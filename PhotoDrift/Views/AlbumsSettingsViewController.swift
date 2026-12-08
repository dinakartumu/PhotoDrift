import AppKit
import Photos
import SwiftData

/// One album as the Albums tab shows it.
nonisolated struct AlbumRow: Equatable {
    let id: String
    let title: String
    let count: Int
    var isSelected: Bool
}

/// What the Albums tab shows in place of the list when the list would be empty.
nonisolated enum AlbumsEmptyState: Equatable {
    case none
    case notConnected(SourceType)
    case noAlbums(SourceType)
    case noMatches(String)
}

nonisolated enum AlbumList {
    /// Rows sorted the way Finder sorts names, with Lightroom's trailing " (123)" counts
    /// moved out of the title.
    @MainActor static func rows(from albums: [Album]) -> [AlbumRow] {
        albums
            .map { AlbumRow(id: $0.id, title: displayTitle($0.name), count: $0.assetCount, isSelected: $0.isSelected) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func filter(_ rows: [AlbumRow], query: String) -> [AlbumRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { $0.title.localizedStandardContains(query) }
    }

    static func emptyState(
        source: SourceType,
        isConnected: Bool,
        allCount: Int,
        visibleCount: Int,
        query: String
    ) -> AlbumsEmptyState {
        if allCount == 0 {
            return isConnected ? .noAlbums(source) : .notConnected(source)
        }
        if visibleCount == 0 {
            return .noMatches(query.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .none
    }

    static func displayTitle(_ rawName: String) -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.hasSuffix(")"),
              let openParen = name.lastIndex(of: "("),
              openParen > name.startIndex else {
            return name
        }

        let closeParen = name.index(before: name.endIndex)
        let countText = name[name.index(after: openParen)..<closeParen]
        guard !countText.isEmpty, countText.allSatisfy(\.isNumber) else {
            return name
        }

        let prefix = name[..<openParen]
        guard prefix.hasSuffix(" ") else { return name }
        return String(prefix.dropLast())
    }
}

final class AlbumsSettingsViewController: NSViewController, SettingsPane {
    static let selectedSourceDefaultsKey = "PhotoDrift.settingsAlbumsSource"

    private let modelContainer: ModelContainer
    private let shuffleEngine: ShuffleEngine

    var onShowSources: (() -> Void)?
    var paneContentSize: NSSize { NSSize(width: settingsPaneWidth, height: 480) }

    private var sourceTabs: NSSegmentedControl!
    private var noticeRow: NSStackView!
    private var noticeLabel: NSTextField!
    private var searchField: NSSearchField!
    private var selectAllButton: NSButton!
    private var deselectAllButton: NSButton!
    private var tableView: AlbumTableView!
    private var tableScrollView: NSScrollView!
    private var emptyStateView: NSStackView!
    private var emptyTitleLabel: NSTextField!
    private var emptyDetailLabel: NSTextField!
    private var emptyButton: NSButton!
    private var footerLabel: NSTextField!

    private var allRows: [AlbumRow] = []
    private var visibleRows: [AlbumRow] = []
    private var isConnected = true
    private var lightroomSignedIn = false

    private var currentSource: SourceType {
        sourceTabs.selectedSegment == 1 ? .lightroomCloud : .applePhotos
    }

    init(modelContainer: ModelContainer, shuffleEngine: ShuffleEngine) {
        self.modelContainer = modelContainer
        self.shuffleEngine = shuffleEngine
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        sourceTabs = NSSegmentedControl(
            labels: [String(localized: "Apple Photos"), String(localized: "Adobe Lightroom")],
            trackingMode: .selectOne,
            target: self,
            action: #selector(sourceTabChanged(_:))
        )
        sourceTabs.selectedSegment = UserDefaults.standard.integer(forKey: Self.selectedSourceDefaultsKey) == 1 ? 1 : 0
        sourceTabs.setAccessibilityLabel(String(localized: "Album source"))

        // Shown when the chosen source is switched off in Sources.
        noticeLabel = NSTextField(wrappingLabelWithString: "")
        noticeLabel.textColor = .secondaryLabelColor
        noticeLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        noticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let noticeIcon = NSImageView(image: NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil) ?? NSImage())
        noticeIcon.contentTintColor = .secondaryLabelColor
        let noticeButton = NSButton(title: String(localized: "Open Sources"), target: self, action: #selector(showSources))
        noticeButton.controlSize = .small
        noticeRow = NSStackView(views: [noticeIcon, noticeLabel, noticeButton])
        noticeRow.orientation = .horizontal
        noticeRow.alignment = .centerY
        noticeRow.spacing = 6

        searchField = NSSearchField()
        searchField.placeholderString = String(localized: "Search Albums")
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)

        selectAllButton = NSButton(title: String(localized: "Select All"), target: self, action: #selector(selectAllVisible))
        deselectAllButton = NSButton(title: String(localized: "Deselect All"), target: self, action: #selector(deselectAllVisible))
        let toolbarRow = NSStackView(views: [searchField, selectAllButton, deselectAllButton])
        toolbarRow.orientation = .horizontal
        toolbarRow.alignment = .centerY
        toolbarRow.spacing = 8

        tableView = AlbumTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("album"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .fullWidth
        tableView.rowHeight = 24
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsTypeSelect = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(toggleClickedRow)
        tableView.onToggleSelection = { [weak self] in self?.toggleSelectedRows() }
        tableView.setAccessibilityLabel(String(localized: "Albums"))

        tableScrollView = NSScrollView()
        tableScrollView.documentView = tableView
        tableScrollView.hasVerticalScroller = true
        tableScrollView.autohidesScrollers = true
        tableScrollView.borderType = .bezelBorder
        tableScrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

        footerLabel = NSTextField(labelWithString: "")
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let content = NSStackView(views: [sourceTabs, noticeRow, toolbarRow, tableScrollView, footerLabel])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 10
        content.setCustomSpacing(16, after: sourceTabs)
        content.detachesHiddenViews = true
        content.translatesAutoresizingMaskIntoConstraints = false

        emptyTitleLabel = NSTextField(labelWithString: "")
        emptyTitleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        emptyTitleLabel.alignment = .center
        emptyDetailLabel = NSTextField(wrappingLabelWithString: "")
        emptyDetailLabel.textColor = .secondaryLabelColor
        emptyDetailLabel.alignment = .center
        emptyButton = NSButton(title: String(localized: "Open Sources"), target: self, action: #selector(showSources))
        emptyStateView = NSStackView(views: [emptyTitleLabel, emptyDetailLabel, emptyButton])
        emptyStateView.orientation = .vertical
        emptyStateView.alignment = .centerX
        emptyStateView.spacing = 6
        emptyStateView.setCustomSpacing(12, after: emptyDetailLabel)
        emptyStateView.detachesHiddenViews = true
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(content)
        container.addSubview(emptyStateView)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            noticeRow.widthAnchor.constraint(equalTo: content.widthAnchor),
            toolbarRow.widthAnchor.constraint(equalTo: content.widthAnchor),
            tableScrollView.widthAnchor.constraint(equalTo: content.widthAnchor),
            footerLabel.widthAnchor.constraint(equalTo: content.widthAnchor),
            emptyStateView.centerXAnchor.constraint(equalTo: tableScrollView.centerXAnchor),
            emptyStateView.centerYAnchor.constraint(equalTo: tableScrollView.centerYAnchor),
            emptyStateView.widthAnchor.constraint(lessThanOrEqualTo: tableScrollView.widthAnchor, constant: -48),
            emptyDetailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])

        self.view = container
        reloadAlbums()
    }

    /// Re-reads the albums and the source's connection state from the store.
    func reloadAlbums() {
        guard isViewLoaded else { return }
        let source = currentSource
        let context = ModelContext(modelContainer)
        let sourceRaw = source.rawValue
        let descriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.sourceTypeRaw == sourceRaw })
        allRows = AlbumList.rows(from: (try? context.fetch(descriptor)) ?? [])

        let settings = AppSettings.current(in: context)
        let isEnabled = source == .applePhotos ? settings.photosEnabled : settings.lightroomEnabled
        switch source {
        case .applePhotos:
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            isConnected = status == .authorized || status == .limited
        case .lightroomCloud:
            isConnected = lightroomSignedIn
            Task {
                let signedIn = await AdobeAuthManager.shared.isSignedIn
                guard signedIn != self.lightroomSignedIn else { return }
                self.lightroomSignedIn = signedIn
                self.reloadAlbums()
            }
        }

        let sourceName = source == .applePhotos ? String(localized: "Apple Photos") : String(localized: "Adobe Lightroom")
        noticeLabel.stringValue = String(localized: "\(sourceName) is turned off in Sources, so these albums aren’t used.")
        noticeRow.isHidden = isEnabled || !isConnected

        applyFilter()
    }

    // MARK: Actions

    @objc private func sourceTabChanged(_ sender: NSSegmentedControl) {
        UserDefaults.standard.set(sender.selectedSegment, forKey: Self.selectedSourceDefaultsKey)
        tableView.deselectAll(nil)
        reloadAlbums()
        tableView.scrollRowToVisible(0)
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        tableView.deselectAll(nil)
        applyFilter()
    }

    @objc private func showSources() {
        onShowSources?()
    }

    @objc private func selectAllVisible() {
        setSelection(visibleRows.map(\.id), isSelected: true)
    }

    @objc private func deselectAllVisible() {
        setSelection(visibleRows.map(\.id), isSelected: false)
    }

    @objc fileprivate func checkboxToggled(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard visibleRows.indices.contains(row) else { return }
        setSelection([visibleRows[row].id], isSelected: sender.state == .on)
    }

    @objc private func toggleClickedRow() {
        let row = tableView.clickedRow
        guard visibleRows.indices.contains(row) else { return }
        setSelection([visibleRows[row].id], isSelected: !visibleRows[row].isSelected)
    }

    /// Space bar: checks every highlighted row, or unchecks them if all are already checked.
    private func toggleSelectedRows() {
        let rows = tableView.selectedRowIndexes.filter { visibleRows.indices.contains($0) }.map { visibleRows[$0] }
        guard !rows.isEmpty else { return }
        let select = rows.contains { !$0.isSelected }
        setSelection(rows.map(\.id), isSelected: select)
    }

    // MARK: Selection

    private func setSelection(_ ids: [String], isSelected: Bool) {
        let idSet = Set(ids)
        let changedIDs = allRows.filter { idSet.contains($0.id) && $0.isSelected != isSelected }.map(\.id)
        guard !changedIDs.isEmpty else {
            applyFilter()
            return
        }
        for index in allRows.indices where idSet.contains(allRows[index].id) {
            allRows[index].isSelected = isSelected
        }
        applyFilter()

        let source = currentSource
        let coversWholeSource = Set(allRows.map(\.id)).isSubset(of: idSet)
        Task {
            if coversWholeSource {
                let albumIDs = await self.shuffleEngine.setAlbumsSelection(for: source, isSelected: isSelected)
                await self.syncAssets(albumIDs, isSelected: isSelected)
            } else {
                for albumID in changedIDs {
                    let changed = await self.shuffleEngine.setAlbumSelection(forAlbumID: albumID, isSelected: isSelected)
                    if changed { await self.syncAssets([albumID], isSelected: isSelected) }
                }
            }
        }
    }

    private func syncAssets(_ albumIDs: [String], isSelected: Bool) async {
        for albumID in albumIDs {
            if isSelected {
                await shuffleEngine.syncAssets(forAlbumID: albumID)
            } else {
                await shuffleEngine.clearAssetsIfAlbumDeselected(forAlbumID: albumID)
            }
        }
    }

    // MARK: Display

    private func applyFilter() {
        visibleRows = AlbumList.filter(allRows, query: searchField.stringValue)
        // Stripes behind the empty-state message read as a list that failed to load.
        tableView.usesAlternatingRowBackgroundColors = !visibleRows.isEmpty
        tableView.reloadData()

        let selectedCount = allRows.filter(\.isSelected).count
        selectAllButton.isEnabled = visibleRows.contains { !$0.isSelected }
        deselectAllButton.isEnabled = visibleRows.contains(where: \.isSelected)
        searchField.isEnabled = !allRows.isEmpty
        footerLabel.stringValue = String(localized: "\(selectedCount) of \(allRows.count) albums selected")
        footerLabel.isHidden = allRows.isEmpty

        let state = AlbumList.emptyState(
            source: currentSource,
            isConnected: isConnected,
            allCount: allRows.count,
            visibleCount: visibleRows.count,
            query: searchField.stringValue
        )
        showEmptyState(state)
    }

    private func showEmptyState(_ state: AlbumsEmptyState) {
        emptyStateView.isHidden = state == .none
        emptyButton.isHidden = true
        switch state {
        case .none:
            return
        case .notConnected(.applePhotos):
            emptyTitleLabel.stringValue = String(localized: "Apple Photos Isn’t Connected")
            emptyDetailLabel.stringValue = String(localized: "Give PhotoDrift access to your Photos library to choose albums.")
            emptyButton.isHidden = false
        case .notConnected(.lightroomCloud):
            emptyTitleLabel.stringValue = String(localized: "Not Signed In to Lightroom")
            emptyDetailLabel.stringValue = String(localized: "Sign in to Adobe Lightroom to choose albums.")
            emptyButton.isHidden = false
        case .noAlbums(.applePhotos):
            emptyTitleLabel.stringValue = String(localized: "No Albums")
            emptyDetailLabel.stringValue = String(localized: "Albums you make in Apple Photos appear here.")
        case .noAlbums(.lightroomCloud):
            emptyTitleLabel.stringValue = String(localized: "No Albums")
            emptyDetailLabel.stringValue = String(localized: "Albums in your Lightroom library appear here.")
        case .noMatches(let query):
            emptyTitleLabel.stringValue = String(localized: "No Results for “\(query)”")
            emptyDetailLabel.stringValue = String(localized: "Check the spelling or try a new search.")
        }
    }
}

extension AlbumsSettingsViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        visibleRows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: AlbumCellView.identifier, owner: self) as? AlbumCellView)
            ?? AlbumCellView()
        let album = visibleRows[row]
        cell.checkbox.title = album.title
        cell.checkbox.state = album.isSelected ? .on : .off
        cell.checkbox.target = self
        cell.checkbox.action = #selector(checkboxToggled(_:))
        cell.countLabel.stringValue = album.count > 0 ? album.count.formatted() : ""
        cell.countLabel.setAccessibilityLabel(
            album.count > 0 ? String(localized: "\(album.count) items") : nil
        )
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        visibleRows[row].title
    }
}

/// Space toggles the highlighted albums' checkboxes, like a list in Apple's own apps.
private final class AlbumTableView: NSTableView {
    var onToggleSelection: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            onToggleSelection?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class AlbumCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("AlbumCell")

    let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier

        checkbox.lineBreakMode = .byTruncatingTail
        checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkbox.translatesAutoresizingMaskIntoConstraints = false

        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        countLabel.alignment = .right
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(checkbox)
        addSubview(countLabel)
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            countLabel.firstBaselineAnchor.constraint(equalTo: checkbox.firstBaselineAnchor),
            checkbox.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
