import AppKit
import UniformTypeIdentifiers
import WebKit

final class WindowController: NSWindowController, NSPopoverDelegate, NSWindowDelegate {
    let tabs: TabManager
    var tab: Tab? { tabs.activeTab }
    let rail = Rail()
    let navigationPill = NavigationPill()
    let switcher = SwitcherView()
    let backdrop = BackdropView()
    /// The page's own color beside it, under the slim or pinned rail.
    let pageColor = PageColorView()
    let pill = DomainPill()
    /// Holding Shift on its own brings up both pills and lets them take clicks.
    let shiftHold = ShiftHold()
    let findBar = FindBar()
    let privateBadge = PrivateBadge()
    private(set) var usesFallbackBlur = false
    private(set) var railState = RailState()
    /// Replaceable because tests need history to answer late.
    var searchHistory: (String) async -> [HistoryEntry]
    var onTabsChanged: (() -> Void)?
    /// The active page finished a load. `AppController` times launch by the first one.
    var onActivePageFinished: (() -> Void)?
    var onClose: (() -> Void)?
    /// `AppController` owns the windows, and the switcher's New Window row starts here.
    var onNewWindow: (() -> Void)?
    var onNewPrivateWindow: (() -> Void)?
    var onMakeDefaultBrowser: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var profileChoices: () -> [ProfileInfo] = { [] }
    var onSwitchProfile: ((UUID) -> Void)?

    private let appearance: AppearanceModel
    private let contentView = NSView()
    private let topStrip = TopDragStrip()
    private weak var shownPage: NSView?
    private var blurGate = BlurGate()
    private var fallbackBlurView: NSVisualEffectView?
    let edgeStrip = EdgeStrip()
    /// Where the rail's width is headed. Its frame only gets there once the change ends.
    private var railIsWide = false
    /// Where the rail is headed when the slim rail would have nothing to show: past the window's left edge, then hidden.
    private var railIsGone = false
    private var railCloseTask: Task<Void, Never>?
    /// A background tab's picture, beside its row while the rail is wide.
    let previewCard = TabPreviewCard()
    /// How long the pointer rests on a tab before its card shows. Replaceable so tests needn't wait it out.
    var previewDelay: Duration = .milliseconds(300)
    /// The tab the card shows, or nil while it's hidden.
    private(set) var previewedTab: UUID?
    private var previewTask: Task<Void, Never>?
    /// A card came up since the pointer reached the tabs, so the next tab's card comes up at once.
    private var previewIsWarm = false
    private lazy var previewTop = previewCard.topAnchor.constraint(equalTo: contentView.topAnchor)
    private(set) var openPopover: NSPopover?
    private var historySearch: Task<Void, Never>?
    private var shownHistory: [HistoryEntry] = []
    private var isClosed = false
    private lazy var commands = CommandList.standard { [weak self] in self?.perform($0) }

    init(appearance: AppearanceModel, tabs: TabManager) {
        self.appearance = appearance
        self.tabs = tabs
        searchHistory = { [profile = tabs.profile] query in
            guard !profile.isPrivate else { return [] } // a private window offers no history, not even its parent's
            return await profile.history.search(query, limit: SwitcherModel.historySearchLimit)
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.hasShadow = true
        // An empty toolbar moves the window buttons in from the corner, to where the rail's rounded corner clears them.
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        PrivateAPI.setCornerRadius(window, Self.cornerRadius)
        window.minSize = NSSize(width: 480, height: 360)
        window.center()
        super.init(window: window)
        window.delegate = self

        buildContent(in: window)
        connectRail()
        connectTabs()
        connectSwitcher()
        connectFindBar()
        shiftHold.onChange = { [weak self] held in
            self?.pill.isShiftHeld = held
            self?.updateNavigationPill()
        }
        shiftHold.watch(window)
        applyRailState(animated: false) // the slim rail, and everything placed around it
        appearance.addObserver { [weak self] in self?.applyAppearance() }
        tabs.profile.bookmarks.addObserver { [weak self] in self?.updateRailContents() }
        if tabs.profile.isPrivate { // it isn't in the profile list, so nothing else names it
            showProfile(name: "Private")
        }
        showActiveTab()
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// nil for a window with no tabs, which leaves nothing to bring back.
    var snapshot: WindowSnapshot? {
        guard let window, !tabs.isEmpty else { return nil }
        let records = tabs.snapshotRecords
        return WindowSnapshot(
            tabs: records,
            activeIndex: records.firstIndex { $0.id == tabs.list.activeID } ?? 0,
            frame: window.frameDescriptor
        )
    }

    func showProfile(name: String) {
        rail.update(profileName: name, isPrivate: tabs.profile.isPrivate)
    }

    /// What the rail's profile button pops up. A private window has no other profile to go to, but can manage its parent.
    func profileMenu() -> NSMenu {
        let menu = NSMenu()
        if !tabs.profile.isPrivate {
            for info in profileChoices() {
                let item = NSMenuItem(title: info.name, action: #selector(profileChosen(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = info.id
                item.state = info.id == tabs.profile.id ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        if let command = commands.command(.newPrivateWindow) {
            menu.addItem(MainMenu.menuItem(for: command))
        }
        menu.addItem(.separator())
        let manage = NSMenuItem(title: "Manage Profiles…", action: #selector(manageProfiles), keyEquivalent: "")
        manage.target = self
        menu.addItem(manage)
        return menu
    }

    @objc private func manageProfiles() {
        onOpenSettings?()
    }

    @objc private func profileChosen(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            onSwitchProfile?(id)
        }
    }

    private func showProfileMenu() {
        let button = rail.profileButton
        profileMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY : 0), in: button)
    }

    func windowWillClose(_ notification: Notification) {
        isClosed = true
        shiftHold.stop()
        onClose?()
    }

    /// Another window or app has the keyboard now, so Shift coming up would never reach this one.
    func windowDidResignKey(_ notification: Notification) {
        shiftHold.reset()
    }

    /// The rail's corner plus its margin, so the two curves run side by side.
    private static let cornerRadius = Rail.cornerRadius + Rail.inset

    /// A full-screen window fills the display, and round corners there would show what's behind it.
    /// Zero hands the corners back to the system, which knows what full screen needs.
    func windowWillEnterFullScreen(_ notification: Notification) {
        window.map { _ = PrivateAPI.setCornerRadius($0, 0) }
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        window.map { _ = PrivateAPI.setCornerRadius($0, Self.cornerRadius) }
    }

    func applyAppearance() {
        guard let window else { return }
        let effective = appearance.effective
        applyPageStyle()
        backdrop.alphaValue = effective.pageAlpha < 1 ? 0.25 : 1

        if !PrivateAPI.setWindowBlur(window, radius: blurGate.radiusToSend(effective.blurRadius)) {
            installFallbackBlur()
        }
        fallbackBlurView?.isHidden = effective.blurRadius == 0
        window.invalidateShadow()
    }

    /// Replaceable so a test can't open System Settings.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Replaceable because tests can't show a sheet. Nil means cancelled.
    var chooseImportFile: @MainActor (NSWindow?) async -> URL? = { window in
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a bookmarks file exported from Safari or Chrome"
        guard let window else { return panel.runModal() == .OK ? panel.url : nil }
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }
    /// The import in progress, for tests to wait on.
    private(set) var importTask: Task<Void, Never>?
    /// A saved bookmark has no page open to read its icon from, so it comes from the address. Replaceable so a test
    /// never reaches the network.
    var fetchBookmarkIcon: (FaviconStore, URL) async -> Void = { favicons, url in
        guard let host = url.host() else { return }
        await favicons.update(host: host, page: url)
    }
    /// A sheet over the window, before a folder goes with its bookmarks. Replaceable so a test can answer it.
    var confirmDeleteFolder: (WindowController, String, Int) async -> Bool = { @MainActor controller, name, count in
        guard let window = controller.window else { return false }
        let alert = NSAlert()
        alert.messageText = "Delete “\(name)” and the \(count) bookmark\(count == 1 ? "" : "s") in it?"
        alert.informativeText = "This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    private func importBookmarks() {
        guard importTask == nil else { return }
        importTask = Task { [weak self] in
            defer { self?.importTask = nil }
            guard let self, let file = await chooseImportFile(window) else { return }
            // Off the main actor: a large file must not freeze the window.
            guard let items = await Task.detached(operation: { Self.readImportFile(file).map(BookmarkImport.parse) }).value else {
                let alert = NSAlert()
                alert.messageText = "Couldn't read that file"
                alert.informativeText = "Choose a bookmarks file under 50 MB exported from Safari or Chrome."
                if let window { await alert.beginSheetModal(for: window) } else { alert.runModal() }
                return
            }
            let added = tabs.profile.bookmarks.importBookmarks(items)
            showNotice(items.isEmpty ? "No bookmarks found" : added == 0 ? "No new bookmarks" : "Imported \(added) bookmark\(added == 1 ? "" : "s")")
        }
    }

    nonisolated private static func readImportFile(_ url: URL) -> String? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 50_000_000,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    func perform(_ id: CommandID) {
        // The switcher's field is the address field of a window with no page.
        let id = tabs.isEmpty && id == .focusAddress ? .openSwitcher : id
        // That window has nothing else to show, so whatever the command closed, the switcher comes back.
        defer {
            if tabs.isEmpty, !switcher.isOpen, !isClosed { openSwitcher() }
        }
        if switcher.isOpen, id != .openSwitcher, id != .openSwitcherFromPage {
            // Commands act on the window, and several of them move the keyboard, so the panel can't stay up over them.
            closeSwitcher()
            // ⌘T says New Tab, so ⌘T then ⌘W means "never mind", not "close the page behind it". With no page, it closes the window.
            if id == .closeTab, !tabs.isEmpty { return }
        }
        switch id {
        case .back: tab?.webView.goBack()
        case .forward: tab?.webView.goForward()
        case .reload: tab?.webView.reload()
        case .snapOpaque: appearance.toggleSnap()
        case .closeWindow: window?.performClose(nil)
        case .closeTab:
            if let active = tabs.list.activeID {
                tabs.close(active)
            } else {
                window?.performClose(nil)
            }
        case .reopenTab: tabs.reopenLast()
        case .nextTab: tabs.activateNext()
        case .previousTab: tabs.activatePrevious()
        case .selectTab1: tabs.activate(index: 0)
        case .selectTab2: tabs.activate(index: 1)
        case .selectTab3: tabs.activate(index: 2)
        case .selectTab4: tabs.activate(index: 3)
        case .selectTab5: tabs.activate(index: 4)
        case .selectTab6: tabs.activate(index: 5)
        case .selectTab7: tabs.activate(index: 6)
        case .selectTab8: tabs.activate(index: 7)
        case .selectTab9: tabs.activate(index: 8)
        case .openSwitcher, .openSwitcherFromPage:
            let timing = Speed.signposter.beginInterval("Switcher")
            hideFindBar()
            openSwitcher()
            // Ends a turn later with the panel laid out, so it covers what the next frame shows. Nothing waits for it.
            DispatchQueue.main.async { [weak self] in
                self?.window?.layoutIfNeeded()
                Speed.signposter.endInterval("Switcher", timing)
            }
        case .find:
            guard tab != nil else { return }
            findBar.setShown(true)
            findBar.focus()
        case .print: tab?.printPage()
        case .zoomIn: tab?.zoomIn()
        case .zoomOut: tab?.zoomOut()
        case .actualSize: tab?.actualSize()
        case .newWindow: onNewWindow?()
        case .newPrivateWindow: onNewPrivateWindow?()
        case .makeDefaultBrowser: onMakeDefaultBrowser?() // the switcher and the address bar reach it from here
        case .openSettings: onOpenSettings?()
        case .screenRecordingSettings: openURL(Permissions.screenRecordingSettingsURL)
        case .resetSitePermissions:
            guard let tab, let host = tab.webView.url?.host() else { return }
            Permissions.forget(host: host, in: tab.profile.siteSettings)
            tab.webView.reload()
        case .toggleSiteBlocking:
            guard let tab, let host = tab.webView.url?.host() else { return }
            let settings = tab.profile.siteSettings
            settings[host].adBlockerOff = settings[host].adBlockerOff == true ? nil : true // on is the default, so it leaves no entry
            tab.webView.reload()
        case .toggleRail:
            railState.toggleShortcut()
            if railState.visibility == .slim {
                window?.makeFirstResponder(tab?.webView)
            }
            applyRailState()
        case .focusAddress:
            railState.beginEditingAddress()
            applyRailState()
            rail.focusAddress()
        case .toggleInspector:
            guard let webView = tab?.webView else { return }
            let opened = PrivateAPI.isInspectorVisible(webView)
                ? PrivateAPI.closeInspector(webView)
                : PrivateAPI.showInspector(webView)
            reportInspector(available: opened)
        case .showConsole:
            guard let webView = tab?.webView else { return }
            reportInspector(available: PrivateAPI.showConsole(webView))
        case .showPageSource:
            guard let webView = tab?.webView else { return }
            reportInspector(available: PrivateAPI.showPageSource(webView))
        case .openInSafari:
            openInSafari()
        case .signIn:
            showSignInPopover()
        case .importBookmarks: importBookmarks()
        case .bookmarkPage:
            guard let webView = tab?.webView, let url = webView.url, url.scheme != "about" else { return }
            let title = webView.title?.isEmpty == false ? webView.title! : url.host() ?? url.absoluteString
            if tabs.profile.bookmarks.toggle(url: url, title: title) != nil {
                fetchIcon(for: url)
            }
        }
    }

    /// Popovers anchor to the rail, so it has to be in place before one opens.
    func revealRailImmediately() {
        railState.pointerDwelledOnRail()
        applyRailState(animated: false)
        contentView.layoutSubtreeIfNeeded()
    }

    /// The slim rail shows the tabs' icons, so a window with none has no use for it. The wide rail still shows, for
    /// the bookmarks, the profile, downloads and settings.
    private var slimRailIsEmpty: Bool { !railState.isWide && tabs.isEmpty }

    func applyRailState(animated: Bool = true) {
        let isWide = railState.isWide
        let isGone = slimRailIsEmpty
        let changes = isWide != railIsWide || isGone != railIsGone
        railIsWide = isWide
        railIsGone = isGone
        if !isWide { hidePreview() }
        setWindowButtonsVisible(isWide)
        updateNavigationPill() // the pill and the window buttons take turns in the corner
        applyPageStyle()
        switcher.pageInset = isWide ? Rail.footprint : isGone ? 0 : Rail.slimFootprint
        placePill()
        rail.setSlim(!isWide, animated: animated && Motion.isOn)

        let width = isWide ? Rail.width : Rail.slimWidth
        // A rail with nothing to show waits past the window's left edge, so it slides out and back in.
        let frame = NSRect(x: isGone ? -(width + Rail.inset) : Rail.inset, y: rail.frame.minY, width: width, height: rail.frame.height)
        guard animated, Motion.isOn else {
            rail.frame = frame // set directly, which also stops a change still running
            windowButtons.forEach { $0.alphaValue = 1 }
            rail.isHidden = isGone
            return
        }
        guard changes else { return } // already on its way, and starting again would cut that change short
        rail.isHidden = false
        if isWide {
            windowButtons.forEach { $0.alphaValue = 0 }
        }
        // Only a change that ends gone hides the rail. One cut short by another reports its end too, at once.
        let hide: (() -> Void)? = isGone ? { [weak self] in
            guard let self, railIsGone else { return }
            rail.isHidden = true
        } : nil
        Motion.animate(Motion.spring, {
            rail.frame = frame
            windowButtons.forEach { $0.alphaValue = 1 }
        }, completion: hide)
    }

    private var windowButtons: [NSButton] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
    }

    func setWindowButtonsVisible(_ visible: Bool) {
        windowButtons.forEach { $0.isHidden = !visible }
    }

    /// The rail has its own back and forward, so the pill is only up while the rail is slim. A window with no page has nowhere to go.
    /// It also waits for Shift, so it never sits over the page.
    private func updateNavigationPill() {
        let webView = tab?.webView
        navigationPill.update(canGoBack: webView?.canGoBack ?? false, canGoForward: webView?.canGoForward ?? false)
        navigationPill.setShown(!railIsWide && webView != nil && shiftHold.isHeld)
    }

    private func buildContent(in window: NSWindow) {
        window.contentView = contentView

        backdrop.wantsLayer = true
        backdrop.frame = contentView.bounds
        backdrop.autoresizingMask = [.width, .height]
        contentView.addSubview(backdrop)

        // Above the backdrop and behind every page, so it shows only where the page leaves its inset clear.
        pageColor.wantsLayer = true
        pageColor.frame = NSRect(x: 0, y: 0, width: Rail.slimFootprint, height: contentView.bounds.height)
        pageColor.autoresizingMask = [.height]
        contentView.addSubview(pageColor)

        topStrip.frame = NSRect(
            x: 0,
            y: contentView.bounds.height - TopDragStrip.height,
            width: contentView.bounds.width,
            height: TopDragStrip.height
        )
        topStrip.autoresizingMask = [.width, .minYMargin]
        contentView.addSubview(topStrip)

        pill.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(pill)
        NSLayoutConstraint.activate([
            pillLeading,
            pill.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            pill.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.6),
        ])

        privateBadge.translatesAutoresizingMaskIntoConstraints = false
        privateBadge.isHidden = !tabs.profile.isPrivate
        contentView.addSubview(privateBadge)
        NSLayoutConstraint.activate([
            privateBadge.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            privateBadge.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12),
            pill.trailingAnchor.constraint(lessThanOrEqualTo: privateBadge.leadingAnchor, constant: -8), // beside a pinned rail in a narrow window, the pill shortens first
        ])

        // After the top strip, so a press on the pill is the pill's and never the start of a window drag.
        navigationPill.translatesAutoresizingMaskIntoConstraints = false
        navigationPill.isHidden = true // Shift isn't held yet, so this is where the first update leaves it and a new window doesn't fade it
        contentView.addSubview(navigationPill)
        NSLayoutConstraint.activate([
            navigationPill.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Rail.inset + Rail.slimWidth + NavigationPill.inset),
            navigationPill.topAnchor.constraint(equalTo: contentView.topAnchor, constant: NavigationPill.inset),
        ])

        // Placed by its frame, because a frame springs and a constraint doesn't.
        rail.frame = NSRect(
            x: Rail.inset,
            y: Rail.inset,
            width: Rail.slimWidth,
            height: contentView.bounds.height - 2 * Rail.inset
        )
        rail.autoresizingMask = [.height]
        contentView.addSubview(rail)

        // Beside the wide rail and over the page, under the find bar and the switcher. It never takes clicks.
        previewCard.translatesAutoresizingMaskIntoConstraints = false
        previewCard.isHidden = true
        contentView.addSubview(previewCard)
        NSLayoutConstraint.activate([
            previewCard.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Rail.footprint),
            previewTop,
        ])

        // It watches the margin left of the slim rail, so a pointer pushed to the screen's edge still widens the rail.
        edgeStrip.frame = NSRect(
            x: 0,
            y: 0,
            width: EdgeStrip.width,
            height: contentView.bounds.height
        )
        edgeStrip.autoresizingMask = [.height]
        contentView.addSubview(edgeStrip)

        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        contentView.addSubview(findBar)
        NSLayoutConstraint.activate([
            findBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: TopDragStrip.height + 10),
            findBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            findBar.widthAnchor.constraint(equalToConstant: FindBar.width),
            findBar.heightAnchor.constraint(equalToConstant: FindBar.height),
        ])

        switcher.frame = contentView.bounds
        switcher.autoresizingMask = [.width, .height]
        switcher.isHidden = true
        contentView.addSubview(switcher)
    }

    private func connectRail() {
        let dwelled: () -> Void = { [weak self] in
            guard let self else { return }
            railCloseTask?.cancel()
            railState.pointerDwelledOnRail()
            applyRailState()
        }
        rail.onDwell = dwelled
        edgeStrip.onDwell = dwelled
        edgeStrip.onExit = { [weak self] in self?.scheduleRailClose() }
        rail.onPointerExit = { [weak self] in self?.scheduleRailClose() }
        rail.onNavigate = { [weak self] in self?.perform($0) }
        navigationPill.onNavigate = { [weak self] in self?.perform($0) }
        rail.onSettings = { [weak self] in self?.showAppearancePopover() }
        rail.onDownloads = { [weak self] in self?.showDownloadsPopover() }
        rail.onProfile = { [weak self] in self?.showProfileMenu() }
        rail.onAddressFocus = { [weak self] in
            guard let self else { return }
            railState.beginEditingAddress()
            applyRailState()
        }
        rail.onAddressChange = { [weak self] text in
            self?.suggest(text) { rows in
                // Blank text matches every open tab, and the tab list already shows those.
                self?.rail.showSuggestions(AddressInput.classify(text) == nil ? [] : rows)
            }
        }
        rail.onAddressEndEditing = { [weak self] in
            guard let self else { return }
            historySearch?.cancel()
            rail.showSuggestions([])
            railState.endEditingAddress(pointerInsideRail: isPointerOverRail)
            applyRailState()
        }
        rail.onSubmit = { [weak self] text in
            guard let self else { return }
            if let input = AddressInput.classify(text, engine: appearance.searchEngine) {
                navigate(input)
            }
            leaveAddressField()
        }
        rail.onCancel = { [weak self] in self?.leaveAddressField() }
        rail.suggestions.onChoose = { [weak self] in self?.chooseSuggestion($0) }
    }

    /// The rail leaves a field being edited alone, so the address can only come back once the keyboard has moved.
    private func leaveAddressField() {
        window?.makeFirstResponder(tab?.webView)
        if tab == nil, switcher.isOpen { // no page to take the keyboard, so it goes back to the switcher
            switcher.focus()
        }
        updateRailContents()
    }

    /// Loads in the current tab, or in a new one when the window has none.
    private func navigate(_ input: AddressInput) {
        if let tab {
            tab.load(input)
        } else {
            tabs.newTab(input, activate: true)
        }
    }

    private func chooseSuggestion(_ row: SwitcherRow) {
        leaveAddressField()
        switch row.target {
        case .tab(let id):
            if let url = tabs.list.records.first(where: { $0.id == id })?.url {
                navigate(.url(url))
            }
        case .url(let url): navigate(.url(url))
        case .address(let input): navigate(input)
        case .command(let id): commands.command(id)?.perform()
        }
    }

    /// A bookmark opens in the current tab, or in a new one when the window has none.
    func openBookmark(_ bookmark: Bookmark) {
        navigate(.url(bookmark.url))
    }

    /// A ⌘-click opens a new tab in the background, as a ⌘-click on a link does. With no tab, it opens as a click does.
    func openBookmarkInNewTab(_ bookmark: Bookmark) {
        guard tab != nil else { return openBookmark(bookmark) }
        tabs.newTab(.url(bookmark.url), activate: false)
    }

    /// A new bookmark when `bookmark` is nil, filled in from the page. A new address fetches its icon.
    private func showBookmarkEditor(for bookmark: Bookmark?, focus: BookmarkEditor.Field, from anchor: NSView) {
        let store = tabs.profile.bookmarks
        let page = tab?.webView.url.flatMap { $0.scheme == "about" ? nil : $0 }
        let editor = BookmarkEditor(
            heading: bookmark == nil ? "New Bookmark" : "Edit Bookmark",
            name: bookmark?.title ?? (page == nil ? "" : tab?.title ?? ""),
            address: bookmark?.url ?? page,
            folder: bookmark?.folder,
            folders: store.folders,
            focus: focus
        ) { [weak self] entry in
            guard let self else { return }
            openPopover?.close()
            if let bookmark {
                store.update(id: bookmark.id, title: entry.title, url: entry.url, folder: entry.folder)
                if entry.url != bookmark.url { fetchIcon(for: entry.url) }
            } else {
                let added = store.add(title: entry.title, url: entry.url, folder: entry.folder)
                rail.bookmarks.reveal(bookmark: added.id)
                fetchIcon(for: entry.url)
            }
        }
        revealRailImmediately()
        showPopover(editor, from: anchor)
    }

    /// A new folder when `folder` is nil. An empty or taken name is refused, and the editor stays.
    private func showFolderEditor(renaming folder: String?, from anchor: NSView) {
        let store = tabs.profile.bookmarks
        let editor = FolderEditor(heading: folder == nil ? "New Folder" : "Rename Folder", name: folder ?? "") { [weak self] name in
            guard let self else { return false }
            if let folder {
                guard store.renameFolder(folder, to: name) != nil else { return false }
            } else {
                guard let added = store.addFolder(name) else { return false }
                rail.bookmarks.reveal(folder: added)
            }
            openPopover?.close()
            return true
        }
        revealRailImmediately()
        showPopover(editor, from: anchor)
    }

    /// Its bookmarks go with it, so a folder that has any asks first.
    private func deleteFolder(_ name: String) {
        let store = tabs.profile.bookmarks
        let count = store.all.count { $0.folder == name }
        guard count > 0 else {
            store.removeFolder(name)
            return
        }
        Task { [weak self] in
            guard let self, await confirmDeleteFolder(self, name, count) else { return }
            store.removeFolder(name)
        }
    }

    /// When the icon lands, every window of the profile shows it. A private window's bookmark is its parent's, so it
    /// gets an icon too.
    private func fetchIcon(for url: URL) {
        let store = tabs.profile.bookmarks
        let favicons = tabs.profile.favicons
        let fetch = fetchBookmarkIcon
        Task {
            await fetch(favicons, url)
            store.iconsChanged()
        }
    }

    private func connectSwitcher() {
        switcher.onChoose = { [weak self] in self?.chooseInSwitcher($0) }
        switcher.onCancel = { [weak self] in
            guard let self, !tabs.isEmpty else { return } // with no page behind it, the switcher is all the window has
            closeSwitcher()
        }
        switcher.onQueryChange = { [weak self] in self?.searchInSwitcher($0) }
    }

    private func connectFindBar() {
        findBar.onSearch = { [weak self] text, backwards in
            guard let tab = self?.tab else { return }
            Task { [weak self] in
                let found = await tab.find(text, backwards: backwards)
                if tab === self?.tab { self?.findBar.showResult(found: found) }
            }
        }
        findBar.onClose = { [weak self] in
            self?.hideFindBar()
            self?.window?.makeFirstResponder(self?.tab?.webView)
        }
    }

    private func hideFindBar() {
        findBar.setShown(false)
        findBar.showResult(found: true)
    }

    private func openSwitcher() {
        switcher.dimsPage = !tabs.isEmpty
        guard !switcher.isOpen else {
            switcher.focus()
            return
        }
        switcher.open()
        searchInSwitcher("")
    }

    /// A link from outside opens as the active tab, and the switcher a fresh window opens with has no business over it.
    func openLink(_ input: AddressInput) {
        if switcher.isOpen { closeSwitcher() }
        tabs.newTab(input, activate: true)
    }

    private func closeSwitcher() {
        window?.makeFirstResponder(tab?.webView)
        switcher.close()
    }

    private func chooseInSwitcher(_ row: SwitcherRow) {
        closeSwitcher()
        switch row.target {
        case .tab(let id): tabs.activate(id)
        case .url(let url): tabs.newTab(.url(url), activate: true)
        case .address(let input): tabs.newTab(input, activate: true)
        case .command(let id): commands.command(id)?.perform()
        }
    }

    private func searchInSwitcher(_ query: String) {
        suggest(query) { [weak self] in self?.switcher.show(rows: $0) }
    }

    /// Everything but history shows at once. History the last answer found stays while it still matches, so the list
    /// holds still between keys, until the next answer replaces it. Each search cancels the one before, so a late
    /// answer for old text is dropped.
    private func suggest(_ query: String, show: @escaping ([SwitcherRow]) -> Void) {
        historySearch?.cancel()
        shownHistory = SwitcherModel.stillMatching(shownHistory, query: query)
        show(rows(for: query, history: shownHistory))
        historySearch = Task { [weak self, searchHistory] in
            let history = await searchHistory(query)
            guard !Task.isCancelled, let self, history != shownHistory else { return }
            shownHistory = history
            show(rows(for: query, history: history))
        }
    }

    private func rows(for query: String, history: [HistoryEntry]) -> [SwitcherRow] {
        SwitcherModel.rows(query: query, tabs: tabs.list.records, bookmarks: tabs.profile.bookmarks.all, history: history, commands: commands.all, engine: appearance.searchEngine)
    }

    private func connectTabs() {
        let bookmarks = tabs.profile.bookmarks
        rail.bookmarks.favicons = tabs.profile.favicons
        rail.bookmarks.onOpen = { [weak self] in self?.openBookmark($0) }
        rail.bookmarks.onOpenInNewTab = { [weak self] in self?.openBookmarkInNewTab($0) }
        rail.bookmarks.onMove = { bookmarks.move(id: $0, to: $1) }
        rail.bookmarks.onDelete = { bookmarks.remove(id: $0) }
        rail.bookmarks.onAdd = { [weak self] in self?.showBookmarkEditor(for: nil, focus: .name, from: $0) }
        rail.bookmarks.onRename = { [weak self] in self?.showBookmarkEditor(for: $0, focus: .name, from: $1) }
        rail.bookmarks.onEditAddress = { [weak self] in self?.showBookmarkEditor(for: $0, focus: .address, from: $1) }
        rail.bookmarks.onNewFolder = { [weak self] in self?.showFolderEditor(renaming: nil, from: $0) }
        rail.bookmarks.onRenameFolder = { [weak self] in self?.showFolderEditor(renaming: $0, from: $1) }
        rail.bookmarks.onDeleteFolder = { [weak self] in self?.deleteFolder($0) }
        rail.tabList.favicons = tabs.profile.favicons
        rail.tabList.onSelect = { [weak self] in self?.tabs.activate($0) }
        rail.tabList.onClose = { [weak self] in self?.tabs.close($0) }
        rail.tabList.onMove = { [weak self] in self?.tabs.move(from: $0, to: $1) }
        rail.tabList.onNewTab = { [weak self] in self?.perform(.openSwitcher) }
        rail.tabList.onHoverChange = { [weak self] in self?.tabHovered($0) }
        tabs.onChange = { [weak self] in
            guard let self else { return }
            updateRailContents()
            applyPageColor() // a page's color changes with each page, and as it runs
            if slimRailIsEmpty != railIsGone { applyRailState() } // the first tab came, or the last one went
            onTabsChanged?()
        }
        tabs.onLoadFinished = { [weak self] finished in
            guard let self, finished === tab else { return }
            pill.show(url: finished.webView.url)
            onActivePageFinished?()
        }
        tabs.onActiveProgress = { [weak self] in self?.pill.update(url: self?.tab?.webView.url, progress: $0, isLoading: $1) }
        tabs.onActiveChange = { [weak self] in
            guard let self else { return }
            hidePreview()
            showActiveTab()
            if tabs.isEmpty { // the window owns what ⇧⌘T brings back, so it stays, and the next ⌘W closes it
                perform(.openSwitcher)
            } else if switcher.isOpen, !switcher.dimsPage { // it was only up because the window was empty
                closeSwitcher()
            }
        }
    }

    /// The pointer moved onto a tab, or off the tabs with nil.
    private func tabHovered(_ id: UUID?) {
        previewTask?.cancel()
        guard let id else { return hidePreview() }
        guard !previewIsWarm else { return showPreview(of: id) }
        previewTask = Task { [weak self, previewDelay] in
            try? await Task.sleep(for: previewDelay)
            guard !Task.isCancelled else { return }
            self?.showPreview(of: id)
        }
    }

    /// Only a background tab has a card, and only beside the wide rail. The active tab's row hides the card, but
    /// the next tab's still comes up at once.
    private func showPreview(of id: UUID) {
        guard railState.isWide, id != tabs.list.activeID,
              let record = tabs.list.records.first(where: { $0.id == id }),
              let row = rail.tabList.rowFrame(of: id) else {
            previewedTab = nil
            previewCard.setShown(false, scales: false)
            return
        }
        previewIsWarm = true
        previewedTab = id
        previewCard.show(title: TabListView.displayTitle(for: record), host: DomainPill.displayHost(for: record.url), picture: tabs.previews[id])
        let height = previewCard.fittingSize.height
        let middle = contentView.bounds.maxY - contentView.convert(row, from: nil).midY // from the top
        previewTop.constant = max(Rail.inset, min(middle - height / 2, contentView.bounds.height - Rail.inset - height))
        previewCard.setShown(true, scales: false)
    }

    private func hidePreview() {
        previewTask?.cancel()
        previewIsWarm = false
        previewedTab = nil
        previewCard.setShown(false, scales: false)
    }

    /// Puts the active page under the top strip. `TabManager` detaches the tabs it steps down, so the page
    /// being replaced is only still here if it's capturing. Clear, not hidden, because hidden pages stop running.
    private func showActiveTab() {
        openPopover?.close()
        openPopover = nil
        hideFindBar()
        shownPage?.alphaValue = 0
        shownPage = tab?.pageView
        if let tab {
            tab.pageView.alphaValue = 1
            tab.pageView.frame = contentView.bounds
            contentView.addSubview(tab.pageView, positioned: .below, relativeTo: topStrip)
            if !switcher.isOpen { // a page coming forward behind the panel mustn't catch what's being typed
                window?.makeFirstResponder(tab.webView)
            }
        }
        applyPageStyle()
        updateRailContents()
        pill.showPage(url: tab?.webView.url, progress: tab?.webView.estimatedProgress ?? 0, isLoading: tab?.webView.isLoading ?? false)
    }

    /// What the page leaves to the rail at its left: a pinned rail's footprint, or the slim rail's.
    private var pageInset: CGFloat { railState.visibility == .pinned ? Rail.footprint : Rail.slimFootprint }

    /// The active page's own color runs on beside it, under the slim or pinned rail, as see-through as the page. A
    /// window with no page has nothing beside it.
    private func applyPageColor() {
        pageColor.isHidden = tab == nil
        guard let tab else { return }
        PrivateAPI.clearInsetFills(in: tab.webView) // `PageWebView` clears each fill as it arrives. This catches one shown again.
        pageColor.frame = NSRect(x: 0, y: 0, width: pageInset, height: contentView.bounds.height)
        pageColor.alphaValue = appearance.effective.pageAlpha
        pageColor.color = tab.pageColor
    }

    private func applyPageStyle() {
        applyPageColor()
        guard let webView = tab?.webView else { return }
        webView.alphaValue = appearance.effective.pageAlpha
        webView.obscuredContentInsets.left = pageInset
    }

    private func updateRailContents() {
        updateNavigationPill()
        let webView = tab?.webView
        rail.update(url: webView?.url, canGoBack: webView?.canGoBack ?? false, canGoForward: webView?.canGoForward ?? false)
        rail.showSecurity(tab?.security ?? .none)
        rail.bookmarks.update(folders: tabs.profile.bookmarks.folders, bookmarks: tabs.profile.bookmarks.all)
        rail.tabList.update(records: tabs.list.records, activeID: tabs.list.activeID)
    }

    /// The rail closes shortly after the pointer leaves, unless it comes back or is still over the rail.
    private func scheduleRailClose() {
        railCloseTask?.cancel()
        railCloseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, let self, !isPointerOverRail, openPopover == nil else { return }
            railState.pointerLeftRail()
            applyRailState()
        }
    }

    private func reportInspector(available: Bool) {
        guard !available else { return }
        let alert = NSAlert()
        alert.messageText = "Web Inspector isn't available in the window. Open this page in Safari's Develop menu instead."
        alert.present(in: window) { _ in }
    }

    private func openInSafari() {
        guard let url = tab?.safariURL else { return }
        guard let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") else { return }
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: safari,
            configuration: NSWorkspace.OpenConfiguration()
        )
    }

    private func showAppearancePopover() {
        let host = tab?.webView.url?.host()
        let popover = AppearancePopover(
            model: appearance,
            site: host,
            isBlocking: host.map { tab?.profile.siteSettings[$0].adBlockerOff != true } ?? true,
            onToggleBlocking: { [weak self] in self?.perform(.toggleSiteBlocking) },
            onOpenSettings: { [weak self] in
                self?.openPopover?.close()
                self?.onOpenSettings?()
            }
        )
        showPopover(popover, from: rail.settingsButton)
    }

    private func showDownloadsPopover() {
        let downloads = tabs.profile.downloads
        // Resume and Retry start from the current page, so with no tab they do nothing.
        let popover = DownloadsPopover(downloads: downloads, actions: DownloadActions(
            pause: { downloads.pause($0) },
            resume: { [weak self] id in
                guard let webView = self?.tab?.webView else { return }
                downloads.resume(id, in: webView)
            },
            cancel: { downloads.cancel($0) },
            retry: { [weak self] id in
                guard let webView = self?.tab?.webView else { return }
                downloads.retry(id, in: webView)
            }
        ))
        showPopover(popover, from: rail.downloadsButton)
    }

    /// A download's name, in the pill.
    func showNotice(_ text: String) {
        pill.showNotice(text)
    }

    /// The pill's left edge: beside the slim rail or a pinned one, or near the window's edge while the rail is gone.
    private lazy var pillLeading = pill.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12)

    /// A rail opened by hovering covers the pill's corner, so the pill waits it out. The slim rail and a pinned rail
    /// leave the page beside them, and the pill works there. With the rail gone, the pill has the window's corner.
    private func placePill() {
        let besideRail = railState.visibility == .pinned ? Rail.inset + Rail.width : railIsGone ? 0 : Rail.inset + Rail.slimWidth
        pillLeading.constant = besideRail + 12
        pill.isSuppressed = railState.visibility == .hover
    }

    private func showSignInPopover() {
        guard let webView = tab?.webView else { return }
        revealRailImmediately()
        let host = webView.url?.host() ?? "this site"
        let popover = SignInPopover(host: host) { [weak self] username, password in
            self?.fillLogin(webView, username: username, password: password)
        }
        showPopover(popover, from: rail.addressField)
    }

    private func fillLogin(_ webView: WKWebView, username: String, password: String) {
        openPopover?.close()
        Task { [weak self] in
            guard let self else { return }
            let filled = (try? await LoginFiller.fill(webView, username: username, password: password)) ?? false
            if !filled {
                let alert = NSAlert()
                alert.messageText = "No sign-in form was found on this page."
                alert.present(in: window) { _ in }
            }
        }
    }

    private func showPopover(_ content: NSViewController, from anchor: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = Motion.isOn
        popover.contentViewController = content
        popover.delegate = self
        openPopover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxX)
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === openPopover {
            openPopover = nil
        }
        scheduleRailClose()
    }

    private var isPointerOverRail: Bool {
        guard let window else { return false }
        let point = contentView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        // The intended width, because mid-change the frame is still on its way.
        return contentView.bounds.contains(point) && point.x <= Rail.inset + (railIsWide ? Rail.width : Rail.slimWidth)
    }

    private func installFallbackBlur() {
        guard fallbackBlurView == nil else { return }
        let blurView = NSVisualEffectView(frame: contentView.bounds)
        blurView.autoresizingMask = [.width, .height]
        blurView.blendingMode = .behindWindow
        blurView.material = .underWindowBackground
        blurView.state = .active
        contentView.addSubview(blurView, positioned: .above, relativeTo: backdrop)
        fallbackBlurView = blurView
        usesFallbackBlur = true
    }
}
