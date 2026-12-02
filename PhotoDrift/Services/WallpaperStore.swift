import Foundation
import CryptoKit

/// Published images are documents owned by the desktop, not disposable downloads.
/// There is no public API to enumerate image references in inactive Spaces, so only a
/// successful all-desktops update retires older snapshots, keeping a few newest for
/// Spaces on displays that were disconnected at the time.
nonisolated struct WallpaperStore {
    static let retainedCount = 10

    struct Wallpaper: Codable, Equatable, Sendable {
        let filename: String
        let scaling: WallpaperScaling
    }

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PhotoDriftWallpapers", isDirectory: true)
    }

    let directory: URL

    init(directory: URL = Self.defaultDirectory) {
        self.directory = directory
    }

    func url(for wallpaper: Wallpaper) -> URL {
        directory.appendingPathComponent(wallpaper.filename)
    }

    func publish(data: Data, isPNG: Bool, scaling: WallpaperScaling) throws -> Wallpaper {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excludedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excludedDirectory.setResourceValues(values)

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let wallpaper = Wallpaper(filename: digest + (isPNG ? ".png" : ".jpg"), scaling: scaling)
        let destination = url(for: wallpaper)
        if FileManager.default.fileExists(atPath: destination.path) {
            // Retirement keeps the newest files; a re-shown image is new again.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
        } else {
            try data.write(to: destination, options: .atomic)
        }
        // Save the intended wallpaper before applying: a crash or a partially successful
        // multi-display update can then recover without waiting for album sync/downloads.
        try JSONEncoder().encode(wallpaper).write(to: manifestURL, options: .atomic)
        return wallpaper
    }

    func restore() -> Wallpaper? {
        guard let data = try? Data(contentsOf: manifestURL),
              let wallpaper = try? JSONDecoder().decode(Wallpaper.self, from: data),
              wallpaper.filename == (wallpaper.filename as NSString).lastPathComponent,
              FileManager.default.fileExists(atPath: url(for: wallpaper).path)
        else { return nil }
        return wallpaper
    }

    /// Deletes all but the `keeping` most recently published images. `current` always survives.
    func retire(keeping: Int = Self.retainedCount, preserving current: Wallpaper) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
        ) else { return }
        let currentURL = url(for: current).standardizedFileURL
        let images = files
            .filter { ["jpg", "png"].contains($0.pathExtension.lowercased()) && $0.standardizedFileURL != currentURL }
            .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (file, _) in images.dropFirst(max(keeping - 1, 0)) {
            try? fm.removeItem(at: file)
        }
    }

    private var manifestURL: URL { directory.appendingPathComponent("current.json") }
}
