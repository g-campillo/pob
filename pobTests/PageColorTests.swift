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

    // MARK: On screen

    /// What the view's layers draw at x on its middle row, as sRGB bytes. The page's color and WebKit's inset fill are
    /// layer backgrounds, which this draws as the screen shows them. The middle row reads the same whichever way up
    /// the bitmap is.
    private func pixel(atX x: CGFloat, in view: NSView) throws -> [Int] {
        let layer = try #require(view.layer)
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        layer.render(in: context)
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let start = ((height / 2) * width + Int(x)) * 4
        return (0..<4).map { Int(data[start + $0]) }
    }

    /// Polls for up to 3 s, because WebKit paints a page a little after its load finishes.
    private func settles(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<30 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    /// The window's content view, which draws through its layer.
    private func contentView(of controller: WindowController) throws -> NSView {
        let content = try #require(controller.window?.contentView)
        if content.layer == nil { content.wantsLayer = true }
        return content
    }

    @Test(.timeLimit(.minutes(1))) func webKitsFillBesideThePageIsFoundAndMadeClear() async throws {
        let controller = onScreen()
        defer { controller.close() }
        let tab = try await page("<body style='background:#3c3'><p>x</p>", in: controller)
        #expect(await settles { tab.webView.subviews.contains(where: PrivateAPI.isInsetFill) })
        let fills = tab.webView.subviews.filter(PrivateAPI.isInsetFill)
        #expect(!fills.isEmpty)
        #expect(fills.allSatisfy { $0.alphaValue == 0 })
    }
    @Test(.timeLimit(.minutes(1))) func thePagesColorShowsUnderTheSlimAndPinnedRail() async throws {
        let model = testAppearance()
        model.toggleSnap() // opaque, so the color shows as it is
        let controller = onScreen(model)
        defer { controller.close() }
        _ = try await page("<body style='background:#3c3'><p>x</p>", in: controller)
        let content = try contentView(of: controller)
        // x 66 lies between the slim rail's right edge (62) and the page's inset (70).
        #expect(await settles { isClose((try? pixel(atX: 66, in: content)) ?? [], green, within: 6) })
        #expect(await settles { isClose((try? pixel(atX: 600, in: content)) ?? [], green, within: 6) })
        controller.perform(.toggleRail)
        // x 252 lies between the pinned rail's right edge (248) and the page's inset (256).
        #expect(await settles { isClose((try? pixel(atX: 252, in: content)) ?? [], green, within: 6) })
        #expect(await settles { isClose((try? pixel(atX: 600, in: content)) ?? [], green, within: 6) })
    }
    @Test(.timeLimit(.minutes(1))) func withTransparencyTheStripLooksLikeThePage() async throws {
        let controller = onScreen()
        defer { controller.close() }
        _ = try await page("<html style='background:#123'><p>x</p>", in: controller)
        let content = try contentView(of: controller)
        // Until the strip has the page's color, the backdrop shows at both places and they'd match for no reason.
        #expect(await eventually { isClose(bytes(controller.pageColor.color), [17, 34, 51, 255]) })
        #expect(await settles {
            guard let strip = try? pixel(atX: 66, in: content), let page = try? pixel(atX: 600, in: content) else { return false }
            return isClose(strip, page, within: 4)
        })
    }
    @Test(.timeLimit(.minutes(1))) func aPageWithNoBackgroundStillPaintsWhite() async throws {
        let model = testAppearance()
        model.toggleSnap()
        let controller = onScreen(model)
        defer { controller.close() }
        _ = try await page("<p>x</p>", in: controller)
        let content = try contentView(of: controller)
        #expect(await settles { isClose((try? pixel(atX: 600, in: content)) ?? [], white, within: 6) })
        #expect(await settles { isClose((try? pixel(atX: 66, in: content)) ?? [], white, within: 6) })
    }
}
