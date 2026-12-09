import Foundation

/// Published images are documents owned by the desktop, not disposable downloads.
/// There is no public API to enumerate image references in inactive Spaces, so only a
/// successful all-desktops update retires older snapshots, keeping a few newest for
/// Spaces on displays that were disconnected at the time.
///
/// Images go into a fixed set of file names (`wallpaper-0.jpg` … `wallpaper-9.jpg`).
/// macOS's image wallpaper extension remembers every file URL it is ever given and
/// re-resolves the whole list on each change; one new name per shuffle grew it to
/// 1,755 entries and made each wallpaper change take over 30 seconds. Reusing names
/// keeps that list at `slotCount` entries. macOS shows the new contents of a reused
/// name, because the name being applied is never the one currently on screen.
nonisolated struct WallpaperStore {
    static let retainedCount = 10
    static let slotCount = retainedCount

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

        let slot = nextSlot()
        let wallpaper = Wallpaper(filename: Self.filename(slot: slot, isPNG: isPNG), scaling: scaling)
        // A slot holds one image; drop its copy in the other format.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.filename(slot: slot, isPNG: !isPNG)))
        try data.write(to: url(for: wallpaper), options: .atomic)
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

    static func filename(slot: Int, isPNG: Bool) -> String {
        "wallpaper-\(slot)" + (isPNG ? ".png" : ".jpg")
    }

    /// An empty slot if there is one, otherwise the least recently written slot. Never the
    /// slot on screen: macOS ignores a request for the URL it already shows.
    private func nextSlot() -> Int {
        let fm = FileManager.default
        let current = (try? Data(contentsOf: manifestURL))
            .flatMap { try? JSONDecoder().decode(Wallpaper.self, from: $0) }?.filename
        func written(_ slot: Int) -> Date? {
            [true, false].compactMap { isPNG -> Date? in
                let path = directory.appendingPathComponent(Self.filename(slot: slot, isPNG: isPNG)).path
                return (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            }.max()
        }
        let candidates = (0..<Self.slotCount).filter {
            current != Self.filename(slot: $0, isPNG: true) && current != Self.filename(slot: $0, isPNG: false)
        }
        if let empty = candidates.first(where: { written($0) == nil }) { return empty }
        return candidates.min { (written($0) ?? .distantPast) < (written($1) ?? .distantPast) } ?? 0
    }

    private var manifestURL: URL { directory.appendingPathComponent("current.json") }
}
