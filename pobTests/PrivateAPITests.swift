import AppKit
import Testing
import WebKit
@testable import pob

@Suite struct PrivateAPITests {
    @Test func blurWorksOnARealWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        #expect(PrivateAPI.setWindowBlur(window, radius: 10))
    }
    @Test func cornerRadiusWorksOnARealWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        #expect(PrivateAPI.setCornerRadius(window, 26))
        #expect(window.value(forKey: "cornerRadius") as? CGFloat == 26)
    }
    @Test func inspectorAPIsStillExist() {
        let configuration = WKWebViewConfiguration()
        PrivateAPI.enableDeveloperExtras(configuration)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        #expect(PrivateAPI.missingSelectors(on: webView).isEmpty)
    }
    /// Real capture can't be simulated, so `inspectorAPIsStillExist` is what catches `_displayCaptureState` going away.
    @Test func aFreshPageIsntCapturing() {
        let tab = Tab(profile: .temporary())
        #expect(!PrivateAPI.isCapturingDisplay(tab.webView))
        #expect(!tab.isCapturing)
    }
    @Test func blurNeverReturnsToZeroOnceUsed() {
        var gate = BlurGate()
        #expect(gate.radiusToSend(0) == 0)
        #expect(gate.radiusToSend(16) == 16)
        #expect(gate.radiusToSend(0) == 1)
        #expect(gate.radiusToSend(8) == 8)
    }

    @Test func unknownPrivateKeysAreSkippedInsteadOfCrashing() {
        #expect(PrivateAPI.setValue(true, forKey: "madeUpKey", setter: "_setMadeUpKey:", on: NSObject()) == false)
    }
    /// `PageColorTests.webKitsFillBesideThePageIsFoundAndMadeClear` is what notices WebKit renaming its fill.
    @Test func aWebViewWithNoFillsIsLeftAlone() {
        #expect(PrivateAPI.clearInsetFills(in: WKWebView(frame: .zero)) == 0)
    }
    @Test func theWebViewsBackgroundCanBeCleared() {
        #expect(PrivateAPI.clearBackground(WKWebView(frame: .zero)))
    }
}
