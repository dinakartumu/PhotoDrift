import os
import AppKit

enum WallpaperService {
    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static var connectedDisplayIDs: Set<CGDirectDisplayID> {
        Set(NSScreen.screens.compactMap { displayID(for: $0) })
    }

    static func canInitializeDisplay(_ id: CGDirectDisplayID) -> Bool {
        guard let screen = NSScreen.screens.first(where: { displayID(for: $0) == id }) else { return false }
        return canInitializeWallpaper(at: NSWorkspace.shared.desktopImageURL(for: screen))
    }

    static func isShowing(_ url: URL, scaling: WallpaperScaling, on id: CGDirectDisplayID) -> Bool {
        guard let screen = NSScreen.screens.first(where: { displayID(for: $0) == id }) else { return false }
        return isShowing(url, scaling: scaling,
                         currentURL: NSWorkspace.shared.desktopImageURL(for: screen),
                         currentOptions: NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:])
    }

    /// Compares what a display reports for its current Space, normalizing path spelling and
    /// scaling modes that share the same system options.
    nonisolated static func isShowing(
        _ url: URL, scaling: WallpaperScaling,
        currentURL: URL?, currentOptions: [NSWorkspace.DesktopImageOptionKey: Any]
    ) -> Bool {
        guard let currentURL, currentURL.isFileURL else { return false }
        return currentURL.resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
            && Self.scaling(from: currentOptions) == Self.scaling(from: desktopImageOptions(for: scaling))
    }

    nonisolated static func canInitializeWallpaper(at url: URL?) -> Bool {
        // Sandbox denial is indistinguishable from absence in fileExists/isReadableFile.
        // An unrelated URL belongs to the user, even when we cannot inspect its file.
        guard let url else { return true }
        return ownsWallpaper(at: url)
    }

    nonisolated static func ownsWallpaper(at url: URL) -> Bool {
        [ImageCacheManager.previousCacheDirectory, ImageCacheManager.legacyCacheDirectory, WallpaperStore.defaultDirectory]
            .contains { $0.standardizedFileURL == url.deletingLastPathComponent().standardizedFileURL }
    }

    nonisolated static func scaling(from options: [NSWorkspace.DesktopImageOptionKey: Any]) -> WallpaperScaling {
        switch (options[.imageScaling] as? NSNumber)?.uintValue {
        case NSImageScaling.scaleAxesIndependently.rawValue: .stretchToFill
        case NSImageScaling.scaleNone.rawValue: .center
        default: (options[.allowClipping] as? Bool) == true ? .fillScreen : .fitToScreen
        }
    }

    /// Only import this app's own images; never adopt a user's unrelated desktop image.
    static func existingPhotoDriftWallpaper() -> (data: Data, isPNG: Bool, scaling: WallpaperScaling)? {
        for screen in NSScreen.screens {
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen),
                  ownsWallpaper(at: url),
                  let data = try? Data(contentsOf: url)
            else { continue }
            let options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:]
            return (data, url.pathExtension.lowercased() == "png", scaling(from: options))
        }
        return nil
    }

    enum Warning: LocalizedError, Equatable {
        case allDesktopsPermissionDenied
        case allDesktopsAutomationFailed(message: String)

        var errorDescription: String? {
            switch self {
            case .allDesktopsPermissionDenied:
                return "Wallpaper updated for current desktop only. Allow PhotoDrift to control System Events in Privacy & Security > Automation."
            case .allDesktopsAutomationFailed(let message):
                return "Wallpaper updated for current desktop only. \(message)"
            }
        }

        var recoverySuggestion: String? {
            switch self {
            case .allDesktopsPermissionDenied:
                return "Allow PhotoDrift to control System Events in System Settings > Privacy & Security > Automation to update all desktops."
            case .allDesktopsAutomationFailed:
                return nil
            }
        }
    }

    private enum AutomationError: Error {
        case permissionDenied
        case executionFailed(String)
    }

    nonisolated static func desktopImageOptions(for scaling: WallpaperScaling) -> [NSWorkspace.DesktopImageOptionKey: Any] {
        switch scaling {
        case .fillScreen:
            return [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true,
            ]
        case .fitToScreen:
            return [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: false,
            ]
        case .stretchToFill:
            return [
                .imageScaling: NSImageScaling.scaleAxesIndependently.rawValue,
                .allowClipping: true,
            ]
        case .center:
            return [
                .imageScaling: NSImageScaling.scaleNone.rawValue,
                .allowClipping: false,
            ]
        case .tile:
            return [
                .imageScaling: NSImageScaling.scaleNone.rawValue,
                .allowClipping: false,
            ]
        }
    }

    @discardableResult
    static func setWallpaper(
        from url: URL,
        scaling: WallpaperScaling = .fitToScreen,
        applyToAllDesktops: Bool = true,
        displayIDs: Set<CGDirectDisplayID>? = nil
    ) throws -> Warning? {
        let options = desktopImageOptions(for: scaling)
        for screen in NSScreen.screens {
            if let displayIDs {
                guard let id = displayID(for: screen),
                      displayIDs.contains(id) else { continue }
            }
            var opts = options
            opts[.fillColor] = NSColor.black
            let started = ContinuousClock.now
            do {
                try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: opts)
                Log.wallpaper.notice("setDesktopImageURL on \(screen.localizedName, privacy: .public) took \(started.duration(to: .now), privacy: .public)")
            } catch {
                Log.wallpaper.error("setDesktopImageURL on \(screen.localizedName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }

        guard applyToAllDesktops else { return nil }

        do {
            try applyWallpaperToAllDesktops(url: url)
            return nil
        } catch AutomationError.permissionDenied {
            return .allDesktopsPermissionDenied
        } catch AutomationError.executionFailed(let message) {
            return .allDesktopsAutomationFailed(message: message)
        }
    }

    nonisolated static func allDesktopsAppleScript(for url: URL, ensureLaunched: Bool = false) -> String {
        let escapedPath = escapeForAppleScript(url.path)
        let launchPrefix = ensureLaunched ? """
            launch
            repeat 30 times
                try
                    set _desktopCount to count of desktops
                    exit repeat
                on error
                    delay 0.1
                end try
            end repeat

        """ : ""
        return """
        tell application "System Events"
        \(launchPrefix)    -- Apply to every Space/desktop in the active display set.
            repeat with desk in desktops
                set picture of desk to POSIX file "\(escapedPath)"
            end repeat
        end tell
        """
    }

    nonisolated static func escapeForAppleScript(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func applyWallpaperToAllDesktops(url: URL) throws {
        let started = ContinuousClock.now
        defer { Log.wallpaper.notice("All-Spaces update via System Events took \(started.duration(to: .now), privacy: .public)") }
        let script = allDesktopsAppleScript(for: url, ensureLaunched: true)
        let deadline = Date().addingTimeInterval(8)
        var lastRetryError: AutomationError?

        while Date() < deadline {
            do {
                try executeAppleScript(script)
                return
            } catch let retryError as AutomationError {
                if case .permissionDenied = retryError { throw retryError }
                lastRetryError = retryError
                if shouldRetryAfterLaunchingSystemEvents(retryError) {
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                throw retryError
            }
        }

        throw lastRetryError ?? .executionFailed("Timed out while updating all desktops.")
    }

    private static func executeAppleScript(_ source: String) throws {
        guard let script = NSAppleScript(source: source) else {
            throw AutomationError.executionFailed("Failed to compile AppleScript.")
        }

        var errorInfo: NSDictionary?
        script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            throw mapAppleScriptError(errorInfo)
        }
    }

    private static func mapAppleScriptError(_ errorInfo: NSDictionary) -> AutomationError {
        let errorNumber = errorInfo[NSAppleScript.errorNumber] as? Int
        let errorMessage = (errorInfo[NSAppleScript.errorMessage] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if errorNumber == -1743 {
            return .permissionDenied
        }

        if let errorMessage,
           errorMessage.localizedCaseInsensitiveContains("not authorized")
            || errorMessage.localizedCaseInsensitiveContains("not permitted") {
            return .permissionDenied
        }

        if let errorMessage, !errorMessage.isEmpty {
            return .executionFailed(errorMessage)
        }

        if let errorNumber {
            return .executionFailed("AppleScript failed with error \(errorNumber).")
        }

        return .executionFailed("AppleScript failed with an unknown error.")
    }

    private static func shouldRetryAfterLaunchingSystemEvents(_ error: AutomationError) -> Bool {
        guard case .executionFailed(let message) = error else { return false }
        return message.localizedCaseInsensitiveContains("application isn’t running")
            || message.localizedCaseInsensitiveContains("application isn't running")
            || message.localizedCaseInsensitiveContains("not running")
    }
}
