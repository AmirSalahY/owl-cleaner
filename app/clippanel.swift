// The ⌘⇧V panel: search field over a paged list, with a preview pane beside it.
//
// The list alone truncated every entry to one line, which is useless for what
// people actually copy — multi-line code, SQL, long URLs, stack traces. The
// right pane shows the highlighted entry in full so you can confirm it before
// pasting, and it is selectable so you can lift just part of an entry out.
//
// .titled + .fullSizeContentView with a hidden titlebar rather than pure
// .borderless — borderless panels are quirky about first responder and about
// clipping an NSVisualEffectView's corners.
//
// NSTableView rather than a stack of custom rows: the history runs to
// thousands of entries and a stack would rebuild all of them on every
// keystroke of the filter.

import Cocoa

// A displayed row is either a section header or an entry. Headers exist only
// on page 1, above the pinned block.
enum ClipRow {
    case header(String)
    case entry(ClipEntry)
}

final class ClipboardPanel: NSPanel {
    // Borderless windows return false, and then the search field can never
    // become first responder.
    override var canBecomeKey: Bool { true }
    // Never main: that would displace the WKWebView window's status.
    override var canBecomeMain: Bool { false }

    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

final class ClipboardPanelController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    var onPaste: ((ClipEntry) -> Void)?
    var onTogglePin: ((ClipEntry) -> Void)?
    var onDelete: ((ClipEntry) -> Void)?
    var onExport: (() -> Void)?
    var onImport: (() -> Void)?

    private(set) var panel: ClipboardPanel!
    private let search = NSSearchField()
    private let table = NSTableView()
    private let footer = NSTextField(labelWithString: "")
    private let previewText = NSTextView()
    private let previewScroll = NSScrollView()
    private let previewMeta = NSTextField(labelWithString: "")
    private let previewEmpty = label("", size: 12, color: .tertiaryLabelColor)
    private let previewHost = NSView()
    private let hint = NSTextField(labelWithString: "↑↓ browse · ⏎ paste · ⌘P pin · ⌘⌫ delete · esc close")
    private let prevPage = NSButton()
    private let nextPage = NSButton()

    private var entries: [ClipEntry] = []
    private var rows: [ClipRow] = []
    private var page = 0
    private var keyMonitor: Any?

    private var pageSize: Int { SettingsStore.shared.current.clipboard.pageSize }

    // MARK: - Build

    override init() {
        super.init()
        build()
    }

    private func build() {
        panel = ClipboardPanel(contentRect: NSRect(x: 0, y: 0, width: 880, height: 520),
                               styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                               backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(b)?.isHidden = true
        }
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow
        panel.acceptsMouseMovedEvents = true
        // Without .canJoinAllSpaces the hotkey inside a full-screen app yanks
        // the user to another Space instead of showing the panel in place.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.onCancel = { [weak self] in self?.hide() }
        // hidesOnDeactivate orders the panel out on its own, but doesn't run
        // our teardown — without this the key monitor outlives the panel.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
                self?.removeKeyMonitor()
                self?.panel.orderOut(nil)
        }

        let effect = vibrantContainer(material: .hudWindow, radius: OwlDesign.Radius.panel)
        effect.layer?.backgroundColor = OwlDesign.Color.sidebar.cgColor

        search.placeholderString = "Search clipboard history"
        search.font = OwlDesign.Font.sectionTitle
        search.textColor = OwlDesign.Color.ink
        search.delegate = self
        search.sendsWholeSearchString = false
        search.sendsSearchStringImmediately = true
        search.focusRingType = .none
        search.translatesAutoresizingMaskIntoConstraints = false

        table.headerView = nil
        table.rowHeight = 46
        table.usesAutomaticRowHeights = false
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.style = .inset
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)
        table.addTableColumn(NSTableColumn(identifier: .init("clip")))

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        buildPreview()
        // Fixed-width list, flexible preview: the list only ever holds one
        // truncated line per row, so extra width there buys nothing while the
        // preview can always use more.
        let split = NSStackView(views: [scroll, verticalHairline(), previewPane()])
        split.orientation = .horizontal
        split.alignment = .top
        split.distribution = .fill
        split.spacing = OwlDesign.Space.sm
        split.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: 320),
            // A scroll view has no intrinsic height, so with .top alignment
            // both sides must be told to fill the split or they collapse.
            scroll.heightAnchor.constraint(equalTo: split.heightAnchor),
            previewHost.heightAnchor.constraint(equalTo: split.heightAnchor),
        ])

        footer.font = OwlDesign.Font.caption
        footer.textColor = OwlDesign.Color.inkSecondary
        hint.font = OwlDesign.Font.caption
        hint.textColor = OwlDesign.Color.inkTertiary

        // Real buttons, not just the ⌘E/⌘I hints they replace: a shortcut
        // nobody can see is a feature nobody knows exists.
        let exportBtn = linkButton("Export", action: #selector(exportClicked))
        let importBtn = linkButton("Import", action: #selector(importClicked))

        configurePageButton(prevPage, symbol: "chevron.left", title: "Previous page", action: #selector(prevPageClicked))
        configurePageButton(nextPage, symbol: "chevron.right", title: "Next page", action: #selector(nextPageClicked))
        let pager = NSStackView(views: [prevPage, nextPage])
        pager.orientation = .horizontal
        pager.spacing = 4

        let footerRow = NSStackView(views: [footer, pager, NSView(), hint, exportBtn, importBtn])
        footerRow.orientation = .horizontal
        footerRow.distribution = .fill
        footerRow.spacing = 10
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [search, hairline(), split, hairline(), footerRow])
        stack.orientation = .vertical
        stack.spacing = OwlDesign.Space.sm
        stack.edgeInsets = NSEdgeInsets(top: OwlDesign.Space.md,
                                        left: OwlDesign.Space.md,
                                        bottom: OwlDesign.Space.md,
                                        right: OwlDesign.Space.md)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.defaultLow, for: .vertical)

        effect.addSubview(stack)
        panel.contentView = effect
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            // A vertical NSStackView sizes children to their intrinsic width
            // rather than stretching them, so without this the split sits at
            // its intrinsic 320+320 and the panel carries ~200pt of dead space
            // to the right of the preview.
            split.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                         constant: -2 * OwlDesign.Space.md),
        ])
    }

    // MARK: - Preview pane

    private func buildPreview() {
        previewText.isEditable = false
        // Selectable on purpose: lifting one line out of a long entry is the
        // main thing a preview is good for beyond confirming what you grabbed.
        previewText.isSelectable = true
        previewText.drawsBackground = false
        previewText.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        previewText.textColor = OwlDesign.Color.ink
        previewText.textContainerInset = NSSize(width: 2, height: 4)
        previewText.isVerticallyResizable = true
        previewText.isHorizontallyResizable = false
        previewText.autoresizingMask = [.width]
        previewText.textContainer?.widthTracksTextView = true

        previewScroll.documentView = previewText
        previewScroll.hasVerticalScroller = true
        previewScroll.drawsBackground = false
        previewScroll.translatesAutoresizingMaskIntoConstraints = false

        previewMeta.font = OwlDesign.Font.caption
        previewMeta.textColor = OwlDesign.Color.inkTertiary
        previewMeta.lineBreakMode = .byTruncatingMiddle
        previewMeta.translatesAutoresizingMaskIntoConstraints = false

        previewEmpty.alignment = .center
    }

    private func previewPane() -> NSView {
        let column = NSStackView(views: [previewScroll, hairline(), previewMeta])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 6
        column.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        previewMeta.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        let host = previewHost
        host.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(column)
        host.addSubview(previewEmpty)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            column.topAnchor.constraint(equalTo: host.topAnchor),
            column.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            previewEmpty.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            previewEmpty.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            host.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
        ])
        // Without this the pane sits at its 320 minimum and the panel carries
        // ~200pt of dead space: the list is fixed-width, so the preview is the
        // only thing that should absorb the remainder.
        host.setContentHuggingPriority(.init(1), for: .horizontal)
        host.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return host
    }

    /// Very long entries are shown truncated: NSTextView will happily try to
    /// lay out a 2 MB paste and stall the panel on every arrow key.
    private static let previewLimit = 20_000

    private func updatePreview() {
        guard let e = entry(at: table.selectedRow) else {
            previewText.string = ""
            previewMeta.stringValue = ""
            previewEmpty.stringValue = rows.isEmpty
                ? (entries.isEmpty ? "Nothing copied yet." : "No matches.")
                : "Select an entry"
            previewEmpty.isHidden = false
            previewScroll.isHidden = true
            previewMeta.isHidden = true
            return
        }
        previewEmpty.isHidden = true
        previewScroll.isHidden = false
        previewMeta.isHidden = false

        let truncated = e.text.count > Self.previewLimit
        previewText.string = truncated
            ? String(e.text.prefix(Self.previewLimit)) + "\n\n… truncated for display"
            : e.text
        previewText.scroll(NSPoint(x: 0, y: 0))

        var bits: [String] = []
        if e.pinned { bits.append("📌 pinned") }
        if let app = e.app { bits.append(app) }
        bits.append(shortAge(e.at))
        bits.append("\(e.text.count) chars")
        let lines = e.text.reduce(into: 1) { n, c in if c == "\n" { n += 1 } }
        if lines > 1 { bits.append("\(lines) lines") }
        previewMeta.stringValue = bits.joined(separator: "  ·  ")
    }

    private func verticalHairline() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        return v
    }

    private func linkButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: "", target: self, action: action)
        b.isBordered = false
        b.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: OwlDesign.Color.accent,
            .font: OwlDesign.Font.captionStrong,
        ])
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    private func configurePageButton(_ b: NSButton, symbol: String, title: String, action: Selector) {
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        b.title = ""
        b.target = self
        b.action = action
        b.isBordered = false
        b.toolTip = title
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    @objc private func prevPageClicked() { goToPage(page - 1, selectLast: false) }
    @objc private func nextPageClicked() { goToPage(page + 1, selectLast: false) }

    @objc private func exportClicked() { onExport?() }
    @objc private func importClicked() { onImport?() }

    // MARK: - Show / hide

    var isVisible: Bool { panel.isVisible }

    func show(entries: [ClipEntry]) {
        self.entries = entries
        search.stringValue = ""
        page = 0
        rebuild()
        position()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(search)
        // Keyboard events go to the frontmost *application*, so without this
        // the search field never sees a keystroke. Deliberately not touching
        // the Dock icon — flashing one on every ⌘⇧V is jarring.
        NSApp.activate(ignoringOtherApps: true)
        installKeyMonitor()
    }

    func hide() {
        removeKeyMonitor()
        panel.orderOut(nil)     // not close(): the panel is reused
    }

    /// Refresh in place after a pin or a delete. Holding the row position
    /// matters here: jumping back to the top after every ⌘⌫ would make
    /// clearing out a run of entries needlessly painful.
    func update(entries: [ClipEntry]) {
        guard panel.isVisible else { return }
        self.entries = entries
        rebuild(keepingSelection: true)
    }

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: vf.midX - panel.frame.width / 2,
                                     y: vf.maxY - panel.frame.height - 120))
    }

    // MARK: - Rows

    private func rebuild(keepingSelection: Bool = false) {
        let previousRow = table.selectedRow
        let q = search.stringValue.trimmingCharacters(in: .whitespaces)
        let match = { (e: ClipEntry) in q.isEmpty || e.text.localizedCaseInsensitiveContains(q) }
        // Filter the whole history, never just the visible page.
        let pinned = entries.filter { $0.pinned && match($0) }
        let recent = entries.filter { !$0.pinned && match($0) }

        let pages = max(1, Int(ceil(Double(recent.count) / Double(pageSize))))
        page = min(max(page, 0), pages - 1)
        let start = page * pageSize
        let slice = Array(recent[min(start, recent.count) ..< min(start + pageSize, recent.count)])

        rows = []
        // Pinned live on page 1 only, so they never eat slots further in.
        if page == 0 && !pinned.isEmpty {
            rows.append(.header("Pinned"))
            rows.append(contentsOf: pinned.map { ClipRow.entry($0) })
            if !slice.isEmpty { rows.append(.header("Recent")) }
        }
        rows.append(contentsOf: slice.map { ClipRow.entry($0) })

        table.reloadData()
        // After a delete the row that shifted up into the old index is the
        // natural next target; if it was the last one, fall back to the row
        // above rather than to the top of the list.
        if keepingSelection, previousRow >= 0, let candidate = nearestEntry(to: previousRow) {
            table.selectRowIndexes(IndexSet(integer: candidate), byExtendingSelection: false)
            table.scrollRowToVisible(candidate)
        } else {
            selectFirstEntry()
        }

        let total = pinned.count + recent.count
        prevPage.isEnabled = page > 0
        nextPage.isEnabled = page < pages - 1

        if total == 0 {
            footer.stringValue = entries.isEmpty ? "Nothing copied yet." : "No matches."
        } else {
            footer.stringValue = "Page \(page + 1) / \(pages) · \(total) item\(total == 1 ? "" : "s")"
        }

        // Selecting the same index after a reload fires no selection change,
        // so the preview has to be refreshed explicitly here.
        updatePreview()
    }

    private func entryIndexes() -> [Int] {
        rows.indices.filter { if case .entry = rows[$0] { return true } else { return false } }
    }

    private func entry(at row: Int) -> ClipEntry? {
        guard rows.indices.contains(row), case let .entry(e) = rows[row] else { return nil }
        return e
    }

    /// The entry row at `row`, else the closest one before it, else the first.
    private func nearestEntry(to row: Int) -> Int? {
        let idx = entryIndexes()
        guard !idx.isEmpty else { return nil }
        return idx.last { $0 <= row } ?? idx.first
    }

    private func selectFirstEntry() {
        guard let first = entryIndexes().first else { return }
        table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
    }

    // MARK: - NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        entry(at: row) != nil
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .header = rows[row] { return 24 }
        return 46
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case let .header(title):
            let id = NSUserInterfaceItemIdentifier("header")
            let v = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
                let cell = NSTableCellView()
                cell.identifier = id
                let l = label(title, size: 10.5, weight: .semibold, color: .tertiaryLabelColor)
                cell.addSubview(l)
                cell.textField = l
                NSLayoutConstraint.activate([
                    l.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                    l.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -4),
                ])
                return cell
            }()
            v.textField?.stringValue = title.uppercased()
            return v

        case let .entry(e):
            let id = NSUserInterfaceItemIdentifier("clip")
            let v = tableView.makeView(withIdentifier: id, owner: self) as? ClipRowView ?? {
                let cell = ClipRowView()
                cell.identifier = id
                return cell
            }()
            // Position among the entries on this page, so ⌘1–⌘9 line up with
            // what the user can actually see.
            let shortcut = (entryIndexes().firstIndex(of: row) ?? -1) + 1
            v.configure(e, shortcut: shortcut <= 9 ? shortcut : nil)
            return v
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updatePreview()
    }

    @objc private func rowClicked() {
        guard let e = entry(at: table.clickedRow) else { return }
        onPaste?(e)
    }

    // MARK: - Keyboard

    private func move(by delta: Int) {
        let idx = entryIndexes()
        guard !idx.isEmpty else { return }
        guard let pos = idx.firstIndex(of: table.selectedRow) else {
            table.selectRowIndexes(IndexSet(integer: idx[0]), byExtendingSelection: false)
            return
        }
        let next = pos + delta
        // Walking off either end turns the page rather than dead-ending.
        if next < 0 { goToPage(page - 1, selectLast: true); return }
        if next >= idx.count { goToPage(page + 1, selectLast: false); return }
        table.selectRowIndexes(IndexSet(integer: idx[next]), byExtendingSelection: false)
        table.scrollRowToVisible(idx[next])
    }

    private func goToPage(_ p: Int, selectLast: Bool) {
        let before = page
        page = max(0, p)
        rebuild()
        guard page != before else { return }
        if selectLast, let last = entryIndexes().last {
            table.selectRowIndexes(IndexSet(integer: last), byExtendingSelection: false)
            table.scrollRowToVisible(last)
        }
    }

    private func pasteSelected() {
        guard let e = entry(at: table.selectedRow) else { return }
        onPaste?(e)
    }

    func controlTextDidChange(_ obj: Notification) {
        page = 0
        rebuild()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)):        move(by: 1); return true
        case #selector(NSResponder.moveUp(_:)):          move(by: -1); return true
        case #selector(NSResponder.insertNewline(_:)):   pasteSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        case #selector(NSResponder.pageDown(_:)):        goToPage(page + 1, selectLast: false); return true
        case #selector(NSResponder.pageUp(_:)):          goToPage(page - 1, selectLast: false); return true
        default: return false
        }
    }

    // An .accessory app has no main menu, so ⌘-anything never reaches the
    // responder chain through key equivalents. This is that menu.
    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.panel.isKeyWindow,
                  e.modifierFlags.contains(.command) else { return e }
            let chars = e.charactersIgnoringModifiers ?? ""
            // ⌘-digit, not a bare digit: bare digits must reach the search
            // field, since people search for things like "2024".
            if let n = Int(chars), (1...9).contains(n) {
                let idx = self.entryIndexes()
                if idx.indices.contains(n - 1), let entry = self.entry(at: idx[n - 1]) { self.onPaste?(entry) }
                return nil
            }
            switch chars {
            case "p":
                if let entry = self.entry(at: self.table.selectedRow) { self.onTogglePin?(entry) }
                return nil
            case "\u{7F}", "\u{8}":     // ⌘⌫ — delete the selected entry
                if let entry = self.entry(at: self.table.selectedRow) { self.onDelete?(entry) }
                return nil
            case "e": self.onExport?(); return nil
            case "i": self.onImport?(); return nil
            case "a": NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil); return nil
            case "c": NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil); return nil
            case "x": NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil); return nil
            case "v": NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil); return nil
            default: return e
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
}

// MARK: - Row view

private final class ClipRowView: NSView {
    private let badge = label("", size: 10, weight: .medium, color: .tertiaryLabelColor)
    private let preview = label("", size: 12.5, mono: true)
    private let meta = label("", size: 10.5, color: .tertiaryLabelColor)
    private let pin = NSImageView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        pin.image = NSImage(systemSymbolName: "pin.fill", accessibilityDescription: "Pinned")
        pin.contentTintColor = ACCENT
        pin.translatesAutoresizingMaskIntoConstraints = false
        badge.alignment = .right

        let text = NSStackView(views: [preview, meta])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false

        addSubview(badge); addSubview(text); addSubview(pin)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            badge.widthAnchor.constraint(equalToConstant: 24),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            text.trailingAnchor.constraint(equalTo: pin.leadingAnchor, constant: -8),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            pin.centerYAnchor.constraint(equalTo: centerYAnchor),
            pin.widthAnchor.constraint(equalToConstant: 12),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ e: ClipEntry, shortcut: Int?) {
        // Flatten and hard-cap before handing it to NSTextField: lineBreakMode
        // does not stop AppKit measuring a 200 KB string, and the scroll
        // stutters if you let it.
        let flat = e.text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
        preview.stringValue = String(flat.prefix(200))

        var bits: [String] = []
        if let app = e.app { bits.append(app) }
        bits.append(shortAge(e.at))
        bits.append("\(e.text.count) chars")
        meta.stringValue = bits.joined(separator: " · ")

        badge.stringValue = shortcut.map { "⌘\($0)" } ?? ""
        pin.isHidden = !e.pinned
    }
}
