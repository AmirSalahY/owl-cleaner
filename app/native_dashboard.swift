// Owl Cleaner native dashboard.
//
// Shape of the screen (see DESIGN.md):
//
//   +--------------------+---------------------------------------------+
//   | brand              | page title / scan state      actions        |
//   | cleanable ring     | progress row                                |
//   | category nav       +---------------------------------------------+
//   |                    | overview: category cards                    |
//   |                    |   -or-                                      |
//   | reclaimed footer   | detail: item table + inspector              |
//   +--------------------+---------------------------------------------+
//
// The first screen answers "how much can I reclaim", "what is taking space"
// and "what is safe right now" before the user reads a single instruction.
// Destructive actions live in their own cluster, away from scan/navigation.

import Cocoa

// MARK: - Wire types

private struct NativeGroup: Decodable {
    let id: String
    let title: String
}

private struct NativeScanState: Decodable {
    let status: String
    let tasksDone: Int
    let tasksTotal: Int
    let threads: Int?
}

private struct NativeItem: Decodable {
    let id: String
    let group: String
    let name: String
    let display: String
    let safety: String
    let why: String?
    let regen: String?
    let deleteMode: String?
    let permanentOnly: Bool?
    let displayOnly: Bool?
    let status: String
    let bytes: Double
    let files: Int?
    let denied: Int?
    let error: String?
    let projectName: String?
    let dupNewest: Bool?
    let noTotal: Bool?
    let badges: [String]?
    // ---- classification (lib/policy.js) ----
    let sized: Bool?
    let tier: String?
    let action: String?
    let autoSelect: Bool?
    let blockers: [String]?
    let runningApp: Bool?
    let ownerName: String?
    let ownerRunningPath: String?
    let quitRequired: Bool?
    let ageDays: Double?
    let regenKind: String?
    let regenBytes: Double?
    let commandKey: String?
    let ignored: Bool?

    /// The one definition of "safe" for every bulk action: exactly what the
    /// server pre-selects (lib/policy.js). `safety == "safe"` is wider, and
    /// using it here once ticked caches of open apps in rows nobody could see.
    var isSafePick: Bool { autoSelect == true && canDelete && !excludedFromBulk }

    /// Safe by nature, but held back right now. Shown with the reason.
    var isHeldBack: Bool { tier == "reclaim" && canDelete && !isSafePick }

    /// Your data, or root-owned: reported with its size, never with a checkbox.
    var isOwned: Bool { tier == "owned" || displayOnly == true }

    /// The one signal that needs acting on before a delete makes sense.
    var blockedByRunningApp: Bool { runningApp == true }

    /// Unreadable without Full Disk Access, so its size is a lower bound.
    var needsFullDiskAccess: Bool { blockers?.contains("needs-fda") == true }

    /// Deleting this while the owner runs really does corrupt state, so the
    /// server refuses it outright rather than warning.
    var mustQuitFirst: Bool { quitRequired == true && runningApp == true }

    var canDelete: Bool {
        if displayOnly == true { return false }
        if deleteMode == "thin" { return false }
        return !["deleting", "deleted", "gone", "missing"].contains(status)
    }

    /// Deletable, but deliberately kept out of every *bulk* selection. Each of
    /// these is safe to remove when the user picks it by hand and wrong to
    /// pre-tick on their behalf:
    ///   permanentOnly — the Trash itself; emptying it is irreversible
    ///   dupNewest     — the copy badged "newest — suggest keep"; ticking the
    ///                   whole cluster must always leave one file behind
    ///   noTotal       — already counted inside a parent that gets selected
    ///   active project— its build dir was touched days ago, so it is in use
    /// Mirrors selectAllSafe() in the web UI, which had these exclusions and
    /// the native side did not.
    var excludedFromBulk: Bool {
        if permanentOnly == true { return true }
        if dupNewest == true { return true }
        if noTotal == true { return true }
        if badges?.contains("active project") == true { return true }
        return false
    }
}

/// Server-computed headline figures. There is exactly one definition of
/// "reclaimable" and it lives in server.js `totals()` — the native side used to
/// sum every item locally, which counted iPhone backups and Photos libraries.
private struct NativeTotals: Decodable {
    let reclaim: Double
    let cost: Double
    let owned: Double
    let autoSelect: Double
    let autoSelectCount: Int
}

private struct HomeSummary: Decodable {
    struct Suggestion: Decodable {
        let id: String
        let action: String
        let group: String
        let title: String
        let reason: String
        let bytes: Double
        let count: Int
        let itemIds: [String]
    }
    struct Growth: Decodable {
        struct Entry: Decodable { let group: String; let bytes: Double }
        let since: Double
        let grew: [Entry]
    }
    struct Security: Decodable { let checked: Bool; let running: Bool; let issues: Int }
    let suggestions: [Suggestion]
    let growth: Growth?
    let security: Security
    let slimmable: Int
}

private struct NativeSnapshot: Decodable {
    let groups: [NativeGroup]
    let items: [NativeItem]
    let scan: NativeScanState
    let disk: OwlDisk?
    let reclaimed: Double?
    let fda: Bool?
    let totals: NativeTotals?
    let commands: [OwlCommand]?
}

/// What the workspace is currently showing. Cleanup keeps its own two-level
/// state (overview vs. a chosen category); every tool is a single pane.
private enum DashboardSection: Equatable {
    case cleanup
    case spaceReport
    case security
    case quickClean
    case slimApps
    case memory
    case battery
    case status
    case performance
    case uninstaller
    case history
    case settings

    var title: String {
        switch self {
        case .cleanup: return "Cleanup"
        case .spaceReport: return "Big & Yours"
        case .security: return "Security"
        case .quickClean: return "Quick Clean"
        case .slimApps: return "Slim Apps"
        case .memory: return "Memory"
        case .battery: return "Battery"
        case .status: return "Status"
        case .performance: return "Performance"
        case .uninstaller: return "Uninstaller"
        case .history: return "History"
        case .settings: return "Settings"
        }
    }

    var subtitle: String {
        switch self {
        case .cleanup: return ""
        case .spaceReport:
            return "Large things you own — review them yourself, don't auto-clean"
        case .security: return "Protections, startup items, apps and project packages. Nothing is changed without you."
        case .quickClean: return "One-click fixes and space macOS can give back"
        case .slimApps: return "Remove code this Mac's processor never uses"
        case .memory: return "What is holding RAM, and what freeing it actually buys you"
        case .battery: return "Charge limit, health and the helper that keeps it applied"
        case .status: return "Live CPU, memory, disk and network"
        case .performance: return "Login items and background agents"
        case .uninstaller: return "Remove an app together with the files it leaves behind"
        case .history: return "Every change Owl Cleaner has made on this Mac"
        case .settings: return "Clipboard, breaks and permissions"
        }
    }

    var symbol: String {
        switch self {
        case .cleanup: return "sparkles"
        case .spaceReport: return "archivebox"
        case .security: return "checkmark.shield"
        case .quickClean: return "wand.and.stars"
        case .slimApps: return "cpu"
        case .memory: return "memorychip"
        case .battery: return "battery.100"
        case .status: return "waveform.path.ecg"
        case .performance: return "bolt"
        case .uninstaller: return "trash.square"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape"
        }
    }

    /// Derived from the scan, so the progress row and Rescan button apply.
    /// Selection and cleaning remain exclusive to `.cleanup`.
    var isScanDerived: Bool { self == .cleanup || self == .spaceReport }

    /// The order they appear under TOOLS in the sidebar.
    static let tools: [DashboardSection] = [
        .security, .quickClean, .slimApps, .memory, .battery, .status, .performance, .uninstaller, .history, .settings,
    ]

    /// Deep links from the menu bar popover (`showWindow(hash:)`).
    init?(hash: String) {
        switch hash.lowercased() {
        case "security": self = .security
        case "quick", "quickclean": self = .quickClean
        case "slim", "universal": self = .slimApps
        case "memory": self = .memory
        case "battery": self = .battery
        case "status": self = .status
        case "perf", "performance": self = .performance
        case "uninstall", "uninstaller": self = .uninstaller
        case "history": self = .history
        case "settings": self = .settings
        case "overview", "cleanup", "clean": self = .cleanup
        case "space", "report", "owned": self = .spaceReport
        default: return nil
        }
    }
}

/// One row in the sidebar / one card in the overview.
private struct CategorySummary {
    let id: String
    let title: String
    let bytes: Double
    let count: Int
    /// Bytes in the reclaim tier — pre-selected, regenerates for free.
    let safe: Double
    /// Bytes in the cost tier — listed, never pre-selected.
    let caution: Double
    /// Bytes the report owns. Counted here only so a card can link across; it
    /// is deliberately NOT part of `bytes`.
    let owned: Double
    let largest: String?
}

// MARK: - Background

/// Dark base with slowly drifting aurora colour fields. Without them a
/// full-bleed near-black window reads as a flat rectangle rather than glass.
private final class DashboardBackgroundView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let aurora = OwlAuroraView()
        addSubview(aurora)
        NSLayoutConstraint.activate([
            aurora.leadingAnchor.constraint(equalTo: leadingAnchor),
            aurora.trailingAnchor.constraint(equalTo: trailingAnchor),
            aurora.topAnchor.constraint(equalTo: topAnchor),
            aurora.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var allowsVibrancy: Bool { false }
}

// MARK: - Brand mark

private final class BrandMarkView: NSView {
    private let gradient = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false

        gradient.colors = [OwlDesign.Color.accent.cgColor, OwlDesign.Color.accentDeep.cgColor, OwlDesign.Color.accentGlow.cgColor]
        gradient.startPoint = CGPoint(x: 0.12, y: 0.12)
        gradient.endPoint = CGPoint(x: 0.88, y: 0.88)
        gradient.cornerRadius = 9
        layer?.addSublayer(gradient)

        let glyph = NSImageView()
        glyph.translatesAutoresizingMaskIntoConstraints = false
        glyph.image = OwlDesign.symbolImage("internaldrive", size: 16, weight: .bold)
        glyph.contentTintColor = .white
        addSubview(glyph)
        NSLayoutConstraint.activate([
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        gradient.frame = bounds
        gradient.cornerRadius = layer?.cornerRadius ?? 9
        layer?.shadowColor = OwlDesign.Color.accentDeep.cgColor
        layer?.shadowOpacity = 0.55
        layer?.shadowRadius = 14
        layer?.shadowOffset = NSSize(width: 0, height: 4)
    }
}

// MARK: - Sidebar navigation row

private final class SidebarRowView: OwlHoverView {
    private var title = ""
    private var trailing = ""
    private var tint = OwlDesign.Color.accent
    private var symbol = "folder"
    private var dimmed = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.cornerRadius = OwlDesign.Radius.medium
        heightAnchor.constraint(equalToConstant: OwlDesign.Metric.sidebarRowHeight).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, trailing: String, tint: NSColor, symbol: String, dimmed: Bool) {
        self.title = title
        self.trailing = trailing
        self.tint = tint
        self.symbol = symbol
        self.dimmed = dimmed
        applyState()
    }

    override func applyState() {
        layer?.backgroundColor = NSColor.clear.cgColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let body = bounds.insetBy(dx: 0.5, dy: 1)
        let shape = NSBezierPath(roundedRect: body, xRadius: OwlDesign.Radius.medium, yRadius: OwlDesign.Radius.medium)
        if selected {
            // Brand-tinted pill that fades out to the right, plus a glowing rail.
            NSGradient(colors: [OwlDesign.Color.accent.withAlphaComponent(0.28),
                                OwlDesign.Color.accentDeep.withAlphaComponent(0.12),
                                OwlDesign.Color.accentDeep.withAlphaComponent(0.04)])?
                .draw(in: shape, angle: 0)
            NSColor.white.withAlphaComponent(0.10).setStroke()
            shape.lineWidth = 1
            shape.stroke()

            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = OwlDesign.Color.accent
            glow.shadowBlurRadius = 8
            glow.shadowOffset = .zero
            glow.set()
            let rail = NSBezierPath(roundedRect: NSRect(x: 1, y: 10, width: 3, height: bounds.height - 20),
                                    xRadius: 1.5, yRadius: 1.5)
            NSGradient(colors: [OwlDesign.Color.accent, OwlDesign.Color.accentDeep])?.draw(in: rail, angle: -90)
            NSGraphicsContext.restoreGraphicsState()
        } else if hovering {
            NSColor.white.withAlphaComponent(0.055).setFill()
            shape.fill()
        }

        let iconTint = selected ? NSColor.white : tint.withAlphaComponent(dimmed ? 0.45 : 0.85)
        if let image = OwlDesign.symbolImage(symbol, size: 14, color: iconTint) {
            // Aspect-fit into a 17pt box: symbols have different proportions,
            // and squeezing each into a fixed square distorted the wide ones.
            let box: CGFloat = 17
            let scale = min(box / max(image.size.width, 1), box / max(image.size.height, 1), 1)
            let w = image.size.width * scale, h = image.size.height * scale
            let rect = NSRect(x: 11 + (box - w) / 2, y: bounds.midY - h / 2, width: w, height: h)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        }

        let titleColor = selected ? OwlDesign.Color.ink
                                  : (dimmed ? OwlDesign.Color.inkTertiary : OwlDesign.Color.inkSecondary)
        let trailingWidth: CGFloat = 78
        (title as NSString).draw(
            in: NSRect(x: 36, y: bounds.midY - 8, width: bounds.width - 36 - trailingWidth - 10, height: 16),
            withAttributes: OwlDesign.attributed(title, font: OwlDesign.Font.rowTitle, color: titleColor))
        (trailing as NSString).draw(
            in: NSRect(x: bounds.width - trailingWidth - 10, y: bounds.midY - 7, width: trailingWidth, height: 15),
            withAttributes: OwlDesign.attributed(trailing,
                                                 font: OwlDesign.Font.data,
                                                 color: OwlDesign.Color.inkTertiary,
                                                 alignment: .right))
    }
}

// MARK: - Overview card

private final class CategoryCardView: OwlHoverView {
    private let bar = OwlSegmentBar()
    private var title = ""
    private var meta = ""
    private var sizeText = ""
    private var tint = OwlDesign.Color.accent
    private var symbol = "folder"
    /// Grid cards stack the size under the title; the full-width single-column
    /// card puts it on the right, where there is room for it.
    private var compact = false
    private var measuring = false
    private var barLeading: NSLayoutConstraint!
    private var barBottom: NSLayoutConstraint!
    private var heightConstraint: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.cornerRadius = OwlDesign.Radius.large
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -5)
        heightConstraint = heightAnchor.constraint(equalToConstant: OwlDesign.Metric.categoryCardHeight)
        heightConstraint.isActive = true

        addSubview(bar)
        barLeading = bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 58)
        barBottom = bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)
        NSLayoutConstraint.activate([
            barLeading,
            barBottom,
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            bar.heightAnchor.constraint(equalToConstant: 5),
        ])
        applyState()
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ summary: CategorySummary, isSelected: Bool, compact: Bool, measuring: Bool) {
        title = summary.title
        // Names arrive before sizes do. "0 B" on a category that clearly holds
        // something reads as a bug, so say what is actually happening.
        self.measuring = measuring && summary.bytes == 0
        sizeText = self.measuring ? "sizing…" : formatBytes(summary.bytes)
        tint = OwlDesign.categoryColor(for: summary.id)
        symbol = OwlDesign.categorySymbol(for: summary.id)
        self.compact = compact

        let countText = summary.count == 1 ? "1 item" : "\(summary.count) items"
        if compact {
            // No room for the largest-item hint next to a wrapped title.
            meta = countText
        } else if let largest = summary.largest, !largest.isEmpty {
            meta = "\(countText)  ·  largest: \(largest)"
        } else {
            meta = countText
        }
        // Point at what this category holds that Cleanup deliberately won't
        // touch, so the number in the report is never a surprise.
        if !compact, summary.owned > 0 {
            meta += "  ·  + \(formatBytes(summary.owned)) you own →"
        }

        heightConstraint.constant = compact ? 100 : OwlDesign.Metric.categoryCardHeight
        barLeading.constant = compact ? 16 : 58
        barBottom.constant = compact ? -8 : -14
        bar.configure(safe: summary.safe, caution: summary.caution)
        setSelected(isSelected)
        applyState()
    }

    override func applyState() {
        layer?.backgroundColor = NSColor.clear.cgColor
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let radius = OwlDesign.Radius.large
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// Hover lifts the card toward the viewer: it rises two points and its
    /// shadow deepens and tints with the category colour.
    override func hoverChanged() {
        let lift: CGFloat = hovering ? 2 : 0
        OwlDesign.Motion.spring(layer, "transform",
                                to: NSValue(caTransform3D: OwlDesign.Motion.centeredTransform(bounds, scale: hovering ? 1.012 : 1, lift: lift)),
                                damping: 15, stiffness: 260)
        layer?.shadowColor = (hovering ? tint.blended(withFraction: 0.5, of: .black) ?? .black : .black).cgColor
        OwlDesign.Motion.spring(layer, "shadowOpacity", to: Float(hovering ? 0.45 : 0.28), damping: 20, stiffness: 200)
        OwlDesign.Motion.spring(layer, "shadowRadius", to: hovering ? 20 : 12, damping: 20, stiffness: 200)
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = OwlDesign.Radius.large
        let body = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

        // Glass body: top-lit fill, tinted by the category on hover/selection.
        let lift: CGFloat = hovering ? 0.03 : 0
        let top: NSColor
        let bottom: NSColor
        if selected {
            top = OwlDesign.Color.accent.withAlphaComponent(0.20)
            bottom = OwlDesign.Color.accentDeep.withAlphaComponent(0.08)
        } else {
            top = NSColor.white.withAlphaComponent(0.075 + lift)
            bottom = NSColor.white.withAlphaComponent(0.030 + lift * 0.5)
        }
        NSGradient(colors: [top, bottom])?.draw(in: shape, angle: -90)
        if hovering && !selected {
            // Category-coloured wash rising from the icon corner.
            NSGradient(colors: [tint.withAlphaComponent(0.14), tint.withAlphaComponent(0)])?
                .draw(in: shape, relativeCenterPosition: NSPoint(x: -0.8, y: 0.8))
        }

        // Edge: bright along the top, fading down.
        NSGraphicsContext.saveGraphicsState()
        let ring = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)
        ring.append(NSBezierPath(roundedRect: body.insetBy(dx: 1, dy: 1),
                                 xRadius: radius - 1, yRadius: radius - 1).reversed)
        ring.addClip()
        let edgeTint: NSColor = selected ? OwlDesign.Color.accent : .white
        let edgeStrength: CGFloat = selected ? 0.8 : (hovering ? 0.30 : 0.18)
        NSGradient(colors: [edgeTint.withAlphaComponent(edgeStrength),
                            edgeTint.withAlphaComponent(edgeStrength * 0.30)])?
            .draw(in: body, angle: -90)
        NSGraphicsContext.restoreGraphicsState()

        // Icon tile: the one place a category's own colour appears at full
        // strength — a lit gradient chip with a white glyph.
        let tileRect = NSRect(x: 16, y: bounds.height - 48, width: 32, height: 32)
        let tile = NSBezierPath(roundedRect: tileRect, xRadius: 9, yRadius: 9)
        NSGraphicsContext.saveGraphicsState()
        let tileGlow = NSShadow()
        tileGlow.shadowColor = tint.withAlphaComponent(hovering ? 0.75 : 0.45)
        tileGlow.shadowBlurRadius = hovering ? 12 : 8
        tileGlow.shadowOffset = NSSize(width: 0, height: -2)
        tileGlow.set()
        tint.setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(colors: [tint.blended(withFraction: 0.25, of: .white) ?? tint,
                            tint.blended(withFraction: 0.25, of: .black) ?? tint])?
            .draw(in: tile, angle: -90)
        NSColor.white.withAlphaComponent(0.25).setStroke()
        tile.lineWidth = 0.5
        tile.stroke()
        if let image = OwlDesign.symbolImage(symbol, size: 16, weight: .semibold, color: .white) {
            let scale = min(19 / max(image.size.width, 1), 19 / max(image.size.height, 1), 1)
            let w = image.size.width * scale, h = image.size.height * scale
            image.draw(in: NSRect(x: tileRect.midX - w / 2, y: tileRect.midY - h / 2, width: w, height: h),
                       from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        }

        let chevronTint = hovering || selected ? OwlDesign.Color.inkSecondary : OwlDesign.Color.inkTertiary

        if compact {
            // Grid card: size is the hero line, title sits under the icon row.
            (sizeText as NSString).draw(
                in: NSRect(x: 54, y: bounds.height - 42, width: bounds.width - 54 - 34, height: 22),
                withAttributes: OwlDesign.attributed(sizeText,
                                                     font: OwlDesign.Font.metricSmall,
                                                     color: measuring ? OwlDesign.Color.inkTertiary : OwlDesign.Color.ink))
            (title as NSString).draw(
                in: NSRect(x: 16, y: bounds.height - 64, width: bounds.width - 32, height: 18),
                withAttributes: OwlDesign.attributed(title,
                                                     font: OwlDesign.Font.rowTitle,
                                                     color: OwlDesign.Color.inkSecondary))
            (meta as NSString).draw(
                in: NSRect(x: 16, y: bounds.height - 82, width: bounds.width - 32, height: 15),
                withAttributes: OwlDesign.attributed(meta,
                                                     font: OwlDesign.Font.caption,
                                                     color: OwlDesign.Color.inkTertiary))
            if let chevron = OwlDesign.symbolImage("chevron.right", size: 10, weight: .medium, color: chevronTint) {
                chevron.draw(in: NSRect(x: bounds.width - 24, y: bounds.height - 36, width: 11, height: 11),
                             from: .zero, operation: .sourceOver, fraction: 1,
                             respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
            }
            return
        }

        let sizeWidth: CGFloat = 110
        let textLeft: CGFloat = 58
        let textWidth = bounds.width - textLeft - sizeWidth - 34

        (title as NSString).draw(
            in: NSRect(x: textLeft, y: bounds.height - 34, width: textWidth, height: 19),
            withAttributes: OwlDesign.attributed(title, font: OwlDesign.Font.sectionTitle, color: OwlDesign.Color.ink))
        (meta as NSString).draw(
            in: NSRect(x: textLeft, y: bounds.height - 51, width: textWidth, height: 15),
            withAttributes: OwlDesign.attributed(meta, font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary))
        (sizeText as NSString).draw(
            in: NSRect(x: bounds.width - sizeWidth - 30, y: bounds.height - 33, width: sizeWidth, height: 18),
            withAttributes: OwlDesign.attributed(sizeText,
                                                 font: OwlDesign.Font.dataStrong,
                                                 color: measuring ? OwlDesign.Color.inkTertiary : OwlDesign.Color.ink,
                                                 alignment: .right))

        if let chevron = OwlDesign.symbolImage("chevron.right", size: 11, weight: .medium, color: chevronTint) {
            chevron.draw(in: NSRect(x: bounds.width - 24, y: bounds.midY - 6, width: 12, height: 12),
                         from: .zero, operation: .sourceOver, fraction: 1,
                         respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        }
    }
}

// MARK: - Table chrome

/// Accent-tinted selection with a left rail, instead of the stock blue slab.
private final class ItemTableRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 4, dy: 1)
        NSGradient(colors: [OwlDesign.Color.accent.withAlphaComponent(0.26),
                            OwlDesign.Color.accentDeep.withAlphaComponent(0.08)])?
            .draw(in: NSBezierPath(roundedRect: rect, xRadius: OwlDesign.Radius.small, yRadius: OwlDesign.Radius.small),
                  angle: 0)
        OwlDesign.Color.accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY + 3, width: 2.5, height: rect.height - 6),
                     xRadius: 1.25, yRadius: 1.25).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard !isSelected else { return }
        // Hairline between rows only; a full grid would fight the glass surface.
        OwlDesign.Color.hairline.withAlphaComponent(0.05).setFill()
        NSRect(x: 4, y: 0, width: bounds.width - 8, height: 1).fill()
    }
}

/// Checkbox that reports through a closure, so cells can be reused without
/// mapping row indexes back to item ids.
private final class OwlCheckbox: NSButton {
    var onToggle: (() -> Void)?

    init() {
        super.init(frame: .zero)
        setButtonType(.switch)
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        target = self
        action = #selector(toggled)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggled() { onToggle?() }
}

private final class CleanupItemTableView: NSTableView {
    var onToggleFocusedRow: (() -> Void)?
    var onSelectAllRows: (() -> Void)?

    var onFocusSearch: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let chars = event.charactersIgnoringModifiers ?? ""
        if chars == " " {
            onToggleFocusedRow?()
            return
        }
        if event.modifierFlags.contains(.command), chars.lowercased() == "a" {
            onSelectAllRows?()
            return
        }
        // Only fires while the table has focus, so it can never swallow a "/"
        // typed into the search field itself. ⌘F is the primary route.
        if chars == "/", !event.modifierFlags.contains(.command) {
            onFocusSearch?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class ItemCellView: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    /// Intercell spacing is zero so rows read as one continuous surface;
    /// the breathing room between columns is padding inside the cell instead.
    init(font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        super.init(frame: .zero)
        label.font = font
        label.textColor = color
        label.alignment = alignment
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.cell?.usesSingleLineMode = true
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Controller

final class NativeDashboardViewController: NSViewController,
                                           URLSessionDataDelegate,
                                           NSTableViewDataSource,
                                           NSTableViewDelegate {

    // Model
    private let api: OwlAPI
    private var groups: [NativeGroup] = []
    private var commands: [OwlCommand] = []
    private var totals: NativeTotals?
    private var itemsById: [String: NativeItem] = [:]
    private var scan = NativeScanState(status: "idle", tasksDone: 0, tasksTotal: 0, threads: nil)
    private var disk: OwlDisk?
    private var reclaimed: Double = 0
    private var fdaGranted = true
    private var section: DashboardSection = .cleanup
    /// What the Cleanup screen is showing. Previously two independent
    /// variables (`selectedGroupId` + `showingSafeRemoval`) whose cross-product
    /// made "a group AND safe-removal" representable but meaningless. As one
    /// enum that state cannot exist.
    private enum CleanupFocus: Equatable {
        case overview
        case group(String)
        case safeRemoval
        case searchResults
    }

    private var focus: CleanupFocus = .overview

    /// Derived reads, so the call sites that only ask "which group?" stay put.
    private var selectedGroupId: String? {
        if case .group(let id) = focus { return id }
        return nil
    }
    private var showingSafeRemoval: Bool {
        focus == .safeRemoval || focus == .searchResults
    }
    private var summaries: [CategorySummary] = []
    private var visibleItems: [NativeItem] = []
    private var checkedItemIds = Set<String>()

    // Delete feedback. The server ack for /api/delete comes back the instant
    // the job is *queued* — the actual file removal (and the SSE update that
    // would otherwise make a row disappear) trails it by however long the
    // disk I/O takes. Without this, a delete of anything past a few items
    // looked like nothing happened: the confirm sheet closed and the row was
    // still sitting right there. `pendingRemovalIds` hides accepted rows the
    // moment the server accepts them, instead of waiting for that round trip.
    private var pendingRemovalIds = Set<String>()
    private var pendingRemovalBytes: Double = 0
    private var pendingRemovalFailures: [(name: String, reason: String)] = []
    private var pendingRemovalFallback: DispatchWorkItem?
    /// While set, `updateSelectionBar()` leaves the "Removed …" banner alone
    /// instead of overwriting it with the ordinary selection count on the
    /// next refresh (which can land within milliseconds, e.g. a queued→
    /// deleting status tick for one of the very items just removed).
    private var completionBannerUntil: Date?

    // Auto-selection against a streaming scan.
    //
    // The SSE `items` event delivers the SAME id repeatedly — names arrive
    // first, then bytes, then files/denied — so "tick it on arrival" would
    // resurrect anything the user had just unticked. `autoSelectApplied` is the
    // decide-once-per-item guard that makes it stream-safe.
    private var autoSelectApplied = Set<String>()
    /// Rows the user ticked themselves. Only these stay ticked when an item
    /// stops being safe, for example because its app was opened.
    private var userChecked = Set<String>()
    /// Per-item vetoes. Unticking one cache must not stop the other twenty
    /// categories still streaming in from pre-selecting.
    private var userUnchecked = Set<String>()
    /// "Clear All" mid-scan means "stop choosing for me". Without this, items
    /// would keep reappearing after the user cleared them and the app would
    /// look possessed.
    private var autoSelectSuspended = false

    /// Cleanup's search and filter state. Never reaches the `owned` tier: those
    /// items are not in this screen's dataset at all, which is what makes
    /// "search only the cleanable things" structurally true rather than a
    /// filter the user can switch off.
    private struct CleanupFilter {
        var query = ""
        var minBytes: Double = 0
        var includeReview = true
        var sort = SortKey.size

        var isActive: Bool {
            !query.isEmpty || minBytes > 0 || !includeReview
        }
    }

    private enum SortKey: Int {
        case size, name, age, project
    }

    private var filter = CleanupFilter()
    private let searchField = NSSearchField()
    private let minSizePopup = NSPopUpButton()
    private let sortPopup = NSPopUpButton()
    private let reviewSwitch = NSSwitch()
    private let filterBar = OwlPanel()
    private var inspectedItemId: String?
    private var lastStatus: OwlStatus?
    /// Rebuilds are coalesced: a live scan emits item batches far faster than
    /// a full nav + grid rebuild is worth doing.
    private var refreshScheduled = false
    private var gridColumns = 0
    private var scanPollTimer: Timer?

    // Event stream
    private var eventSession: URLSession?
    private var eventTask: URLSessionDataTask?
    private var eventBuffer = ""
    /// Set right before a deliberate teardown so the reconnect handler
    /// knows not to fight it. Without this distinction, every `deinit`
    /// would race its own reconnect attempt back into existence.
    private var eventStreamTornDown = false
    private var eventReconnectAttempt = 0

    // Sidebar
    private let navStack = NSStackView()
    private let navScroll = NSScrollView()
    private let reclaimedValue = OwlDesign.text("0 B", font: OwlDesign.Font.metricSmall, color: OwlDesign.Color.safe)
    private let reclaimedCaption = OwlDesign.text("cleaned so far",
                                                  font: OwlDesign.Font.caption,
                                                  color: OwlDesign.Color.inkTertiary)

    // Header
    private let pageTitle = OwlDesign.text("Overview", font: OwlDesign.Font.pageTitle, color: OwlDesign.Color.ink)
    private let pageSubtitle = OwlDesign.text("Starting local scanner…",
                                              font: OwlDesign.Font.body,
                                              color: OwlDesign.Color.inkSecondary)
    private let progressRow = OwlProgressRow()
    private let scanButton = OwlButton("Start Scan", variant: .primary, symbol: "magnifyingglass")
    private let cancelButton = OwlButton("Cancel", variant: .ghost)
    private let backButton = OwlButton("All Categories", variant: .ghost, symbol: "chevron.left")

    // Selection bar
    private let selectionBar = OwlPanel(cornerRadius: OwlDesign.Radius.large)
    private let selectionLabel = OwlDesign.text("Nothing selected",
                                                font: OwlDesign.Font.label,
                                                color: OwlDesign.Color.inkSecondary)
    private let selectAllButton = OwlButton("Select All", variant: .secondary, symbol: "checkmark.circle")
    private let selectSafeButton = OwlButton("Select Safe Items", variant: .secondary, symbol: "checkmark.shield")
    private let includeOpenButton = OwlButton("Include Open Apps", variant: .ghost, symbol: "plus.circle")
    private let clearSelectionButton = OwlButton("Clear All", variant: .ghost)
    private let trashButton = OwlButton("Move to Trash", variant: .secondary, symbol: "trash")
    private let deleteButton = OwlButton("Remove Selected", variant: .danger, symbol: "trash")

    // Content
    private let contentArea = NSView()
    private let overviewScroll = NSScrollView()
    private let overviewStack = NSStackView()
    private let diskPanel = OwlPanel(cornerRadius: OwlDesign.Radius.panel)
    private let diskFree = OwlDesign.text("", font: OwlDesign.Font.metric, color: OwlDesign.Color.ink)
    private let diskCaption = OwlDesign.text("", font: OwlDesign.Font.body, color: OwlDesign.Color.inkSecondary)
    private let diskBar = OwlDiskBar()
    private let cleanSafeButton = OwlButton("Clean Safe Items", variant: .primary, symbol: "sparkles")
    private let suggestionSection = OwlSection(title: "Suggested for you")
    private let securityTile = OwlNavTile(title: "Security", symbol: "checkmark.shield")
    private let quickTile = OwlNavTile(title: "Quick Clean", symbol: "wand.and.stars")
    private let slimTile = OwlNavTile(title: "Slim Apps", symbol: "cpu")
    private let categoriesHeading = OwlDesign.text("Everything found", font: OwlDesign.Font.sectionTitle,
                                                   color: OwlDesign.Color.ink)
    private var home: HomeSummary?
    private var purgeable: Double = 0
    private let detailContainer = NSView()
    private let table = CleanupItemTableView()
    private let tableScroll = NSScrollView()
    private let inspector = OwlPanel(cornerRadius: OwlDesign.Radius.large)
    private let inspectorTitle = OwlDesign.text("Select an item",
                                                font: OwlDesign.Font.sectionTitle,
                                                color: OwlDesign.Color.ink)
    private let inspectorPath = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let inspectorSafety = OwlChip(text: "unknown", tint: OwlDesign.Color.inkTertiary)
    private let inspectorWhy = NSTextField(wrappingLabelWithString: "")
    private let inspectorRegen = NSTextField(wrappingLabelWithString: "")
    private let inspectorError = NSTextField(wrappingLabelWithString: "")
    private let ignoreButton = OwlButton("Never Suggest", variant: .ghost)

    /// Which screen is up, so a change of screen (not a data refresh) is what
    /// plays the entrance animation.
    private var lastPageKey = ""

    // Full Disk Access banner
    private let fdaBanner = OwlPanel(cornerRadius: OwlDesign.Radius.large,
                                     fill: OwlDesign.Color.serious.withAlphaComponent(0.10),
                                     stroke: OwlDesign.Color.serious.withAlphaComponent(0.35))

    // Tool panes, built lazily the first time each one is opened.
    private let paneContainer = NSView()
    private var panes: [DashboardSection: OwlPane] = [:]

    init(port: Int, nativeToken: String) {
        self.api = OwlAPI(port: port, nativeToken: nativeToken)
        super.init(nibName: nil, bundle: nil)
    }

    /// Deep link from the menu bar popover; safe to call before the view loads.
    func show(hash: String) {
        guard let target = DashboardSection(hash: hash) else { return }
        if isViewLoaded {
            select(section: target)
        } else {
            section = target
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        eventStreamTornDown = true
        scanPollTimer?.invalidate()
        eventTask?.cancel()
        eventSession?.invalidateAndCancel()
    }

    override func loadView() {
        let root = DashboardBackgroundView()
        // Forcing dark aqua keeps every stock control (scrollers, checkboxes,
        // the table header, NSAlert) consistent with the painted surfaces.
        root.appearance = NSAppearance(named: .darkAqua)
        view = root
        buildLayout()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        refreshAll()
        rebuildHome()
        connectEvents() // its first event is a full snapshot
    }

    // MARK: Layout

    private func buildLayout() {
        let sidebar = buildSidebar()
        let main = buildMain()

        let divider = NSView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor

        view.addSubview(sidebar)
        view.addSubview(divider)
        view.addSubview(main)

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: view.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: OwlDesign.Metric.sidebarWidth),

            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.topAnchor.constraint(equalTo: view.topAnchor),
            divider.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),

            main.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            main.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            main.topAnchor.constraint(equalTo: view.topAnchor),
            main.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func buildSidebar() -> NSView {
        let sidebar = NSVisualEffectView()
        sidebar.material = .hudWindow
        // Never sample other apps through this surface. With behindWindow,
        // a white window underneath Owl Cleaner turned the sidebar light while
        // its intentionally light labels stayed unchanged and disappeared.
        sidebar.blendingMode = .withinWindow
        sidebar.state = .active
        sidebar.appearance = NSAppearance(named: .darkAqua)
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.wantsLayer = true
        // Translucent enough for the aurora to tint it through the blur.
        sidebar.layer?.backgroundColor = OwlDesign.Color.pageRaised.withAlphaComponent(0.55).cgColor

        // Brand
        let mark = BrandMarkView()

        let brandName = OwlDesign.text("Owl Cleaner", font: OwlDesign.Font.sectionTitle, color: OwlDesign.Color.ink)
        let brand = NSStackView(views: [mark, brandName])
        brand.orientation = .horizontal
        brand.alignment = .centerY
        brand.spacing = OwlDesign.Space.sm
        brand.translatesAutoresizingMaskIntoConstraints = false

        // Category nav
        navStack.orientation = .vertical
        navStack.alignment = .leading
        navStack.spacing = 1
        navStack.translatesAutoresizingMaskIntoConstraints = false

        let navDocument = OwlFlippedView()
        navDocument.translatesAutoresizingMaskIntoConstraints = false
        navDocument.addSubview(navStack)
        NSLayoutConstraint.activate([
            navStack.leadingAnchor.constraint(equalTo: navDocument.leadingAnchor),
            navStack.trailingAnchor.constraint(equalTo: navDocument.trailingAnchor),
            navStack.topAnchor.constraint(equalTo: navDocument.topAnchor),
            navStack.bottomAnchor.constraint(lessThanOrEqualTo: navDocument.bottomAnchor),
        ])

        navScroll.documentView = navDocument
        navScroll.hasVerticalScroller = true
        navScroll.drawsBackground = false
        navScroll.borderType = .noBorder
        navScroll.automaticallyAdjustsContentInsets = false
        navScroll.scrollerStyle = .overlay
        navScroll.verticalScroller = OwlScroller()
        navScroll.translatesAutoresizingMaskIntoConstraints = false

        // Footer
        let footer = OwlPanel(cornerRadius: OwlDesign.Radius.large)
        let footerStack = NSStackView(views: [reclaimedValue, reclaimedCaption])
        footerStack.orientation = .vertical
        footerStack.alignment = .leading
        footerStack.spacing = 1
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(footerStack)
        NSLayoutConstraint.activate([
            footerStack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 12),
            footerStack.trailingAnchor.constraint(lessThanOrEqualTo: footer.trailingAnchor, constant: -12),
            footerStack.topAnchor.constraint(equalTo: footer.topAnchor, constant: 10),
            footerStack.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -10),
        ])

        // The section eyebrows scroll with the rows: at the 620pt minimum
        // height a fixed TOOLS block plus 25 categories does not fit, and a
        // single scrolling source list is the platform-native answer anyway.
        for child in [brand, navScroll, footer] as [NSView] {
            sidebar.addSubview(child)
        }

        let inset: CGFloat = 18
        NSLayoutConstraint.activate([
            mark.widthAnchor.constraint(equalToConstant: 30),
            mark.heightAnchor.constraint(equalToConstant: 30),

            // Leaves the traffic lights their own strip of the full-height sidebar.
            brand.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: OwlDesign.Metric.titlebarInset + 6),
            brand.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: OwlDesign.Space.lg),
            brand.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -inset),

            navScroll.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: OwlDesign.Space.sm),
            navScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: OwlDesign.Space.sm),
            navScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -OwlDesign.Space.sm),
            navScroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -OwlDesign.Space.sm),

            // Against the clip view, not the scroll view: with legacy (always
            // visible) scrollers those differ by the scroller width, and rows
            // pinned to the wider one get their right edge clipped away.
            navDocument.widthAnchor.constraint(equalTo: navScroll.contentView.widthAnchor),

            footer.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: inset),
            footer.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -inset),
            footer.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -inset),
        ])

        return sidebar
    }

    private func buildMain() -> NSView {
        let main = NSView()
        main.translatesAutoresizingMaskIntoConstraints = false

        // Header ------------------------------------------------------------
        scanButton.target = self
        scanButton.action = #selector(startScan)
        cancelButton.target = self
        cancelButton.action = #selector(cancelScan)
        backButton.target = self
        backButton.action = #selector(showOverview)

        let titleRow = NSStackView(views: [pageTitle])
        titleRow.orientation = .horizontal
        titleRow.alignment = .lastBaseline
        titleRow.spacing = OwlDesign.Space.sm

        let headerText = NSStackView(views: [backButton, titleRow, pageSubtitle])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 4

        let headerActions = NSStackView(views: [cancelButton, scanButton])
        headerActions.orientation = .horizontal
        headerActions.alignment = .centerY
        headerActions.spacing = OwlDesign.Space.xs

        // A dedicated spacer, rather than hugging priorities on the stacks:
        // nested NSStackViews report their arranged content's hugging, which
        // is not reliably weaker than the button cluster's.
        let headerSpacer = NSView()
        headerSpacer.translatesAutoresizingMaskIntoConstraints = false
        headerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        headerSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let header = NSStackView(views: [headerText, headerSpacer, headerActions])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = OwlDesign.Space.md
        header.translatesAutoresizingMaskIntoConstraints = false
        headerActions.setContentHuggingPriority(.required, for: .horizontal)
        headerActions.setContentCompressionResistancePriority(.required, for: .horizontal)

        // FDA banner ---------------------------------------------------------
        let fdaText = NSTextField(wrappingLabelWithString:
            "Full Disk Access is off. Some caches and app leftovers stay invisible until you grant it.")
        fdaText.font = OwlDesign.Font.label
        fdaText.textColor = OwlDesign.Color.ink
        fdaText.translatesAutoresizingMaskIntoConstraints = false
        let fdaButton = OwlButton("Open Settings", variant: .secondary)
        fdaButton.target = self
        fdaButton.action = #selector(openFullDiskAccess)
        let fdaIcon = NSImageView()
        fdaIcon.translatesAutoresizingMaskIntoConstraints = false
        fdaIcon.image = OwlDesign.symbolImage("lock.shield", size: 15, weight: .medium)
        fdaIcon.contentTintColor = OwlDesign.Color.serious
        let fdaStack = NSStackView(views: [fdaIcon, fdaText, fdaButton])
        fdaStack.orientation = .horizontal
        fdaStack.alignment = .centerY
        fdaStack.spacing = OwlDesign.Space.sm
        fdaStack.translatesAutoresizingMaskIntoConstraints = false
        fdaBanner.addSubview(fdaStack)
        NSLayoutConstraint.activate([
            fdaStack.leadingAnchor.constraint(equalTo: fdaBanner.leadingAnchor, constant: OwlDesign.Space.sm),
            fdaStack.trailingAnchor.constraint(equalTo: fdaBanner.trailingAnchor, constant: -OwlDesign.Space.sm),
            fdaStack.topAnchor.constraint(equalTo: fdaBanner.topAnchor, constant: OwlDesign.Space.xs),
            fdaStack.bottomAnchor.constraint(equalTo: fdaBanner.bottomAnchor, constant: -OwlDesign.Space.xs),
        ])
        fdaBanner.isHidden = true

        // Selection / action bar ---------------------------------------------
        selectAllButton.target = self
        selectAllButton.action = #selector(selectAllItems)
        selectSafeButton.target = self
        selectSafeButton.action = #selector(selectSafeItems)
        includeOpenButton.target = self
        includeOpenButton.action = #selector(includeOpenApps)
        clearSelectionButton.target = self
        clearSelectionButton.action = #selector(clearSelection)
        trashButton.target = self
        trashButton.action = #selector(trashSelected)
        deleteButton.target = self
        deleteButton.action = #selector(deleteSelected)

        let bulkSpacer = NSView()
        bulkSpacer.translatesAutoresizingMaskIntoConstraints = false
        bulkSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bulkRow = NSStackView(views: [
            selectionLabel, bulkSpacer, selectSafeButton, selectAllButton, clearSelectionButton,
        ])
        bulkRow.orientation = .horizontal
        bulkRow.alignment = .centerY
        bulkRow.spacing = OwlDesign.Space.xs

        let actionSpacer = NSView()
        actionSpacer.translatesAutoresizingMaskIntoConstraints = false
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actionRow = NSStackView(views: [includeOpenButton, actionSpacer, trashButton, deleteButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = OwlDesign.Space.xs

        // Two rows keep every bulk control visible at the minimum window
        // width. The previous seven-control row compressed from both ends,
        // hiding Select All while leaving only the delete buttons readable.
        let selectionStack = NSStackView(views: [bulkRow, actionRow])
        selectionStack.orientation = .vertical
        selectionStack.alignment = .leading
        selectionStack.spacing = OwlDesign.Space.xs
        selectionStack.translatesAutoresizingMaskIntoConstraints = false
        selectionBar.addSubview(selectionStack)
        NSLayoutConstraint.activate([
            selectionStack.leadingAnchor.constraint(equalTo: selectionBar.leadingAnchor, constant: OwlDesign.Space.sm),
            selectionStack.trailingAnchor.constraint(equalTo: selectionBar.trailingAnchor, constant: -OwlDesign.Space.sm),
            selectionStack.topAnchor.constraint(equalTo: selectionBar.topAnchor, constant: OwlDesign.Space.xs),
            selectionStack.bottomAnchor.constraint(equalTo: selectionBar.bottomAnchor, constant: -OwlDesign.Space.xs),
            bulkRow.widthAnchor.constraint(equalTo: selectionStack.widthAnchor),
            actionRow.widthAnchor.constraint(equalTo: selectionStack.widthAnchor),
        ])

        // Content -------------------------------------------------------------
        contentArea.translatesAutoresizingMaskIntoConstraints = false
        buildOverview()
        buildFilterBar()
        buildDetail()
        paneContainer.translatesAutoresizingMaskIntoConstraints = false
        paneContainer.isHidden = true
        for child in [overviewScroll, detailContainer, paneContainer] as [NSView] {
            contentArea.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
                child.topAnchor.constraint(equalTo: contentArea.topAnchor),
                child.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),
            ])
        }

        progressRow.translatesAutoresizingMaskIntoConstraints = false

        // A stack, not raw anchors: the FDA banner and the selection bar are
        // conditional, and a hidden arranged subview collapses its space
        // instead of leaving a hole in the column.
        let column = NSStackView(views: [header, progressRow, fdaBanner, filterBar, selectionBar, contentArea])
        column.orientation = .vertical
        column.alignment = .leading
        column.distribution = .fill
        column.spacing = OwlDesign.Space.sm
        column.setCustomSpacing(OwlDesign.Space.md, after: header)
        column.translatesAutoresizingMaskIntoConstraints = false
        contentArea.setContentHuggingPriority(.init(1), for: .vertical)
        main.addSubview(column)

        let pad = OwlDesign.Space.lg
        var constraints: [NSLayoutConstraint] = [
            column.topAnchor.constraint(equalTo: main.topAnchor, constant: OwlDesign.Metric.titlebarInset),
            column.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: pad),
            column.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: -pad),
            column.bottomAnchor.constraint(equalTo: main.bottomAnchor, constant: -pad),
        ]
        for child in [header, progressRow, fdaBanner, filterBar, selectionBar, contentArea] as [NSView] {
            constraints.append(child.widthAnchor.constraint(equalTo: column.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        return main
    }

    private func buildOverview() {
        overviewStack.orientation = .vertical
        overviewStack.alignment = .leading
        overviewStack.spacing = OwlDesign.Space.xs
        overviewStack.translatesAutoresizingMaskIntoConstraints = false

        // Top half: built once and updated in place. A live scan refreshes
        // several times a second, and rebuilding would eat clicks.
        let diskText = NSStackView(views: [diskFree, diskCaption])
        diskText.orientation = .vertical
        diskText.alignment = .leading
        diskText.spacing = 0
        cleanSafeButton.target = self
        cleanSafeButton.action = #selector(cleanSafeItems)
        diskBar.onSelect = { [weak self] in self?.openDiskSegment($0) }
        for view in [diskText, cleanSafeButton, diskBar] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            diskPanel.addSubview(view)
        }
        let inset = OwlDesign.Space.lg
        NSLayoutConstraint.activate([
            diskText.leadingAnchor.constraint(equalTo: diskPanel.leadingAnchor, constant: inset),
            diskText.topAnchor.constraint(equalTo: diskPanel.topAnchor, constant: OwlDesign.Space.md),
            diskText.trailingAnchor.constraint(lessThanOrEqualTo: cleanSafeButton.leadingAnchor, constant: -OwlDesign.Space.sm),
            cleanSafeButton.trailingAnchor.constraint(equalTo: diskPanel.trailingAnchor, constant: -inset),
            cleanSafeButton.centerYAnchor.constraint(equalTo: diskText.centerYAnchor),
            diskBar.topAnchor.constraint(equalTo: diskText.bottomAnchor, constant: OwlDesign.Space.md),
            diskBar.leadingAnchor.constraint(equalTo: diskPanel.leadingAnchor, constant: inset),
            diskBar.trailingAnchor.constraint(equalTo: diskPanel.trailingAnchor, constant: -inset),
            diskBar.bottomAnchor.constraint(equalTo: diskPanel.bottomAnchor, constant: -inset),
        ])

        securityTile.onClick = { [weak self] in self?.select(section: .security) }
        quickTile.onClick = { [weak self] in self?.select(section: .quickClean) }
        slimTile.onClick = { [weak self] in self?.select(section: .slimApps) }
        let tiles = NSStackView(views: [securityTile, quickTile, slimTile])
        tiles.orientation = .horizontal
        tiles.distribution = .fillEqually
        tiles.spacing = OwlDesign.Space.xs

        let homeStack = NSStackView(views: [diskPanel, suggestionSection, tiles, categoriesHeading, overviewStack])
        homeStack.orientation = .vertical
        homeStack.alignment = .leading
        homeStack.spacing = OwlDesign.Space.md
        homeStack.setCustomSpacing(OwlDesign.Space.lg, after: tiles)
        homeStack.setCustomSpacing(OwlDesign.Space.sm, after: categoriesHeading)
        homeStack.translatesAutoresizingMaskIntoConstraints = false

        let document = OwlFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(homeStack)
        NSLayoutConstraint.activate([
            homeStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            homeStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            homeStack.topAnchor.constraint(equalTo: document.topAnchor),
            homeStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            diskPanel.widthAnchor.constraint(equalTo: homeStack.widthAnchor),
            suggestionSection.widthAnchor.constraint(equalTo: homeStack.widthAnchor),
            tiles.widthAnchor.constraint(equalTo: homeStack.widthAnchor),
            overviewStack.widthAnchor.constraint(equalTo: homeStack.widthAnchor),
        ])

        overviewScroll.documentView = document
        overviewScroll.hasVerticalScroller = true
        overviewScroll.drawsBackground = false
        overviewScroll.borderType = .noBorder
        overviewScroll.scrollerStyle = .overlay
        overviewScroll.verticalScroller = OwlScroller()
        overviewScroll.translatesAutoresizingMaskIntoConstraints = false
        document.widthAnchor.constraint(equalTo: overviewScroll.contentView.widthAnchor).isActive = true
    }

    private func buildFilterBar() {
        searchField.placeholderString = "Search cleanable items"
        searchField.font = OwlDesign.Font.body
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = false
        searchField.target = self
        searchField.action = #selector(filterChanged)
        searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        // Default is "All sizes". A first screen that hides rows by default
        // cannot honestly answer "how much can I reclaim" — the old web UI's
        // 10 MB default was the root of its select-all inconsistency. The size
        // floor is a convenience here, never a safety gate.
        for (title, bytes) in [
            ("All sizes", 0.0),
            ("≥ 1 MB", 1_048_576.0),
            ("≥ 10 MB", 10_485_760.0),
            ("≥ 100 MB", 104_857_600.0),
            ("≥ 1 GB", 1_073_741_824.0),
        ] {
            minSizePopup.addItem(withTitle: title)
            minSizePopup.lastItem?.representedObject = bytes
        }
        minSizePopup.translatesAutoresizingMaskIntoConstraints = false
        minSizePopup.target = self
        minSizePopup.action = #selector(filterChanged)

        for title in ["Largest first", "Name", "Oldest first", "Project"] {
            sortPopup.addItem(withTitle: title)
        }
        sortPopup.translatesAutoresizingMaskIntoConstraints = false
        sortPopup.target = self
        sortPopup.action = #selector(filterChanged)

        reviewSwitch.state = .on
        reviewSwitch.translatesAutoresizingMaskIntoConstraints = false
        reviewSwitch.target = self
        reviewSwitch.action = #selector(filterChanged)
        let reviewLabel = OwlDesign.text("Include items to review",
                                         font: OwlDesign.Font.label,
                                         color: OwlDesign.Color.inkSecondary)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [
            searchField, minSizePopup, sortPopup, spacer, reviewSwitch, reviewLabel,
        ])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.xs
        row.translatesAutoresizingMaskIntoConstraints = false
        filterBar.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: filterBar.leadingAnchor, constant: OwlDesign.Space.sm),
            row.trailingAnchor.constraint(equalTo: filterBar.trailingAnchor, constant: -OwlDesign.Space.sm),
            row.topAnchor.constraint(equalTo: filterBar.topAnchor, constant: OwlDesign.Space.xs),
            row.bottomAnchor.constraint(equalTo: filterBar.bottomAnchor, constant: -OwlDesign.Space.xs),
        ])
    }

    @objc private func filterChanged() {
        filter.query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        filter.minBytes = minSizePopup.selectedItem?.representedObject as? Double ?? 0
        filter.includeReview = reviewSwitch.state == .on
        filter.sort = SortKey(rawValue: sortPopup.indexOfSelectedItem) ?? .size

        // Searching from Overview must show results, not an empty table. An
        // empty query on that screen simply lists everything.
        if focus == .overview, !filter.query.isEmpty { focus = .searchResults }

        rebuildVisibleItems()
        rebuildNav()
        table.reloadData()
        restoreTableSelection()
        updateHeader()
        updateSelectionBar()
        updateMode()
    }

    /// ⌘F from the Edit menu, via the responder chain.
    override func performTextFinderAction(_ sender: Any?) {
        focusSearch()
    }

    @objc private func focusSearch() {
        if section != .cleanup { select(section: .cleanup) }
        if focus == .overview { showAllItems() }
        view.window?.makeFirstResponder(searchField)
    }

    /// Filters belong to the list they were set on. Left active behind the
    /// home screen, they would quietly shrink "clean everything safe".
    private func resetFilters() {
        searchField.stringValue = ""
        minSizePopup.selectItem(at: 0)
        reviewSwitch.state = .on
        filter = CleanupFilter(sort: filter.sort)
    }

    private func buildDetail() {
        detailContainer.translatesAutoresizingMaskIntoConstraints = false

        table.dataSource = self
        table.delegate = self
        table.onToggleFocusedRow = { [weak self] in self?.toggleFocusedRowCheck() }
        table.onSelectAllRows = { [weak self] in self?.selectAllItems() }
        table.onFocusSearch = { [weak self] in self?.focusSearch() }
        table.rowHeight = OwlDesign.Metric.itemRowHeight
        table.backgroundColor = .clear
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = false
        table.style = .plain
        table.headerView = NSTableHeaderView()
        // The stock corner view above the scroller renders as a light notch
        // against the dark table; an empty view leaves the surface unbroken.
        table.cornerView = NSView()

        func column(_ id: String, _ title: String, width: CGFloat, min: CGFloat? = nil, max: CGFloat? = nil) {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            col.minWidth = min ?? width
            col.maxWidth = max ?? width
            table.addTableColumn(col)
        }
        column("check", "", width: 26)
        column("name", "Name", width: 260, min: 160, max: 900)
        column("size", "Size", width: 88)
        column("note", "Note", width: 150, min: 110, max: 300)
        column("age", "Age", width: 62)
        column("status", "Status", width: 88)
        column("path", "Path", width: 320, min: 140, max: 2000)

        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.borderType = .noBorder
        tableScroll.scrollerStyle = .overlay
        tableScroll.verticalScroller = OwlScroller()
        tableScroll.translatesAutoresizingMaskIntoConstraints = false

        let tablePanel = OwlPanel(cornerRadius: OwlDesign.Radius.panel)
        tablePanel.layer?.masksToBounds = true
        tablePanel.addSubview(tableScroll)
        NSLayoutConstraint.activate([
            tableScroll.leadingAnchor.constraint(equalTo: tablePanel.leadingAnchor, constant: 1),
            tableScroll.trailingAnchor.constraint(equalTo: tablePanel.trailingAnchor, constant: -1),
            tableScroll.topAnchor.constraint(equalTo: tablePanel.topAnchor, constant: 1),
            tableScroll.bottomAnchor.constraint(equalTo: tablePanel.bottomAnchor, constant: -1),
        ])

        // Inspector
        for field in [inspectorWhy, inspectorRegen, inspectorError] {
            field.font = OwlDesign.Font.caption
            field.textColor = OwlDesign.Color.inkSecondary
            field.maximumNumberOfLines = 2
            field.translatesAutoresizingMaskIntoConstraints = false
        }
        inspectorError.textColor = OwlDesign.Color.risky

        let titleRow = NSStackView(views: [inspectorTitle, inspectorSafety])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = OwlDesign.Space.xs

        let inspectorStack = NSStackView(views: [
            titleRow, inspectorPath, inspectorWhy, inspectorRegen, inspectorError,
        ])
        inspectorStack.orientation = .vertical
        inspectorStack.alignment = .leading
        inspectorStack.spacing = 3
        inspectorStack.translatesAutoresizingMaskIntoConstraints = false
        inspector.addSubview(inspectorStack)
        ignoreButton.target = self
        ignoreButton.action = #selector(toggleIgnored)
        ignoreButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        inspector.addSubview(ignoreButton)
        NSLayoutConstraint.activate([
            inspectorStack.leadingAnchor.constraint(equalTo: inspector.leadingAnchor, constant: OwlDesign.Space.sm),
            inspectorStack.trailingAnchor.constraint(equalTo: ignoreButton.leadingAnchor, constant: -OwlDesign.Space.sm),
            ignoreButton.trailingAnchor.constraint(equalTo: inspector.trailingAnchor, constant: -OwlDesign.Space.sm),
            ignoreButton.centerYAnchor.constraint(equalTo: inspector.centerYAnchor),
            inspectorStack.topAnchor.constraint(greaterThanOrEqualTo: inspector.topAnchor, constant: OwlDesign.Space.xs),
            inspectorStack.centerYAnchor.constraint(equalTo: inspector.centerYAnchor),
        ])

        detailContainer.addSubview(tablePanel)
        detailContainer.addSubview(inspector)
        NSLayoutConstraint.activate([
            tablePanel.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            tablePanel.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            tablePanel.topAnchor.constraint(equalTo: detailContainer.topAnchor),

            inspector.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            inspector.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            inspector.topAnchor.constraint(equalTo: tablePanel.bottomAnchor, constant: OwlDesign.Space.xs),
            inspector.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),
            // MUST stay a fixed height. tablePanel's height is purely
            // whatever this leaves over, and an NSScrollView has no intrinsic
            // height to push back with — so any slack here (a >= with no cap)
            // lets the inspector grow to fit its content and collapse the
            // table to zero rows. Extra signals go into the five existing
            // lines, never a sixth.
            inspector.heightAnchor.constraint(equalToConstant: 104),
        ])
    }

    // MARK: Data

    private func loadState() {
        api.get("api/state", as: NativeSnapshot.self) { [weak self] result in
            switch result {
            case .success(let snapshot):
                self?.apply(snapshot)
            case .failure(let error):
                self?.pageSubtitle.stringValue = "Could not reach the local scanner: \(error.localizedDescription)"
            }
        }
    }

    private func connectEvents() {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        eventSession = session
        // URLRequest, not a bare URL: the SSE stream needs the token too.
        eventTask = session.dataTask(with: api.request("api/events"))
        eventTask?.resume()
    }

    /// The stream ended — dropped connection, brief network hiccup, server
    /// restart. Without this the dashboard silently stopped receiving every
    /// live update (scan progress, item status, delete completion) for the
    /// rest of the session the moment that happened, with nothing on screen
    /// to say so: a delete could finish for real and the row would just sit
    /// there forever looking untouched.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === eventTask, !eventStreamTornDown else { return }
        eventTask = nil
        eventReconnectAttempt += 1
        // Capped backoff, not a fixed delay: a server that's genuinely down
        // (relaunching, crashed) must not get hammered every second.
        let delay = min(1.0 * Double(eventReconnectAttempt), 10.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.eventStreamTornDown else { return }
            self.connectEvents()
            // A reconnect misses whatever changed while it was down — the
            // stream only pushes deltas, it has no "catch me up" semantics.
            // One full snapshot after reconnecting closes that gap.
            self.loadState()
        }
    }

    private func updateScanPolling(active: Bool) {
        if active {
            guard scanPollTimer == nil else { return }
            scanPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.pollScanState()
            }
            scanPollTimer?.tolerance = 0.5
            pollScanState()
        } else {
            scanPollTimer?.invalidate()
            scanPollTimer = nil
        }
    }

    private func pollScanState() {
        api.get("api/state", as: NativeSnapshot.self) { [weak self] result in
            guard let self, case .success(let snapshot) = result else { return }
            if self.scan.status == "scanning" || snapshot.scan.status != self.scan.status {
                self.apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: NativeSnapshot) {
        groups = snapshot.groups
        itemsById = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.id, $0) })
        scan = snapshot.scan
        disk = snapshot.disk
        reclaimed = snapshot.reclaimed ?? 0
        fdaGranted = snapshot.fda ?? true
        totals = snapshot.totals
        if let list = snapshot.commands, !list.isEmpty { commands = list }
        if snapshot.items.isEmpty { focus = .overview }
        // apply() swaps the whole item map wholesale. Re-deciding every item
        // here would fight the user, but applyAutoSelect is idempotent per
        // item, so a full pass only ever picks up items this session has not
        // decided yet — which is exactly what is needed when the poll beats
        // the SSE stream to the end of a scan.
        reconcileAutoSelect()
        purgeable = OwlQuickCleanPane.purgeableBytes()
        refreshAll()
        if scan.status == "scanning" { rebuildHome() } else { loadHome() }
    }

    private func loadHome() {
        api.get("api/home", as: HomeSummary.self) { [weak self] result in
            guard let self, case .success(let summary) = result else { return }
            self.home = summary
            self.rebuildHome()
            self.rebuildNav()
        }
    }

    /// Coalescing entry point for the event stream. A live scan pushes item
    /// batches many times a second; rebuilding the nav and the card grid at
    /// that rate burns CPU and makes the sidebar flicker.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refreshAll()
        }
    }

    private func refreshAll() {
        pruneSelection()
        pushSpaceReport()
        rebuildSummaries()
        rebuildVisibleItems()
        rebuildNav()
        rebuildOverview()
        updateDiskPanel()
        table.reloadData()
        restoreTableSelection()
        updateHeader()
        updateSelectionBar()
        updateInspector()
        updateMode()
    }

    /// The space report is the one pane that is pushed rather than fetched: its
    /// items are already streaming in on the dashboard's SSE connection.
    private func pushSpaceReport() {
        guard let pane = panes[.spaceReport] as? OwlSpaceReportPane else { return }
        let titles = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.title) })
        let rows = itemsById.values
            .filter(\.isOwned)
            .filter { !["deleted", "gone", "missing"].contains($0.status) }
            .map { item in
                OwlSpaceReportPane.Row(
                    id: item.id,
                    group: item.group,
                    groupTitle: titles[item.group] ?? item.group,
                    name: item.name,
                    display: item.display,
                    bytes: item.bytes,
                    ageDays: item.ageDays,
                    command: item.commandKey.flatMap { key in
                        commands.first { $0.key == key }
                    }
                )
            }
        pane.apply(rows: rows, scanning: scan.status == "scanning")
    }

    private func rebuildSummaries() {
        // Cleanup counts only what Cleanup can act on. Owned items are summed
        // separately so a category can still point at them, and groups that are
        // *entirely* owned (Biggest Files, Personal & Media, Device Backups)
        // drop out of the overview grid altogether rather than showing an
        // all-zero card with a Clean button.
        var byGroup: [String: [NativeItem]] = [:]
        var ownedByGroup: [String: Double] = [:]
        for item in itemsById.values {
            if item.isOwned {
                ownedByGroup[item.group, default: 0] += item.bytes
            } else {
                byGroup[item.group, default: []].append(item)
            }
        }
        summaries = groups.compactMap { group -> CategorySummary? in
            guard let items = byGroup[group.id], !items.isEmpty else { return nil }
            let largest = items.max(by: { $0.bytes < $1.bytes })
            return CategorySummary(
                id: group.id,
                title: group.title,
                bytes: items.reduce(0) { $0 + $1.bytes },
                count: items.count,
                safe: items.filter { $0.safety == "safe" }.reduce(0) { $0 + $1.bytes },
                caution: items.filter { $0.safety != "safe" }.reduce(0) { $0 + $1.bytes },
                owned: ownedByGroup[group.id] ?? 0,
                largest: largest.map { "\($0.projectName ?? $0.name) · \(formatBytes($0.bytes))" }
            )
        }

        // Ranking by size *during* a scan makes rows leapfrog each other every
        // couple of hundred milliseconds, so the list is unclickable while it
        // matters most. Hold the server's canonical order until the scan ends,
        // then rank by what was actually found.
        if scan.status != "scanning" {
            summaries.sort { $0.bytes > $1.bytes }
        }

        // The focused group disappeared (rescan, or everything in it deleted).
        if let selectedGroupId, !summaries.contains(where: { $0.id == selectedGroupId }) {
            focus = .overview
        }
    }

    /// Everything Cleanup is allowed to act on. The `owned` tier is excluded
    /// here, once, so no filter, search or bulk control downstream can reach it.
    private func cleanablePool() -> [NativeItem] {
        // Universal apps are slimmed, not deleted, and have their own screen.
        itemsById.values.filter { !$0.isOwned && $0.deleteMode != "thin" }
    }

    private func matches(_ item: NativeItem) -> Bool {
        if !filter.includeReview && item.safety != "safe" { return false }
        // An item still being measured must not vanish under a size filter.
        if item.bytes < filter.minBytes && item.status != "scanning" { return false }
        guard !filter.query.isEmpty else { return true }
        let q = filter.query.lowercased()
        if item.name.lowercased().contains(q) { return true }
        if item.display.lowercased().contains(q) { return true }
        if item.projectName?.lowercased().contains(q) == true { return true }
        if item.ownerName?.lowercased().contains(q) == true { return true }
        return false
    }

    private func sorted(_ items: [NativeItem]) -> [NativeItem] {
        switch filter.sort {
        case .size: return items.sorted { $0.bytes > $1.bytes }
        case .name:
            return items.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .age:
            // Unknown age sorts last rather than pretending to be brand new.
            return items.sorted { ($0.ageDays ?? -1) > ($1.ageDays ?? -1) }
        case .project:
            // Keeps a project's artifacts contiguous, which is what makes
            // "select this whole project" workable without an outline view.
            return items.sorted {
                let a = $0.projectName ?? ""
                let b = $1.projectName ?? ""
                if a == b { return $0.bytes > $1.bytes }
                return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
            }
        }
    }

    private func rebuildVisibleItems() {
        let pool: [NativeItem]
        switch focus {
        case .safeRemoval:
            // Held-back items stay in the list, unticked and with the reason,
            // so nothing is skipped without saying so.
            pool = cleanablePool().filter { $0.isSafePick || $0.isHeldBack }
        case .searchResults:
            pool = cleanablePool()
        case .group(let id):
            pool = cleanablePool().filter { $0.group == id }
        case .overview:
            pool = []
        }
        visibleItems = sorted(pool.filter(matches).filter { !pendingRemovalIds.contains($0.id) })
    }

    /// Decide once, per item, whether it starts out ticked.
    private func applyAutoSelect(_ item: NativeItem) {
        // We ticked it, so we untick it when it is no longer safe. Forgetting
        // the decision lets it come back once the app is closed.
        if item.isHeldBack, checkedItemIds.contains(item.id), !userChecked.contains(item.id) {
            checkedItemIds.remove(item.id)
            autoSelectApplied.remove(item.id)
        }
        guard !autoSelectSuspended,
              !userUnchecked.contains(item.id),
              !autoSelectApplied.contains(item.id)
        else { return }
        guard item.isSafePick else { return }
        // Decide only once the size is final. Keying this off the global scan
        // status instead was racy: the 2s /api/state poll can consume the
        // scanning->done transition before the SSE `scan` event lands, so the
        // end-of-scan reconciliation never ran and most items were never
        // pre-ticked. `sized` is per item and cannot be missed.
        guard item.sized == true else { return }
        autoSelectApplied.insert(item.id)
        checkedItemIds.insert(item.id)
    }

    /// Idempotent full pass, affordable only at the end of a scan. Catches
    /// items whose autoSelect became true only once their size arrived.
    private func reconcileAutoSelect() {
        for item in itemsById.values { applyAutoSelect(item) }
    }

    private func pruneSelection() {
        checkedItemIds = Set(
            checkedItemIds.filter { id in
                guard let item = itemsById[id], item.canDelete else { return false }
                // A later update can move an item into the report tier; it must
                // not come back on the next auto-select pass either.
                if item.isOwned {
                    autoSelectApplied.insert(id)
                    return false
                }
                return true
            }
        )
    }

    private func rebuildNav() {
        navStack.arrangedSubviews.forEach {
            navStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        addNavHeading("Cleanup")

        let overviewRow = SidebarRowView()
        overviewRow.configure(title: "Overview",
                              trailing: "",
                              tint: OwlDesign.Color.accent,
                              symbol: "square.grid.2x2",
                              dimmed: false)
        overviewRow.setSelected(section == .cleanup && focus == .overview)
        overviewRow.onClick = { [weak self] in self?.showOverview() }
        addNavRow(overviewRow)

        for (title, bytes, symbol, target, open) in [
            ("Safe to Clean", readyBytes(), "checkmark.circle", CleanupFocus.safeRemoval, #selector(showSafeItems)),
            ("All Items", totalCleanable(), "list.bullet", CleanupFocus.searchResults, #selector(showAllItems)),
        ] where !itemsById.isEmpty {
            let row = SidebarRowView()
            row.configure(title: title, trailing: formatBytes(bytes), tint: OwlDesign.Color.inkSecondary,
                          symbol: symbol, dimmed: false)
            row.setSelected(section == .cleanup && focus == target)
            row.onClick = { [weak self] in _ = self?.perform(open) }
            addNavRow(row)
        }

        // Sits under CLEANUP rather than TOOLS: it is scan-derived, not a tool,
        // and TOOLS is already seven rows plus every category in one scroller.
        if ownedBytes() > 0 || section == .spaceReport {
            let reportRow = SidebarRowView()
            reportRow.configure(title: DashboardSection.spaceReport.title,
                                trailing: formatBytes(ownedBytes()),
                                tint: OwlDesign.Color.inkSecondary,
                                symbol: DashboardSection.spaceReport.symbol,
                                dimmed: false)
            reportRow.setSelected(section == .spaceReport)
            reportRow.onClick = { [weak self] in self?.select(section: .spaceReport) }
            addNavRow(reportRow)
        }

        addNavHeading("Tools")
        for tool in DashboardSection.tools {
            let row = SidebarRowView()
            let issues = tool == .security ? home?.security.issues ?? 0 : 0
            row.configure(title: tool.title,
                          trailing: issues > 0 ? "\(issues) to check" : "",
                          tint: OwlDesign.Color.inkSecondary,
                          symbol: tool.symbol,
                          dimmed: false)
            row.setSelected(section == tool)
            row.onClick = { [weak self] in self?.select(section: tool) }
            addNavRow(row)
        }
    }

    private func addNavHeading(_ title: String) {
        let heading = OwlDesign.eyebrow(title)
        let holder = NSView()
        holder.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(heading)
        NSLayoutConstraint.activate([
            heading.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 12),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor),
            heading.topAnchor.constraint(equalTo: holder.topAnchor, constant: OwlDesign.Space.sm),
            heading.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -4),
        ])
        navStack.addArrangedSubview(holder)
        holder.widthAnchor.constraint(equalTo: navStack.widthAnchor).isActive = true
    }

    private func addNavRow(_ row: SidebarRowView) {
        navStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: navStack.widthAnchor).isActive = true
    }

    /// Cards are laid out as a grid of equal-width columns. A card needs about
    /// 330pt before the title and the size collide, so the column count comes
    /// from the available width rather than a fixed breakpoint.
    private func columnCount(for width: CGFloat) -> Int {
        guard width > 0 else { return 1 }
        return max(1, min(3, Int(width / 330)))
    }

    private func rebuildOverview() {
        overviewStack.arrangedSubviews.forEach {
            overviewStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        let columns = max(gridColumns, 1)
        var pending: [NSView] = []

        func flushRow() {
            guard !pending.isEmpty else { return }
            // The last row is padded with invisible spacers so three cards and
            // one card end up the same width instead of stretching to fill.
            while pending.count < columns {
                let filler = NSView()
                filler.translatesAutoresizingMaskIntoConstraints = false
                pending.append(filler)
            }
            let row = NSStackView(views: pending)
            row.orientation = .horizontal
            row.alignment = .top
            row.distribution = .fillEqually
            row.spacing = OwlDesign.Space.xs
            row.translatesAutoresizingMaskIntoConstraints = false
            overviewStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: overviewStack.widthAnchor).isActive = true
            pending = []
        }

        for summary in summaries {
            let card = CategoryCardView()
            card.configure(summary,
                           isSelected: false,
                           compact: columns > 1,
                           measuring: scan.status == "scanning")
            card.onClick = { [weak self] in
                if summary.id == "universal" { self?.select(section: .slimApps) } else { self?.select(groupId: summary.id) }
            }
            pending.append(card)
            if pending.count == columns { flushRow() }
        }
        flushRow()
    }

    // MARK: Home

    private func updateDiskPanel() {
        guard let disk, disk.total > 0 else {
            diskFree.stringValue = "Reading disk…"
            diskCaption.stringValue = ""
            cleanSafeButton.isHidden = true
            return
        }
        diskFree.stringValue = "\(formatBytes(disk.free)) free"
        diskCaption.stringValue = "of \(formatBytes(disk.total)) on this Mac"
        // Same figure as the button and the sidebar. Safe-by-nature items that
        // are held back right now (open apps, the Trash) count as review.
        let safe = readyBytes(), review = totalCleanable() - readyBytes()
        // Purgeable space can overlap caches we also found; never let the
        // parts add up to more than what is actually in use.
        let used = max(0, disk.total - disk.free)
        let removable = min(purgeable, max(0, used - safe - review))
        let scanned = !itemsById.isEmpty
        var parts: [OwlDiskBar.Segment] = [
            .init(id: "used", title: scanned ? "Everything else" : "Used", bytes: max(0, used - safe - review - removable),
                  color: OwlDesign.Color.other, clickable: scanned, hint: "Large files of yours that are worth a look"),
        ]
        if scanned {
            parts.append(.init(id: "safe", title: "Safe to clean", bytes: safe, color: OwlDesign.Color.safe,
                               hint: "Comes back by itself when needed"))
            parts.append(.init(id: "review", title: "Review first", bytes: review, color: OwlDesign.Color.caution,
                               hint: "Your call, item by item"))
        }
        if removable > 0 {
            parts.append(.init(id: "purgeable", title: "macOS can remove", bytes: removable, color: OwlDesign.Color.category4,
                               hint: "macOS frees this by itself when space runs low"))
        }
        parts.append(.init(id: "free", title: "Free", bytes: disk.free, color: NSColor.white.withAlphaComponent(0.14),
                           clickable: false))
        diskBar.configure(parts)
        cleanSafeButton.isHidden = readyBytes() <= 0 || scan.status == "scanning"
        cleanSafeButton.title = "Clean Safe Items · \(formatBytes(readyBytes()))"
    }

    private func openDiskSegment(_ id: String) {
        switch id {
        case "safe": showSafeItems()
        case "review": showAllItems()
        case "purgeable": select(section: .quickClean)
        case "used": select(section: .spaceReport)
        default: break
        }
    }

    private func rebuildHome() {
        let scanning = scan.status == "scanning"
        suggestionSection.clear()
        if scanning {
            suggestionSection.add(OwlEmptyNote(symbol: "magnifyingglass", text: "Suggestions appear when the scan finishes."))
        } else if itemsById.isEmpty {
            suggestionSection.add(OwlEmptyNote(symbol: "magnifyingglass",
                                               text: "Scan this Mac to see what's worth cleaning. Nothing is removed until you say so."))
        } else if let list = home?.suggestions, !list.isEmpty {
            for suggestion in list { suggestionSection.add(suggestionRow(suggestion)) }
        } else if home != nil {
            suggestionSection.add(OwlEmptyNote(symbol: "checkmark", text: "Nothing big to clean right now.", tint: OwlDesign.Color.safe))
        }
        if !scanning, let growth = home?.growth, !growth.grew.isEmpty, !itemsById.isEmpty {
            let titles = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.title) })
            let days = Int((Date().timeIntervalSince1970 - growth.since / 1000) / 86_400)
            let when = days < 1 ? "earlier today" : days == 1 ? "yesterday" : "\(days) days ago"
            let what = growth.grew.prefix(3).map { "\(titles[$0.group] ?? $0.group) +\(formatBytes($0.bytes))" }
            suggestionSection.add(OwlFindingRow(title: "Growing since your last scan (\(when))",
                                                detail: what.joined(separator: ", "),
                                                symbol: "chart.line.uptrend.xyaxis", tint: OwlDesign.Color.category6))
        }

        if let security = home?.security {
            if !security.checked {
                securityTile.set("Checking…", tint: OwlDesign.Color.accent)
            } else if security.issues == 0 {
                securityTile.set("Nothing to fix", tint: OwlDesign.Color.safe)
            } else {
                securityTile.set("\(security.issues) thing\(security.issues == 1 ? "" : "s") to check", tint: OwlDesign.Color.caution)
            }
        } else {
            securityTile.set("Protections and startup items", tint: OwlDesign.Color.accent)
        }
        quickTile.set("Flush DNS, snapshots, fixes", tint: OwlDesign.Color.category4)
        let slim = home?.slimmable ?? 0
        slimTile.set(itemsById.isEmpty ? "Scan to find apps" : slim == 0 ? "Nothing to slim" : "\(slim) app\(slim == 1 ? "" : "s") can slim",
                     tint: OwlDesign.Color.category2)
        categoriesHeading.isHidden = summaries.isEmpty
    }

    private func suggestionRow(_ s: HomeSummary.Suggestion) -> NSView {
        let hide = OwlActionButton.make("Hide", variant: .ghost) { [weak self] _ in
            self?.api.action("api/suggestions/hide", body: ["id": s.id]) { _, _ in self?.loadHome() }
        }
        hide.toolTip = "Don't suggest this again. Undo it in Settings."
        var buttons: [NSView] = [hide]
        switch s.action {
        case "clean":
            buttons.append(OwlActionButton.make("Show", variant: .ghost) { [weak self] _ in self?.select(groupId: s.group) })
            buttons.append(OwlActionButton.make("Clean") { [weak self] _ in
                guard let self else { return }
                // The list may be a few seconds old; only take what is still safe.
                self.confirmDelete(mode: "trash", items: s.itemIds.compactMap { self.itemsById[$0] }.filter(\.isSafePick))
            })
        case "slim":
            buttons.append(OwlActionButton.make("Review") { [weak self] _ in self?.select(section: .slimApps) })
        default:
            buttons.append(OwlActionButton.make("Review") { [weak self] _ in self?.select(groupId: s.group) })
        }
        return OwlListRow(title: s.title, subtitle: s.reason, value: formatBytes(s.bytes),
                          symbol: OwlDesign.categorySymbol(for: s.group),
                          tint: OwlDesign.categoryColor(for: s.group), accessories: buttons)
    }

    /// Cards cascade in row by row when the overview comes on screen.
    private func staggerOverviewCards() {
        var index = 0
        for row in overviewStack.arrangedSubviews {
            for card in (row as? NSStackView)?.arrangedSubviews ?? [] where card is CategoryCardView {
                OwlDesign.Motion.reveal(card, delay: min(Double(index) * 0.035, 0.5), distance: 16)
                index += 1
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let columns = columnCount(for: overviewScroll.contentView.bounds.width)
        guard columns != gridColumns else { return }
        gridColumns = columns
        rebuildOverview()
    }

    // The headline figures come from the server (server.js `totals()`), which
    // is the single definition of "reclaimable". This used to be a local sum
    // over *every* item — risky and display-only included — so the ring
    // advertised iPhone backups and Photos libraries as reclaimable and
    // promised a number the user could never reach.
    private func reclaimBytes() -> Double { totals?.reclaim ?? 0 }
    private func reviewBytes() -> Double { totals?.cost ?? 0 }
    private func ownedBytes() -> Double { totals?.owned ?? 0 }

    /// What one press of the primary button actually frees right now.
    /// Summed from the server's own per-item flag rather than its totals, which
    /// only arrive with a full snapshot and go stale when an app opens.
    private func readyBytes() -> Double {
        itemsById.values.filter(\.isSafePick).reduce(0) { $0 + $1.bytes }
    }

    /// Everything the app is willing to delete at all — the ring's arc, never
    /// its number, because it must not shrink as the scan resolves.
    private func totalCleanable() -> Double { reclaimBytes() + reviewBytes() }

    private func checkedItems() -> [NativeItem] {
        checkedItemIds.compactMap { itemsById[$0] }
    }

    /// Exactly what the user can see, never a superset.
    ///
    /// The web dashboard deliberately had its group checkbox ignore the active
    /// filters "so the checkbox reflects what would be deleted" — which is
    /// precisely the surprise. A Select All that ticks rows the user cannot see
    /// is the one thing a cleaner must never do, so the scope is the filtered
    /// set and the button's label carries the count as disclosure.
    private func bulkSelectionScope() -> [NativeItem] {
        focus == .overview ? cleanablePool() : visibleItems
    }

    /// Checked items the current filters are hiding. Stated in the selection
    /// bar and again in the delete confirmation — filters never silently
    /// deselect, so the alert must never under-report.
    private func hiddenCheckedCount() -> Int {
        checkedItems().filter { !matches($0) || $0.isOwned }.count
    }

    // MARK: View state

    private func updateHeader() {
        let scanning = scan.status == "scanning"

        if section != .cleanup {
            pageTitle.stringValue = section.title
            pageSubtitle.stringValue = section.subtitle
        } else if focus == .searchResults {
            let bytes = visibleItems.reduce(0) { $0 + $1.bytes }
            let categoryCount = Set(visibleItems.map(\.group)).count
            pageTitle.stringValue = filter.query.isEmpty ? "All Items" : "Search: “\(filter.query)”"
            pageSubtitle.stringValue = visibleItems.isEmpty
                ? "No cleanable items match. The space report is searched separately."
                : "\(visibleItems.count) items · \(formatBytes(bytes)) across \(categoryCount) categories"
        } else if showingSafeRemoval {
            let safe = visibleItems.filter(\.isSafePick)
            let held = visibleItems.count - safe.count
            pageTitle.stringValue = "Safe to Clean"
            pageSubtitle.stringValue = "\(safe.count) items · \(formatBytes(safe.reduce(0) { $0 + $1.bytes }))"
                + (held > 0 ? " · \(held) held back, see Note" : "")
        } else if let selectedGroupId, let summary = summaries.first(where: { $0.id == selectedGroupId }) {
            pageTitle.stringValue = summary.title
            // Sizes stream in after the item names do, so a mid-scan category
            // reads "0 B · 0% safe" — true, useless, and alarming.
            if scanning && summary.bytes == 0 {
                pageSubtitle.stringValue = "\(summary.count) items · measuring…"
            } else {
                let safeShare = summary.bytes > 0 ? Int((summary.safe / summary.bytes) * 100) : 0
                pageSubtitle.stringValue = "\(summary.count) items · \(formatBytes(summary.bytes)) · \(safeShare)% safe to remove"
            }
        } else {
            pageTitle.stringValue = "Overview"
            if itemsById.isEmpty {
                pageSubtitle.stringValue = scanning
                    ? "Looking through caches, build folders and leftovers…"
                    : "Run a scan to see what is using this Mac's disk."
            } else if scanning {
                pageSubtitle.stringValue = "\(summaries.count) categories · \(itemsById.count) items so far · \(formatBytes(reclaimBytes())) measured"
            } else {
                var parts = ["\(summaries.count) categories",
                             "\(formatBytes(readyBytes())) safe to clean"]
                let review = totalCleanable() - readyBytes()
                if review > 0 { parts.append("\(formatBytes(review)) to review") }
                if ownedBytes() > 0 { parts.append("\(formatBytes(ownedBytes())) in files you own") }
                pageSubtitle.stringValue = parts.joined(separator: " · ")
            }
        }

        scanButton.title = scanning ? "Scanning…" : (itemsById.isEmpty ? "Start Scan" : "Rescan")
        scanButton.isEnabled = !scanning
        cancelButton.isHidden = !scanning
        backButton.isHidden = !(section == .cleanup && focus != .overview)

        let fraction: Double
        if scan.tasksTotal > 0 {
            fraction = Double(scan.tasksDone) / Double(scan.tasksTotal)
        } else {
            fraction = scan.status == "done" ? 1 : 0
        }
        progressRow.scanning = scanning
        progressRow.fraction = CGFloat(fraction)
        if scanning {
            // The task count is zero until the walker has enumerated its work;
            // "Scanning 0 of 0 locations" is worse than saying nothing yet.
            progressRow.label = scan.tasksTotal > 0
                ? "Scanning \(scan.tasksDone) of \(scan.tasksTotal) locations"
                : "Starting scan…"
        } else {
            switch scan.status {
            case "done": progressRow.label = "Scan complete"
            case "cancelled": progressRow.label = "Scan cancelled"
            case "idle": progressRow.label = "Ready"
            default: progressRow.label = "Scanner \(scan.status)"
            }
        }
        if let disk {
            progressRow.detail = "\(formatBytes(disk.free)) free of \(formatBytes(disk.total))"
        } else {
            progressRow.detail = ""
        }
        updateScanPolling(active: scanning)

        reclaimedValue.stringValue = formatBytes(reclaimed)
    }

    private func updateSelectionBar() {
        // A "Removed · freed …" banner is showing — let it finish its run
        // rather than getting clobbered by the next routine refresh.
        if let until = completionBannerUntil {
            if Date() < until { return }
            completionBannerUntil = nil
        }
        let checked = checkedItems()
        let deletable = checked.filter(\.canDelete)
        let bytes = deletable.reduce(0) { $0 + $1.bytes }

        let scope = bulkSelectionScope()
        let safeAvailable = scope.filter(\.isSafePick)
        let openApps = scope.filter { $0.isHeldBack && $0.blockedByRunningApp && !checkedItemIds.contains($0.id) }
        let hidden = hiddenCheckedCount()

        if deletable.isEmpty {
            if autoSelectSuspended && scan.status == "scanning" {
                selectionLabel.stringValue = "Nothing selected · auto-selection off for this scan"
            } else {
                selectionLabel.stringValue = safeAvailable.isEmpty
                    ? "Nothing selected"
                    : "\(safeAvailable.count) safe item\(safeAvailable.count == 1 ? "" : "s") available"
            }
            selectionLabel.textColor = OwlDesign.Color.inkTertiary
        } else {
            let running = deletable.filter(\.blockedByRunningApp).count
            var text = "\(deletable.count) selected · \(formatBytes(bytes))"
            if running > 0 { text += " · \(running) in use" }
            // Filters never deselect, so anything hidden must be said out loud.
            if hidden > 0 { text += " · \(hidden) hidden by filters" }
            selectionLabel.stringValue = text
            selectionLabel.textColor = (running > 0 || hidden > 0)
                ? OwlDesign.Color.caution
                : OwlDesign.Color.ink
        }

        // The count in the label is the disclosure that Select All is scoped.
        selectAllButton.title = filter.isActive
            ? "Select All \(scope.filter { $0.canDelete && !$0.excludedFromBulk }.count) Shown"
            : "Select All"
        selectAllButton.isEnabled = scope.contains { $0.canDelete && !$0.excludedFromBulk }
        let safeIds = Set(safeAvailable.map(\.id))
        let alreadySafe = !safeIds.isEmpty && checkedItemIds.intersection(scope.map(\.id)) == safeIds
        selectSafeButton.title = alreadySafe ? "Safe Items Selected"
            : "Select Safe · \(formatBytes(safeAvailable.reduce(0) { $0 + $1.bytes }))"
        selectSafeButton.isEnabled = !safeAvailable.isEmpty && !alreadySafe
        includeOpenButton.isHidden = openApps.isEmpty
        includeOpenButton.title = "Include \(openApps.count) from Open Apps · \(formatBytes(openApps.reduce(0) { $0 + $1.bytes }))"
        clearSelectionButton.isEnabled = !checkedItemIds.isEmpty
        trashButton.isEnabled = !deletable.isEmpty
        deleteButton.isEnabled = !deletable.isEmpty
    }

    private func updateInspector() {
        guard let id = inspectedItemId, let item = itemsById[id] else {
            inspectorTitle.stringValue = visibleItems.isEmpty ? "No item selected" : "Select a row"
            inspectorPath.stringValue = ""
            inspectorWhy.stringValue = "The inspector explains why an item is cleanable and how it comes back."
            inspectorRegen.stringValue = ""
            inspectorError.stringValue = ""
            inspectorSafety.isHidden = true
            ignoreButton.isHidden = true
            collapseEmptyInspectorLines()
            return
        }

        inspectorSafety.isHidden = false
        ignoreButton.isHidden = item.isOwned
        ignoreButton.title = item.ignored == true ? "Suggest Again" : "Never Suggest"
        inspectorTitle.stringValue = item.projectName ?? item.name
        // User-facing language, not the wire taxonomy.
        let chip = item.safety == "safe" ? "REGENERATES" : "CHECK FIRST"
        inspectorSafety.configure(text: chip, tint: OwlDesign.Color.safety(item.safety))

        // Staleness rides along with the path — it is the fact that settles
        // most by-hand decisions in the cost tier.
        if let age = item.ageDays, let text = formatAge(age) {
            inspectorPath.stringValue = "\(item.display)  ·  untouched \(text)"
        } else {
            inspectorPath.stringValue = item.display
        }

        inspectorWhy.stringValue = (item.why?.isEmpty == false) ? "Why: \(item.why!)" : ""

        // A number beats prose: "re-download 1.2 GB" is what the user weighs.
        if let bytes = item.regenBytes, bytes > 0 {
            inspectorRegen.stringValue = "Comes back: re-downloads about \(formatBytes(bytes))"
        } else if item.regenKind == "rebuild" {
            inspectorRegen.stringValue = (item.regen?.isEmpty == false)
                ? "Comes back: \(item.regen!)"
                : "Comes back: rebuilt locally, nothing to download"
        } else if item.regenKind == "free" {
            inspectorRegen.stringValue = "Comes back: nothing comes back — this is the final delete"
        } else {
            inspectorRegen.stringValue = (item.regen?.isEmpty == false) ? "Comes back: \(item.regen!)" : ""
        }

        // One attention line, by priority — a real failure outranks advice.
        if let error = item.error, !error.isEmpty {
            inspectorError.stringValue = "Error: \(error)"
            inspectorError.textColor = OwlDesign.Color.risky
        } else if item.blockedByRunningApp {
            let name = item.ownerName ?? "the owning app"
            inspectorError.stringValue = item.mustQuitFirst
                ? "Quit \(name) first — removing this while it runs corrupts its state, so the delete is refused until it exits."
                : "\(name) is running. Usually harmless for a cache, but quitting first is safer, so this is left unticked."
            inspectorError.textColor = OwlDesign.Color.serious
        } else if item.isOwned {
            inspectorError.stringValue = "Owl Cleaner reports this location but never deletes it."
            inspectorError.textColor = OwlDesign.Color.inkTertiary
        } else {
            inspectorError.stringValue = ""
        }
        collapseEmptyInspectorLines()
    }

    /// Empty lines are hidden, not blank: the stack collapses them so a short
    /// explanation stays vertically centred instead of floating at the top.
    private func collapseEmptyInspectorLines() {
        for field in [inspectorPath, inspectorWhy, inspectorRegen, inspectorError] {
            field.isHidden = field.stringValue.isEmpty
        }
    }

    private func updateMode() {
        let scanning = scan.status == "scanning"
        let cleanup = section == .cleanup
        // The space report is scan-derived too, so it keeps the progress row
        // and the Rescan button — but never the selection bar.
        let scanDerived = section.isScanDerived
        let showDetail = cleanup && focus != .overview
        let showOverview = cleanup && focus == .overview

        let pageKey: String
        switch (section, focus) {
        case (.cleanup, .overview): pageKey = "overview"
        case (.cleanup, .group(let id)): pageKey = "group:\(id)"
        case (.cleanup, let other): pageKey = "cleanup:\(other)"
        default: pageKey = "pane:\(section)"
        }
        let pageChanged = pageKey != lastPageKey
        lastPageKey = pageKey

        overviewScroll.isHidden = !showOverview
        detailContainer.isHidden = !showDetail
        paneContainer.isHidden = cleanup
        progressRow.isHidden = !(scanDerived && scanning)
        scanButton.isHidden = !scanDerived
        if !scanDerived { cancelButton.isHidden = true }
        fdaBanner.isHidden = fdaGranted || !scanDerived
        // Selection and cleaning are exclusive to Cleanup. The report has no
        // checkboxes at all, so it must never show these controls.
        selectionBar.isHidden = !showDetail
        filterBar.isHidden = !showDetail

        if pageChanged {
            // Panes cascade their own sections; Cleanup screens move as one.
            if cleanup { OwlDesign.Motion.reveal(contentArea) } else { panes[section]?.animateIn() }
            OwlDesign.Motion.reveal(pageTitle, distance: 6)
            if showOverview { staggerOverviewCards() }
        }

    }

    private func restoreTableSelection() {
        guard let inspectedItemId,
              let row = visibleItems.firstIndex(where: { $0.id == inspectedItemId }) else {
            table.deselectAll(nil)
            return
        }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    // MARK: Actions

    /// Switches the workspace between cleanup and a tool pane. Panes are built
    /// on first use so opening the app does not pay for seven screens.
    private func select(section target: DashboardSection) {
        section = target
        if target == .cleanup {
            focus = .overview
            resetFilters()
            rebuildVisibleItems()
        }
        if target != .cleanup {
            let pane = panes[target] ?? makePane(target)
            for (key, view) in panes { view.isHidden = key != target }
            pane.didAppear()
            if let status = lastStatus { pane.apply(status: status) }
            // Its rows are pushed on data changes, and a finished scan has none.
            if target == .spaceReport { pushSpaceReport() }
        }
        rebuildNav()
        updateHeader()
        updateSelectionBar()
        updateMode()
    }

    private func makePane(_ target: DashboardSection) -> OwlPane {
        let pane: OwlPane
        switch target {
        case .security: pane = OwlSecurityPane(api: api)
        case .quickClean: pane = OwlQuickCleanPane(api: api)
        case .slimApps: pane = OwlSlimPane(api: api)
        case .memory: pane = OwlMemoryPane(api: api)
        case .battery: pane = OwlBatteryPane(api: api)
        case .status: pane = OwlStatusPane(api: api)
        case .performance: pane = OwlPerformancePane(api: api)
        case .uninstaller: pane = OwlUninstallerPane(api: api)
        case .history: pane = OwlHistoryPane(api: api)
        case .settings: pane = OwlSettingsPane(api: api)
        case .spaceReport:
            pane = OwlSpaceReportPane(api: api) { [weak self] id in
                self?.api.post("api/reveal", body: ["id": id])
            }
        case .cleanup: pane = OwlPane(api: api)
        }
        panes[target] = pane
        paneContainer.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
            pane.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            pane.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),
        ])
        return pane
    }

    private func select(groupId: String) {
        section = .cleanup
        focus = .group(groupId)
        inspectedItemId = nil
        rebuildVisibleItems()
        rebuildNav()
        table.reloadData()
        table.scrollRowToVisible(0)
        updateHeader()
        updateSelectionBar()
        updateInspector()
        updateMode()
    }

    @objc private func showSafeItems() { showList(.safeRemoval) }
    @objc private func showAllItems() { showList(.searchResults) }

    private func showList(_ target: CleanupFocus) {
        resetFilters()
        section = .cleanup
        focus = target
        inspectedItemId = nil
        rebuildVisibleItems()
        rebuildNav()
        table.reloadData()
        if !visibleItems.isEmpty { table.scrollRowToVisible(0) }
        updateHeader()
        updateSelectionBar()
        updateInspector()
        updateMode()
    }

    /// The home screen's one button: show the safe list, ticked, and ask.
    @objc private func cleanSafeItems() {
        selectSafeItems()
        confirmDelete(mode: "trash")
    }

    @objc private func includeOpenApps() {
        // Ticking only selects them. The confirmation lists the apps and asks
        // which ones to quit.
        let ids = bulkSelectionScope().filter { $0.isHeldBack && $0.blockedByRunningApp }.map(\.id)
        checkedItemIds.formUnion(ids)
        userChecked.formUnion(ids)
        userUnchecked.subtract(ids)
        table.reloadData()
        restoreTableSelection()
        updateSelectionBar()
    }

    @objc private func toggleIgnored() {
        guard let id = inspectedItemId, let item = itemsById[id] else { return }
        let ignore = item.ignored != true
        ignoreButton.isEnabled = false
        api.action("api/ignore", body: ["id": id, "ignored": ignore]) { [weak self] error, _ in
            guard let self else { return }
            self.ignoreButton.isEnabled = true
            if let error { self.presentDeleteError(error, title: "Couldn't save that"); return }
            if ignore { self.checkedItemIds.remove(id) }
            self.updateSelectionBar()
            self.loadHome()
        }
    }

    @objc private func showOverview() {
        resetFilters()
        section = .cleanup
        focus = .overview
        inspectedItemId = nil
        rebuildVisibleItems()
        rebuildNav()
        table.reloadData()
        updateHeader()
        updateSelectionBar()
        updateInspector()
        updateMode()
    }

    @objc private func startScan() {
        scan = NativeScanState(status: "scanning", tasksDone: 0, tasksTotal: 0, threads: scan.threads)
        itemsById.removeAll()
        focus = .overview
        checkedItemIds.removeAll()
        userChecked.removeAll()
        // Session boundary for auto-selection.
        autoSelectApplied.removeAll()
        userUnchecked.removeAll()
        autoSelectSuspended = false
        inspectedItemId = nil
        home = nil
        totals = nil
        refreshAll()
        rebuildHome()
        api.post("api/scan/start")
    }

    @objc private func cancelScan() {
        api.post("api/scan/cancel")
    }

    /// Selects exactly the safe set of what is on screen: safe rows on,
    /// everything else off. From the home screen that is the whole scan.
    @objc private func selectSafeItems() {
        if focus == .overview { showSafeItems(); checkedItemIds.removeAll() }
        let scope = bulkSelectionScope()
        let safe = scope.filter(\.isSafePick).map(\.id)
        checkedItemIds.subtract(scope.map(\.id))
        userChecked.subtract(scope.map(\.id))
        checkedItemIds.formUnion(safe)
        userUnchecked.subtract(safe)
        autoSelectApplied.formUnion(safe)
        autoSelectSuspended = false
        table.reloadData()
        restoreTableSelection()
        updateSelectionBar()
        updateMode()
    }

    @objc private func selectAllItems() {
        let ids = bulkSelectionScope().filter { $0.canDelete && !$0.excludedFromBulk }.map(\.id)
        checkedItemIds.formUnion(ids)
        userChecked.formUnion(ids)
        table.reloadData()
        restoreTableSelection()
        updateSelectionBar()
        updateMode()
    }

    @objc private func clearSelection() {
        checkedItemIds.removeAll()
        userChecked.removeAll()
        // An explicit "none of this" outranks anything still streaming in.
        autoSelectSuspended = true
        table.reloadData()
        restoreTableSelection()
        updateSelectionBar()
        updateMode()
    }

    @objc private func openFullDiskAccess() {
        api.post("api/settings/fda")
    }

    @objc private func trashSelected() {
        confirmDelete(mode: "trash")
    }

    @objc private func deleteSelected() {
        confirmDelete(mode: "rm")
    }

    /// `items` cleans a specific set, such as one suggestion, and leaves the
    /// user's own ticks alone.
    private func confirmDelete(mode: String, items chosenItems: [NativeItem]? = nil) {
        let items = (chosenItems ?? checkedItems()).filter(\.canDelete)
        guard !items.isEmpty else { return }
        // Risky items cannot reach this screen any more, but a stale client
        // could still hold the Trash, whose delete really is irreversible.
        let trashItems = items.filter { $0.permanentOnly == true }
        let running = items.filter(\.blockedByRunningApp)
        let hidden = chosenItems == nil ? items.filter { !matches($0) } : []
        let permanent = mode != "trash"

        // Skipped unless the user ticks the app that owns them.
        let byApp: [String: [NativeItem]] = Dictionary(grouping: running) { item in
            item.ownerRunningPath ?? ("name:" + (item.ownerName ?? ""))
        }
        var apps: [RunningAppChoice] = byApp.values.map { group in
            let total: Double = group.reduce(0) { $0 + $1.bytes }
            return RunningApps.choice(path: group[0].ownerRunningPath,
                                      fallbackName: group[0].ownerName ?? "Another app",
                                      itemIds: group.map { $0.id },
                                      bytes: total)
        }
        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let runningIds = Set(running.map(\.id))
        var tickedPaths: Set<String> = []
        func included() -> [NativeItem] {
            let opened = Set(apps.filter { tickedPaths.contains($0.path) }.flatMap(\.itemIds))
            return items.filter { !runningIds.contains($0.id) || opened.contains($0.id) }
        }

        var notes: [OwlConfirmSheet.Note] = []
        if !running.isEmpty {
            notes.append(.init(symbol: "exclamationmark.triangle.fill", tint: OwlDesign.Color.serious,
                               text: "\(running.count) item\(running.count == 1 ? " belongs" : "s belong") to apps that are open, so \(running.count == 1 ? "it" : "they") will be skipped. Tick an app to quit it, clean, then reopen it. Nothing is force-quit."))
        }
        if !trashItems.isEmpty {
            notes.append(.init(symbol: "trash.slash.fill", tint: OwlDesign.Color.risky,
                               text: "This includes emptying the Trash, which cannot be undone."))
        }
        // Filters never deselect, so the last honest moment must say what is
        // in the delete set but out of sight.
        if !hidden.isEmpty {
            notes.append(.init(symbol: "eye.slash.fill", tint: OwlDesign.Color.caution,
                               text: "\(hidden.count) of these are not currently visible (hidden by your filters)."))
        }
        if let redownload = totalRedownload(items), redownload > 0 {
            notes.append(.init(symbol: "arrow.down.circle.fill", tint: OwlDesign.Color.accent,
                               text: "About \(formatBytes(redownload)) of this will be re-downloaded the next time you build or install."))
        }

        // You could not previously see WHAT you were about to permanently rm —
        // only a count and a byte total. This is the list.
        let sorted = items.sorted { $0.bytes > $1.bytes }
        var appNames: [String: RunningAppChoice] = [:]
        for app in apps { for id in app.itemIds { appNames[id] = app } }
        let rows = sorted.prefix(200).map { item -> OwlConfirmSheet.Row in
            var (note, noteTint) = noteFor(item)
            if let app = appNames[item.id] {
                note = app.canQuit ? "only if \(app.name) is ticked" : "skipped, \(app.name) is open"
                noteTint = OwlDesign.Color.serious
            }
            return OwlConfirmSheet.Row(symbol: OwlDesign.categorySymbol(for: item.group),
                                       tint: OwlDesign.categoryColor(for: item.group),
                                       title: item.projectName ?? item.name,
                                       detail: item.display,
                                       value: formatBytes(item.bytes),
                                       note: note,
                                       noteTint: noteTint)
        }

        func summary() -> OwlConfirmSheet.Summary {
            let chosen = included()
            let count = "\(chosen.count) item\(chosen.count == 1 ? "" : "s")"
            return .init(title: chosen.isEmpty ? "Nothing to clean while these apps are open"
                             : permanent ? "Permanently delete \(count)?" : "Move \(count) to the Trash?",
                         headline: formatBytes(chosen.reduce(0) { $0 + $1.bytes }),
                         canConfirm: !chosen.isEmpty)
        }
        let initial = summary()
        OwlConfirmSheet.present(
            on: view.window,
            tone: (permanent || !trashItems.isEmpty) ? .destructive : .reversible,
            title: initial.title,
            headline: initial.headline,
            subtitle: permanent
                ? "Removed immediately. This cannot be undone."
                : "Undo it from History. Empty the Trash to free the space.",
            notes: notes,
            rows: Array(rows),
            overflow: max(0, items.count - 200),
            confirmTitle: permanent ? "Delete Permanently" : "Move to Trash",
            confirmSymbol: "trash",
            apps: apps,
            onTick: { ticked in
                tickedPaths = ticked
                return summary()
            }
        ) { [weak self] confirmed in
            guard confirmed, let self else { return }
            let chosen = included()
            let closing = apps.filter { tickedPaths.contains($0.path) }
            if chosenItems == nil { self.checkedItemIds.removeAll() }
            self.checkedItemIds.subtract(chosen.map(\.id))
            self.updateMode()
            if closing.isEmpty {
                self.sendDelete(chosen, mode: mode)
            } else {
                self.closeThenDelete(chosen, closing: closing, mode: mode)
            }
        }
    }

    /// Close the ticked apps, delete, and reopen them when it has finished.
    /// Whatever wouldn't close is left alone and reported with the failures.
    private func closeThenDelete(_ items: [NativeItem], closing: [RunningAppChoice], mode: String) {
        let names = closing.map(\.name).joined(separator: ", ")
        selectionLabel.stringValue = "Closing \(names)…"
        selectionLabel.textColor = OwlDesign.Color.accent
        completionBannerUntil = Date().addingTimeInterval(35)

        RunningApps.quit(closing.map(\.path)) { [weak self] closed in
            // From here every path has to end in a reopen.
            guard let self else { AppReopener.shared.reopen(closed, after: []); return }
            let owned = Set(closing.flatMap(\.itemIds))
            self.api.post("api/running-check", body: ["ids": Array(owned)]) { [weak self] result in
                guard let self else { AppReopener.shared.reopen(closed, after: []); return }
                // An app can be gone while its helper still writes. If the
                // check itself fails, assume that is the case.
                var busy = owned
                if case .success(let data) = result,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let ids = obj["running"] as? [String] {
                    busy = Set(ids)
                }
                busy.formUnion(closing.filter { !closed.contains($0.path) }.flatMap(\.itemIds))

                let skipped = closing.compactMap { app -> (name: String, reason: String)? in
                    let n = app.itemIds.filter(busy.contains).count
                    return n == 0 ? nil : (app.name, "still open, so \(n) item\(n == 1 ? " was" : "s were") skipped")
                }
                let ready = items.filter { !busy.contains($0.id) }
                self.completionBannerUntil = Date()
                guard !ready.isEmpty else {
                    AppReopener.shared.reopen(closed, after: [])
                    self.updateSelectionBar()
                    self.presentDeleteError(
                        skipped.map { "• \($0.name): \($0.reason)" }.joined(separator: "\n"),
                        title: "Nothing was removed")
                    return
                }
                self.pendingRemovalFailures.append(contentsOf: skipped)
                self.sendDelete(ready, mode: mode, reopen: closed)
            }
        }
    }

    private func sendDelete(_ items: [NativeItem], mode: String, reopen: Set<String> = []) {
        let ids = items.map(\.id)
        let count = "\(items.count) item\(items.count == 1 ? "" : "s")"
        // Was fire-and-forget: the POST's response (rejection, network
        // failure) was never read, so a delete that never reached the
        // server looked identical to one that succeeded — silence either
        // way. This is the only feedback the user gets between clicking
        // confirm and the per-row status catching up via SSE.
        self.selectionLabel.stringValue = "Removing \(count)…"
        self.selectionLabel.textColor = OwlDesign.Color.accent
        // Registered before sending: a small delete can finish before the reply.
        let narrowReopen = AppReopener.shared.reopen(reopen, after: ids)
        self.api.post("api/delete", body: ["ids": ids, "mode": mode]) { [weak self] result in
            guard let self else { narrowReopen([]); return }
            switch result {
            case .failure(let error):
                narrowReopen([])
                self.presentDeleteError(
                    "Couldn't reach Owl Cleaner's background process: \(error.localizedDescription)")
                self.updateSelectionBar()
            case .success(let data):
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    narrowReopen([])
                    self.presentDeleteError("The background process sent back something unreadable.")
                    self.updateSelectionBar()
                    return
                }
                let ok = obj["ok"] as? Bool ?? false
                let accepted = (obj["accepted"] as? [String]) ?? []
                // Ahead of any alert: those block until dismissed.
                narrowReopen(ok ? accepted : [])
                if !ok {
                    self.presentDeleteError((obj["error"] as? String) ?? "The delete request was rejected.")
                    self.updateSelectionBar()
                    return
                }
                if accepted.count < ids.count {
                    self.presentDeleteError(
                        "Only \(accepted.count) of \(ids.count) items were accepted — the rest changed since the scan. Rescan and try again.")
                }
                self.beginTrackingRemoval(of: accepted)
            }
        }
    }

    /// The server has queued `ids` for real — hide them now rather than
    /// waiting out the SSE round trip, and watch for every one of them to
    /// land on a terminal status so the "Removed…" banner says something
    /// true instead of guessing.
    private func beginTrackingRemoval(of ids: [String]) {
        guard !ids.isEmpty else { updateSelectionBar(); return }
        pendingRemovalBytes += ids.compactMap { itemsById[$0]?.bytes }.reduce(0, +)
        pendingRemovalIds.formUnion(ids)
        refreshAll()

        // Safety net: if something wedges server-side (a stuck `ps` call, a
        // crashed child), rows must not stay hidden forever with the user
        // never told why.
        pendingRemovalFallback?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishTrackingRemoval(timedOut: true) }
        pendingRemovalFallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: work)
    }

    /// Called from the SSE `items` handler once every id from the last
    /// `beginTrackingRemoval` batch has reached a terminal status.
    private func finishTrackingRemoval(timedOut: Bool = false) {
        pendingRemovalFallback?.cancel()
        pendingRemovalFallback = nil
        let bytes = pendingRemovalBytes
        let failures = pendingRemovalFailures
        let stillPending = pendingRemovalIds.count
        pendingRemovalBytes = 0
        pendingRemovalFailures = []
        if timedOut {
            // Whatever never reported back is no longer optimistically
            // hidden — let the ordinary canDelete/autoSelect filtering take
            // over so a genuinely stuck item reappears instead of vanishing.
            pendingRemovalIds.removeAll()
        }

        if stillPending > 0 && timedOut {
            presentDeleteError(
                "\(stillPending) item\(stillPending == 1 ? "" : "s") didn't finish — check the Status column and try again.")
            updateSelectionBar()
        } else if !failures.isEmpty {
            let errors = failures.count
            let detail = failures.prefix(5).map { "• \($0.name): \($0.reason)" }.joined(separator: "\n")
                + (failures.count > 5 ? "\n… and \(failures.count - 5) more" : "")
            presentDeleteError(detail, title: "Some items couldn't be removed")
            selectionLabel.stringValue = "Removed — \(errors) item\(errors == 1 ? "" : "s") failed"
            selectionLabel.textColor = OwlDesign.Color.caution
            completionBannerUntil = Date().addingTimeInterval(3)
        } else {
            selectionLabel.stringValue = bytes > 0 ? "Removed · freed \(formatBytes(bytes))" : "Removed"
            selectionLabel.textColor = OwlDesign.Color.accent
            completionBannerUntil = Date().addingTimeInterval(2.5)
        }
        loadState() // totals and suggestions both changed
    }

    private func presentDeleteError(_ message: String, title: String = "Delete didn't go through") {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func totalRedownload(_ items: [NativeItem]) -> Double? {
        let sum = items.reduce(0.0) { $0 + ($1.regenBytes ?? 0) }
        return sum > 0 ? sum : nil
    }

    private func toggleItemSelection(_ item: NativeItem) {
        guard item.canDelete else { return }
        if checkedItemIds.contains(item.id) {
            checkedItemIds.remove(item.id)
            userChecked.remove(item.id)
            userUnchecked.insert(item.id)
        } else {
            checkedItemIds.insert(item.id)
            userChecked.insert(item.id)
            userUnchecked.remove(item.id)
            autoSelectApplied.insert(item.id)
        }
        table.reloadData()
        restoreTableSelection()
        updateSelectionBar()
        updateMode()
    }

    private func toggleFocusedRowCheck() {
        let row = table.selectedRow
        guard row >= 0, row < visibleItems.count else { return }
        toggleItemSelection(visibleItems[row])
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { visibleItems.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        ItemTableRowView()
    }

    func tableView(_ tableView: NSTableView,
                   viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        guard let tableColumn, row < visibleItems.count else { return nil }
        let item = visibleItems[row]

        switch tableColumn.identifier.rawValue {
        case "check":
            let box = OwlCheckbox()
            box.state = checkedItemIds.contains(item.id) ? .on : .off
            box.isEnabled = item.canDelete
            box.onToggle = { [weak self] in
                self?.toggleItemSelection(item)
            }
            let container = NSTableCellView()
            container.addSubview(box)
            NSLayoutConstraint.activate([
                box.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                box.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
            return container

        case "name":
            let cell = ItemCellView(font: OwlDesign.Font.rowTitle,
                                    color: item.canDelete ? OwlDesign.Color.ink : OwlDesign.Color.inkTertiary,
                                    alignment: .left)
            cell.label.stringValue = item.projectName ?? item.name
            cell.label.lineBreakMode = .byTruncatingTail
            return cell

        case "size":
            let cell = ItemCellView(font: OwlDesign.Font.data, color: OwlDesign.Color.inkSecondary, alignment: .right)
            cell.label.stringValue = formatBytes(item.bytes)
            return cell

        case "note":
            // One signal per row, by priority. The raw taxonomy words
            // (safe/caution/risky) are gone: with risky out of this screen
            // entirely, "safe" on 95% of rows was noise. A blank note is the
            // strongest possible "nothing to think about here", which is what
            // makes the rows that DO carry one scannable.
            let (text, color) = noteFor(item)
            let cell = ItemCellView(font: OwlDesign.Font.captionStrong,
                                    color: color,
                                    alignment: .left)
            cell.label.stringValue = text
            cell.label.lineBreakMode = .byTruncatingTail
            return cell

        case "age":
            let cell = ItemCellView(font: OwlDesign.Font.data,
                                    color: OwlDesign.Color.inkTertiary,
                                    alignment: .right)
            cell.label.stringValue = item.ageDays.flatMap { formatAge($0) } ?? ""
            return cell

        case "status":
            let cell = ItemCellView(font: OwlDesign.Font.caption,
                                    color: statusColor(item),
                                    alignment: .left)
            cell.label.stringValue = item.status
            return cell

        case "path":
            let cell = ItemCellView(font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary, alignment: .left)
            cell.label.stringValue = item.display
            return cell

        default:
            return nil
        }
    }

    /// The row's single most important thing to know, in words. Colour only
    /// ever reinforces the text — never carries the meaning on its own.
    private func noteFor(_ item: NativeItem) -> (String, NSColor) {
        if item.error?.isEmpty == false { return ("failed", OwlDesign.Color.risky) }
        if item.blockedByRunningApp {
            let name = item.ownerName ?? "the app"
            return ("Quit \(name)", OwlDesign.Color.serious)
        }
        if item.needsFullDiskAccess { return ("needs disk access", OwlDesign.Color.caution) }
        for (blocker, text) in [
            ("ignored", "never suggest"), ("is-trash", "can't be undone"), ("keep-newest", "newest copy, keep"),
            ("counted-elsewhere", "part of another item"), ("active-project", "project in use"),
            ("pinned", "used by a project"), ("unreadable", "couldn't read it all"),
        ] where item.blockers?.contains(blocker) == true {
            return (text, OwlDesign.Color.caution)
        }
        if item.safety != "safe" { return ("check first", OwlDesign.Color.caution) }
        if let bytes = item.regenBytes, bytes > 0 {
            return ("re-downloads \(formatBytes(bytes))", OwlDesign.Color.inkSecondary)
        }
        if let age = item.ageDays, age >= 60, let text = formatAge(age) {
            return ("\(text) idle", OwlDesign.Color.inkTertiary)
        }
        return ("", OwlDesign.Color.inkTertiary)
    }

    private func statusColor(_ item: NativeItem) -> NSColor {
        switch item.status {
        case "deleted", "gone": return OwlDesign.Color.safe
        case "deleting": return OwlDesign.Color.accent
        case "error": return OwlDesign.Color.risky
        default: return OwlDesign.Color.inkTertiary
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = table.selectedRow
        inspectedItemId = (row >= 0 && row < visibleItems.count) ? visibleItems[row].id : nil
        updateInspector()
    }

    // MARK: Server-sent events

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let chunk = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.eventReconnectAttempt = 0 // the stream is live — un-escalate backoff
            self.consumeEventChunk(chunk)
        }
    }

    private func consumeEventChunk(_ chunk: String) {
        eventBuffer += chunk
        while let range = eventBuffer.range(of: "\n\n") {
            let raw = String(eventBuffer[..<range.lowerBound])
            eventBuffer.removeSubrange(eventBuffer.startIndex..<range.upperBound)
            handle(rawEvent: raw)
        }
    }

    private func handle(rawEvent: String) {
        var event = "message"
        var payload = ""
        for line in rawEvent.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("event: ") {
                event = String(line.dropFirst(7))
            } else if line.hasPrefix("data: ") {
                payload += String(line.dropFirst(6))
            }
        }
        guard !payload.isEmpty, let data = payload.data(using: .utf8) else { return }
        let decoder = JSONDecoder()

        switch event {
        case "hello":
            if let snapshot = try? decoder.decode(NativeSnapshot.self, from: data) {
                apply(snapshot)
                AppReopener.shared.reconcile { id in
                    // Absent means a rescan replaced it.
                    guard let status = itemsById[id]?.status else { return true }
                    return ["deleted", "gone", "missing"].contains(status)
                }
            }
        case "items":
            if let items = try? decoder.decode([NativeItem].self, from: data) {
                for item in items {
                    itemsById[item.id] = item
                    applyAutoSelect(item)
                    if ["deleted", "gone", "missing", "error"].contains(item.status) {
                        AppReopener.shared.itemFinished(item.id)
                    }
                    if pendingRemovalIds.contains(item.id) {
                        switch item.status {
                        case "deleted", "gone":
                            pendingRemovalIds.remove(item.id)
                        case "error":
                            pendingRemovalIds.remove(item.id)
                            pendingRemovalFailures.append(
                                (name: item.projectName ?? item.name, reason: item.error ?? "unknown error"))
                        default: break // still queued/deleting — keep waiting
                        }
                    }
                }
                if pendingRemovalFallback != nil, pendingRemovalIds.isEmpty {
                    finishTrackingRemoval()
                }
                scheduleRefresh()
            }
        case "scan", "progress":
            if let state = try? decoder.decode(NativeScanState.self, from: data) {
                let finished = scan.status == "scanning" && state.status != "scanning"
                scan = state
                updateHeader()
                updateMode()
                // Categories are ranked by size only once the scan settles, so
                // the end of a scan is the moment the ordering changes.
                if finished {
                    // Also the moment every size is final, so any item whose
                    // autoSelect only became true once measured gets its one
                    // decision now.
                    reconcileAutoSelect()
                    loadState() // final totals, then suggestions
                }
            }
        case "disk":
            disk = try? decoder.decode(OwlDisk.self, from: data)
            purgeable = OwlQuickCleanPane.purgeableBytes()
            updateHeader()
            updateDiskPanel()
        case "reclaimed":
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let bytes = object["bytes"] as? Double {
                reclaimed = bytes
                updateHeader()
                updateMode()
            }
        case "fda":
            if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let granted = object["granted"] as? Bool {
                fdaGranted = granted
                updateMode()
            }
        case "security":
            loadHome()
            if section == .security { (panes[.security] as? OwlSecurityPane)?.reload() }
        case "status":
            // One broadcast drives Memory, Battery and Status; none of them polls.
            if let status = try? decoder.decode(OwlStatus.self, from: data) {
                lastStatus = status
                panes[section]?.apply(status: status)
            }
        default:
            break
        }
    }
}
