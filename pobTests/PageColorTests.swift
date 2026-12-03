import AppKit
import Foundation
import Testing
import WebKit
@testable import pob

/// The color as sRGB bytes: red, green, blue and alpha.
private func bytes(_ color: NSColor?) -> [Int] {
    guard let color = color?.usingColorSpace(.sRGB) else { return [] }
    return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent].map { Int(($0 * 255).rounded()) }
}

/// Within a few steps of each other in every channel, which allows for rounding.
private func isClose(_ a: [Int], _ b: [Int], within tolerance: Int = 3) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) <= tolerance }
}

/// The page's own color fills the strip beside it under the slim or pinned rail, so the rail rests on the page's color
/// and not on a gray band.
@Suite struct PageColorTests {
    let green = [51, 204, 51, 255] // #3c3
    let red = [204, 51, 51, 255] // #c33
    let white = [255, 255, 255, 255]
    let clear = [0, 0, 0, 0]
    let https = URL(string: "https://localhost/")

    /// A window far off every display, not ordered front, with `count` tabs, the last one active.
    private func window(_ model: AppearanceModel = testAppearance(), tabs count: Int = 1) -> WindowController {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        for _ in 0..<count { tabs.newTab(nil, activate: true) }
        return window(model, on: tabs)
    }

    private func window(_ model: AppearanceModel = testAppearance(), on tabs: TabManager) -> WindowController {
        let controller = WindowController(appearance: model, tabs: tabs)
        controller.window?.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        return controller
    }

    /// A window with one tab, on screen far off every display, so WebKit lays out and paints its page. A page in no
    /// window that shows sometimes never reports its color: WebKit leaves the system's background color there.
    private func onScreen(_ model: AppearanceModel = testAppearance()) -> WindowController {
        let controller = window(model)
        controller.window?.orderFrontRegardless()
        return controller
    }

    /// The window's tab, with this page loaded at https://localhost/.
    private func page(_ html: String, in controller: WindowController) async throws -> Tab {
        let tab = try #require(controller.tab)
        await finishLoading(tab) { tab.webView.loadHTMLString(html, baseURL: https) }
        return tab
    }

    // MARK: What a page reports

    @Test func aFreshTabHasNoColor() {
        #expect(bytes(Tab(profile: .temporary()).pageColor) == clear)
    }
    @Test(.timeLimit(.minutes(1))) func aPageReportsItsOwnBackground() async throws {
        let controller = onScreen()
        defer { controller.close() }
        let tab = try await page("<body style='background:#3c3'><p>x</p>", in: controller)
        #expect(await eventually { isClose(bytes(tab.pageColor), green) })
    }
    @Test(.timeLimit(.minutes(1))) func aPageWithNoBackgroundReportsTheWhiteWebKitPaintsIt() async throws {
        let controller = onScreen()
        defer { controller.close() }
        let tab = try await page("<p>x</p>", in: controller)
        #expect(await eventually { isClose(bytes(tab.pageColor), white) })
    }
    @Test(.timeLimit(.minutes(1))) func theBlankPageStaysClear() async {
        let tab = Tab(profile: .temporary())
        await finishLoading(tab) { tab.load(.url(URL(string: "about:blank")!)) }
        #expect(await eventually { bytes(tab.pageColor) == clear })
    }
    @Test(.timeLimit(.minutes(1))) func theColorFollowsThePageThroughNavigations() async throws {
        let controller = onScreen()
        defer { controller.close() }
        let tab = try await page("<body style='background:#3c3'><p>x</p>", in: controller)
        #expect(await eventually { isClose(bytes(tab.pageColor), green) })
        await finishLoading(tab) { tab.load(.url(URL(string: "about:blank")!)) }
        #expect(await eventually { bytes(tab.pageColor) == clear })
        await finishLoading(tab) { tab.webView.loadHTMLString("<body style='background:#c33'><p>x</p>", baseURL: https) }
        #expect(await eventually { isClose(bytes(tab.pageColor), red) })
    }
    @Test(.timeLimit(.minutes(1))) func aScriptChangingTheBackgroundTellsTheWindow() async throws {
        let controller = onScreen()
        defer { controller.close() }
        let tab = try await page("<p>x</p>", in: controller)
        var changes = 0
        let previous = tab.onStateChange // the tab list's own, which tells the window
        tab.onStateChange = {
            previous?()
            changes += 1
        }
        _ = try await tab.webView.evaluateJavaScript("document.body.style.background = '#c33'; 1")
        #expect(await eventually { isClose(bytes(tab.pageColor), red) })
        #expect(changes > 0)
    }

    // MARK: The window's strip

    @Test(.timeLimit(.minutes(1))) func theStripTakesTheActivePagesColor() async throws {
        let controller = window()
        let tab = try #require(controller.tab)
        let content = try #require(controller.window?.contentView)
        await finishLoading(tab) { tab.webView.loadHTMLString("<body style='background:#3c3'><p>x</p>", baseURL: https) }
        #expect(await eventually { isClose(bytes(controller.pageColor.color), green) })
        #expect(!controller.pageColor.isHidden)
        #expect(controller.pageColor.frame == NSRect(x: 0, y: 0, width: Rail.slimFootprint, height: content.bounds.height))
    }
    @Test func theStripIsAsWideAsThePagesInset() throws {
        let controller = window()
        let tab = try #require(controller.tab)
        #expect(controller.pageColor.frame.width == Rail.slimFootprint)
        controller.perform(.toggleRail)
        #expect(controller.pageColor.frame.width == Rail.footprint)
        #expect(controller.pageColor.frame.width == tab.webView.obscuredContentInsets.left)
        controller.perform(.toggleRail)
        #expect(controller.pageColor.frame.width == Rail.slimFootprint)
        controller.rail.onDwell?() // the hover-wide rail floats over the page
        #expect(controller.railState.visibility == .hover)
        #expect(controller.pageColor.frame.width == Rail.slimFootprint)
    }
    @Test func theStripIsAsSeeThroughAsThePage() throws {
        let model = testAppearance()
        let controller = window(model)
        let tab = try #require(controller.tab)
        #expect(abs(controller.pageColor.alphaValue - 0.82) < 0.0001)
        #expect(controller.pageColor.alphaValue == tab.webView.alphaValue)
        model.toggleSnap()
        #expect(controller.pageColor.alphaValue == 1)
    }
    @Test func theStripSitsAboveTheBackdropAndBehindThePage() throws {
        let controller = window()
        let tab = try #require(controller.tab)
        let content = try #require(controller.window?.contentView)
        let strip = try #require(content.subviews.firstIndex { $0 === controller.pageColor })
        let backdrop = try #require(content.subviews.firstIndex { $0 === controller.backdrop })
        let page = try #require(content.subviews.firstIndex { $0 === tab.pageView })
        #expect(backdrop == 0)
        #expect(backdrop < strip)
        #expect(strip < page)
    }
    @Test(.timeLimit(.minutes(1))) func switchingTabsShowsThatPagesColor() async throws {
        let tabs = TabManager(profile: .temporary(), keepsSpare: false)
        let first = tabs.newTab(nil, activate: true)
        let second = tabs.newTab(nil, activate: false)
        await finishLoading(first) { first.webView.loadHTMLString("<body style='background:#3c3'><p>x</p>", baseURL: https) }
        await finishLoading(second) { second.webView.loadHTMLString("<body style='background:#c33'><p>x</p>", baseURL: https) }
        let controller = window(on: tabs)
        #expect(controller.tab === first)
        #expect(await eventually { isClose(bytes(controller.pageColor.color), green) })
        tabs.activateNext()
        #expect(controller.tab === second)
        #expect(await eventually { isClose(bytes(controller.pageColor.color), red) })
    }
    @Test func aWindowWithNoTabsHasNoStrip() {
        let controller = window(tabs: 0)
        #expect(controller.pageColor.isHidden)
        controller.tabs.newTab(nil, activate: true)
        #expect(!controller.pageColor.isHidden)
        controller.perform(.closeTab)
        #expect(controller.pageColor.isHidden)
    }
}
