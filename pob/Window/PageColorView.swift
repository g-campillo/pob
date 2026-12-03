import AppKit

/// The active page's own background color, behind the page's inset under the slim or pinned rail, so the rail
/// rests on the page's color and not on a gray band.
final class PageColorView: NSView {
    var color: NSColor = .clear {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
    }
}
