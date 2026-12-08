import Testing
import AppKit
@testable import PhotoDrift

@MainActor
struct MainMenuTests {
    private func item(withKey key: String, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem? {
        AppDelegate.makeMainMenu().items
            .compactMap(\.submenu)
            .flatMap(\.items)
            .first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
    }

    @Test func commandWClosesTheFrontWindow() throws {
        let close = try #require(item(withKey: "w"))
        #expect(close.action == #selector(NSWindow.performClose(_:)))
    }

    @Test func editingShortcutsReachTheResponderChain() throws {
        #expect(try #require(item(withKey: "c")).action == #selector(NSText.copy(_:)))
        #expect(try #require(item(withKey: "v")).action == #selector(NSText.paste(_:)))
        #expect(try #require(item(withKey: "z")).action == Selector(("undo:")))
        #expect(try #require(item(withKey: "z", modifiers: [.command, .shift])).action == Selector(("redo:")))
    }

    @Test func menuTitlesUseTheEllipsisCharacter() {
        let titles = AppDelegate.makeMainMenu().items.compactMap(\.submenu).flatMap(\.items).map(\.title)
        #expect(titles.contains("Settings…"))
        #expect(!titles.contains { $0.hasSuffix("...") })
    }
}

struct AlbumListTests {
    private let rows = [
        AlbumRow(id: "1", title: "Trip 10", count: 4, source: .applePhotos, isSelected: false),
        AlbumRow(id: "2", title: "Trip 2", count: 0, source: .applePhotos, isSelected: true),
        AlbumRow(id: "3", title: "Café", count: 9, source: .applePhotos, isSelected: false),
        AlbumRow(id: "4", title: "Trip LR", count: 0, source: .lightroomCloud, isSelected: false),
    ]

    @Test func searchIgnoresCaseAndAccents() {
        #expect(AlbumList.filter(rows, query: "cafe").map(\.id) == ["3"])
        #expect(AlbumList.filter(rows, query: "TRIP").map(\.id) == ["1", "2", "4"])
    }

    @Test func blankSearchShowsEverything() {
        #expect(AlbumList.filter(rows, query: "  ") == rows)
    }

    @Test func pickerOffersOnlyThatSourcesAlbumsNotAlreadyInUse() {
        #expect(AlbumList.candidates(rows, source: .applePhotos, query: "").map(\.id) == ["1", "3"])
        #expect(AlbumList.candidates(rows, source: .applePhotos, query: "trip").map(\.id) == ["1"])
        #expect(AlbumList.candidates(rows, source: .lightroomCloud, query: "").map(\.id) == ["4"])
    }

    @Test func countShowsCountingUntilTheAlbumHasLoaded() {
        #expect(AlbumList.countText(0, isCounting: true) == "Counting…")
        #expect(AlbumList.countText(0, isCounting: false) == "")
        #expect(AlbumList.countText(24, isCounting: true) == "24 items")
    }

    @Test func countsUseTheRightPlural() {
        #expect(AlbumList.chosenCount(1) == "1 album chosen")
        #expect(AlbumList.chosenCount(3) == "3 albums chosen")
        #expect(AlbumList.albumCount(1) == "1 album")
        #expect(AlbumList.itemCount(1) == "1 item")
        #expect(AlbumList.itemCount(12) == "12 items")
    }

    @Test func lightroomCountSuffixIsStripped() {
        #expect(AlbumList.displayTitle("Iceland (123)") == "Iceland")
        #expect(AlbumList.displayTitle("Route (A)") == "Route (A)")
        #expect(AlbumList.displayTitle("(12)") == "(12)")
    }

    @Test func pickerEmptyStateExplainsWhyTheListIsEmpty() {
        func state(_ connected: Bool, _ all: Int, _ unadded: Int, _ visible: Int, _ query: String = "") -> AlbumPickerEmptyState {
            AlbumList.pickerEmptyState(source: .lightroomCloud, isConnected: connected, sourceCount: all,
                                       unaddedCount: unadded, visibleCount: visible, query: query)
        }
        #expect(state(false, 0, 0, 0) == .notConnected(.lightroomCloud))
        #expect(state(true, 0, 0, 0) == .noAlbums(.lightroomCloud))
        #expect(state(true, 5, 0, 0) == .allAdded(.lightroomCloud))
        #expect(state(true, 5, 2, 0, " zz ") == .noMatches("zz"))
        #expect(state(true, 5, 2, 2) == AlbumPickerEmptyState.none)
    }

    @Test func albumsFromAnUnusableSourceSayWhy() {
        var availability = SourceAvailability()
        #expect(availability.problem(for: .applePhotos) == nil)
        availability.lightroomConnected = false
        #expect(availability.problem(for: .lightroomCloud) == "Not signed in")
        availability.lightroomEnabled = false
        #expect(availability.problem(for: .lightroomCloud) == "Turned off in Sources")
    }
}

@MainActor
struct ShuffleIntervalTitleTests {
    @Test func intervalsReadNaturally() {
        #expect(GeneralSettingsViewController.intervalTitle(minutes: 15) == "Every 15 minutes")
        #expect(GeneralSettingsViewController.intervalTitle(minutes: 60) == "Every hour")
        #expect(GeneralSettingsViewController.intervalTitle(minutes: 240) == "Every 4 hours")
    }
}
