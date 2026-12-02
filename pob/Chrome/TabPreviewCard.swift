import AppKit

/// A background tab's picture, title and host, beside its row in the rail. It never takes clicks, so the page under
/// it still gets them.
final class TabPreviewCard: NSView {
    static let width: CGFloat = 280
    static let cornerRadius: CGFloat = 14
    /// Where the picture goes, 16:10. A page's picture scales to fit inside it.
    static let pictureSize = NSSize(width: 260, height: 162)

    let pictureView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let hostLabel = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let content = addGlass(cornerRadius: Self.cornerRadius)

        pictureView.imageScaling = .scaleProportionallyUpOrDown
        pictureView.wantsLayer = true
        pictureView.layer?.cornerRadius = 8
        pictureView.layer?.cornerCurve = .continuous
        pictureView.layer?.masksToBounds = true
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        hostLabel.font = .systemFont(ofSize: 11)
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.lineBreakMode = .byTruncatingTail
        hostLabel.maximumNumberOfLines = 1

        let stack = NSStackView(views: [pictureView, titleLabel, hostLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.setCustomSpacing(8, after: pictureView)
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            pictureView.widthAnchor.constraint(equalToConstant: Self.pictureSize.width),
            pictureView.heightAnchor.constraint(equalToConstant: Self.pictureSize.height),
            titleLabel.widthAnchor.constraint(equalToConstant: Self.pictureSize.width),
            hostLabel.widthAnchor.constraint(equalToConstant: Self.pictureSize.width),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// With no picture the card is text only, and with no host it's the title alone. The stack closes the gaps.
    func show(title: String, host: String?, picture: NSImage?) {
        titleLabel.stringValue = title
        hostLabel.stringValue = host ?? ""
        hostLabel.isHidden = host == nil
        pictureView.image = picture
        pictureView.isHidden = picture == nil
    }
}
