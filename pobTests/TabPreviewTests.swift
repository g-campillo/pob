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
