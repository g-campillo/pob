import AppKit

/// What the row buttons do. The window answers them, because Resume and Retry start from its current page.
struct DownloadActions {
    var pause: (UUID) -> Void = { _ in }
    var resume: (UUID) -> Void = { _ in }
    var cancel: (UUID) -> Void = { _ in }
    var retry: (UUID) -> Void = { _ in }
}

/// This run's downloads: each one's size, progress, speed and time left, with Pause, Resume, Cancel, Show in Finder and Retry.
final class DownloadsPopover: NSViewController {
    private let downloads: Downloads
    let actions: DownloadActions
    private let stack = NSStackView()
    private var bars: [UUID: NSProgressIndicator] = [:]
    private var details: [UUID: NSTextField] = [:]
    private var shownRows: [[AnyHashable]]? // nil until the first build, so an empty list still builds

    /// Ticks once a second while the popover is open and something is running, so a stall shows when no bytes arrive
    /// to say so. It only refreshes. The model and DownloadText decide what a stall is.
    private var ticker: Timer?
    private var isOpen = false
    /// Read by tests.
    var isTicking: Bool { ticker != nil }

    init(downloads: Downloads, actions: DownloadActions = DownloadActions()) {
        self.downloads = downloads
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Tall enough for a few rows. More scroll.
    private static let maxHeight: CGFloat = 400

    private let scrollView = NSScrollView()

    override func loadView() {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.autohidesScrollers = true
        NSLayoutConstraint.activate([
            scrollView.widthAnchor.constraint(equalToConstant: 300),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -14),
        ])
        view = scrollView
        refresh()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        downloads.onChange = { [weak self] in self?.refresh() }
        isOpen = true
        refresh()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        downloads.onChange = nil
        isOpen = false
        updateTicker()
    }

    /// Progress alone moves the bars and rewrites the detail lines. A new row or a changed state rebuilds the list.
    func refresh() {
        let items = downloads.items
        let rows = items.map { [AnyHashable($0.id), AnyHashable($0.state)] }
        if rows != shownRows {
            shownRows = rows
            rebuild(items)
        } else {
            let now = downloads.now()
            for item in items {
                let text = DownloadText.detail(item, now: now)
                details[item.id]?.stringValue = text
                details[item.id]?.toolTip = text
                if let bar = bars[item.id] { show(item, on: bar, text: text) }
            }
        }
        updateTicker()
    }

    private func updateTicker() {
        let needed = isOpen && downloads.items.contains { $0.state == .running }
        if needed, ticker == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else if !needed {
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func rebuild(_ items: [DownloadItem]) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        bars = [:]
        details = [:]
        itemsByButton = [:]
        if items.isEmpty {
            stack.addArrangedSubview(NSTextField(labelWithString: "No downloads yet"))
        }
        for item in items.reversed() {
            let row = makeRow(item)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        // The popover grows to fit its rows, up to a limit, and scrolls past it.
        stack.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: 300, height: min(stack.fittingSize.height + 28, Self.maxHeight))
    }

    /// A running download with no length from the server has no fraction, so its bar just moves. A paused bar stays where it stopped.
    /// VoiceOver reads the detail line as the bar's value.
    private func show(_ item: DownloadItem, on bar: NSProgressIndicator, text: String) {
        bar.isIndeterminate = item.state == .running && item.progress <= 0
        if bar.isIndeterminate {
            bar.startAnimation(nil)
        } else {
            bar.stopAnimation(nil)
            bar.doubleValue = item.progress
        }
        bar.setAccessibilityValue(text)
    }

    private func makeRow(_ item: DownloadItem) -> NSView {
        let name = NSTextField(labelWithString: item.filename)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let text = DownloadText.detail(item, now: downloads.now())
        let detail = NSTextField(labelWithString: text)
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 1
        detail.lineBreakMode = .byTruncatingTail // the string stays whole, so VoiceOver and the tooltip get all of it
        detail.toolTip = text
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        details[item.id] = detail

        var views: [NSView] = [name]
        var controls: NSStackView?
        switch item.state {
        case .running, .paused:
            let bar = NSProgressIndicator()
            bar.style = .bar
            bar.minValue = 0
            bar.maxValue = 1
            bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
            bar.setAccessibilityLabel("Progress of \(item.filename)")
            show(item, on: bar, text: text)
            bars[item.id] = bar
            let first = item.state == .running
                ? icon("pause.circle", "Pause", #selector(pausePressed(_:)), item)
                : icon("play.circle", "Resume", #selector(resumePressed(_:)), item)
            let line = NSStackView(views: [bar, first, icon("xmark.circle", "Cancel", #selector(cancelPressed(_:)), item)])
            line.orientation = .horizontal
            line.distribution = .fill
            line.spacing = 4
            controls = line
            views += [line, detail]
        case .finished:
            views += [detail, button("Show in Finder", #selector(reveal(_:)), item)]
        case .failed, .cancelled:
            views += [detail, button("Retry", #selector(retry(_:)), item)]
        }
        let row = NSStackView(views: views)
        row.orientation = .vertical
        row.alignment = .leading
        row.spacing = 4
        controls?.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        detail.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor).isActive = true
        return row
    }

    private var itemsByButton: [ObjectIdentifier: DownloadItem] = [:]

    private func button(_ title: String, _ action: Selector, _ item: DownloadItem) -> NSButton {
        let button = HoverButton(title: title, target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.setAccessibilityLabel("\(title), \(item.filename)")
        itemsByButton[ObjectIdentifier(button)] = item
        return button
    }

    /// A small round icon beside the bar. The tooltip names the action, and VoiceOver also hears the file.
    private func icon(_ symbol: String, _ title: String, _ action: Selector, _ item: DownloadItem) -> NSButton {
        let label = "\(title) \(item.filename)"
        let button = HoverButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(), target: self, action: action)
        button.isBordered = false
        button.isRound = true
        button.toolTip = title
        button.setAccessibilityLabel(label)
        button.widthAnchor.constraint(equalToConstant: 20).isActive = true
        button.heightAnchor.constraint(equalToConstant: 20).isActive = true
        itemsByButton[ObjectIdentifier(button)] = item
        return button
    }

    @objc private func pausePressed(_ sender: NSButton) {
        guard let item = itemsByButton[ObjectIdentifier(sender)] else { return }
        actions.pause(item.id)
    }

    @objc private func resumePressed(_ sender: NSButton) {
        guard let item = itemsByButton[ObjectIdentifier(sender)] else { return }
        actions.resume(item.id)
    }

    @objc private func cancelPressed(_ sender: NSButton) {
        guard let item = itemsByButton[ObjectIdentifier(sender)] else { return }
        actions.cancel(item.id)
    }

    /// A file moved or deleted since it finished opens its folder instead, because selecting nothing does nothing.
    @objc private func reveal(_ sender: NSButton) {
        guard let item = itemsByButton[ObjectIdentifier(sender)] else { return }
        let exists = FileManager.default.fileExists(atPath: item.destination.path)
        NSWorkspace.shared.activateFileViewerSelecting([exists ? item.destination : item.destination.deletingLastPathComponent()])
    }

    @objc private func retry(_ sender: NSButton) {
        guard let item = itemsByButton[ObjectIdentifier(sender)] else { return }
        actions.retry(item.id)
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
