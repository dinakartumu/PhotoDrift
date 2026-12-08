import os
import AppKit
import AuthenticationServices
import Photos
import ServiceManagement
import SwiftData

final class SettingsWindowController: NSWindowController {
    static let frameAutosaveName = "PhotoDriftSettingsWindow"

    convenience init(modelContainer: ModelContainer, shuffleEngine: ShuffleEngine) {
        let vc = SettingsTabViewController(modelContainer: modelContainer, shuffleEngine: shuffleEngine)
        let window = NSWindow(contentViewController: vc)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.center()
        // Puts the window back where the user left it last time (if anywhere), and keeps
        // saving its position as it moves.
        window.setFrameAutosaveName(Self.frameAutosaveName)
        self.init(window: window)
    }

    override func showWindow(_ sender: Any?) {
        (contentViewController as? SettingsTabViewController)?.refreshAll()
        super.showWindow(sender)
    }
}

final class SettingsTabViewController: NSTabViewController {
    static let selectedTabDefaultsKey = "PhotoDrift.settingsSelectedTab"

    private let generalViewController: GeneralSettingsViewController
    private let sourceViewController: SourceSettingsViewController
    private let albumsViewController: AlbumsSettingsViewController

    /// Tab selection changes while the tabs are being added; only the user's choices after
    /// the saved tab has been restored are worth remembering.
    private var hasRestoredSelection = false

    init(modelContainer: ModelContainer, shuffleEngine: ShuffleEngine) {
        generalViewController = GeneralSettingsViewController(modelContainer: modelContainer)
        sourceViewController = SourceSettingsViewController(modelContainer: modelContainer)
        albumsViewController = AlbumsSettingsViewController(
            modelContainer: modelContainer,
            shuffleEngine: shuffleEngine
        )
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        setupTabs()

        sourceViewController.onAlbumsUpdated = { [weak self] in
            self?.albumsViewController.reloadAlbums()
        }
        albumsViewController.onShowSources = { [weak self] in
            guard let self else { return }
            self.selectedTabViewItemIndex = self.tabViewItems.firstIndex {
                $0.viewController === self.sourceViewController
            } ?? 0
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        let saved = UserDefaults.standard.integer(forKey: Self.selectedTabDefaultsKey)
        if tabViewItems.indices.contains(saved) {
            selectedTabViewItemIndex = saved
        }
        hasRestoredSelection = true
        syncWindowTitle()
    }

    func refreshAll() {
        // Ensure tab views are created before touching any controls.
        _ = view
        _ = generalViewController.view
        _ = sourceViewController.view
        _ = albumsViewController.view

        generalViewController.refreshState()
        sourceViewController.refreshConnectionStatus()
        albumsViewController.reloadAlbums()
        syncWindowTitle()
        applyWindowSize(for: tabView.selectedTabViewItem?.viewController, animated: false)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        if hasRestoredSelection {
            UserDefaults.standard.set(selectedTabViewItemIndex, forKey: Self.selectedTabDefaultsKey)
        }
        syncWindowTitle()
        applyWindowSize(for: tabViewItem?.viewController)
    }

    private func setupTabs() {
        addTab(label: String(localized: "General"), systemImageName: "gearshape", viewController: generalViewController)
        addTab(label: String(localized: "Sources"), systemImageName: "link", viewController: sourceViewController)
        addTab(label: String(localized: "Albums"), systemImageName: "photo.on.rectangle.angled", viewController: albumsViewController)
    }

    private func syncWindowTitle() {
        let current = tabView.selectedTabViewItem?.label ?? String(localized: "Settings")
        title = current
        view.window?.title = current
    }

    private func applyWindowSize(for viewController: NSViewController?, animated: Bool = true) {
        guard let window = view.window, let viewController else { return }
        let size = (viewController as? SettingsPane)?.paneContentSize ?? viewController.view.fittingSize
        let currentSize = window.contentRect(forFrameRect: window.frame).size
        guard currentSize != size else { return }

        // Resize from the top edge, so the toolbar stays put under the pointer.
        let targetFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var frame = window.frame
        frame.origin.y += frame.height - targetFrame.height
        frame.size = targetFrame.size
        let animate = animated && window.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.setFrame(frame, display: true, animate: animate)
    }

    private func addTab(label: String, systemImageName: String, viewController: NSViewController) {
        viewController.title = label
        let item = NSTabViewItem(viewController: viewController)
        item.label = label
        item.image = NSImage(systemSymbolName: systemImageName, accessibilityDescription: label)
        addTabViewItem(item)
    }
}

/// A Settings tab whose window size is computed from its content rather than fixed.
protocol SettingsPane: NSViewController {
    var paneContentSize: NSSize { get }
}

/// Width shared by every Settings tab, so switching tabs only changes the height.
let settingsPaneWidth: CGFloat = 500

// MARK: - General

final class GeneralSettingsViewController: NSViewController, SettingsPane {
    private let context: ModelContext
    private var settings: AppSettings!

    static let intervalChoices: [Int] = [15, 30, 60, 120, 240]

    private var launchAtLoginCheckbox: NSButton!
    private var intervalPopup: NSPopUpButton!
    private var scalingPopup: NSPopUpButton!
    private var applyAllDesktopsCheckbox: NSButton!

    var paneContentSize: NSSize { view.fittingSize }

    init(modelContainer: ModelContainer) {
        self.context = ModelContext(modelContainer)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    static func intervalTitle(minutes: Int) -> String {
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return hours == 1
                ? String(localized: "Every hour")
                : String(localized: "Every \(hours) hours")
        }
        return String(localized: "Every \(minutes) minutes")
    }

    override func loadView() {
        settings = AppSettings.current(in: context)

        launchAtLoginCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Open at Login"),
            target: self,
            action: #selector(launchAtLoginToggled(_:))
        )

        intervalPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        intervalPopup.target = self
        intervalPopup.action = #selector(intervalChanged(_:))

        scalingPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        scalingPopup.target = self
        scalingPopup.action = #selector(scalingChanged(_:))
        for scaling in WallpaperScaling.allCases {
            scalingPopup.addItem(withTitle: scaling.displayName)
            scalingPopup.lastItem?.representedObject = scaling.rawValue
        }

        applyAllDesktopsCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Show on all Spaces"),
            target: self,
            action: #selector(applyAllDesktopsToggled(_:))
        )

        let root = makeForm([
            [(String(localized: "Startup:"), launchAtLoginCheckbox)],
            [(String(localized: "Change Wallpaper:"), intervalPopup)],
            [
                (String(localized: "Scaling:"), scalingPopup),
                ("", applyAllDesktopsCheckbox),
            ],
        ])
        self.view = makePaneContainer(for: root)
        refreshState()
    }

    func refreshState() {
        guard isViewLoaded else { return }
        let isLoginEnabled = SMAppService.mainApp.status == .enabled
        launchAtLoginCheckbox.state = isLoginEnabled ? .on : .off

        // Rebuilt each time so a stored interval outside the usual choices still shows.
        let current = settings.shuffleIntervalMinutes
        let choices = Set(Self.intervalChoices + [current]).sorted()
        intervalPopup.removeAllItems()
        for minutes in choices {
            intervalPopup.addItem(withTitle: Self.intervalTitle(minutes: minutes))
            intervalPopup.lastItem?.tag = minutes
        }
        intervalPopup.selectItem(withTag: current)

        if let item = scalingPopup.itemArray.first(where: {
            ($0.representedObject as? String) == settings.wallpaperScaling.rawValue
        }) {
            scalingPopup.select(item)
        }

        applyAllDesktopsCheckbox.state = settings.applyToAllDesktops ? .on : .off
    }

    @objc private func intervalChanged(_ sender: NSPopUpButton) {
        guard let minutes = sender.selectedItem?.tag, minutes > 0 else { return }
        Log.settings.notice("Shuffle interval set to \(minutes, privacy: .public) minutes")
        settings.shuffleIntervalMinutes = minutes
        save()
    }

    @objc private func launchAtLoginToggled(_ sender: NSButton) {
        let enable = sender.state == .on
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
            showSettingsError(
                title: String(localized: "Couldn’t Change Open at Login"),
                message: error.localizedDescription,
                in: view.window
            )
        }
    }

    @objc private func scalingChanged(_ sender: NSPopUpButton) {
        guard let rawValue = sender.selectedItem?.representedObject as? String,
              let scaling = WallpaperScaling(rawValue: rawValue) else { return }
        settings.wallpaperScaling = scaling
        Log.settings.notice("Scaling set to \(scaling.rawValue, privacy: .public)")
        save()
    }

    @objc private func applyAllDesktopsToggled(_ sender: NSButton) {
        settings.applyToAllDesktops = sender.state == .on
        Log.settings.notice("Show on all Spaces \(sender.state == .on ? "on" : "off", privacy: .public)")
        save()
    }

    private func save() {
        try? context.save()
    }
}

// MARK: - Sources

final class SourceSettingsViewController: NSViewController, SettingsPane {
    private let modelContainer: ModelContainer
    private let context: ModelContext
    private var settings: AppSettings!

    var onAlbumsUpdated: (() -> Void)?

    private var photosCheckbox: NSButton!
    private var lightroomCheckbox: NSButton!

    private var photosStatus: SourceStatusView!
    private var photosGrantButton: NSButton!
    private var photosRefreshButton: NSButton!

    private var lightroomStatus: SourceStatusView!
    private var lightroomSignInButton: NSButton!
    private var lightroomSignOutButton: NSButton!
    private var lightroomRefreshButton: NSButton!

    var paneContentSize: NSSize { view.fittingSize }

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
        self.context = ModelContext(modelContainer)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        settings = AppSettings.current(in: context)

        photosCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Use Apple Photos"),
            target: self,
            action: #selector(photosToggled(_:))
        )
        photosGrantButton = makeButton(String(localized: "Grant Access…"), #selector(grantPhotosAccess))
        photosRefreshButton = makeButton(String(localized: "Refresh Albums"), #selector(refreshPhotosAlbums))
        photosStatus = SourceStatusView(buttons: [photosGrantButton, photosRefreshButton])

        lightroomCheckbox = NSButton(
            checkboxWithTitle: String(localized: "Use Adobe Lightroom"),
            target: self,
            action: #selector(lightroomToggled(_:))
        )
        lightroomSignInButton = makeButton(String(localized: "Sign In…"), #selector(signInToLightroom))
        lightroomSignOutButton = makeButton(String(localized: "Sign Out…"), #selector(signOutOfLightroom))
        lightroomRefreshButton = makeButton(String(localized: "Refresh Albums"), #selector(refreshLightroomAlbums))
        lightroomStatus = SourceStatusView(
            buttons: [lightroomSignInButton, lightroomRefreshButton, lightroomSignOutButton]
        )

        let root = makeForm([
            [(String(localized: "Apple Photos:"), makeSourceGroup(photosCheckbox, photosStatus))],
            [(String(localized: "Adobe Lightroom:"), makeSourceGroup(lightroomCheckbox, lightroomStatus))],
        ])
        self.view = makePaneContainer(for: root)
        refreshConnectionStatus()
    }

    func refreshConnectionStatus() {
        guard isViewLoaded else { return }
        photosCheckbox.state = settings.photosEnabled ? .on : .off
        lightroomCheckbox.state = settings.lightroomEnabled ? .on : .off
        updatePhotosStatus()
        Task {
            let signedIn = await AdobeAuthManager.shared.isSignedIn
            self.applyLightroomUI(signedIn: signedIn)
        }
    }

    @objc private func photosToggled(_ sender: NSButton) {
        settings.photosEnabled = sender.state == .on
        Log.settings.notice("Apple Photos \(self.settings.photosEnabled ? "turned on" : "turned off", privacy: .public)")
        save()
        if settings.photosEnabled {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .authorized || status == .limited {
                syncPhotosAlbums()
            }
        }
        onAlbumsUpdated?()
    }

    @objc private func lightroomToggled(_ sender: NSButton) {
        settings.lightroomEnabled = sender.state == .on
        Log.settings.notice("Lightroom \(self.settings.lightroomEnabled ? "turned on" : "turned off", privacy: .public)")
        save()
        if settings.lightroomEnabled {
            Task {
                if await AdobeAuthManager.shared.isSignedIn {
                    self.syncLightroomAlbums()
                }
            }
        }
        onAlbumsUpdated?()
    }

    @objc private func refreshPhotosAlbums() {
        syncPhotosAlbums()
    }

    @objc private func refreshLightroomAlbums() {
        syncLightroomAlbums()
    }

    @objc private func grantPhotosAccess() {
        photosStatus.beginBusy(String(localized: "Waiting for permission…"))
        Task {
            let status = await PhotoKitConnector.shared.requestAuthorization()
            self.photosStatus.endBusy()
            self.updatePhotosStatus()
            if status == .authorized || status == .limited {
                self.syncPhotosAlbums()
            } else if status == .denied || status == .restricted {
                self.showPhotosDeniedAlert()
            }
        }
    }

    @objc private func signInToLightroom() {
        guard let window = view.window else { return }
        lightroomStatus.beginBusy(String(localized: "Signing in…"))

        Task {
            do {
                _ = try await AdobeAuthManager.shared.signIn(from: window)
                Log.auth.notice("Signed in to Adobe")
                self.lightroomStatus.endBusy()
                self.applyLightroomUI(signedIn: true)
                NotificationCenter.default.post(name: .lightroomAuthStateChanged, object: nil)
                self.syncLightroomAlbums()
            } catch {
                self.lightroomStatus.endBusy()
                Log.auth.error("Adobe sign-in did not complete: \(error.localizedDescription, privacy: .public)")
                // Closing the sign-in sheet is a choice, not a failure.
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return }
                showSettingsError(
                    title: String(localized: "Lightroom Sign In Failed"),
                    message: error.localizedDescription,
                    in: self.view.window
                )
            }
        }
    }

    @objc private func signOutOfLightroom() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Sign out of Adobe Lightroom?")
        alert.informativeText = String(localized: "PhotoDrift will stop using your Lightroom photos and forget which Lightroom albums you chose. You can sign in again at any time.")
        alert.alertStyle = .warning
        let signOut = alert.addButton(withTitle: String(localized: "Sign Out"))
        signOut.hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.performLightroomSignOut()
        }
    }

    private func performLightroomSignOut() {
        lightroomStatus.beginBusy(String(localized: "Signing out…"))
        Task {
            // The tokens themselves are cleared from the Keychain by signOut().
            await AdobeAuthManager.shared.signOut()

            let context = ModelContext(self.modelContainer)
            let currentSettings = AppSettings.current(in: context)
            currentSettings.lightroomEnabled = false
            let descriptor = FetchDescriptor<Album>(
                predicate: #Predicate { $0.sourceTypeRaw == "lightroomCloud" }
            )
            for album in (try? context.fetch(descriptor)) ?? [] {
                context.delete(album)
            }
            try? context.save()

            self.settings = currentSettings
            self.lightroomCheckbox.state = .off
            self.lightroomStatus.endBusy()
            self.applyLightroomUI(signedIn: false)
            NotificationCenter.default.post(name: .lightroomAuthStateChanged, object: nil)
            self.onAlbumsUpdated?()
        }
    }

    private func updatePhotosStatus() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let connected = status == .authorized || status == .limited
        photosStatus.setConnected(
            connected,
            text: status == .limited
                ? String(localized: "Connected (limited access)")
                : (connected ? String(localized: "Connected") : String(localized: "Not connected"))
        )
        photosGrantButton.isHidden = connected
        photosRefreshButton.isHidden = !connected
    }

    private func applyLightroomUI(signedIn: Bool) {
        lightroomStatus.setConnected(
            signedIn,
            text: signedIn ? String(localized: "Signed in") : String(localized: "Not signed in")
        )
        lightroomSignInButton.isHidden = signedIn
        lightroomSignOutButton.isHidden = !signedIn
        lightroomRefreshButton.isHidden = !signedIn
    }

    private func syncPhotosAlbums() {
        guard !photosStatus.isBusy else { return }
        photosStatus.beginBusy(String(localized: "Refreshing albums…"))
        Task {
            let infos = await PhotoKitConnector.shared.fetchAlbums()
            let selectedIDs = self.storeAlbums(infos, source: .applePhotos)
            self.onAlbumsUpdated?()
            await self.syncAssets(forAlbumIDs: selectedIDs)
            self.photosStatus.endBusy()
            self.onAlbumsUpdated?()
        }
    }

    private func syncLightroomAlbums() {
        guard !lightroomStatus.isBusy else { return }
        lightroomStatus.beginBusy(String(localized: "Refreshing albums…"))
        Task {
            let infos: [AlbumInfo]
            do {
                infos = try await LightroomConnector.shared.fetchAlbums()
            } catch {
                Log.sync.error("Refreshing Lightroom albums failed: \(error.localizedDescription, privacy: .public)")
                // The albums already stored stay as they were.
                self.lightroomStatus.endBusy()
                showSettingsError(
                    title: String(localized: "Couldn’t Refresh Lightroom Albums"),
                    message: error.localizedDescription,
                    in: self.view.window
                )
                return
            }
            let selectedIDs = self.storeAlbums(infos, source: .lightroomCloud)
            self.onAlbumsUpdated?()
            await self.syncAssets(forAlbumIDs: selectedIDs)
            self.lightroomStatus.endBusy()
            self.onAlbumsUpdated?()
        }
    }

    /// Replaces the stored albums for `source` with `infos`, keeping each surviving album's
    /// selection. Returns the IDs of the albums that are selected afterwards.
    private func storeAlbums(_ infos: [AlbumInfo], source: SourceType) -> [String] {
        let context = ModelContext(modelContainer)
        let sourceRaw = source.rawValue
        let descriptor = FetchDescriptor<Album>(predicate: #Predicate { $0.sourceTypeRaw == sourceRaw })
        let existing = (try? context.fetch(descriptor)) ?? []
        let existingByID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let fetchedIDs = Set(infos.map(\.id))

        for album in existing where !fetchedIDs.contains(album.id) {
            context.delete(album)
        }
        for info in infos {
            if let match = existingByID[info.id] {
                match.name = info.name
                if info.assetCount > 0 { match.assetCount = info.assetCount }
            } else {
                context.insert(Album(id: info.id, name: info.name, sourceType: source, assetCount: info.assetCount))
            }
        }
        try? context.save()
        return existing.filter { fetchedIDs.contains($0.id) && $0.isSelected }.map(\.id)
    }

    private func syncAssets(forAlbumIDs albumIDs: [String]) async {
        let pool = UnifiedPool(modelContainer: modelContainer)
        for albumID in albumIDs {
            _ = await pool.syncAssets(forAlbumID: albumID)
        }
    }

    private func showPhotosDeniedAlert() {
        guard let window = view.window else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Photos Access Required")
        alert.informativeText = String(localized: "PhotoDrift needs access to your Photos library. Turn it on in System Settings > Privacy & Security > Photos.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Open System Settings"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private func makeButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .push
        return button
    }

    private func makeSourceGroup(_ checkbox: NSButton, _ status: SourceStatusView) -> NSStackView {
        let group = NSStackView(views: [checkbox, status])
        group.orientation = .vertical
        group.alignment = .leading
        group.spacing = 6
        return group
    }

    private func save() {
        try? context.save()
    }
}

/// One source's connection line: a status (with an icon once connected), the buttons that
/// act on it, and a spinner with a message while one of those actions runs.
private final class SourceStatusView: NSStackView {
    private let iconView = NSImageView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let buttons: [NSButton]
    private var isConnected = false
    private var statusText = ""

    private(set) var isBusy = false

    init(buttons: [NSButton]) {
        self.buttons = buttons
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 6
        detachesHiddenViews = true

        iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .systemGreen
        iconView.setAccessibilityElement(false)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail

        addArrangedSubview(iconView)
        addArrangedSubview(spinner)
        addArrangedSubview(statusLabel)
        setCustomSpacing(12, after: statusLabel)
        buttons.forEach(addArrangedSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setConnected(_ connected: Bool, text: String) {
        isConnected = connected
        statusText = text
        guard !isBusy else { return }
        render()
    }

    func beginBusy(_ message: String) {
        isBusy = true
        iconView.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        statusLabel.stringValue = message
        statusLabel.textColor = .secondaryLabelColor
        buttons.forEach { $0.isEnabled = false }
        NSAccessibility.post(
            element: statusLabel,
            notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
        )
    }

    func endBusy() {
        isBusy = false
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        buttons.forEach { $0.isEnabled = true }
        render()
    }

    private func render() {
        iconView.isHidden = !isConnected
        statusLabel.stringValue = statusText
        statusLabel.textColor = isConnected ? .labelColor : .secondaryLabelColor
    }
}

// MARK: - Shared layout

func showSettingsError(title: String, message: String, in window: NSWindow?) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: String(localized: "OK"))
    if let window {
        alert.beginSheetModal(for: window, completionHandler: nil)
    } else {
        alert.runModal()
    }
}

/// Every form tab lines its labels up on the same column, so the colons align across tabs.
private let formLabelWidth: CGFloat = 140

/// A right-aligned "Label:" column beside a control column, as in Apple's own settings, with
/// a separator between sections. One grid per tab keeps every label on the same column.
/// Each label is tied to its control so VoiceOver reads them together.
private func makeForm(_ sections: [[(String, NSView)]]) -> NSGridView {
    let grid = NSGridView()
    grid.rowSpacing = 10
    grid.columnSpacing = 8
    grid.translatesAutoresizingMaskIntoConstraints = false

    for (sectionIndex, rows) in sections.enumerated() {
        if sectionIndex > 0 {
            let separator = NSBox()
            separator.boxType = .separator
            let separatorRow = grid.addRow(with: [separator])
            grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2),
                            verticalRange: NSRange(location: grid.numberOfRows - 1, length: 1))
            separatorRow.topPadding = 6
            separatorRow.bottomPadding = 6
            separatorRow.cell(at: 0).xPlacement = .fill
        }
        for (label, control) in rows {
            let labelField = NSTextField(labelWithString: label)
            labelField.alignment = .right
            let gridRow = grid.addRow(with: [labelField, control])
            if control is NSControl {
                gridRow.rowAlignment = .firstBaseline
            } else {
                gridRow.yPlacement = .top
            }
            linkForAccessibility(label: label, labelField: labelField, control: control)
        }
    }

    grid.column(at: 0).width = formLabelWidth
    grid.column(at: 0).xPlacement = .trailing
    grid.column(at: 1).xPlacement = .leading
    return grid
}

private func linkForAccessibility(label: String, labelField: NSTextField, control: NSView) {
    guard !label.isEmpty else {
        labelField.setAccessibilityElement(false)
        return
    }
    let name = label.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    switch control {
    case let stack as NSStackView:
        stack.setAccessibilityElement(true)
        stack.setAccessibilityRole(.group)
        stack.setAccessibilityLabel(name)
        labelField.setAccessibilityElement(false)
    case is NSPopUpButton:
        control.setAccessibilityTitleUIElement(labelField)
    default:
        // A checkbox already names itself; the section label becomes its context.
        control.setAccessibilityHelp(name)
        labelField.setAccessibilityElement(false)
    }
}

/// Wraps a form so the tab is a fixed width and exactly as tall as its content.
private func makePaneContainer(for root: NSView) -> NSView {
    let container = NSView()
    container.addSubview(root)
    let width = container.widthAnchor.constraint(equalToConstant: settingsPaneWidth)
    width.priority = .defaultHigh
    let bottom = root.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -24)
    bottom.priority = .defaultHigh
    NSLayoutConstraint.activate([
        width,
        bottom,
        root.topAnchor.constraint(equalTo: container.topAnchor, constant: 24),
        root.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
        root.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
        root.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -24),
    ])
    return container
}
