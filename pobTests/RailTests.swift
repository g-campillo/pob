import AppKit
import Foundation
import Testing
@testable import pob

@Suite struct RailTests {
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
    private func windowAwayFromThePointer() -> WindowController {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        tabs.newTab(nil, activate: true)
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
    /// The views behind what a screen reader reaches from the rail, walking each element's children as it does. It
    /// starts from a view that holds the rail, as a window does. A control shows up as its cell.
    private func accessibleViews(in rail: Rail) -> [NSView] {
        func children(of element: Any) -> [Any] {
            let attribute = NSAccessibility.Attribute.children.rawValue
            return (element as? NSObject)?.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: attribute)?.takeUnretainedValue() as? [Any] ?? []
        }
        func views(under element: Any) -> [NSView] {
            children(of: element).flatMap { child in
                [child as? NSView ?? (child as? NSCell)?.controlView].compactMap { $0 } + views(under: child)
            }
        }
        let holder = NSView(frame: rail.frame)
        holder.addSubview(rail)
        defer { rail.removeFromSuperview() }
        return views(under: holder)
    }

    @Test func theSlimRailsSizes() {
        #expect(Rail.slimFootprint == 70)
        #expect(Rail.footprint == 256)
    }
    @Test func everythingKeepsItsPlaceAtBothWidths() {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.width, height: 600))
        func frames() -> [NSRect] {
            rail.layoutSubtreeIfNeeded()
            return [rail.tabList, rail.settingsButton, rail.addressField].map { rail.convert($0.bounds, from: $0) }
        }
        let wide = frames()
        rail.setSlim(true, animated: false)
        rail.frame.size.width = Rail.slimWidth
        #expect(frames() == wide)
    }
    @Test func theSlimRailFadesAllButTheTabs() throws {
        let rail = Rail(frame: NSRect(x: 0, y: 0, width: Rail.width, height: 600))
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let rows = [rail.addressField, rail.settingsButton, back].map(\.superview) // the address, bottom and top rows
        rail.setSlim(true, animated: false)
        #expect(rail.bookmarks.alphaValue == 0)
        #expect(rows.map { $0?.alphaValue } == [0, 0, 0])
        #expect(rail.tabList.alphaValue == 1)
        #expect(rail.tabList.isSlim)

        rail.setSlim(false, animated: false)
        #expect(rail.bookmarks.alphaValue == 1)
        #expect(rows.map { $0?.alphaValue } == [1, 1, 1])
        #expect(rail.tabList.alphaValue == 1)
        #expect(!rail.tabList.isSlim)
    }
    @Test func inTheSlimRailOnlyTheTabsTakeClicks() throws {
        let rail = railShowingOneTab()
        rail.layoutSubtreeIfNeeded()
        let controls: [NSView] = [rail.profileButton, rail.addressField, rail.bookmarks.toggleButton]
        let points = controls.map { control in
            let frame = rail.convert(control.bounds, from: control)
            return NSPoint(x: frame.minX + 6, y: frame.midY)
        }
        for (control, point) in zip(controls, points) {
            #expect(rail.hitTest(point)?.isDescendant(of: control) == true)
        }

        rail.setSlim(true, animated: false)
        rail.frame.size.width = Rail.slimWidth
        rail.layoutSubtreeIfNeeded()
        for point in points {
            #expect(rail.hitTest(point) === rail)
        }
        let table = try tabTable(in: rail)
        let row = rail.convert(table.rect(ofRow: 0), from: table)
        #expect(rail.hitTest(NSPoint(x: Rail.slimWidth / 2, y: row.midY))?.isDescendant(of: rail.tabList) == true)
        #expect(rail.hitTest(NSPoint(x: Rail.slimWidth + 20, y: row.midY)) == nil)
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
        let rail = railShowingOneTab()
        let back = try #require(rail.subviewsDeep.first { $0.accessibilityLabel() == "Back" })
        let newTab = try #require(rail.tabList.subviewsDeep.first { $0.accessibilityLabel() == "New Tab" })
        let faded = [rail.addressField, back, rail.settingsButton, rail.downloadsButton, newTab, rail.profileButton, rail.bookmarks.toggleButton]
        let table = try tabTable(in: rail)
        func isReached(_ view: NSView, in reached: [NSView]) -> Bool { reached.contains { $0 === view } }

        rail.setSlim(true, animated: false)
        let slim = accessibleViews(in: rail)
        #expect(isReached(table, in: slim))
        #expect(faded.filter { isReached($0, in: slim) } == [])

        rail.setSlim(false, animated: false)
        let wide = accessibleViews(in: rail)
        #expect(isReached(table, in: wide))
        #expect(faded.allSatisfy { isReached($0, in: wide) })
    }
}

extension NSView {
    var subviewsDeep: [NSView] { subviews + subviews.flatMap(\.subviewsDeep) }
}
