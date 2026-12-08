import OSLog

/// PhotoDrift's unified-log categories. Read them with
/// `/usr/bin/log stream --predicate 'subsystem == "com.dinakartumu.PhotoDrift"' --level debug`
/// or in Console.app filtered to the subsystem. Album names and photo IDs stay private
/// (redacted unless a profile enables private data); counts, timings and errors are public.
nonisolated enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "com.dinakartumu.PhotoDrift"

    /// Launch, quit, other running copies.
    static let app = Logger(subsystem: subsystem, category: "app")
    /// Choosing and fetching the next photo.
    static let shuffle = Logger(subsystem: subsystem, category: "shuffle")
    /// Requests to macOS to change the desktop picture.
    static let wallpaper = Logger(subsystem: subsystem, category: "wallpaper")
    /// Re-applying the current wallpaper after Space, screen, launch and wake changes.
    static let recovery = Logger(subsystem: subsystem, category: "recovery")
    /// Loading album and photo lists from Apple Photos and Lightroom.
    static let sync = Logger(subsystem: subsystem, category: "sync")
    /// Adobe sign-in, sign-out and token refresh.
    static let auth = Logger(subsystem: subsystem, category: "auth")
    /// Changes made in the Settings window.
    static let settings = Logger(subsystem: subsystem, category: "settings")
}
