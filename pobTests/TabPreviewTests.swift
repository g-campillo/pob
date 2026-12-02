import AppKit
import Foundation
import Testing
@testable import pob

@Suite struct TabPreviewCardTests {
    let picture = NSImage(size: NSSize(width: 320, height: 200))

    func card(title: String = "Example", host: String? = "example.com", picture: NSImage?) -> TabPreviewCard {
        let card = TabPreviewCard()
        card.show(title: title, host: host, picture: picture)
        return card
    }

    @Test func itsRegularGlassWithRoundCorners() throws {
        let glass = try #require(TabPreviewCard().subviewsDeep.compactMap { $0 as? NSGlassEffectView }.first)
        #expect(glass.style == .regular)
        #expect(glass.cornerRadius == TabPreviewCard.cornerRadius)
    }

    @Test func itNeverTakesClicks() {
        let card = TabPreviewCard(frame: NSRect(x: 0, y: 0, width: 280, height: 220))
        #expect(card.hitTest(NSPoint(x: 140, y: 110)) == nil)
    }

    @Test func itShowsThePictureTitleAndHost() {
        let card = card(picture: picture)
        #expect(card.titleLabel.stringValue == "Example")
        #expect(card.hostLabel.stringValue == "example.com")
        #expect(card.pictureView.image === picture)
        #expect(!card.pictureView.isHidden)
        #expect(!card.titleLabel.isHidden)
        #expect(!card.hostLabel.isHidden)
        #expect(card.fittingSize.width == TabPreviewCard.width)
    }

    @Test func withNoPictureItsTextOnly() {
        let pictured = card(picture: picture)
        let textOnly = card(picture: nil)
        #expect(textOnly.pictureView.isHidden)
        #expect(textOnly.fittingSize.height <= pictured.fittingSize.height - TabPreviewCard.pictureSize.height)
        #expect(textOnly.fittingSize.width == TabPreviewCard.width)
    }

    @Test func withNoHostTheHostLineGoes() {
        let card = card(host: nil, picture: picture)
        #expect(card.hostLabel.isHidden)
    }

    @Test func aLongTitleStaysOnOneLine() {
        let long = card(title: String(repeating: "word ", count: 60), picture: nil)
        let short = card(title: "Example", picture: nil)
        #expect(long.fittingSize.width == TabPreviewCard.width)
        #expect(long.fittingSize.height == short.fittingSize.height)
    }
}

@Suite struct TabPreviewWindowTests {
    let picture = NSImage(size: NSSize(width: 320, height: 200))

    /// Three tabs, the last one active, so the first two have stepped down and left `picture`. The card needs no wait.
    func make(pinned: Bool = true) -> (WindowController, [UUID]) {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let picture = self.picture
        tabs.takePreview = { _, done in done(picture) }
        for _ in 0..<3 { tabs.newTab(nil, activate: true) }
        let controller = WindowController(appearance: testAppearance(), tabs: tabs)
        controller.previewDelay = .milliseconds(10)
        if pinned { controller.perform(.toggleRail) }
        controller.window?.layoutIfNeeded()
        return (controller, tabs.list.records.map(\.id))
    }

    /// Rests on the tab's icon, which the slim rail shows too. The rest of the row is clipped there.
    func hover(_ id: UUID, in controller: WindowController) throws {
        let row = try #require(controller.rail.tabList.rowFrame(of: id))
        controller.rail.tabList.pointerMoved(to: NSPoint(x: row.minX + TabListView.slimFillWidth / 2, y: row.midY))
    }

    /// Waits for the card of `id`, so the next tab's card comes up at once.
    func showCard(of id: UUID, in controller: WindowController) async throws {
        try hover(id, in: controller)
        try #require(await eventually { controller.previewedTab == id && !controller.previewCard.isHidden })
    }

    @Test func aBackgroundTabsCardComesUpBesideItsRow() async throws {
        let (controller, ids) = make()
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        let card = controller.previewCard
        try hover(ids[0], in: controller)
        #expect(card.isHidden)
        #expect(await eventually { !card.isHidden })
        #expect(controller.previewedTab == ids[0])
        #expect(card.titleLabel.stringValue == "New Tab")
        #expect(card.pictureView.image === picture)
        #expect(card.hostLabel.isHidden)

        window.layoutIfNeeded()
        #expect(card.frame.minX == Rail.footprint)
        let row = content.convert(try #require(controller.rail.tabList.rowFrame(of: ids[0])), from: nil)
        #expect(card.frame.minY <= row.midY && row.midY <= card.frame.maxY)
        let index = try #require(content.subviews.firstIndex(of: card))
        #expect(index > (try #require(content.subviews.firstIndex(of: controller.rail))))
        #expect(index < (try #require(content.subviews.firstIndex(of: controller.switcher))))
    }

    @Test func theActiveTabHasNoCard() async throws {
        let (controller, ids) = make()
        try hover(ids[2], in: controller)
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.previewCard.isHidden)
        #expect(controller.previewedTab == nil)
    }

    @Test func movingToAnotherTabMovesTheCardAtOnce() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.previewDelay = .seconds(10)
        try hover(ids[1], in: controller)
        #expect(controller.previewedTab == ids[1])
        #expect(!controller.previewCard.isHidden)
    }

    @Test func theActiveRowHidesTheCardButTheNextComesAtOnce() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.previewDelay = .seconds(10)
        try hover(ids[2], in: controller)
        #expect(controller.previewCard.isHidden)
        try hover(ids[1], in: controller)
        #expect(controller.previewedTab == ids[1])
        #expect(!controller.previewCard.isHidden)
    }

    @Test func aTabWithNoPictureShowsItsTitleOnly() async throws {
        let (controller, ids) = make()
        controller.tabs.newTab(nil, activate: false)
        controller.window?.layoutIfNeeded()
        let added = try #require(controller.tabs.list.records.first { !ids.contains($0.id) })
        try await showCard(of: added.id, in: controller)
        #expect(controller.previewCard.pictureView.isHidden)
    }

    @Test func leavingTheTabsHidesTheCardAndTheNextOneWaits() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.rail.tabList.pointerLeft()
        #expect(controller.previewCard.isHidden)
        #expect(controller.previewedTab == nil)
        controller.previewDelay = .seconds(10)
        try hover(ids[1], in: controller)
        #expect(controller.previewCard.isHidden)
    }

    @Test func aClickHidesTheCard() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.rail.tabList.selectRow(0)
        #expect(controller.previewCard.isHidden)
        #expect(controller.tabs.list.activeID == ids[0])
    }

    @Test func closingTheTabHidesItsCard() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.tabs.close(ids[0])
        #expect(controller.previewCard.isHidden)
    }

    @Test func switchingTabsHidesTheCard() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.perform(.nextTab)
        #expect(controller.previewCard.isHidden)
    }

    @Test func theCardGoesWhenTheRailGoesSlim() async throws {
        let (controller, ids) = make()
        try await showCard(of: ids[0], in: controller)
        controller.perform(.toggleRail)
        #expect(controller.previewCard.isHidden)
    }

    @Test func theSlimRailShowsNoCard() async throws {
        let (controller, ids) = make(pinned: false)
        try hover(ids[0], in: controller)
        #expect(controller.rail.tabList.hoveredID == ids[0])
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.previewCard.isHidden)
        #expect(controller.previewedTab == nil)
    }

    @Test func aTabRestedOnInTheSlimRailGetsItsCardOnceTheRailWidens() async throws {
        let (controller, ids) = make(pinned: false)
        try hover(ids[0], in: controller)
        controller.rail.onDwell?()
        #expect(await eventually { controller.previewedTab == ids[0] && !controller.previewCard.isHidden })
    }
}
