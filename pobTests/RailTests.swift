import AppKit
import Foundation
import Testing
@testable import pob

@Suite struct RailTests {
    let payroll = Bookmark(id: UUID(), title: "Payroll", url: URL(string: "https://w1.example/")!, folder: "Work")
    let aardvark = Bookmark(id: UUID(), title: "Aardvark", url: URL(string: "https://a.example/")!, folder: nil)

    @Test func theRailStartsSlim() {
        let state = RailState()
        #expect(state.visibility == .slim)
        #expect(!state.isWide)
    }
    @Test func aDwellWidensTheRailAndLeavingMakesItSlim() {
        var state = RailState()
        state.pointerDwelledOnRail()
        #expect(state.visibility == .hover)
        #expect(state.isWide)
        state.pointerLeftRail()
        #expect(state.visibility == .slim)
    }
    @Test func aDwellOnAPinnedRailChangesNothing() {
        var state = RailState()
        state.toggleShortcut()
        state.pointerDwelledOnRail()
        #expect(state.visibility == .pinned)
    }
    @Test func shortcutPinsAndMakesItSlimAgain() {
        var state = RailState()
        state.toggleShortcut()
        #expect(state.visibility == .pinned)
        state.pointerLeftRail()
        #expect(state.visibility == .pinned)
        state.toggleShortcut()
        #expect(state.visibility == .slim)
    }
    @Test func shortcutPinsARailOpenOnHover() {
        var state = RailState()
        state.pointerDwelledOnRail()
        state.toggleShortcut()
        #expect(state.visibility == .pinned)
    }
    @Test func typingKeepsTheRailWide() {
        var state = RailState()
        state.beginEditingAddress()
        #expect(state.visibility == .hover)
        state.pointerLeftRail()
        #expect(state.visibility == .hover)
        state.endEditingAddress(pointerInsideRail: false)
        #expect(state.visibility == .slim)
    }
    @Test func finishingWithThePointerInsideKeepsItWide() {
        var state = RailState()
        state.beginEditingAddress()
        state.endEditingAddress(pointerInsideRail: true)
        #expect(state.visibility == .hover)
    }
    @Test func unpinningEndsAnEdit() {
        var state = RailState()
        state.beginEditingAddress()
        state.toggleShortcut()
        state.toggleShortcut()
        #expect(state.visibility == .slim)
        #expect(!state.isEditingAddress)
    }
    @Test func edgeStripNeverTakesClicks() {
        let strip = EdgeStrip(frame: NSRect(x: 0, y: 0, width: 8, height: 400))
        #expect(strip.hitTest(NSPoint(x: 4, y: 200)) == nil)
    }
    @Test func railIsRegularGlass() throws {
        let glass = try #require(Rail(frame: .zero).subviewsDeep.compactMap { $0 as? NSGlassEffectView }.first)
        #expect(glass.style == .regular)
    }
    /// The lists above it come and go, and the bottom row mustn't ride up when neither is showing.
    @Test func theBottomRowStaysAtTheBottomWhateverTheListsShow() {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.width, height: 600))
        func frame(of view: NSView) -> NSRect {
            rail.layoutSubtreeIfNeeded()
            return rail.convert(view.bounds, from: view)
        }
        let settings = frame(of: rail.settingsButton)
        #expect(settings.minY < 20) // the stack's 10 pt margin, not somewhere up the rail
        #expect(frame(of: rail.tabList).minY - settings.maxY <= 12) // the tab list still fills the space down to it

        rail.showSuggestions([SwitcherRow(target: .command(.reload), title: "Reload", subtitle: "", section: "")])
        #expect(frame(of: rail.settingsButton) == settings) // one short row of suggestions

        rail.showSuggestions([])
        rail.tabList.isHidden = true
        #expect(frame(of: rail.settingsButton) == settings) // neither list
    }
    @Test func aNewWindowShowsTheSlimRail() throws {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        tabs.newTab(nil, activate: true)
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        let content = try #require(controller.window?.contentView)
        #expect(!controller.rail.isHidden)
        #expect(controller.rail.isSlim)
        #expect(controller.railState.visibility == .slim)
        #expect(controller.rail.frame == NSRect(x: Rail.inset, y: Rail.inset, width: Rail.slimWidth, height: content.bounds.height - 2 * Rail.inset))
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint)
        #expect(controller.window?.standardWindowButton(.closeButton)?.isHidden == true)
    }
    @Test func pinningMovesThePageOverAndHoverDoesNot() {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        let model = AppearanceModel(store: SettingsStore(fileURL: url), reduceTransparency: false)
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        tabs.newTab(nil, activate: true)
        let controller = WindowController(appearance: model, tabs: tabs)
        let close = controller.window?.standardWindowButton(.closeButton)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint)

        controller.perform(.toggleRail)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.footprint)
        #expect(controller.rail.frame.width == Rail.width)
        #expect(close?.isHidden == false)

        controller.perform(.toggleRail)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint)
        #expect(controller.rail.frame.width == Rail.slimWidth)
        #expect(close?.isHidden == true)

        controller.revealRailImmediately()
        #expect(controller.rail.frame.width == Rail.width)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint)
    }

    @Test func revealingImmediatelyPutsTheRailInPlaceForPopovers() {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        let model = AppearanceModel(store: SettingsStore(fileURL: url), reduceTransparency: false)
        let controller = WindowController(appearance: model, tabs: TabManager(profile: .temporary(), keepsSpare: false))
        controller.revealRailImmediately()
        #expect(controller.rail.isHidden == false)
        #expect(controller.rail.frame.minX == Rail.inset)
        #expect(controller.rail.frame.width == Rail.width)
        #expect(!controller.rail.isSlim)
    }

    /// A window far off every display, so the real pointer is never over its rail.
    private func windowAwayFromThePointer(tabs count: Int = 1) -> WindowController {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        for _ in 0..<count { tabs.newTab(nil, activate: true) }
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        controller.window?.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        return controller
    }
    @Test func restingOnTheSlimRailWidensItAndLeavingNarrowsIt() async throws {
        let controller = windowAwayFromThePointer()
        let close = try #require(controller.window?.standardWindowButton(.closeButton))
        controller.rail.onDwell?()
        #expect(controller.railState.visibility == .hover)
        #expect(controller.rail.frame.width == Rail.width)
        #expect(!controller.rail.isSlim)
        #expect(!close.isHidden)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint) // it floats over the page

        controller.rail.onPointerExit?()
        #expect(await eventually { controller.railState.visibility == .slim })
        #expect(controller.rail.frame.width == Rail.slimWidth)
        #expect(controller.rail.isSlim)
        #expect(close.isHidden)
    }
    @Test func restingInTheMarginLeftOfTheSlimRailWidensIt() throws {
        let controller = windowAwayFromThePointer()
        let content = try #require(controller.window?.contentView)
        let strip = controller.edgeStrip
        #expect(strip.frame.minX == 0)
        #expect(strip.frame.minY == 0)
        #expect(strip.frame.width == Rail.inset)
        #expect(strip.frame.height == content.bounds.height)

        strip.onDwell?()
        #expect(controller.railState.visibility == .hover)
        #expect(controller.rail.frame.width == Rail.width)
    }
    @Test func restingOnAPinnedRailLeavesItPinned() {
        let controller = windowAwayFromThePointer()
        controller.perform(.toggleRail)
        controller.rail.onDwell?()
        #expect(controller.railState.visibility == .pinned)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.footprint)
    }
    @Test func aClickOnTheSlimSearchIconWidensTheRailWithTheAddressSelected() throws {
        let controller = windowAwayFromThePointer()
        let rail = controller.rail
        #expect(!rail.searchButton.isHidden)
        rail.addressField.stringValue = "example.com"
        rail.searchButton.performClick(nil)
        #expect(controller.railState.visibility == .hover)
        #expect(controller.railState.isEditingAddress)
        #expect(rail.frame.width == Rail.width)
        #expect(!rail.isSlim)
        #expect(rail.searchButton.isHidden)
        let editor = try #require(rail.addressField.currentEditor())
        #expect(controller.window?.firstResponder === editor)
        #expect(editor.selectedRange == NSRange(location: 0, length: 11))
    }
    @Test func aClickOnTheSlimBookmarkIconOpensTheSection() {
        let controller = windowAwayFromThePointer()
        #expect(!controller.rail.bookmarks.slimToggleButton.isHidden)
        controller.rail.bookmarks.slimToggleButton.performClick(nil)
        #expect(controller.rail.bookmarks.isExpanded)
        #expect(controller.railState.visibility == .slim)
        #expect(controller.rail.isSlim)
    }

    // MARK: A window with no tabs

    @Test func aWindowWithNoTabsHasNoRail() throws {
        let controller = windowAwayFromThePointer(tabs: 0)
        let window = try #require(controller.window)
        #expect(controller.rail.isHidden)
        #expect(controller.rail.frame.minX == -(Rail.slimWidth + Rail.inset))
        #expect(controller.railState.visibility == .slim)
        #expect(controller.switcher.pageInset == 0)
        window.layoutIfNeeded()
        #expect(controller.pill.frame.minX == 12)
    }
    @Test func closingTheLastTabTakesTheRailAway() {
        let controller = windowAwayFromThePointer()
        controller.perform(.closeTab)
        #expect(controller.tabs.isEmpty)
        #expect(controller.rail.isHidden)
        #expect(controller.switcher.pageInset == 0)
        #expect(controller.switcher.isOpen)
    }
    @Test func theFirstTabBringsTheSlimRailBack() throws {
        let controller = windowAwayFromThePointer(tabs: 0)
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        controller.tabs.newTab(nil, activate: true)
        #expect(!controller.rail.isHidden)
        #expect(controller.rail.isSlim)
        #expect(controller.rail.frame == NSRect(x: Rail.inset, y: Rail.inset, width: Rail.slimWidth, height: content.bounds.height - 2 * Rail.inset))
        #expect(controller.switcher.pageInset == Rail.slimFootprint)
        #expect(controller.tab?.webView.obscuredContentInsets.left == Rail.slimFootprint)
        window.layoutIfNeeded()
        #expect(controller.pill.frame.minX == Rail.inset + Rail.slimWidth + 12)
    }
    @Test func reopeningAClosedTabBringsTheSlimRailBack() {
        let controller = windowAwayFromThePointer()
        controller.perform(.closeTab)
        controller.perform(.reopenTab)
        #expect(!controller.rail.isHidden)
        #expect(controller.rail.frame.minX == Rail.inset)
    }
    @Test func restingInTheMarginOfAWindowWithNoTabsOpensTheRailUntilThePointerLeaves() async {
        let controller = windowAwayFromThePointer(tabs: 0)
        controller.edgeStrip.onDwell?()
        #expect(controller.railState.visibility == .hover)
        #expect(!controller.rail.isHidden)
        #expect(!controller.rail.isSlim)
        #expect(controller.rail.frame.minX == Rail.inset)
        #expect(controller.rail.frame.width == Rail.width)
        #expect(controller.switcher.pageInset == Rail.footprint)

        controller.edgeStrip.onExit?()
        #expect(await eventually { controller.rail.isHidden })
        #expect(controller.railState.visibility == .slim)
        #expect(controller.switcher.pageInset == 0)
        #expect(controller.rail.frame.minX == -(Rail.slimWidth + Rail.inset))
    }
    @Test func aPinnedRailStaysWhenTheLastTabCloses() {
        let controller = windowAwayFromThePointer()
        controller.perform(.toggleRail)
        controller.perform(.closeTab)
        #expect(controller.tabs.isEmpty)
        #expect(controller.railState.visibility == .pinned)
        #expect(!controller.rail.isHidden)
        #expect(controller.rail.frame.width == Rail.width)
        #expect(controller.switcher.pageInset == Rail.footprint)

        controller.perform(.toggleRail)
        #expect(controller.rail.isHidden)
        #expect(controller.switcher.pageInset == 0)
    }

    // MARK: The site's security

    @Test func theSlimRailShowsTheSitesSecurityAboveTheSearchIcon() throws {
        let rail = railShowingOneTab(width: Rail.slimWidth)
        rail.setSlim(true, animated: false)
        rail.showSecurity(.secure)
        rail.layoutSubtreeIfNeeded()
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let topRow = try #require(back.superview)
        func frame(_ view: NSView) -> NSRect { rail.convert(view.bounds, from: view) }
        let icon = frame(rail.slimSecurityIcon)
        #expect(!rail.slimSecurityIcon.isHidden)
        #expect(rail.slimSecurityIcon.alphaValue == 1)
        #expect(icon.width == TabListView.slimFillWidth)
        #expect(icon.height == 28)
        #expect(icon.minX == frame(rail.searchButton).minX)
        #expect(abs(icon.midX - Rail.slimWidth / 2) <= 1)
        #expect(abs(icon.midY - frame(topRow).midY) <= 0.5) // centered on the top row
        #expect(icon.minY >= frame(rail.searchButton).maxY) // above it, as the rail isn't flipped
    }
    @Test func eachSecurityIconSaysWhatItShows() {
        let rail = railShowingOneTab()
        let icons = [rail.slimSecurityIcon, rail.securityIcon]
        #expect(icons.allSatisfy { $0.isHidden })

        rail.showSecurity(.secure)
        for icon in icons {
            #expect(icon.image != nil)
            #expect(icon.accessibilityLabel() == "Secure connection")
            #expect(icon.contentTintColor == .secondaryLabelColor)
        }

        rail.showSecurity(.notSecure)
        for icon in icons {
            #expect(icon.image != nil)
            #expect(icon.accessibilityLabel() == "Not secure")
            #expect(icon.contentTintColor == .systemOrange)
        }

        rail.showSecurity(.none)
        #expect(icons.allSatisfy { $0.isHidden })
    }
    @Test func theSecurityIconsTakeNoClicks() {
        let rail = railShowingOneTab(width: Rail.slimWidth)
        rail.setSlim(true, animated: false)
        rail.showSecurity(.notSecure)
        rail.layoutSubtreeIfNeeded()
        let icon = rail.convert(rail.slimSecurityIcon.bounds, from: rail.slimSecurityIcon)
        #expect(rail.hitTest(NSPoint(x: icon.midX, y: icon.midY)) === rail)
        #expect(rail.securityIcon.hitTest(.zero) == nil)
        #expect(rail.slimSecurityIcon.hitTest(.zero) == nil)
    }
    @Test func theWideRailShowsTheSecurityAtTheAddressFieldsLeftEnd() throws {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.width, height: 600))
        let fill = try #require(rail.addressField.superview)
        func frame(_ view: NSView) -> NSRect {
            rail.layoutSubtreeIfNeeded()
            return rail.convert(view.bounds, from: view)
        }
        /// The field's alignment rect, which its constraints place. A text field's frame reaches 2 pt past it.
        func fieldInset() -> CGFloat {
            let fillFrame = frame(fill) // lays out first
            let field = rail.addressField
            return rail.convert(field.alignmentRect(forFrame: field.frame), from: fill).minX - fillFrame.minX
        }
        #expect(rail.securityIcon.isHidden)
        #expect(fieldInset() == 10)

        rail.showSecurity(.secure)
        #expect(!rail.securityIcon.isHidden)
        #expect(rail.slimSecurityIcon.isHidden)
        let icon = frame(rail.securityIcon)
        #expect(icon.minX - frame(fill).minX == 10)
        #expect(icon.width == Rail.securityIconWidth)
        #expect(abs(icon.midY - frame(fill).midY) <= 0.5)
        #expect(fieldInset() == 30)

        rail.showSecurity(.none)
        #expect(rail.securityIcon.isHidden)
        #expect(fieldInset() == 10)
    }
    @Test func theSecurityIconsTakeTurnsForVoiceOver() {
        let rail = railShowingOneTab()
        rail.showSecurity(.notSecure)
        func isReached(_ view: NSView, in reached: [NSView]) -> Bool { reached.contains { $0 === view } }

        let wide = accessibleViews(in: rail)
        #expect(isReached(rail.securityIcon, in: wide))
        #expect(!isReached(rail.slimSecurityIcon, in: wide))

        rail.setSlim(true, animated: false)
        let slim = accessibleViews(in: rail)
        #expect(isReached(rail.slimSecurityIcon, in: slim))
        #expect(!isReached(rail.securityIcon, in: slim))
        #expect(rail.slimSecurityIcon.accessibilityLabel() == "Not secure")
    }
    /// In a window that shows, because a fade's end only comes there.
    @Test func theSlimSecurityIconFadesWithTheRail() async throws {
        let window = offscreenWindow()
        defer { window.close() }
        let content = try #require(window.contentView)
        let rail = railShowingOneTab(width: Rail.slimWidth)
        content.addSubview(rail)
        rail.setSlim(true, animated: false)
        rail.showSecurity(.secure)

        withMotion(.smooth) {
            rail.setSlim(false, animated: true)
            #expect(!rail.slimSecurityIcon.isHidden) // still fading
        }
        #expect(await eventually { rail.slimSecurityIcon.isHidden })

        withMotion(.smooth) {
            rail.setSlim(true, animated: true)
            #expect(!rail.slimSecurityIcon.isHidden)
        }
        #expect(await eventually { rail.slimSecurityIcon.alphaValue == 1 })
    }
    @Test func theRailShowsTheActivePagesSecurity() async throws {
        let controller = windowAwayFromThePointer()
        let tab = try #require(controller.tab)
        let rail = controller.rail
        #expect(rail.security == .none)
        #expect(rail.slimSecurityIcon.isHidden)

        await finishLoading(tab) { tab.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://localhost/")) }
        #expect(rail.security == .secure)
        #expect(!rail.slimSecurityIcon.isHidden)
        #expect(rail.slimSecurityIcon.accessibilityLabel() == "Secure connection")

        await finishLoading(tab) { tab.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "http://localhost/")) }
        #expect(rail.security == .notSecure)

        await finishLoading(tab) { tab.load(.url(URL(string: "about:blank")!)) }
        #expect(rail.security == .none)
        #expect(rail.slimSecurityIcon.isHidden)
    }
    @Test func switchingTabsShowsThatPagesSecurity() async {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let first = tabs.newTab(nil, activate: true)
        let second = tabs.newTab(nil, activate: false)
        await finishLoading(first) { first.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://localhost/")) }
        await finishLoading(second) { second.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "http://localhost/")) }
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        #expect(controller.rail.security == .secure)

        tabs.activateNext()
        #expect(controller.rail.security == .notSecure)
    }
    @Test func usingTheAddressFieldHidesTheSecurityIconUntilItsDone() async throws {
        let controller = windowAwayFromThePointer()
        let tab = try #require(controller.tab)
        let rail = controller.rail
        let fill = try #require(rail.addressField.superview)
        await finishLoading(tab) { tab.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://localhost/")) }
        controller.perform(.toggleRail) // pinned, so the rail stays wide
        /// The field's alignment rect, which its constraints place. A text field's frame reaches 2 pt past it.
        func fieldInset() -> CGFloat {
            controller.window?.layoutIfNeeded()
            let field = rail.addressField
            return rail.convert(field.alignmentRect(forFrame: field.frame), from: fill).minX - rail.convert(fill.bounds, from: fill).minX
        }
        #expect(!rail.securityIcon.isHidden)
        #expect(fieldInset() == 30)

        controller.window?.makeFirstResponder(rail.addressField)
        #expect(rail.securityIcon.isHidden)
        #expect(fieldInset() == 10)

        controller.window?.makeFirstResponder(tab.webView)
        #expect(!rail.securityIcon.isHidden)
        #expect(fieldInset() == 30)

        controller.perform(.focusAddress) // ⌘L
        #expect(rail.securityIcon.isHidden)
        controller.rail.onCancel?() // Esc
        #expect(!rail.securityIcon.isHidden)
    }

    // MARK: Smooth animations, where the width springs

    private func pinned() -> WindowController {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        tabs.newTab(nil, activate: true)
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        controller.perform(.toggleRail)
        return controller
    }
    @Test func unpinningNarrowsTheRailAndLeavesItUp() async {
        let controller = pinned()
        withMotion(.smooth) {
            controller.perform(.toggleRail)
            #expect(controller.rail.frame.width > Rail.slimWidth) // still on its way
            controller.applyRailState() // nothing changed, and the change mustn't be cut short
            #expect(controller.rail.frame.width > Rail.slimWidth)
        }
        #expect(await eventually { controller.rail.frame.width == Rail.slimWidth })
        #expect(!controller.rail.isHidden)
    }
    @Test func pinningAgainMidChangeEndsWide() async throws {
        let controller = pinned()
        withMotion(.smooth) {
            controller.perform(.toggleRail)
            controller.perform(.toggleRail)
        }
        try await Task.sleep(for: .milliseconds(700)) // both changes have ended by now
        #expect(controller.rail.frame.width == Rail.width)
        #expect(controller.window?.standardWindowButton(.closeButton)?.alphaValue == 1)
    }
    @Test func unpinningMidWideningEndsSlim() async {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        tabs.newTab(nil, activate: true)
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        withMotion(.smooth) {
            controller.perform(.toggleRail)
            controller.perform(.toggleRail)
        }
        #expect(await eventually { controller.rail.frame.width == Rail.slimWidth })
    }
    /// A popover anchors to the rail, so this can't wait for a change.
    @Test func revealingImmediatelyStopsANarrowing() async throws {
        let controller = pinned()
        withMotion(.smooth) {
            controller.perform(.toggleRail)
            controller.revealRailImmediately()
            #expect(controller.rail.frame.width == Rail.width)
        }
        try await Task.sleep(for: .milliseconds(500))
        #expect(controller.rail.frame.width == Rail.width)
    }
    /// On screen, far off to the side, because an animation's completion only fires in a window that's showing.
    @Test func theRailSlidesOutBeforeItGoes() async {
        let controller = windowAwayFromThePointer()
        controller.window?.orderFrontRegardless()
        defer { controller.close() }
        withMotion(.smooth) {
            controller.perform(.closeTab)
            #expect(!controller.rail.isHidden) // still sliding
        }
        #expect(await eventually { controller.rail.isHidden })
        #expect(controller.rail.frame.minX == -(Rail.slimWidth + Rail.inset))
    }
    /// The slide out is cut short, which reports its end at once, and that mustn't hide the rail coming back.
    @Test func aTabArrivingMidSlideKeepsTheRail() async throws {
        let controller = windowAwayFromThePointer()
        controller.window?.orderFrontRegardless()
        defer { controller.close() }
        withMotion(.smooth) {
            controller.perform(.closeTab)
            controller.perform(.reopenTab)
        }
        try await Task.sleep(for: .milliseconds(700)) // both changes have ended by now
        #expect(!controller.rail.isHidden)
        #expect(controller.rail.frame.minX == Rail.inset)
        #expect(controller.rail.frame.width == Rail.slimWidth)
    }

    // MARK: Bookmarks

    /// A window on a profile with this many bookmarks in no folder, and one tab.
    private func window(bookmarks count: Int) -> WindowController {
        let profile = Profile.temporary()
        for index in 0..<count {
            profile.bookmarks.add(title: "Site \(index)", url: URL(string: "https://site\(index).example/")!, folder: nil)
        }
        let tabs = TabManager(profile: profile, keepsSpare: false)
        tabs.newTab(nil, activate: true)
        return WindowController(appearance: testAppearance(), tabs: tabs)
    }
    /// The pinned rail at this height, with its Bookmarks section open.
    private func openSection(in controller: WindowController, height: CGFloat) throws -> NSScrollView {
        let window = try #require(controller.window)
        window.setContentSize(NSSize(width: 800, height: height))
        controller.perform(.toggleRail)
        controller.rail.bookmarks.setExpanded(true, animated: false)
        window.layoutIfNeeded()
        return try #require(controller.rail.bookmarks.subviewsDeep.compactMap { $0 as? NSScrollView }.first)
    }
    private func settingsButtonInRail(of controller: WindowController) -> NSRect {
        controller.rail.convert(controller.rail.settingsButton.bounds, from: controller.rail.settingsButton)
    }

    @Test func theBookmarksSectionStartsClosedInANewWindow() throws {
        let controller = window(bookmarks: 1)
        let bookmark = try #require(controller.tabs.profile.bookmarks.all.first)
        #expect(!controller.rail.bookmarks.isExpanded)
        #expect(controller.rail.bookmarks.rows == [.bookmark(bookmark, inFolder: false)])
    }
    @Test func manyBookmarksInAShortWindowLeaveTheTabsAndTheBottomRowAlone() throws {
        let controller = window(bookmarks: 30)
        let scroll = try openSection(in: controller, height: 360)
        #expect(scroll.frame.height > 0)
        #expect(scroll.frame.height <= 0.4 * 360 + 0.5)
        #expect(controller.rail.tabList.frame.height >= 34) // the New Tab row still fits
        #expect(settingsButtonInRail(of: controller).minY < 20)
    }
    @Test func inATallWindowTheListStopsAtSevenRows() throws {
        let controller = window(bookmarks: 30)
        let scroll = try openSection(in: controller, height: 1000)
        #expect(abs(scroll.frame.height - BookmarksSection.maxListHeight) <= 0.5)
        #expect(settingsButtonInRail(of: controller).minY < 20)
    }

    // MARK: The slim rail

    /// A rail on its own, showing a profile and one active tab, as a window's rail does. It has no superview, so
    /// `hitTest` takes rail coordinates.
    private func railShowingOneTab(width: CGFloat = Rail.width) -> Rail {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        rail.update(profileName: "Me", isPrivate: false) // with no name, the profile button has no width
        let record = TabRecord(title: "One")
        rail.tabList.update(records: [record], activeID: record.id)
        return rail
    }
    private func tabTable(in rail: Rail) throws -> NSTableView {
        try #require(rail.tabList.subviewsDeep.compactMap { $0 as? NSTableView }.first)
    }
    /// `railShowingOneTab`, with its Bookmarks section open on a folder, the bookmark in it and one in no folder.
    /// Its bookmark rows are Work (open), Payroll and Aardvark.
    private func railWithBookmarks(width: CGFloat = Rail.width) -> Rail {
        let rail = railShowingOneTab(width: width)
        rail.bookmarks.update(folders: ["Work"], bookmarks: [payroll, aardvark])
        rail.bookmarks.setExpanded(true, animated: false)
        rail.bookmarks.clickRow(0)
        return rail
    }
    private func bookmarkTable(in rail: Rail) throws -> NSTableView {
        try #require(rail.bookmarks.subviewsDeep.compactMap { $0 as? NSTableView }.first)
    }
    /// The first image view of each bookmark row: its icon.
    private func bookmarkTiles(in rail: Rail) throws -> [NSView] {
        let table = try bookmarkTable(in: rail)
        return try (0..<table.numberOfRows).map { row in
            let cell = try #require(table.view(atColumn: 0, row: row, makeIfNecessary: true))
            cell.layoutSubtreeIfNeeded()
            return try #require(cell.subviews.first { $0 is NSImageView })
        }
    }

    @Test func theSlimRailsSizes() {
        #expect(Rail.slimFootprint == 70)
        #expect(Rail.footprint == 256)
    }
    @Test func everythingKeepsItsPlaceAtBothWidths() throws {
        let rail = railWithBookmarks()
        let table = try bookmarkTable(in: rail)
        let views: [NSView] = [
            rail.tabList, rail.settingsButton, rail.addressField, rail.searchButton,
            rail.bookmarks.toggleButton, rail.bookmarks.slimToggleButton,
        ]
        func frames() -> [NSRect] {
            rail.layoutSubtreeIfNeeded()
            return views.map { rail.convert($0.bounds, from: $0) } + (0..<3).map { rail.convert(table.rect(ofRow: $0), from: table) }
        }
        func tiles() throws -> [NSRect] {
            try bookmarkTiles(in: rail).map { rail.convert($0.bounds, from: $0) }
        }
        let wide = frames()
        let wideTiles = try tiles()
        #expect(wideTiles.count == 3)
        rail.setSlim(true, animated: false)
        rail.frame.size.width = Rail.slimWidth
        #expect(frames() == wide)
        let slimTiles = try tiles()
        #expect(slimTiles.map(\.minY) == wideTiles.map(\.minY)) // its x moves to the icon column on purpose
        #expect(slimTiles.map(\.height) == wideTiles.map(\.height))
    }
    @Test func theSlimRailFadesAllButTheIcons() throws {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.width, height: 600))
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let faded = [rail.addressField, rail.settingsButton, back].map(\.superview) // the address fill, the bottom and top rows
        rail.setSlim(true, animated: false)
        #expect(faded.map { $0?.alphaValue } == [0, 0, 0])
        #expect(rail.bookmarks.alphaValue == 1)
        #expect(rail.bookmarks.isSlim)
        #expect(rail.bookmarks.toggleButton.alphaValue == 0)
        #expect(!rail.searchButton.isHidden)
        #expect(rail.searchButton.alphaValue == 1)
        #expect(rail.tabList.alphaValue == 1)
        #expect(rail.tabList.isSlim)

        rail.setSlim(false, animated: false)
        #expect(faded.map { $0?.alphaValue } == [1, 1, 1])
        #expect(rail.bookmarks.alphaValue == 1)
        #expect(rail.bookmarks.toggleButton.alphaValue == 1)
        #expect(rail.tabList.alphaValue == 1)
        #expect(rail.searchButton.isHidden)
        #expect(!rail.bookmarks.isSlim)
        #expect(!rail.tabList.isSlim)
    }
    @Test func inTheSlimRailOnlyTheIconsTakeClicks() throws {
        let rail = railWithBookmarks()
        rail.layoutSubtreeIfNeeded()
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let column = Rail.slimWidth / 2
        func y(_ view: NSView) -> CGFloat { rail.convert(view.bounds, from: view).midY }
        let controls: [NSView] = [rail.profileButton, rail.addressField, rail.bookmarks.toggleButton]
        let points = controls.map { control in
            let frame = rail.convert(control.bounds, from: control)
            return NSPoint(x: frame.minX + 6, y: frame.midY)
        }
        for (control, point) in zip(controls, points) {
            #expect(rail.hitTest(point)?.isDescendant(of: control) == true)
        }
        let address = NSPoint(x: column, y: y(rail.addressField))
        let header = NSPoint(x: column, y: y(rail.bookmarks.toggleButton))
        #expect(rail.hitTest(address)?.isDescendant(of: rail.addressField) == true) // not the hidden icons
        #expect(rail.hitTest(header)?.isDescendant(of: rail.bookmarks.toggleButton) == true)

        rail.setSlim(true, animated: false)
        rail.frame.size.width = Rail.slimWidth
        rail.layoutSubtreeIfNeeded()
        #expect(rail.hitTest(address)?.isDescendant(of: rail.searchButton) == true)
        #expect(rail.hitTest(header)?.isDescendant(of: rail.bookmarks.slimToggleButton) == true)
        let bookmarks = try bookmarkTable(in: rail)
        for row in 0..<3 {
            let frame = rail.convert(bookmarks.rect(ofRow: row), from: bookmarks)
            #expect(rail.hitTest(NSPoint(x: column, y: frame.midY))?.isDescendant(of: bookmarks) == true)
        }
        let tabs = try tabTable(in: rail)
        let tab = rail.convert(tabs.rect(ofRow: 0), from: tabs)
        #expect(rail.hitTest(NSPoint(x: column, y: tab.midY))?.isDescendant(of: rail.tabList) == true)

        let faded = [
            NSPoint(x: Rail.slimWidth - 6, y: y(rail.addressField)),
            NSPoint(x: Rail.slimWidth - 6, y: y(rail.bookmarks.toggleButton)),
            points[0], // the profile button
            NSPoint(x: column, y: y(try #require(back.superview))), // the top row
        ]
        for point in faded {
            #expect(rail.hitTest(point) === rail)
        }
        #expect(rail.hitTest(NSPoint(x: Rail.slimWidth + 20, y: tab.midY)) == nil)
    }
    @Test func theSlimRailsIconSitsInItsMiddle() throws {
        let rail = railShowingOneTab(width: Rail.slimWidth)
        rail.setSlim(true, animated: false)
        rail.layoutSubtreeIfNeeded()
        let row = try #require(tabTable(in: rail).view(atColumn: 0, row: 0, makeIfNecessary: true))
        row.layoutSubtreeIfNeeded()
        let icon = try #require(row.subviews.first { $0 is NSImageView })
        let fill = try #require(row.subviews.first { $0 is ActiveFill })
        #expect(abs(rail.convert(icon.bounds, from: icon).midX - Rail.slimWidth / 2) <= 1)
        #expect(abs(rail.convert(fill.bounds, from: fill).midX - Rail.slimWidth / 2) <= 1)
    }
    @Test func theSlimRailsIconsShareTheTabsColumn() throws {
        let rail = railWithBookmarks(width: Rail.slimWidth)
        rail.setSlim(true, animated: false)
        rail.layoutSubtreeIfNeeded()
        let row = try #require(tabTable(in: rail).view(atColumn: 0, row: 0, makeIfNecessary: true))
        row.layoutSubtreeIfNeeded()
        let tabIcon = try #require(row.subviews.first { $0 is NSImageView })
        let tabFill = try #require(row.subviews.first { $0 is ActiveFill })
        func frame(_ view: NSView) -> NSRect { rail.convert(view.bounds, from: view) }
        let column = frame(tabIcon).midX
        let tiles = try bookmarkTiles(in: rail)
        #expect(tiles.count == 3)
        for icon in [rail.searchButton, rail.bookmarks.slimToggleButton] + tiles {
            #expect(abs(frame(icon).midX - column) <= 1)
        }
        #expect(frame(rail.searchButton).width == TabListView.slimFillWidth)
        #expect(frame(rail.searchButton).minX == frame(tabFill).minX)
    }
    @Test func aClickOnTheSearchIconAsksForTheAddress() {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.slimWidth, height: 600))
        rail.setSlim(true, animated: false)
        var asked: [CommandID] = []
        rail.onNavigate = { asked.append($0) }
        rail.searchButton.performClick(nil)
        #expect(asked == [.focusAddress])
    }
    /// The click goes to the view the window finds under it, as a pointer's does. A window that can become key drops
    /// a list's first click until it's key, and a test run can't make one key, so the rail sits in a borderless window.
    @Test func aRealClickOnASlimBookmarkRowOpensItOrItsFolder() throws {
        let window = offscreenWindow()
        defer { window.close() }
        window.setContentSize(NSSize(width: 300, height: 600))
        let content = try #require(window.contentView)
        let rail = railShowingOneTab(width: Rail.slimWidth)
        rail.frame.origin = NSPoint(x: Rail.inset, y: Rail.inset)
        rail.frame.size.height = content.bounds.height - 2 * Rail.inset
        content.addSubview(rail)
        rail.bookmarks.update(folders: ["Work"], bookmarks: [payroll, aardvark])
        rail.bookmarks.setExpanded(true, animated: false)
        rail.setSlim(true, animated: false)
        var opened: [Bookmark] = []
        var inNewTab: [Bookmark] = []
        rail.bookmarks.onOpen = { opened.append($0) }
        rail.bookmarks.onOpenInNewTab = { inNewTab.append($0) }
        let table = try bookmarkTable(in: rail)
        func click(row: Int, command: Bool = false) throws {
            window.layoutIfNeeded()
            let point = NSPoint(x: Rail.inset + Rail.slimWidth / 2, y: table.convert(table.rect(ofRow: row), to: nil).midY)
            let hit = try #require(content.hitTest(content.convert(point, to: content.superview)))
            #expect(hit.isDescendant(of: table))
            func mouse(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: command ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            window.postEvent(mouse(.leftMouseUp), atStart: false)
            hit.mouseDown(with: mouse(.leftMouseDown))
        }

        try click(row: 0)
        #expect(rail.bookmarks.rows.first == .folder("Work", isOpen: true))
        try click(row: 2)
        #expect(opened == [aardvark])
        try click(row: 1, command: true)
        #expect(inNewTab == [payroll])
        #expect(opened == [aardvark])
        try click(row: 0)
        #expect(rail.bookmarks.rows.first == .folder("Work", isOpen: false))
    }
    @Test func theGlassClipsItsContent() throws {
        let glass = try #require(Rail(frame: .zero).subviewsDeep.compactMap { $0 as? NSGlassEffectView }.first)
        #expect(glass.contentView?.clipsToBounds == true)
        #expect(glass.cornerRadius == Rail.cornerRadius)
    }
    @Test func restingOnTheRailAsksItToWiden() async {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.slimWidth, height: 600))
        var asks = 0
        rail.onDwell = { asks += 1 }
        rail.mouseEntered(with: pointerEvent(.mouseEntered))
        #expect(asks == 0)
        #expect(await eventually { asks == 1 })
    }
    @Test func passingOverTheRailDoesntAskItToWiden() async throws {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.slimWidth, height: 600))
        var asks = 0
        rail.onDwell = { asks += 1 }
        rail.mouseEntered(with: pointerEvent(.mouseEntered))
        rail.mouseExited(with: pointerEvent(.mouseExited))
        try await Task.sleep(for: .milliseconds(150))
        #expect(asks == 0)
    }
    @Test func theSlimRailHidesFadedControlsFromVoiceOver() throws {
        let rail = railWithBookmarks()
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let newTab = try #require(rail.tabList.subviewsDeep.first { $0.accessibilityLabel() == "New Tab" })
        let faded = [
            rail.addressField, back, rail.settingsButton, rail.downloadsButton, newTab, rail.profileButton,
            rail.bookmarks.toggleButton, rail.bookmarks.addButton, rail.bookmarks.newFolderButton,
        ]
        let icons: [NSView] = [rail.searchButton, rail.bookmarks.slimToggleButton]
        let table = try tabTable(in: rail)
        let bookmarks = try bookmarkTable(in: rail)
        func isReached(_ view: NSView, in reached: [NSView]) -> Bool { reached.contains { $0 === view } }

        rail.setSlim(true, animated: false)
        let slim = accessibleViews(in: rail)
        #expect(isReached(table, in: slim))
        #expect(isReached(bookmarks, in: slim))
        #expect(icons.allSatisfy { isReached($0, in: slim) })
        #expect(faded.filter { isReached($0, in: slim) } == [])
        #expect(rail.searchButton.accessibilityLabel() == "Address")
        #expect(rail.bookmarks.slimToggleButton.accessibilityLabel() == "Bookmarks")
        #expect(accessibleRows(of: bookmarks).map(\.label) == ["Work", "Payroll", "Aardvark"])

        rail.setSlim(false, animated: false)
        let wide = accessibleViews(in: rail)
        #expect(isReached(table, in: wide))
        #expect(faded.allSatisfy { isReached($0, in: wide) })
        #expect(icons.filter { isReached($0, in: wide) } == [])
    }
}

extension NSView {
    var subviewsDeep: [NSView] { subviews + subviews.flatMap(\.subviewsDeep) }
}
