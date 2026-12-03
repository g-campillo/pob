import AppKit

/// The site's security as an icon: a gray lock, or an orange warning. It's a status, so it takes no clicks, and a
/// press on it lands on what's under it.
final class SecurityIcon: NSImageView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleNone
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        isHidden = true // nothing to say yet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// The symbol, its color and what VoiceOver reads. With nothing to say there's no image, and the rail hides it.
    func show(_ security: SiteSecurity) {
        let (symbol, label, tint): (String?, String?, NSColor) = switch security {
        case .secure: ("lock.fill", "Secure connection", .secondaryLabelColor)
        case .notSecure: ("exclamationmark.triangle.fill", "Not secure", .systemOrange)
        case .none: (nil, nil, .secondaryLabelColor)
        }
        image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) }
        contentTintColor = tint
        setAccessibilityLabel(label)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Laid out by its frame, so it's exactly as tall as its row and the symbol sits in its middle, as the slim icons
    /// below it do. A symbol's own insets would make it taller and set it lower.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
}
