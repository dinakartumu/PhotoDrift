import os
import AppKit
import Photos
import SwiftData

/// One album as the Albums tab shows it.
nonisolated struct AlbumRow: Equatable {
    let id: String
    let title: String
    let count: Int
    let source: SourceType
    var isSelected: Bool
}

/// What the Add Albums sheet shows in place of the list when the list would be empty.
nonisolated enum AlbumPickerEmptyState: Equatable {
    case none
    case notConnected(SourceType)
    case noAlbums(SourceType)
    case allAdded(SourceType)
    case noMatches(String)
}

nonisolated enum AlbumList {
    /// Rows sorted the way Finder sorts names, with Lightroom's trailing " (123)" counts
    /// moved out of the title.
    @MainActor static func rows(from albums: [Album]) -> [AlbumRow] {
        albums
            .map {
                AlbumRow(id: $0.id, title: displayTitle($0.name), count: $0.assetCount,
                         source: $0.sourceType, isSelected: $0.isSelected)
            }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func filter(_ rows: [AlbumRow], query: String) -> [AlbumRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows }
        return rows.filter { $0.title.localizedStandardContains(query) }
    }

    /// The albums the Add Albums sheet offers for `source`: those not already in use.
    static func candidates(_ rows: [AlbumRow], source: SourceType, query: String) -> [AlbumRow] {
        filter(rows.filter { $0.source == source && !$0.isSelected }, query: query)
    }

    static func pickerEmptyState(
        source: SourceType,
        isConnected: Bool,
        sourceCount: Int,
        unaddedCount: Int,
        visibleCount: Int,
        query: String
    ) -> AlbumPickerEmptyState {
        if sourceCount == 0 {
            return isConnected ? .noAlbums(source) : .notConnected(source)
        }
        if unaddedCount == 0 { return .allAdded(source) }
        if visibleCount == 0 {
            return .noMatches(query.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return .none
    }

    static func itemCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 item") : String(localized: "\(count) items")
    }

    /// The count shown beside an album: its size once known, "Counting…" while its photo
    /// list loads, and nothing when the source hasn't said (Lightroom, before loading).
    static func countText(_ count: Int, isCounting: Bool) -> String {
        if count > 0 { return itemCount(count) }
        return isCounting ? String(localized: "Counting…") : ""
    }

    static func albumCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 album") : String(localized: "\(count) albums")
    }

    static func chosenCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 album chosen") : String(localized: "\(count) albums chosen")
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

extension SourceType {
    var displayName: String {
        switch self {
        case .applePhotos: String(localized: "Apple Photos")
        case .lightroomCloud: String(localized: "Adobe Lightroom")
        }
    }
}

/// Whether each source can supply photos right now, for labelling albums that can't.
nonisolated struct SourceAvailability: Equatable {
    var photosEnabled = true
    var photosConnected = true
    var lightroomEnabled = true
    var lightroomConnected = true

    func isConnected(_ source: SourceType) -> Bool {
        source == .applePhotos ? photosConnected : lightroomConnected
    }

    /// Why albums from `source` aren't being used, or nil when they are.
    func problem(for source: SourceType) -> String? {
        let enabled = source == .applePhotos ? photosEnabled : lightroomEnabled
        if !enabled { return String(localized: "Turned off in Sources") }
        if !isConnected(source) {
            return source == .applePhotos ? String(localized: "Not connected") : String(localized: "Not signed in")
        }
        return nil
    }
}

// MARK: - Albums tab

/// Lists the albums wallpaper is drawn from, with + and − beneath it, the way System
/// Settings lists Login Items: what is in use is always in view, and adding happens in a
/// separate picker.
final class AlbumsSettingsViewController: NSViewController, SettingsPane {
    private let modelContainer: ModelContainer
    private let shuffleEngine: ShuffleEngine

    var onShowSources: (() -> Void)?
    var paneContentSize: NSSize { NSSize(width: settingsPaneWidth, height: 440) }

    private var tableView: AlbumTableView!
    private var addRemoveControl: NSSegmentedControl!
    private var emptyState: EmptyStateView!
    private var footerLabel: NSTextField!

    private var allRows: [AlbumRow] = []
    private var chosenRows: [AlbumRow] = []
    private var availability = SourceAvailability()
    /// Albums just added whose photo list is still loading; their count isn't known yet.
    private var countingIDs: Set<String> = []
    private weak var picker: AlbumPickerViewController?

    private static let addSegment = 0
    private static let removeSegment = 1

    init(modelContainer: ModelContainer, shuffleEngine: ShuffleEngine) {
        self.modelContainer = modelContainer
        self.shuffleEngine = shuffleEngine
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let intro = NSTextField(wrappingLabelWithString: String(localized: "PhotoDrift picks your wallpaper from these albums."))
        intro.translatesAutoresizingMaskIntoConstraints = false

        tableView = AlbumTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("album"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .fullWidth
        tableView.rowHeight = 44
        tableView.allowsMultipleSelection = true
        tableView.allowsTypeSelect = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.onDelete = { [weak self] in self?.removeSelectedAlbums() }
        tableView.setAccessibilityLabel(String(localized: "Albums in use"))

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        // The + / − pair that sits under a list in Apple's own settings.
        let addImage = NSImage(named: NSImage.addTemplateName) ?? NSImage()
        addImage.accessibilityDescription = String(localized: "Add Albums")
        let removeImage = NSImage(named: NSImage.removeTemplateName) ?? NSImage()
        removeImage.accessibilityDescription = String(localized: "Remove Selected Albums")
        addRemoveControl = NSSegmentedControl(
            images: [addImage, removeImage],
            trackingMode: .momentary,
            target: self,
            action: #selector(addRemoveClicked(_:))
        )
        addRemoveControl.segmentStyle = .smallSquare
        addRemoveControl.setToolTip(String(localized: "Add albums"), forSegment: Self.addSegment)
        addRemoveControl.setToolTip(String(localized: "Remove the selected albums"), forSegment: Self.removeSegment)
        addRemoveControl.translatesAutoresizingMaskIntoConstraints = false

        footerLabel = NSTextField(labelWithString: "")
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footerLabel.alignment = .right
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        emptyState = EmptyStateView(buttonTitle: String(localized: "Add Albums…"), target: self, action: #selector(showPicker))
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        [intro, scrollView, addRemoveControl, footerLabel, emptyState].forEach(container.addSubview)
        NSLayoutConstraint.activate([
            intro.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            intro.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            intro.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),

            scrollView.topAnchor.constraint(equalTo: intro.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: intro.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: intro.trailingAnchor),

            addRemoveControl.topAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: 8),
            addRemoveControl.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            addRemoveControl.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),

            footerLabel.centerYAnchor.constraint(equalTo: addRemoveControl.centerYAnchor),
            footerLabel.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            footerLabel.leadingAnchor.constraint(greaterThanOrEqualTo: addRemoveControl.trailingAnchor, constant: 8),

            emptyState.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -48),
        ])

        self.view = container
        reloadAlbums()
    }

    /// Re-reads every album and each source's state from the store.
    func reloadAlbums() {
        guard isViewLoaded else { return }
        let context = ModelContext(modelContainer)
        allRows = AlbumList.rows(from: (try? context.fetch(FetchDescriptor<Album>())) ?? [])

        let settings = AppSettings.current(in: context)
        let photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        availability.photosEnabled = settings.photosEnabled
        availability.photosConnected = photosStatus == .authorized || photosStatus == .limited
        availability.lightroomEnabled = settings.lightroomEnabled
        Task {
            let signedIn = await AdobeAuthManager.shared.isSignedIn
            guard signedIn != self.availability.lightroomConnected else { return }
            self.availability.lightroomConnected = signedIn
            self.reloadAlbums()
        }

        refreshList()
        picker?.update(rows: allRows, availability: availability)
    }

    // MARK: Actions

    @objc private func addRemoveClicked(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case Self.addSegment: showPicker()
        case Self.removeSegment: removeSelectedAlbums()
        default: break
        }
    }

    @objc private func showPicker() {
        guard picker == nil else { return }
        let picker = AlbumPickerViewController(
            rows: allRows,
            availability: availability,
            onAdd: { [weak self] ids in self?.setSelection(ids, isSelected: true) },
            onShowSources: { [weak self] in self?.onShowSources?() }
        )
        self.picker = picker
        presentAsSheet(picker)
    }

    private func removeSelectedAlbums() {
        let selected = tableView.selectedRowIndexes.filter { chosenRows.indices.contains($0) }
        guard let firstRow = selected.first else { return }
        setSelection(selected.map { chosenRows[$0].id }, isSelected: false)
        // Keep the highlight on a nearby row, as Finder does after a delete, so the
        // keyboard can carry on.
        if !chosenRows.isEmpty {
            tableView.selectRowIndexes([min(firstRow, chosenRows.count - 1)], byExtendingSelection: false)
        }
    }

    private func setSelection(_ ids: [String], isSelected: Bool) {
        let idSet = Set(ids)
        let changed = allRows.filter { idSet.contains($0.id) && $0.isSelected != isSelected }.map(\.id)
        guard !changed.isEmpty else { return }
        for index in allRows.indices where idSet.contains(allRows[index].id) {
            allRows[index].isSelected = isSelected
        }
        Log.settings.notice("\(isSelected ? "Added" : "Removed", privacy: .public) \(changed.count, privacy: .public) album(s)")
        if isSelected { countingIDs.formUnion(changed) }
        tableView.deselectAll(nil)
        refreshList()

        Task {
            for albumID in changed {
                let stored = await self.shuffleEngine.setAlbumSelection(forAlbumID: albumID, isSelected: isSelected)
                if stored {
                    if isSelected {
                        await self.shuffleEngine.syncAssets(forAlbumID: albumID)
                    } else {
                        await self.shuffleEngine.clearAssetsIfAlbumDeselected(forAlbumID: albumID)
                    }
                }
                // Loading the album's photo list is what tells us its size (Lightroom
                // reports no count up front), so show it as soon as each one finishes.
                if isSelected {
                    self.countingIDs.remove(albumID)
                    self.reloadAlbums()
                }
            }
        }
    }

    // MARK: Display

    private func refreshList() {
        chosenRows = allRows.filter(\.isSelected)
        tableView.reloadData()
        updateControls()

        emptyState.isHidden = !chosenRows.isEmpty
        emptyState.show(
            title: String(localized: "No Albums"),
            detail: String(localized: "Add albums from Apple Photos or Adobe Lightroom to use them as wallpaper."),
            showsButton: true
        )
        footerLabel.stringValue = chosenRows.isEmpty ? "" : AlbumList.albumCount(chosenRows.count)
    }

    private func updateControls() {
        addRemoveControl.setEnabled(!tableView.selectedRowIndexes.isEmpty, forSegment: Self.removeSegment)
    }
}

extension AlbumsSettingsViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        chosenRows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: ChosenAlbumCellView.identifier, owner: self) as? ChosenAlbumCellView)
            ?? ChosenAlbumCellView()
        let album = chosenRows[row]
        let problem = availability.problem(for: album.source)
        cell.titleLabel.stringValue = album.title
        cell.titleLabel.textColor = problem == nil ? .labelColor : .secondaryLabelColor
        cell.subtitleLabel.stringValue = problem.map { "\(album.source.displayName) · \($0)" } ?? album.source.displayName
        cell.countLabel.stringValue = AlbumList.countText(album.count, isCounting: countingIDs.contains(album.id))
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        chosenRows[row].title
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateControls()
    }
}

// MARK: - Add Albums sheet

/// Picks albums to add: one source at a time, searchable, with checkboxes that survive
/// searching and switching sources until Add is clicked.
final class AlbumPickerViewController: NSViewController {
    private var rows: [AlbumRow]
    private var availability: SourceAvailability
    private let onAdd: ([String]) -> Void
    private let onShowSources: () -> Void

    private var chosenIDs: Set<String> = []
    private var visibleRows: [AlbumRow] = []

    private var sourceTabs: NSSegmentedControl!
    private var searchField: NSSearchField!
    private var tableView: AlbumTableView!
    private var emptyState: EmptyStateView!
    private var chosenLabel: NSTextField!
    private var addButton: NSButton!

    private var currentSource: SourceType {
        sourceTabs.selectedSegment == 1 ? .lightroomCloud : .applePhotos
    }

    init(rows: [AlbumRow], availability: SourceAvailability,
         onAdd: @escaping ([String]) -> Void, onShowSources: @escaping () -> Void) {
        self.rows = rows
        self.availability = availability
        self.onAdd = onAdd
        self.onShowSources = onShowSources
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let title = NSTextField(labelWithString: String(localized: "Add Albums"))
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        sourceTabs = NSSegmentedControl(
            labels: [SourceType.applePhotos.displayName, SourceType.lightroomCloud.displayName],
            trackingMode: .selectOne,
            target: self,
            action: #selector(sourceChanged(_:))
        )
        // Open on Lightroom only when it is usable and Apple Photos isn't.
        let preferLightroom = availability.problem(for: .applePhotos) != nil
            && availability.problem(for: .lightroomCloud) == nil
        sourceTabs.selectedSegment = preferLightroom ? 1 : 0
        sourceTabs.setAccessibilityLabel(String(localized: "Album source"))

        searchField = NSSearchField()
        searchField.placeholderString = String(localized: "Search Albums")
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))

        tableView = AlbumTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("album"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .fullWidth
        tableView.rowHeight = 24
        tableView.allowsMultipleSelection = true
        tableView.allowsTypeSelect = true
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(toggleClickedRow)
        tableView.onToggleSelection = { [weak self] in self?.toggleSelectedRows() }
        tableView.setAccessibilityLabel(String(localized: "Albums you can add"))

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder
        scrollView.setContentHuggingPriority(.defaultLow, for: .vertical)

        chosenLabel = NSTextField(labelWithString: "")
        chosenLabel.textColor = .secondaryLabelColor
        chosenLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let cancelButton = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancel))
        cancelButton.keyEquivalent = "\u{1b}"
        addButton = NSButton(title: String(localized: "Add"), target: self, action: #selector(add))
        addButton.keyEquivalent = "\r"

        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.addView(chosenLabel, in: .leading)
        buttonRow.addView(cancelButton, in: .trailing)
        buttonRow.addView(addButton, in: .trailing)

        let content = NSStackView(views: [title, sourceTabs, searchField, scrollView, buttonRow])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 10
        content.setCustomSpacing(14, after: sourceTabs)
        content.setCustomSpacing(16, after: scrollView)
        content.translatesAutoresizingMaskIntoConstraints = false

        emptyState = EmptyStateView(buttonTitle: String(localized: "Open Sources"), target: self, action: #selector(openSources))
        emptyState.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(content)
        container.addSubview(emptyState)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 440),
            container.heightAnchor.constraint(equalToConstant: 480),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            searchField.widthAnchor.constraint(equalTo: content.widthAnchor),
            scrollView.widthAnchor.constraint(equalTo: content.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: content.widthAnchor),
            emptyState.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor, constant: -40),
        ])
        self.view = container
        refresh()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }

    /// Takes in albums refreshed while the sheet is open, dropping choices that vanished.
    func update(rows: [AlbumRow], availability: SourceAvailability) {
        self.rows = rows
        self.availability = availability
        chosenIDs.formIntersection(rows.filter { !$0.isSelected }.map(\.id))
        guard isViewLoaded else { return }
        refresh()
    }

    // MARK: Actions

    @objc private func sourceChanged(_ sender: NSSegmentedControl) {
        tableView.deselectAll(nil)
        refresh()
        tableView.scrollRowToVisible(0)
    }

    @objc private func searchChanged(_ sender: NSSearchField) {
        tableView.deselectAll(nil)
        refresh()
    }

    @objc fileprivate func checkboxToggled(_ sender: NSButton) {
        let row = tableView.row(for: sender)
        guard visibleRows.indices.contains(row) else { return }
        setChosen([visibleRows[row].id], sender.state == .on)
    }

    @objc private func toggleClickedRow() {
        let row = tableView.clickedRow
        guard visibleRows.indices.contains(row) else { return }
        let id = visibleRows[row].id
        setChosen([id], !chosenIDs.contains(id))
    }

    /// Space: checks every highlighted row, or unchecks them if all are already checked.
    private func toggleSelectedRows() {
        let ids = tableView.selectedRowIndexes.filter { visibleRows.indices.contains($0) }.map { visibleRows[$0].id }
        guard !ids.isEmpty else { return }
        setChosen(ids, !ids.allSatisfy(chosenIDs.contains))
    }

    @objc private func add() {
        let ids = rows.filter { chosenIDs.contains($0.id) }.map(\.id)
        dismiss(nil)
        onAdd(ids)
    }

    @objc private func cancel() {
        dismiss(nil)
    }

    @objc private func openSources() {
        dismiss(nil)
        onShowSources()
    }

    private func setChosen(_ ids: [String], _ chosen: Bool) {
        if chosen { chosenIDs.formUnion(ids) } else { chosenIDs.subtract(ids) }
        let selection = tableView.selectedRowIndexes
        refresh()
        tableView.selectRowIndexes(selection, byExtendingSelection: false)
    }

    // MARK: Display

    private func refresh() {
        let source = currentSource
        let query = searchField.stringValue
        let sourceRows = rows.filter { $0.source == source }
        visibleRows = AlbumList.candidates(rows, source: source, query: query)
        tableView.reloadData()

        let count = chosenIDs.count
        addButton.isEnabled = count > 0
        chosenLabel.stringValue = count == 0 ? "" : AlbumList.chosenCount(count)

        let state = AlbumList.pickerEmptyState(
            source: source,
            isConnected: availability.isConnected(source),
            sourceCount: sourceRows.count,
            unaddedCount: sourceRows.filter { !$0.isSelected }.count,
            visibleCount: visibleRows.count,
            query: query
        )
        searchField.isEnabled = !sourceRows.isEmpty
        tableView.usesAlternatingRowBackgroundColors = state == .none
        emptyState.isHidden = state == .none
        switch state {
        case .none:
            break
        case .notConnected(.applePhotos):
            emptyState.show(title: String(localized: "Apple Photos Isn’t Connected"),
                            detail: String(localized: "Give PhotoDrift access to your Photos library in Sources."),
                            showsButton: true)
        case .notConnected(.lightroomCloud):
            emptyState.show(title: String(localized: "Not Signed In to Lightroom"),
                            detail: String(localized: "Sign in to Adobe Lightroom in Sources."),
                            showsButton: true)
        case .noAlbums(let source):
            emptyState.show(title: String(localized: "No Albums"),
                            detail: String(localized: "\(source.displayName) has no albums yet."),
                            showsButton: false)
        case .allAdded(let source):
            emptyState.show(title: String(localized: "All Albums Added"),
                            detail: String(localized: "Every \(source.displayName) album is already in use."),
                            showsButton: false)
        case .noMatches(let query):
            emptyState.show(title: String(localized: "No Results for “\(query)”"),
                            detail: String(localized: "Check the spelling or try a new search."),
                            showsButton: false)
        }
    }
}

extension AlbumPickerViewController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        visibleRows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: PickerAlbumCellView.identifier, owner: self) as? PickerAlbumCellView)
            ?? PickerAlbumCellView()
        let album = visibleRows[row]
        cell.checkbox.title = album.title
        cell.checkbox.state = chosenIDs.contains(album.id) ? .on : .off
        cell.checkbox.target = self
        cell.checkbox.action = #selector(checkboxToggled(_:))
        cell.countLabel.stringValue = AlbumList.countText(album.count, isCounting: false)
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        visibleRows[row].title
    }
}

// MARK: - Shared views

/// Space toggles the highlighted rows; Delete removes them, as in Apple's own lists.
private final class AlbumTableView: NSTableView {
    var onToggleSelection: (() -> Void)?
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.function, .numericPad])
        let key = event.charactersIgnoringModifiers?.unicodeScalars.first.map { Int($0.value) }
        if modifiers.isEmpty, event.charactersIgnoringModifiers == " ", let onToggleSelection {
            onToggleSelection()
        } else if modifiers.isEmpty, key == NSDeleteCharacter || key == NSDeleteFunctionKey, let onDelete {
            onDelete()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// A message shown in place of an empty list, with an optional button.
private final class EmptyStateView: NSStackView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let button: NSButton

    init(buttonTitle: String, target: AnyObject, action: Selector) {
        button = NSButton(title: buttonTitle, target: target, action: action)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .centerX
        spacing = 6
        detachesHiddenViews = true
        titleLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        titleLabel.alignment = .center
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
        addArrangedSubview(titleLabel)
        addArrangedSubview(detailLabel)
        addArrangedSubview(button)
        setCustomSpacing(12, after: detailLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(title: String, detail: String, showsButton: Bool) {
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        button.isHidden = !showsButton
    }
}

/// A row in the Albums tab: name, source (and why it isn't in use, if it isn't), count.
private final class ChosenAlbumCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ChosenAlbumCell")

    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    let countLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier

        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        countLabel.alignment = .right
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        for label in [titleLabel, subtitleLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let text = NSStackView(views: [titleLabel, subtitleLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false
        countLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        addSubview(countLabel)
        textField = titleLabel
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -8),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// A row in the Add Albums sheet: a checkbox named for the album, and its count.
private final class PickerAlbumCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("PickerAlbumCell")

    let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    let countLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier

        checkbox.lineBreakMode = .byTruncatingTail
        checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkbox.translatesAutoresizingMaskIntoConstraints = false

        countLabel.textColor = .secondaryLabelColor
        countLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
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
