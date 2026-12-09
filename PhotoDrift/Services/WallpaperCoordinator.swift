import os
import AppKit

/// Owns the last published wallpaper and recovery after WindowServer transitions.
@MainActor
final class WallpaperCoordinator {
    typealias Apply = (URL, WallpaperScaling, Bool, Set<CGDirectDisplayID>?) throws -> WallpaperService.Warning?
    typealias Sleep = (Duration) async throws -> Void

    private let store: WallpaperStore
    private let apply: Apply
    private let sleep: Sleep
    private let appliesToAllDesktops: () -> Bool
    private var pendingApplication: (() -> Void)?
    private let canInitializeDisplay: (CGDirectDisplayID) -> Bool
    private let isShowing: (CGDirectDisplayID, URL, WallpaperScaling) -> Bool
    private let displayIDs: () -> Set<CGDirectDisplayID>
    private var knownDisplayIDs: Set<CGDirectDisplayID>
    var shouldRecover: () -> Bool = { true }
    private let legacyWallpaper: () -> (data: Data, isPNG: Bool, scaling: WallpaperScaling)?
    private var current: WallpaperStore.Wallpaper?
    private(set) var refreshTask: Task<Void, Never>?
    // The all-desktops AppleScript waits for System Events in a nested run loop, so Space and
    // screen notifications (launching System Events posts some) arrive mid-shuffle. Handling
    // them there started a recovery round of reads and re-sends while WallpaperAgent was still
    // committing the new image; hold them until the shuffle finishes instead.
    private var isApplyingShuffle = false
    private var spaceChangedDuringShuffle = false
    private var screensChangedDuringShuffle = false
    var onRefreshError: ((String?) -> Void)?

    struct ApplicationError: LocalizedError {
        let underlying: Error
        var errorDescription: String? { "Wallpaper refresh failed: \(underlying.localizedDescription)" }
    }

    init(
        store: WallpaperStore = WallpaperStore(),
        appliesToAllDesktops: @escaping () -> Bool = { WallpaperTargetPreferences.applyToAllDesktops },
        legacyWallpaper: @escaping () -> (data: Data, isPNG: Bool, scaling: WallpaperScaling)? = { WallpaperService.existingPhotoDriftWallpaper() },
        displayIDs: @escaping () -> Set<CGDirectDisplayID> = { WallpaperService.connectedDisplayIDs },
        canInitializeDisplay: @escaping (CGDirectDisplayID) -> Bool = { WallpaperService.canInitializeDisplay($0) },
        isShowing: @escaping (CGDirectDisplayID, URL, WallpaperScaling) -> Bool = { WallpaperService.isShowing($1, scaling: $2, on: $0) },
        apply: @escaping Apply = { try WallpaperService.setWallpaper(from: $0, scaling: $1, applyToAllDesktops: $2, displayIDs: $3) },
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.appliesToAllDesktops = appliesToAllDesktops
        self.legacyWallpaper = legacyWallpaper
        self.apply = apply
        self.sleep = sleep
        self.canInitializeDisplay = canInitializeDisplay
        self.isShowing = isShowing
        self.displayIDs = displayIDs
        knownDisplayIDs = displayIDs()
        current = store.restore()
    }

    deinit { refreshTask?.cancel() }

    @discardableResult
    func publish(data: Data, isPNG: Bool, scaling: WallpaperScaling, applyToAllDesktops: Bool, onApplied: (() -> Void)? = nil) throws -> WallpaperService.Warning? {
        current = try store.publish(data: data, isPNG: isPNG, scaling: scaling)
        pendingApplication = onApplied
        cancelRefresh()
        guard let current else { return nil }
        let started = ContinuousClock.now
        Log.wallpaper.notice("Applying new wallpaper (\(String(describing: current.scaling), privacy: .public), all Spaces: \(applyToAllDesktops, privacy: .public))")
        isApplyingShuffle = true
        do {
            // Apply a successful shuffle once. WallpaperAgent rebuilds the desktop for every
            // request, showing the default image while it does; a Space transition that
            // races this call is handled afterwards by handleEventsHeldDuringShuffle.
            let warning = try apply(store.url(for: current), current.scaling, applyToAllDesktops, nil)
            // Without a confirmed all-desktops update, other Spaces may still show older images.
            if applyToAllDesktops, warning == nil { store.retire(preserving: current) }
            if let warning {
                Log.wallpaper.error("Applied with a warning after \(started.duration(to: .now), privacy: .public): \(warning.errorDescription ?? "unknown", privacy: .public)")
            } else {
                Log.wallpaper.notice("Applied new wallpaper in \(started.duration(to: .now), privacy: .public)")
            }
            completePendingApplication()
            onRefreshError?(nil)
            // Only a confirmed all-desktops update has already reached every Space.
            handleEventsHeldDuringShuffle(everySpaceCovered: applyToAllDesktops && warning == nil)
            return warning
        } catch {
            Log.wallpaper.error("Applying new wallpaper failed after \(started.duration(to: .now), privacy: .public): \(error.localizedDescription, privacy: .public)")
            // A delayed call cannot be bound to a Space with public APIs. In current-desktop
            // mode, apply once so a fast Space switch can never receive a stale retry.
            if applyToAllDesktops {
                scheduleRetries(requiresAllDesktops: true)
            } else {
                pendingApplication = nil
            }
            // Pending retries already cover a Space switch; in current-desktop mode it is ignored.
            handleEventsHeldDuringShuffle(everySpaceCovered: true)
            throw ApplicationError(underlying: error)
        }
    }

    func activeSpaceChanged() {
        guard !isApplyingShuffle else {
            Log.recovery.notice("Active Space changed during a shuffle; holding until it finishes")
            spaceChangedDuringShuffle = true
            return
        }
        Log.recovery.notice("Active Space changed")
        refresh(requiresAllDesktops: true)
    }

    func screensChanged() {
        guard !isApplyingShuffle else {
            Log.recovery.notice("Screens changed during a shuffle; holding until it finishes")
            screensChangedDuringShuffle = true
            return
        }
        let connected = displayIDs()
        Log.recovery.notice("Screens changed: \(connected.count, privacy: .public) connected")
        let added = connected.subtracting(knownDisplayIDs)
        knownDisplayIDs = connected
        if appliesToAllDesktops() {
            refresh(requiresAllDesktops: true)
        } else {
            cancelRefresh()
            let targets = Set(added.filter(canInitializeDisplay))
            guard shouldRecover(), !targets.isEmpty else { return }
            // Preserve existing desktops and custom images on reconnected displays.
            reapplyCurrent(displayIDs: targets)
        }
    }

    func restoreAfterLaunchOrWake() {
        Log.recovery.notice("Restoring wallpaper after launch or wake")
        guard shouldRecover() else { cancelRefresh(); return }
        // Upgrade from versions that kept the current URL only in memory. Import a
        // readable PhotoDrift desktop image before album synchronization can delay us.
        if current == nil, let legacy = legacyWallpaper() {
            do {
                current = try store.publish(data: legacy.data, isPNG: legacy.isPNG, scaling: legacy.scaling)
            } catch {
                onRefreshError?("Wallpaper refresh failed: \(error.localizedDescription)")
            }
        }
        refresh(requiresAllDesktops: true)
    }

    func cancelRefresh(discardPendingApplication: Bool = false) {
        if discardPendingApplication { pendingApplication = nil }
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func handleEventsHeldDuringShuffle(everySpaceCovered: Bool) {
        isApplyingShuffle = false
        let spaceChanged = spaceChangedDuringShuffle
        let screensChanged = screensChangedDuringShuffle
        spaceChangedDuringShuffle = false
        screensChangedDuringShuffle = false
        // A notification without a display change (System Events launching, a resolution
        // tweak) needs nothing; the shuffle already sent the image to every screen.
        if screensChanged, displayIDs() != knownDisplayIDs {
            self.screensChanged()
        } else if spaceChanged, !everySpaceCovered {
            activeSpaceChanged()
        } else if spaceChanged || screensChanged {
            Log.recovery.notice("Ignoring Space/screen change from during the shuffle; every desktop already has the image")
        }
    }

    private func refresh(requiresAllDesktops: Bool) {
        cancelRefresh()
        guard shouldRecover(), current != nil, !requiresAllDesktops || appliesToAllDesktops() else { return }
        reapplyCurrent()
        scheduleRetries(requiresAllDesktops: requiresAllDesktops)
    }

    private func scheduleRetries(requiresAllDesktops: Bool) {
        cancelRefresh()
        refreshTask = Task { [weak self, sleep] in
            // Offsets of 250 ms, 1 s, and 2 s cover display attachment and Space animation.
            // A new event replaces this sequence; no final event is discarded.
            for delay in [Duration.milliseconds(250), .milliseconds(750), .seconds(1)] {
                do {
                    try Task.checkCancellation()
                    try await sleep(delay)
                    try Task.checkCancellation()
                } catch { return }
                guard let self, self.shouldRecover(), !requiresAllDesktops || self.appliesToAllDesktops() else { return }
                self.reapplyCurrent()
            }
        }
    }

    private func completePendingApplication() {
        let completion = pendingApplication
        pendingApplication = nil
        completion?()
    }

    private func reapplyCurrent(displayIDs: Set<CGDirectDisplayID>? = nil) {
        guard let current else { return }
        let url = store.url(for: current)
        // Every request makes WallpaperAgent rebuild the desktop, flashing the default image
        // even when nothing changes. Only send it to displays whose Space shows something else.
        let targets = (displayIDs ?? self.displayIDs()).filter { !isShowing($0, url, current.scaling) }
        do {
            // Uses the existing local file; transition recovery never downloads, renders,
            // or invokes the synchronous all-desktops AppleScript.
            if targets.isEmpty {
                Log.recovery.notice("Every screen already shows the current wallpaper")
            } else {
                Log.recovery.notice("Re-applying the current wallpaper to \(targets.count, privacy: .public) screen(s)")
                _ = try apply(url, current.scaling, false, targets)
            }
            if displayIDs == nil { completePendingApplication() }
            onRefreshError?(nil)
        } catch {
            onRefreshError?("Wallpaper refresh failed: \(error.localizedDescription)")
        }
    }
}
