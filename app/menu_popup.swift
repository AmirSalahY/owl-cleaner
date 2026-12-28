// The popup under the menu bar icon: three live bars, Quick Scan, shortcuts
// and the charge limit. Everything here is display plus callbacks; main.swift
// owns the data and the actions.

import Cocoa

/// Label, thin bar, percentage and one short fact, on a single line.
final class MeterRow: NSView {
    private final class Track: NSView {
        let fill = CALayer()
        var fraction: CGFloat = 0 { didSet { place(animated: true) } }
        override init(frame: NSRect) {
            super.init(frame: frame)
            translatesAutoresizingMaskIntoConstraints = false
            wantsLayer = true
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            layer?.cornerRadius = 3
            layer?.masksToBounds = true
            layer?.addSublayer(fill)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() { super.layout(); place(animated: false) }
        private func place(animated: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(!animated || OwlDesign.Motion.reduced)
            CATransaction.setAnimationDuration(0.35)
            fill.frame = CGRect(x: 0, y: 0, width: bounds.width * fraction, height: bounds.height)
            CATransaction.commit()
        }
    }

    private let name: String
    private let track = Track()
    private let percentLabel = OwlDesign.text("–", font: OwlDesign.Font.dataStrong, color: OwlDesign.Color.ink, alignment: .right)
    private let detailLabel = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary, alignment: .right)

    init(title: String) {
        name = title
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let label = OwlDesign.text(title, font: OwlDesign.Font.label, color: OwlDesign.Color.inkSecondary)
        for view in [label, track, percentLabel, detailLabel] as [NSView] { addSubview(view) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.widthAnchor.constraint(equalToConstant: 52),
            track.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            track.trailingAnchor.constraint(equalTo: percentLabel.leadingAnchor, constant: -6),
            track.heightAnchor.constraint(equalToConstant: 6),
            percentLabel.widthAnchor.constraint(equalToConstant: 42),
            percentLabel.trailingAnchor.constraint(equalTo: detailLabel.leadingAnchor, constant: -6),
            detailLabel.widthAnchor.constraint(equalToConstant: 82),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
        ] + [label, track, percentLabel, detailLabel].map { $0.centerYAnchor.constraint(equalTo: centerYAnchor) })
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(percent: Double, detail: String, tint: NSColor) {
        percentLabel.stringValue = "\(Int(percent.rounded()))%"
        detailLabel.stringValue = detail
        detailLabel.toolTip = detail
        track.fill.backgroundColor = tint.cgColor
        track.fraction = min(max(CGFloat(percent / 100), 0), 1)
        setAccessibilityLabel("\(name), \(Int(percent.rounded())) percent, \(detail)")
    }
}

/// Shortcut tile, or a bare icon button when it has no title. A real NSButton,
/// so keyboard focus and VoiceOver work without extra code.
final class PopupButton: NSButton {
    private let handler: () -> Void
    private let tile: Bool
    private var tracking: NSTrackingArea?

    init(_ label: String, symbol: String, tint: NSColor, tile: Bool, handler: @escaping () -> Void) {
        self.handler = handler
        self.tile = tile
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = tile ? OwlDesign.Radius.medium : OwlDesign.Radius.small
        layer?.cornerCurve = .continuous
        image = tile ? Self.tileIcon(symbol) : OwlDesign.symbolImage(symbol, size: 13, weight: .medium)
        contentTintColor = tint
        imagePosition = tile ? .imageAbove : .imageOnly
        attributedTitle = NSAttributedString(string: tile ? label : "", attributes: [
            .font: OwlDesign.Font.captionStrong, .foregroundColor: OwlDesign.Color.ink,
        ])
        toolTip = tile ? nil : label
        setAccessibilityLabel(label)
        target = self
        action = #selector(fire)
        heightAnchor.constraint(equalToConstant: tile ? 60 : 28).isActive = true
        if !tile { widthAnchor.constraint(equalToConstant: 28).isActive = true }
        paint(hovering: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }

    /// Symbols differ in size and baseline, which shifts each tile. Centring
    /// them on one fixed canvas keeps icons and tiles on the same line.
    private static func tileIcon(_ symbol: String) -> NSImage? {
        guard let glyph = OwlDesign.symbolImage(symbol, size: 16, weight: .medium) else { return nil }
        let canvas = NSImage(size: NSSize(width: 28, height: 32), flipped: false) { _ in
            glyph.draw(in: NSRect(x: (28 - glyph.size.width) / 2, y: 12 - glyph.size.height / 2,
                                  width: glyph.size.width, height: glyph.size.height))
            return true
        }
        canvas.isTemplate = true
        return canvas
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

    private func paint(hovering: Bool) {
        let rest: CGFloat = tile ? 0.06 : 0
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.13 : rest).cgColor
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { paint(hovering: true) }
    override func mouseExited(with event: NSEvent) { paint(hovering: false) }
}

final class StatsViewController: NSViewController {
    enum ScanState {
        case idle
        case running(done: Int, total: Int)
        case results(safe: Double, review: Double)
        case failed(String)
    }

    let memory = MeterRow(title: "Memory")
    let disk = MeterRow(title: "Disk")
    let battery = MeterRow(title: "Battery")
    var buttonHandlers: [String: () -> Void] = [:]
    var limitHandler: ((Int) -> Void)?

    private let scanTitle = OwlDesign.text("Quick Scan", font: OwlDesign.Font.rowTitle, color: OwlDesign.Color.ink)
    private let scanDetail = OwlDesign.text("See what can be cleaned", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary)
    private let scanButton = OwlButton("Scan", variant: .secondary)
    private var scanOpensApp = false
    private let chargeSection = NSStackView()
    private static let limits = [80, 85, 90, 95, 100] // the last one, "Off", is 100
    private let limitPicker = NSSegmentedControl(labels: ["80", "85", "90", "95", "Off"],
                                                 trackingMode: .selectOne, target: nil, action: nil)

    @objc private func limitPicked(_ sender: NSSegmentedControl) {
        guard Self.limits.indices.contains(sender.selectedSegment) else { return }
        limitHandler?(Self.limits[sender.selectedSegment])
    }

    /// Reflects what the daemon is actually enforcing.
    func showLimit(_ limit: Int, enabled: Bool) {
        limitPicker.selectedSegment = Self.limits.firstIndex(of: enabled ? limit : 100) ?? -1
    }

    /// Desktops have neither a battery nor a charge limit.
    func showBattery(_ present: Bool) {
        battery.isHidden = !present
        chargeSection.isHidden = !present
        fit()
    }

    func showScan(_ state: ScanState) {
        scanOpensApp = false
        scanButton.isEnabled = true
        scanButton.title = "Scan"
        switch state {
        case .idle:
            scanTitle.stringValue = "Quick Scan"
            scanDetail.stringValue = "See what can be cleaned"
        case .running(let done, let total):
            scanTitle.stringValue = "Scanning…"
            scanDetail.stringValue = total > 0 ? "\(done) of \(total) locations" : "Starting"
            scanButton.isEnabled = false
        case .results(let safe, let review):
            scanTitle.stringValue = safe > 0 ? "\(formatBytes(safe)) safe to clean" : "Nothing safe to clean"
            scanDetail.stringValue = review > 0 ? "\(formatBytes(review)) more to review" : "All tidy"
            if safe + review > 0 {
                scanButton.title = "Review"
                scanOpensApp = true
            }
        case .failed(let message):
            scanTitle.stringValue = "Scan didn't finish"
            scanDetail.stringValue = message
        }
    }

    @objc private func scanPressed() { run(scanOpensApp ? "open" : "clean") }
    @objc private func openPressed() { run("open") }
    @objc private func chargePressed() { run("charge") }
    private func run(_ name: String) { buttonHandlers[name]?() }

    private func fit() {
        guard isViewLoaded else { return }
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        fit()
    }

    override func loadView() {
        let root = NSVisualEffectView()
        root.material = .hudWindow
        root.blendingMode = .behindWindow
        root.state = .active
        // The labels are light, so the surface has to stay dark in Light Mode.
        root.appearance = NSAppearance(named: .darkAqua)
        root.wantsLayer = true
        root.layer?.backgroundColor = OwlDesign.Color.sidebar.cgColor

        func spacer() -> NSView {
            let view = NSView()
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setContentHuggingPriority(.init(1), for: .horizontal)
            return view
        }
        func row(_ views: [NSView]) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = OwlDesign.Space.xs
            return stack
        }

        let header = row([
            OwlIconChip(symbol: "internaldrive", tint: OwlDesign.Color.accent, side: 26),
            OwlDesign.text("Owl Cleaner", font: OwlDesign.Font.sectionTitle, color: OwlDesign.Color.ink),
            spacer(),
            PopupButton("Settings", symbol: "gearshape", tint: OwlDesign.Color.inkSecondary, tile: false) { [weak self] in self?.run("settings") },
            PopupButton("Quit Owl Cleaner", symbol: "power", tint: OwlDesign.Color.inkSecondary, tile: false) { NSApp.terminate(nil) },
        ])
        header.spacing = OwlDesign.Space.micro
        header.setCustomSpacing(OwlDesign.Space.xs, after: header.views[0])

        let meters = NSStackView(views: [memory, disk, battery])
        meters.orientation = .vertical
        meters.spacing = OwlDesign.Space.hair

        scanButton.target = self
        scanButton.action = #selector(scanPressed)
        scanButton.setContentHuggingPriority(.required, for: .horizontal)
        for label in [scanTitle, scanDetail] { label.setContentCompressionResistancePriority(.init(200), for: .horizontal) }
        let scanText = NSStackView(views: [scanTitle, scanDetail])
        scanText.orientation = .vertical
        scanText.alignment = .leading
        scanText.spacing = 1
        scanText.setHuggingPriority(.init(1), for: .horizontal)
        let scanRow = row([scanText, scanButton])
        scanRow.distribution = .fill
        scanRow.edgeInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 9)
        scanRow.wantsLayer = true
        scanRow.layer?.cornerRadius = OwlDesign.Radius.medium
        scanRow.layer?.cornerCurve = .continuous
        scanRow.layer?.backgroundColor = OwlDesign.Color.accent.withAlphaComponent(0.14).cgColor

        let tiles = row([
            PopupButton("Free Memory", symbol: "memorychip", tint: OwlDesign.Color.category1, tile: true) { [weak self] in self?.run("purge") },
            PopupButton("Clipboard", symbol: "doc.on.clipboard", tint: OwlDesign.Color.category2, tile: true) { [weak self] in self?.run("clipboard") },
            PopupButton("Take a Break", symbol: "cup.and.saucer", tint: OwlDesign.Color.category4, tile: true) { [weak self] in self?.run("break") },
        ])
        tiles.distribution = .fillEqually

        let more = NSButton(title: "", target: self, action: #selector(chargePressed))
        more.isBordered = false
        more.attributedTitle = NSAttributedString(string: "Battery details", attributes: [
            .font: OwlDesign.Font.caption, .foregroundColor: OwlDesign.Color.category1,
        ])
        limitPicker.target = self
        limitPicker.action = #selector(limitPicked(_:))
        limitPicker.segmentDistribution = .fillEqually
        limitPicker.setAccessibilityLabel("Charge limit")
        let chargeHeader = row([
            OwlDesign.text("Charge limit", font: OwlDesign.Font.label, color: OwlDesign.Color.inkSecondary), spacer(), more,
        ])
        chargeSection.orientation = .vertical
        chargeSection.spacing = OwlDesign.Space.micro
        for view in [chargeHeader, limitPicker] as [NSView] {
            chargeSection.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: chargeSection.widthAnchor).isActive = true
        }

        let open = OwlButton("Open Owl Cleaner", variant: .primary)
        open.target = self
        open.action = #selector(openPressed)

        let sections: [NSView] = [header, meters, scanRow, tiles, chargeSection, open]
        let column = NSStackView(views: sections)
        column.orientation = .vertical
        column.spacing = OwlDesign.Space.sm
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        let inset = OwlDesign.Space.md
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 336),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
        ] + sections.map { $0.widthAnchor.constraint(equalTo: column.widthAnchor) }
          + [memory, disk, battery].map { $0.widthAnchor.constraint(equalTo: meters.widthAnchor) })
        view = root
    }
}
