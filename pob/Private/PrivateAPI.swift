import AppKit
import WebKit

/// The only file allowed to use private APIs. Every call reports failure instead of crashing,
/// so callers can fall back when a macOS update removes one.
enum PrivateAPI {
    private typealias DefaultConnection = @convention(c) () -> Int32
    private typealias SetBlurRadius = @convention(c) (Int32, Int, Int32) -> Int32

    private static let inspectorSelectors = [
        "show", "close", "attach", "showConsole", "isVisible", "showMainResourceForFrame:",
    ]

    static func setWindowBlur(_ window: NSWindow, radius: Int) -> Bool {
        let allImages = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connectionSymbol = dlsym(allImages, "CGSDefaultConnectionForThread"),
              let blurSymbol = dlsym(allImages, "CGSSetWindowBackgroundBlurRadius")
        else { return false }
        let connection = unsafeBitCast(connectionSymbol, to: DefaultConnection.self)()
        let setRadius = unsafeBitCast(blurSymbol, to: SetBlurRadius.self)
        return setRadius(connection, window.windowNumber, Int32(radius)) == 0
    }

    /// Rounds the window itself, so its blur, shadow and edge all follow the corner. Clipping the content couldn't
    /// move the blur. False when a macOS update has taken the setter away, and the window keeps the system's corners.
    @discardableResult
    static func setCornerRadius(_ window: NSWindow, _ radius: CGFloat) -> Bool {
        setValue(radius, forKey: "cornerRadius", setter: "_setCornerRadius:", on: window)
    }

    static func setDrawsBackground(_ webView: WKWebView, _ draws: Bool) {
        setValue(draws, forKey: "drawsBackground", setter: "_setDrawsBackground:", on: webView)
    }

    static func drawsBackground(_ webView: WKWebView) -> Bool {
        guard webView.responds(to: NSSelectorFromString("_drawsBackground")) else { return true }
        return webView.value(forKey: "drawsBackground") as? Bool ?? true
    }

    /// WebKit paints a page's obscured inset with a view of its own in the system's background color, over anything
    /// behind the web view. True for that view, which WebKit names for what it paints.
    static func isInsetFill(_ view: NSView) -> Bool {
        view.layer?.name?.hasSuffix("system background color extension") == true
    }

    /// Makes WebKit's inset fills see-through, so what's behind the web view shows beside the page. Returns how many
    /// it found, none once a WebKit update makes them some other way, and then the system color stays.
    @discardableResult
    static func clearInsetFills(in webView: WKWebView) -> Int {
        let fills = webView.subviews.filter(isInsetFill)
        fills.forEach { $0.alphaValue = 0 }
        return fills.count
    }

    /// The web view's own background, which WebKit paints behind the page and its inset. Clear lets what's behind the
    /// web view show beside the page. A page still paints its own background. False when the setter is gone.
    @discardableResult
    static func clearBackground(_ webView: WKWebView) -> Bool {
        let setter = NSSelectorFromString("_setBackgroundColor:")
        guard webView.responds(to: setter) else { return false }
        _ = webView.perform(setter, with: NSColor.clear)
        return true
    }

    static func enableDeveloperExtras(_ configuration: WKWebViewConfiguration) {
        setValue(
            true,
            forKey: "developerExtrasEnabled",
            setter: "_setDeveloperExtrasEnabled:",
            on: configuration.preferences
        )
    }

    /// WebKit's public capture states don't include screen sharing. Anything but 0 means it's in use, muted included.
    static func isCapturingDisplay(_ webView: WKWebView) -> Bool {
        guard webView.responds(to: NSSelectorFromString("_displayCaptureState")) else { return false }
        return (webView.value(forKey: "_displayCaptureState") as? Int ?? 0) != 0
    }

    /// Key-value coding throws an exception Swift can't catch when a key is gone,
    /// so check the setter first. Returns false when it's missing.
    @discardableResult
    static func setValue(_ value: Any?, forKey key: String, setter: String, on object: NSObject) -> Bool {
        guard object.responds(to: NSSelectorFromString(setter)) else { return false }
        object.setValue(value, forKey: key)
        return true
    }

    static func showInspector(_ webView: WKWebView) -> Bool {
        performOnInspector("show", of: webView) && performOnInspector("attach", of: webView)
    }

    static func closeInspector(_ webView: WKWebView) -> Bool {
        performOnInspector("close", of: webView)
    }

    static func isInspectorVisible(_ webView: WKWebView) -> Bool {
        guard let inspector = inspector(of: webView), inspector.responds(to: NSSelectorFromString("isVisible"))
        else { return false }
        return inspector.value(forKey: "isVisible") as? Bool ?? false
    }

    static func showConsole(_ webView: WKWebView) -> Bool {
        performOnInspector("showConsole", of: webView) && performOnInspector("attach", of: webView)
    }

    static func showPageSource(_ webView: WKWebView) -> Bool {
        let mainFrame = NSSelectorFromString("_mainFrame")
        guard webView.responds(to: mainFrame),
              let frame = webView.perform(mainFrame)?.takeUnretainedValue()
        else { return false }
        return performOnInspector("showMainResourceForFrame:", of: webView, with: frame)
            && performOnInspector("attach", of: webView)
    }

    static func missingSelectors(on webView: WKWebView) -> [String] {
        var missing = ["_inspector", "_mainFrame", "_drawsBackground", "_setDrawsBackground:", "_setBackgroundColor:", "_displayCaptureState"]
            .filter { !webView.responds(to: NSSelectorFromString($0)) }
        if !webView.configuration.preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            missing.append("_setDeveloperExtrasEnabled:")
        }
        let inspector = inspector(of: webView)
        missing += inspectorSelectors.filter { inspector?.responds(to: NSSelectorFromString($0)) != true }
        return missing
    }

    private static func inspector(of webView: WKWebView) -> NSObject? {
        guard webView.responds(to: NSSelectorFromString("_inspector")) else { return nil }
        return webView.value(forKey: "_inspector") as? NSObject
    }

    private static func performOnInspector(_ name: String, of webView: WKWebView, with argument: Any? = nil) -> Bool {
        let selector = NSSelectorFromString(name)
        guard let inspector = inspector(of: webView), inspector.responds(to: selector) else { return false }
        _ = inspector.perform(selector, with: argument)
        return true
    }
}

/// iTerm2 found that blur can break for good once it's set from above 0 back to exactly 0,
/// so after the first use this never sends less than 1.
struct BlurGate {
    private var hasBeenUsed = false

    mutating func radiusToSend(_ requested: Int) -> Int {
        if requested > 0 {
            hasBeenUsed = true
            return requested
        }
        return hasBeenUsed ? 1 : 0
    }
}
