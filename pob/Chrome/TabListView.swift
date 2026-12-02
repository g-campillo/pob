import AppKit

/// All a row shows, so comparing two says whether it needs touching. The icon counts, because one can arrive on its own.
private struct ShownTab: Equatable {
    let id: UUID
    let title: String
    let isActive: Bool
    let host: String?
    let favicon: NSImage?

    var icon: NSImage { favicon ?? FaviconStore.letterTile(for: host ?? title, size: 18) }
}

/// The rail's tab rows and its New Tab row. Rows sit on glass, so they use fills, never more glass.
final class TabListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onMove: ((Int, Int) -> Void)?
    var onNewTab: (() -> Void)?
    /// Fires after a reorder drag ends, so the rail can re-check whether the pointer left.
    var onDragEnd: (() -> Void)?
    var favicons: FaviconStore?
    private(set) var isDragging = false
    /// The tab under the pointer, or nil once the pointer leaves the rows, a row is clicked, a reorder drag starts or
    /// that tab goes. It fires only on a change.
    var onHoverChange: ((UUID?) -> Void)?
    private(set) var hoveredID: UUID?
    /// The fill around a row's icon in the slim rail: the 18 pt icon with 8 pt either side.
    static let slimFillWidth: CGFloat = 34
    /// In the slim rail a row shows only its icon, and New Tab fades and takes no clicks.
    private(set) var isSlim = false

    private static let rowType = NSPasteboard.PasteboardType("com.pob.tab-row")
    private let table = ClickOnlyTable()
    private var rows: [ShownTab] = []
    private let newTabButton = HoverButton(title: "New Tab", image: NSImage(systemSymbolName: "plus", accessibilityDescription: nil) ?? NSImage(), target: nil, action: nil)
    private var hoverArea: NSTrackingArea?

    var rowCount: Int { rows.count }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let column = NSTableColumn(identifier: .init("tab"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.rowHeight = 32
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.registerForDraggedTypes([Self.rowType])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setAccessibilityLabel("Tabs")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        newTabButton.target = self
        newTabButton.action = #selector(newTabPressed)
        newTabButton.isBordered = false
        newTabButton.imagePosition = .imageLeading
        newTabButton.alignment = .left
        newTabButton.contentTintColor = .secondaryLabelColor
        newTabButton.setAccessibilityLabel("New Tab")

        for subview in [scroll, newTabButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: newTabButton.topAnchor, constant: -2),
            newTabButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            newTabButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            newTabButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            newTabButton.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Every change to any tab lands here, so it touches only what changed. A reload would drop the hover, and a scroll the reader's place.
    func update(records: [TabRecord], activeID: UUID?) {
        let previous = rows
        rows = records.map { record in
            let host = record.url?.host()
            return ShownTab(
                id: record.id, title: Self.displayTitle(for: record), isActive: record.id == activeID,
                host: host, favicon: host.flatMap { favicons?.image(forHost: $0) }
            )
        }
        if let hoveredID, !rows.contains(where: { $0.id == hoveredID }) {
            setHovered(nil)
        }
        if rows.map(\.id) != previous.map(\.id), Motion.isOn {
            // Rows fade and slide in and out. The difference lists removals first, from the bottom up, as the table wants them.
            table.beginUpdates()
            for change in rows.map(\.id).difference(from: previous.map(\.id)) {
                switch change {
                case .remove(let offset, _, _): table.removeRows(at: [offset], withAnimation: [.effectFade, .slideUp])
                case .insert(let offset, _, _): table.insertRows(at: [offset], withAnimation: [.effectFade, .slideDown])
                }
            }
            table.endUpdates()
            for index in rows.indices { // a row that stayed may no longer be the active one
                (table.view(atColumn: 0, row: index, makeIfNecessary: false) as? TabRow)?.configure(rows[index])
            }
        } else if rows.map(\.id) != previous.map(\.id) {
            table.reloadData()
        } else {
            for index in rows.indices where rows[index] != previous[index] {
                // A row out of view has no view yet, and gets this when it comes in.
                (table.view(atColumn: 0, row: index, makeIfNecessary: false) as? TabRow)?.configure(rows[index])
            }
        }
        let active = rows.firstIndex(where: \.isActive)
        // Selection draws nothing here. It's how a screen reader hears which tab is active, and a reload leaves it on the old index.
        table.selectRowIndexes(active.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
        if previous.first(where: \.isActive)?.id != activeID, let active {
            table.scrollRowToVisible(active)
        }
    }

    /// A call that changes nothing does nothing, unless it isn't animated. That sets the end state directly, which
    /// also stops a fade still running.
    func setSlim(_ slim: Bool, animated: Bool) {
        guard slim != isSlim || !animated else { return }
        isSlim = slim
        for index in 0..<table.numberOfRows {
            (table.view(atColumn: 0, row: index, makeIfNecessary: false) as? TabRow)?.setSlim(slim, animated: animated)
        }
        let alpha: CGFloat = slim ? 0 : 1
        if animated {
            Motion.animate(slim ? Motion.fadeOut : Motion.fadeIn) { newTabButton.alphaValue = alpha }
        } else {
            newTabButton.alphaValue = alpha
        }
    }

    /// New Tab takes no clicks in the slim rail. A press there lands on the list, which does nothing with it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if isSlim, let hit, hit.isDescendant(of: newTabButton) { return self }
        return hit
    }

    /// A screen reader skips New Tab in the slim rail too, where it has faded. A control shows up as its cell.
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren()
        guard isSlim else { return children }
        return children?.filter { child in
            (child as? NSView ?? (child as? NSCell)?.controlView) !== newTabButton
        }
    }

    /// Takes the same path as a click.
    func selectRow(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        setHovered(nil) // a click lets go of the tab before it changes
        onSelect?(rows[index].id)
    }

    static func displayTitle(for record: TabRecord) -> String {
        if !record.title.isEmpty { return record.title }
        return record.url?.host() ?? "New Tab"
    }

    @objc private func rowClicked() { selectRow(table.clickedRow) }
    @objc private func newTabPressed() { onNewTab?() }

    // MARK: The tab under the pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { pointerMoved(to: event.locationInWindow) }

    /// New Tab passes its own exit up the responder chain. Only the list's own area leaving counts.
    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea.map({ $0.owner === self }) ?? true else { return }
        pointerLeft()
    }

    /// The pointer is at this point, in window coordinates. Below the last row, or on New Tab, it's on no tab.
    /// Only the part of the list on show counts, because with more tabs than fit, the rows run on under New Tab.
    func pointerMoved(to windowPoint: NSPoint) {
        guard !isDragging else { return }
        let point = table.convert(windowPoint, from: nil)
        guard table.visibleRect.contains(point) else {
            setHovered(nil)
            return
        }
        let row = table.row(at: point)
        setHovered(rows.indices.contains(row) ? rows[row].id : nil)
    }

    func pointerLeft() { setHovered(nil) }

    /// Where a tab's row is, in window coordinates. Nil for a tab that isn't listed.
    func rowFrame(of id: UUID) -> NSRect? {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
        return table.convert(table.rect(ofRow: index), to: nil)
    }

    private func setHovered(_ id: UUID?) {
        guard id != hoveredID else { return }
        hoveredID = id
        onHoverChange?(id)
    }

    // MARK: NSTableViewDataSource and NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let tab = rows[row]
        let view = tableView.makeView(withIdentifier: TabRow.identifier, owner: nil) as? TabRow ?? TabRow()
        view.identifier = TabRow.identifier
        view.configure(tab)
        view.setSlim(isSlim, animated: false)
        view.onClose = { [weak self] in self?.onClose?(tab.id) }
        return view
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        let item = NSPasteboardItem()
        item.setString(String(row), forType: Self.rowType)
        return item
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        isDragging = true
        setHovered(nil)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        isDragging = false
        onDragEnd?()
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        // Another window's rail registers the same type, and its row index means nothing here.
        guard info.draggingSource as AnyObject === tableView else { return [] }
        tableView.setDropRow(row, dropOperation: .above)
        return .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let text = info.draggingPasteboard.string(forType: Self.rowType), let from = Int(text) else { return false }
        let to = from < row ? row - 1 : row
        guard from != to else { return false }
        onMove?(from, to)
        return true
    }
}

/// A click on a row must not take the keyboard from the page or a text field.
final class ClickOnlyTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

/// Marks a row or a field on glass. The color follows the appearance.
final class ActiveFill: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // Set on the layer, because a corner configuration alone left the fill square.
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
    }
}

private final class TabRow: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("TabRow")
    var onClose: (() -> Void)?

    private let fill = ActiveFill()
    private let tile = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let closeButton = HoverButton()
    private var isSlim = false
    private lazy var fillTrailing = fill.trailingAnchor.constraint(equalTo: trailingAnchor)
    private lazy var slimFillWidth = fill.widthAnchor.constraint(equalToConstant: TabListView.slimFillWidth)
    /// The fill shows on the active tab and on the row under the pointer.
    private var isActive = false {
        didSet { showFill() }
    }
    private var isHovered = false {
        didSet { showFill() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        tile.imageScaling = .scaleProportionallyUpOrDown

        label.lineBreakMode = .byTruncatingTail
        label.font = .systemFont(ofSize: 13)

        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")
        closeButton.isBordered = false
        closeButton.refusesFirstResponder = true
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.setAccessibilityLabel("Close Tab")
        closeButton.alphaValue = 0

        for subview in [fill, tile, label, closeButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: leadingAnchor),
            fillTrailing,
            fill.topAnchor.constraint(equalTo: topAnchor),
            fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            tile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            tile.centerYAnchor.constraint(equalTo: centerYAnchor),
            tile.widthAnchor.constraint(equalToConstant: 18),
            tile.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(_ tab: ShownTab) {
        label.stringValue = tab.title
        label.textColor = tab.isActive ? .labelColor : .secondaryLabelColor
        isActive = tab.isActive
        tile.image = tab.icon
        setAccessibilityLabel(tab.title)
    }

    /// Only the icon shows. The title fades, the close button goes, and the fill shrinks at once to a tile around the icon.
    func setSlim(_ slim: Bool, animated: Bool) {
        guard slim != isSlim || !animated else { return }
        isSlim = slim
        // Off before on, so the two widths are never both required.
        if slim {
            fillTrailing.isActive = false
            slimFillWidth.isActive = true
        } else {
            slimFillWidth.isActive = false
            fillTrailing.isActive = true
        }
        closeButton.isHidden = slim
        let alpha: CGFloat = slim ? 0 : 1
        if animated {
            Motion.animate(slim ? Motion.fadeOut : Motion.fadeIn) { label.alphaValue = alpha }
        } else {
            label.alphaValue = alpha
        }
    }

    /// Not in `configure`, which also runs on the row the pointer may be on.
    override func prepareForReuse() {
        super.prepareForReuse()
        closeButton.alphaValue = 0
        closeButton.resetHover()
        isHovered = false
    }

    /// A row hidden under the pointer gets no `mouseExited`, so it would come back with the hover on.
    override func viewDidHide() {
        super.viewDidHide()
        closeButton.alphaValue = 0
        isHovered = false
    }

    /// The whole row is a click target.
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        Motion.animate(Motion.fadeIn) { closeButton.alphaValue = 1 }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        Motion.animate(Motion.fadeOut) { closeButton.alphaValue = 0 }
    }

    private func showFill() { fill.isHidden = !(isActive || isHovered) }

    @objc private func closePressed() { onClose?() }
}
