import os
import Foundation
import Combine
import SwiftData
import AppKit
import Photos

extension Notification.Name {
    static let shuffleEngineStateChanged = Notification.Name("shuffleEngineStateChanged")
    static let lightroomAuthStateChanged = Notification.Name("lightroomAuthStateChanged")
}

final class ShuffleEngine {
    private(set) var isRunning = false
    private(set) var lastShuffleDate: Date?
    private(set) var nextShuffleDate: Date?
    private(set) var currentSource: String?
    private var taskStatusMessage: String?
    private var wallpaperRefreshError: String?
    private(set) var statusMessage: String? {
        get { wallpaperRefreshError ?? taskStatusMessage }
        set {
            if let newValue, newValue != taskStatusMessage {
                Log.shuffle.notice("Status: \(newValue, privacy: .public)")
            }
            taskStatusMessage = newValue
            wallpaperRefreshError = nil
        }
    }
    private var recoveryPaused = false
    private var isShuffling = false

    private var timerCancellable: AnyCancellable?
    private var observerCancellable: AnyCancellable?
    private var lightroomPollCancellable: AnyCancellable?
    private var selection = ShuffleSelection()
    private let modelContainer: ModelContainer
    private let imageCache: ImageCacheManager
    private let unifiedPool: UnifiedPool
    private let photoObserver = PhotoLibraryObserver()
    let wallpaperCoordinator: WallpaperCoordinator

    init(modelContainer: ModelContainer, wallpaperCoordinator: WallpaperCoordinator = WallpaperCoordinator(), imageCache: ImageCacheManager = .shared) {
        self.imageCache = imageCache
        self.modelContainer = modelContainer
        self.unifiedPool = UnifiedPool(modelContainer: modelContainer)
        self.wallpaperCoordinator = wallpaperCoordinator
        wallpaperCoordinator.shouldRecover = { [weak self] in
            guard let self, !self.recoveryPaused else { return false }
            let context = ModelContext(self.modelContainer)
            let settings = AppSettings.current(in: context)
            let albums = (try? context.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.isSelected }))) ?? []
            return albums.contains { $0.sourceType == .applePhotos ? settings.photosEnabled : settings.lightroomEnabled }
        }
        wallpaperCoordinator.onRefreshError = { [weak self] message in
            guard let self else { return }
            if let message { Log.recovery.error("\(message, privacy: .public)") }
            self.wallpaperRefreshError = message
            self.postStateChange()
        }
    }

    var intervalMinutes: Int {
        let context = ModelContext(modelContainer)
        return AppSettings.current(in: context).shuffleIntervalMinutes
    }

    func syncAssets(forAlbumID albumID: String) async {
        await unifiedPool.syncAssets(forAlbumID: albumID)
    }

    func clearAssetsIfAlbumDeselected(forAlbumID albumID: String) async {
        await unifiedPool.clearAssetsIfAlbumDeselected(forAlbumID: albumID)
    }

    @discardableResult
    func setAlbumSelection(forAlbumID albumID: String, isSelected: Bool) async -> Bool {
        await unifiedPool.setAlbumSelection(forAlbumID: albumID, isSelected: isSelected)
    }

    func setAlbumsSelection(for source: SourceType, isSelected: Bool) async -> [String] {
        await unifiedPool.setAlbumsSelection(for: source, isSelected: isSelected)
    }

    func start() {
        guard !isRunning else { return }
        Log.shuffle.notice("Started; shuffling every \(self.intervalMinutes, privacy: .public) minutes")
        isRunning = true
        recoveryPaused = false
        wallpaperCoordinator.restoreAfterLaunchOrWake()
        scheduleNext()
        startObservers()
        cleanStaleCacheEntries()
        postStateChange()
    }

    private func cleanStaleCacheEntries() {
        Task {
            do {
                let pool = try await unifiedPool.buildPool()
                let validKeys = Set(pool.map { ImageCacheManager.cacheKey(for: $0.id) })
                await imageCache.removeStaleEntries(validKeys: validKeys)
            } catch {
                // Non-critical — stale entries will be evicted by LRU
            }
        }
    }

    func stop() {
        Log.shuffle.notice("Paused")
        isRunning = false
        recoveryPaused = true
        wallpaperCoordinator.cancelRefresh(discardPendingApplication: true)
        timerCancellable?.cancel()
        timerCancellable = nil
        nextShuffleDate = nil
        stopObservers()
        postStateChange()
    }

    func shuffleNow() async {
        Log.shuffle.notice("Shuffle requested")
        await performShuffle()
        if isRunning {
            scheduleNext()
        }
    }

    private func startObservers() {
        let photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if photosStatus == .authorized || photosStatus == .limited {
            photoObserver.startObserving()
            observerCancellable = photoObserver.debouncedChanges
                .sink { [weak self] in
                    guard let self else { return }
                    Task {
                        await self.unifiedPool.syncPhotosAlbums()
                    }
                }
        }

        // Poll Lightroom every 15 minutes
        let context = ModelContext(modelContainer)
        let settings = AppSettings.current(in: context)
        if settings.lightroomEnabled {
            lightroomPollCancellable = Timer.publish(every: 900, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    guard let self else { return }
                    Task {
                        await self.unifiedPool.syncLightroomAlbums()
                    }
                }
        }
    }

    private func stopObservers() {
        photoObserver.stopObserving()
        observerCancellable?.cancel()
        observerCancellable = nil
        lightroomPollCancellable?.cancel()
        lightroomPollCancellable = nil
    }

    private func scheduleNext() {
        timerCancellable?.cancel()
        let interval = TimeInterval(intervalMinutes * 60)
        nextShuffleDate = Date().addingTimeInterval(interval)

        timerCancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    Log.shuffle.info("Scheduled shuffle")
                    await self.performShuffle()
                    self.scheduleNext()
                }
            }
    }

    @MainActor
    private func performShuffle() async {
        guard !isShuffling else {
            Log.shuffle.notice("Shuffle ignored: the previous one is still running")
            return
        }
        isShuffling = true
        let started = ContinuousClock.now
        defer {
            isShuffling = false
            Log.shuffle.info("Shuffle finished in \(started.duration(to: .now), privacy: .public)")
        }
        let context = ModelContext(modelContainer)
        let settings = AppSettings.current(in: context)
        let scaling = settings.wallpaperScaling
        let applyToAllDesktops = settings.applyToAllDesktops

        var pool: [UnifiedPool.PoolEntry]
        do {
            pool = try await unifiedPool.buildPool()
        } catch {
            statusMessage = "Error loading albums: \(error.localizedDescription)"
            postStateChange()
            return
        }

        if pool.isEmpty {
            statusMessage = "Syncing selected albums…"
            postStateChange()

            let syncFailures = await unifiedPool.syncSelectedAlbums()

            do {
                pool = try await unifiedPool.buildPool()
            } catch {
                statusMessage = "Error loading albums: \(error.localizedDescription)"
                postStateChange()
                return
            }

            if !syncFailures.isEmpty && pool.isEmpty {
                statusMessage = syncFailures[0]
                postStateChange()
                return
            }
        }

        guard !pool.isEmpty else {
            let selectedDescriptor = FetchDescriptor<Album>(
                predicate: #Predicate { $0.isSelected == true }
            )
            let selectedAlbums = (try? context.fetch(selectedDescriptor)) ?? []
            let enabledSelectedAlbums = selectedAlbums.filter { album in
                switch album.sourceType {
                case .applePhotos: settings.photosEnabled
                case .lightroomCloud: settings.lightroomEnabled
                }
            }
            if enabledSelectedAlbums.isEmpty, !selectedAlbums.isEmpty {
                statusMessage = "Selected albums are disabled in Sources"
            } else {
                statusMessage = !enabledSelectedAlbums.isEmpty ? "No synced photos yet" : "No photos available"
            }
            postStateChange()
            return
        }

        let cachedKeys = await imageCache.cachedKeys()
        let downloadedIDs = Set(pool.lazy.map(\.id).filter { cachedKeys.contains(ImageCacheManager.cacheKey(for: $0)) })
        guard let pick = selection.select(from: pool, preferring: downloadedIDs) else {
            Log.shuffle.error("No photo could be picked from a pool of \(pool.count, privacy: .public)")
            return
        }
        Log.shuffle.info("Picked a \(pick.sourceType.rawValue, privacy: .public) photo \(pick.id, privacy: .private) from \(pool.count, privacy: .public)")

        statusMessage = "Fetching photo…"
        postStateChange()

        do {
            // Check cache first
            let key = ImageCacheManager.cacheKey(for: pick.id)
            if let cachedData = await imageCache.data(forKey: key) {
                Log.shuffle.notice("Using the prefetched copy")
                let warning: WallpaperService.Warning?
                do {
                    warning = try setWallpaper(
                        imageData: cachedData,
                        scaling: scaling,
                        applyToAllDesktops: applyToAllDesktops,
                        onApplied: { [weak self] in self?.recordApplied(pick) }
                    )
                } catch let error as WallpaperCoordinator.ApplicationError {
                    // Report before yielding: recovery may succeed during cache cleanup.
                    statusMessage = nil
                    wallpaperRefreshError = error.localizedDescription
                    postStateChange()
                    await imageCache.remove(forKey: key)
                    return
                }
                statusMessage = wallpaperWarningMessage(from: warning)
                postStateChange()
                // Consume only after durable publication, so disk errors preserve downloads.
                await imageCache.remove(forKey: key)
                prefetchInBackground(pool: pool)
                return
            }

            let downloadStarted = ContinuousClock.now
            let imageData: Data
            defer {
                Log.shuffle.notice("Fetched the photo in \(downloadStarted.duration(to: .now), privacy: .public)")
            }
            switch pick.sourceType {
            case .applePhotos:
                imageData = try await PhotoKitConnector.shared.requestImage(assetID: pick.id)
            case .lightroomCloud:
                imageData = try await LightroomConnector.shared.downloadImage(assetID: pick.id)
            }

            let warning = try setWallpaper(
                imageData: imageData,
                scaling: scaling,
                applyToAllDesktops: applyToAllDesktops,
                onApplied: { [weak self] in self?.recordApplied(pick) }
            )
            statusMessage = wallpaperWarningMessage(from: warning)

            postStateChange()
            prefetchInBackground(pool: pool)
        } catch let error as AdobeAuthError where error == .noRefreshToken {
            Log.auth.error("Lightroom session expired during shuffle")
            statusMessage = "Lightroom: please sign in again"
            NotificationCenter.default.post(name: .lightroomAuthStateChanged, object: nil)
            postStateChange()
        } catch let error as URLError {
            Log.shuffle.error("Network error fetching the photo: \(error.localizedDescription, privacy: .public)")
            // Network offline — try Photos-only fallback
            let photosOnly = pool.filter { $0.sourceType == .applePhotos }
            if let fallback = photosOnly.randomElement() {
                do {
                    let data = try await PhotoKitConnector.shared.requestImage(assetID: fallback.id)
                    let warning = try setWallpaper(
                        imageData: data,
                        scaling: scaling,
                        applyToAllDesktops: applyToAllDesktops,
                        onApplied: { [weak self] in self?.recordApplied(fallback, offline: true) }
                    )
                    statusMessage = wallpaperWarningMessage(from: warning)
                } catch let error as WallpaperCoordinator.ApplicationError {
                    statusMessage = nil
                    wallpaperRefreshError = error.localizedDescription
                } catch {
                    statusMessage = "Offline, no cached photos available"
                }
            } else {
                statusMessage = "Network offline"
            }
            postStateChange()
        } catch let error as WallpaperCoordinator.ApplicationError {
            statusMessage = nil
            wallpaperRefreshError = error.localizedDescription
            postStateChange()
        } catch {
            statusMessage = "Error: \(error.localizedDescription)"
            postStateChange()
        }
    }

    private func setWallpaper(
        imageData: Data,
        scaling: WallpaperScaling,
        applyToAllDesktops: Bool,
        onApplied: @escaping () -> Void
    ) throws -> WallpaperService.Warning? {
        if scaling == .fitToScreen,
           let composited = GradientRenderer.composite(imageData: imageData, screenSize: ScreenUtility.targetSize) {
            return try wallpaperCoordinator.publish(
                data: composited, isPNG: false, scaling: .fillScreen,
                applyToAllDesktops: applyToAllDesktops, onApplied: onApplied
            )
        }
        // Center and Tile draw pixels 1:1, so resizing would change what they show.
        let data = scaling == .center || scaling == .tile
            ? imageData
            : WallpaperDownscaler.downscaled(imageData: imageData, toCover: ScreenUtility.allTargetSizes) ?? imageData
        return try wallpaperCoordinator.publish(
            data: data, isPNG: false, scaling: scaling,
            applyToAllDesktops: applyToAllDesktops, onApplied: onApplied
        )
    }

    private func wallpaperWarningMessage(from warning: WallpaperService.Warning?) -> String? {
        guard let warning else { return nil }
        if let description = warning.errorDescription,
           let suggestion = warning.recoverySuggestion {
            return "\(description) \(suggestion)"
        }
        return warning.errorDescription
    }

    private func postStateChange() {
        NotificationCenter.default.post(name: .shuffleEngineStateChanged, object: self)
    }

    private func recordApplied(_ pick: UnifiedPool.PoolEntry, offline: Bool = false) {
        selection.addToHistory(pick.id)
        lastShuffleDate = Date()
        currentSource = offline ? "Photos (offline)" : pick.sourceType == .applePhotos ? "Photos" : "Lightroom"
    }

    @MainActor
    func handleLightroomAuthStateChanged(signedIn: Bool) {
        guard signedIn, taskStatusMessage == "Lightroom: please sign in again" else { return }
        taskStatusMessage = nil
        postStateChange()
    }

    /// Entries worth warming the cache with: not shown recently, capped, in random order.
    /// Pure over its inputs, so it carries no isolation.
    nonisolated static func prefetchCandidates(
        from pool: [UnifiedPool.PoolEntry],
        excluding recentIDs: [String],
        limit: Int = 3
    ) -> [UnifiedPool.PoolEntry] {
        let recent = Set(recentIDs)
        return Array(pool.filter { !recent.contains($0.id) }.shuffled().prefix(limit))
    }

    private func prefetchInBackground(pool: [UnifiedPool.PoolEntry]) {
        // Read the history here, on the engine's own actor. Reaching for `selection` from
        // inside the detached task races the main actor mutating it after each shuffle.
        let candidates = Self.prefetchCandidates(from: pool, excluding: selection.recentHistory)

        Task.detached { [imageCache] in
            for candidate in candidates {
                let key = ImageCacheManager.cacheKey(for: candidate.id)
                let cached = await imageCache.retrieve(forKey: key)
                if cached != nil { continue }

                do {
                    switch candidate.sourceType {
                    case .applePhotos:
                        let data = try await PhotoKitConnector.shared.requestImage(assetID: candidate.id)
                        _ = try await imageCache.store(data: data, forKey: key)
                    case .lightroomCloud:
                        let data = try await LightroomConnector.shared.downloadImage(assetID: candidate.id)
                        _ = try await imageCache.store(data: data, forKey: key)
                    }
                } catch {
                    // Prefetch failures are non-critical
                }
            }
        }
    }

    func handleWake() {
        wallpaperCoordinator.restoreAfterLaunchOrWake()
        guard isRunning else { return }
        if let next = nextShuffleDate, Date() > next {
            Task { await shuffleNow() }
        } else {
            scheduleNext()
        }
    }
}
