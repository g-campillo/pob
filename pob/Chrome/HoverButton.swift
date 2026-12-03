import AppKit

/// A button that shows it can be clicked: a pointing hand over it, and for one with no border of its own, a fill behind it.
final class HoverButton: NSButton {
    /// A circle behind the button instead of a rounded square. For a button that shows only an icon.
    var isRound = false
    /// Sizes the button by its frame. A borderless button with only an image otherwise sizes the image's outline, and
    /// its frame and fill reach a few points past the size it's given.
    var laysOutByFrame = false
    private var hoverArea: NSTrackingArea?
    private var isHovered = false {
        didSet { showFill() }
    }

    override var isEnabled: Bool {
        didSet {
            window?.invalidateCursorRects(for: self)
            showFill()
        }
    }

    /// A cursor rect, because WebKit leaves the cursor alone while one is in force. Set any other way, the page
    /// under the rail takes the cursor back on the next move.
    override func resetCursorRects() {
        if isEnabled {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    /// A view taken away under the pointer gets no `mouseExited`.
    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    func resetHover() {
        isHovered = false
    }

    override var alignmentRectInsets: NSEdgeInsets {
        laysOutByFrame ? NSEdgeInsetsZero : super.alignmentRectInsets
    }

    private func showFill() {
        guard !isBordered else { return }
        wantsLayer = true
        layer?.cornerRadius = isRound ? min(bounds.width, bounds.height) / 2 : min(bounds.height / 4, 8)
        layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHovered && isEnabled ? NSColor.quaternaryLabelColor.cgColor : nil
        }
    }
}

extension HoverButton {
    /// An icon in the slim rail's column of icons. It's as wide as a slim tab's fill and starts where that fill
    /// starts, so its middle is the tab icons' middle and the fill it shows under the pointer is the tabs' tile.
    /// The row it sits in sets its height. It starts hidden, because the rail starts wide.
    static func slimIcon(_ symbol: String, label: String, target: AnyObject, action: Selector) -> HoverButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        let button = HoverButton(image: image, target: target, action: action)
        button.isBordered = false
        button.laysOutByFrame = true // so it's exactly as tall as its row, and so is its fill
        button.refusesFirstResponder = true // a click mustn't take the keyboard from the page
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        button.contentTintColor = .secondaryLabelColor
        button.setAccessibilityLabel(label)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: TabListView.slimFillWidth).isActive = true
        button.isHidden = true
        button.alphaValue = 0
        return button
    }
}
