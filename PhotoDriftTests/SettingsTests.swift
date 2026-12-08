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
        AlbumRow(id: "1", title: "Trip 10", count: 4, isSelected: false),
        AlbumRow(id: "2", title: "Trip 2", count: 0, isSelected: true),
        AlbumRow(id: "3", title: "Café", count: 9, isSelected: false),
    ]

    @Test func searchIgnoresCaseAndAccents() {
        #expect(AlbumList.filter(rows, query: "cafe").map(\.id) == ["3"])
        #expect(AlbumList.filter(rows, query: "TRIP").map(\.id) == ["1", "2"])
    }

    @Test func checkedAlbumsComeFirstThenByName() {
        #expect(AlbumList.ordered(rows).map(\.id) == ["2", "3", "1"])
    }

    @Test func backgroundRefreshKeepsRowsInPlace() {
        let shown = [rows[2], rows[0]] // Café, Trip 10
        let fresh = rows + [AlbumRow(id: "4", title: "Aardvark", count: 0, isSelected: true)]
        #expect(AlbumList.keepingOrder(of: shown, fresh).map(\.id) == ["3", "1", "4", "2"])
    }

    @Test func selectedOnlyLimitsTheListAndCombinesWithSearch() {
        #expect(AlbumList.filter(rows, query: "", onlyIDs: ["1", "3"]).map(\.id) == ["1", "3"])
        #expect(AlbumList.filter(rows, query: "trip", onlyIDs: ["1", "3"]).map(\.id) == ["1"])
    }

    @Test func selectedOnlyWithNothingCheckedSaysSo() {
        #expect(AlbumList.emptyState(source: .applePhotos, isConnected: true, allCount: 3, visibleCount: 0, query: "", showingSelectedOnly: true)
            == .noneSelected)
    }

    @Test func blankSearchShowsEverything() {
        #expect(AlbumList.filter(rows, query: "  ") == rows)
    }

    @Test func lightroomCountSuffixIsStripped() {
        #expect(AlbumList.displayTitle("Iceland (123)") == "Iceland")
        #expect(AlbumList.displayTitle("Route (A)") == "Route (A)")
        #expect(AlbumList.displayTitle("(12)") == "(12)")
    }

    @Test func emptyStateExplainsWhyTheListIsEmpty() {
        #expect(AlbumList.emptyState(source: .lightroomCloud, isConnected: false, allCount: 0, visibleCount: 0, query: "")
            == .notConnected(.lightroomCloud))
        #expect(AlbumList.emptyState(source: .applePhotos, isConnected: true, allCount: 0, visibleCount: 0, query: "")
            == .noAlbums(.applePhotos))
        #expect(AlbumList.emptyState(source: .applePhotos, isConnected: true, allCount: 3, visibleCount: 0, query: " zz ")
            == .noMatches("zz"))
        #expect(AlbumList.emptyState(source: .applePhotos, isConnected: true, allCount: 3, visibleCount: 1, query: "t")
            == AlbumsEmptyState.none)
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
