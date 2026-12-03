import WebKit

/// WebKit adds its inset fills as a page first lays out, and again whenever it rebuilds them, so each is made
/// see-through as it arrives.
final class PageWebView: WKWebView {
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if PrivateAPI.isInsetFill(subview) {
            subview.alphaValue = 0
        }
    }
}
