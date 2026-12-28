// Owl Cleaner native design system.
//
// Direction: "Native Utility Glass" (see DESIGN.md). Everything the native
// dashboard draws goes through these tokens and primitives — no ad-hoc colors,
// no ad-hoc radii, no hand-rolled rounded rects scattered through the layout
// code. Primitives are AppKit views so they compose with NSStackView and
// Auto Layout like any other control.

import Cocoa

enum OwlDesign {

    // MARK: - Color

    enum Color {
        private static func srgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                    green: CGFloat((hex >> 8) & 0xff) / 255,
                    blue: CGFloat(hex & 0xff) / 255,
                    alpha: alpha)
        }

        static let page = srgb(0x06060B)
        static let pageRaised = srgb(0x0C0C14)
        static let sidebar = srgb(0x121218, 0.62)

        static let panel = NSColor.white.withAlphaComponent(0.055)
        static let panelSubtle = NSColor.white.withAlphaComponent(0.045)
        static let panelHover = NSColor.white.withAlphaComponent(0.055)
        static let panelSunken = NSColor.black.withAlphaComponent(0.22)
        static let hairline = NSColor.white.withAlphaComponent(0.090)
        static let hairlineStrong = NSColor.white.withAlphaComponent(0.160)
        static let highlight = NSColor.white.withAlphaComponent(0.140)

        static let ink = srgb(0xF7F6F4)
        static let inkSecondary = srgb(0xAEACA6)
        static let inkTertiary = srgb(0x77756F)

        static let accent = srgb(0x6A8DFF)
        /// Second stop of the brand gradient. Primary actions, the brand mark,
        /// progress and selection all run accent → accentDeep.
        static let accentDeep = srgb(0x9A6BFF)
        static let accentGlow = srgb(0xFF6FB5)
        static let category1 = srgb(0x5B9DFF)
        static let category2 = srgb(0xB07CFF)
        static let category3 = srgb(0xFF9A4D)
        static let category4 = srgb(0x4FD6D6)
        static let category5 = srgb(0xFF6FAE)
        static let category6 = srgb(0x95A0B5)
        static let category7 = srgb(0xE0A86B)
        static let category8 = srgb(0x7CC4FF)
        static let other = srgb(0x6A6F7D)
        static let otherUsed = srgb(0x7A6FD6)
        static let safe = srgb(0x3FCF6E)
        static let caution = srgb(0xE5B234)
        static let risky = srgb(0xFF5F56)
        static let serious = srgb(0xFF9A4D)

        /// Category colors deliberately exclude green: green only ever means "safe".
        static let categoryPalette: [NSColor] = [
            category1, category2, category3, category4,
            category5, category6, category7, category8,
        ]

        static func safety(_ value: String) -> NSColor {
            switch value {
            case "safe": return safe
            case "caution": return caution
            case "risky": return risky
            default: return inkTertiary
            }
        }
    }

    // MARK: - Type

    enum Font {
        static let metric = NSFont.monospacedDigitSystemFont(ofSize: 42, weight: .bold)
        static let metricSmall = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        static let pageTitle = NSFont.systemFont(ofSize: 28, weight: .bold)
        static let sectionTitle = NSFont.systemFont(ofSize: 15, weight: .semibold)
        static let rowTitle = NSFont.systemFont(ofSize: 13, weight: .medium)
        static let body = NSFont.systemFont(ofSize: 13, weight: .regular)
        static let label = NSFont.systemFont(ofSize: 12, weight: .medium)
        static let caption = NSFont.systemFont(ofSize: 11, weight: .regular)
        static let captionStrong = NSFont.systemFont(ofSize: 11, weight: .semibold)
        static let data = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        static let dataStrong = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        /// Uppercase eyebrow above sidebar sections.
        static let eyebrow = NSFont.systemFont(ofSize: 10, weight: .semibold)
    }

    // MARK: - Metrics

    enum Space {
        static let hair: CGFloat = 2
        static let micro: CGFloat = 4
        static let xs: CGFloat = 8
        static let sm: CGFloat = 12
        static let md: CGFloat = 16
        static let lg: CGFloat = 24
        static let xl: CGFloat = 32
        static let xxl: CGFloat = 48
    }

    enum Radius {
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let large: CGFloat = 18
        static let panel: CGFloat = 24
        static let pill: CGFloat = 999
    }

    enum Metric {
        static let sidebarWidth: CGFloat = 268
        static let controlHeight: CGFloat = 36
        static let categoryCardHeight: CGFloat = 74
        static let sidebarRowHeight: CGFloat = 38
        static let itemRowHeight: CGFloat = 40
        static let titlebarInset: CGFloat = 28
    }

    // MARK: - Motion

    enum Motion {
        /// Decorative motion is dropped entirely when the user asks for less of it.
        static var reduced: Bool {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        static let press: TimeInterval = 0.13
        static let selection: TimeInterval = 0.20
        static let panel: TimeInterval = 0.26

        /// Centre-anchored scale for a view's backing layer. AppKit pins backing
        /// layers at anchorPoint (0,0), so a bare scale would shrink the view
        /// toward its bottom-left corner instead of in place.
        static func centeredTransform(_ bounds: CGRect, scale: CGFloat, lift: CGFloat = 0) -> CATransform3D {
            var t = CATransform3DMakeTranslation(bounds.width / 2, bounds.height / 2 + lift, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            return CATransform3DTranslate(t, -bounds.width / 2, -bounds.height / 2, 0)
        }

        /// Springs a layer property to `value` from wherever it is right now,
        /// so a hover that reverses mid-flight never jumps.
        static func spring(_ layer: CALayer?,
                           _ keyPath: String,
                           to value: Any,
                           damping: CGFloat = 16,
                           stiffness: CGFloat = 260) {
            guard let layer else { return }
            let from = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.setValue(value, forKeyPath: keyPath)
            CATransaction.commit()
            guard !reduced else { return }
            let anim = CASpringAnimation(keyPath: keyPath)
            anim.fromValue = from
            anim.toValue = value
            anim.damping = damping
            anim.stiffness = stiffness
            anim.mass = 1
            anim.duration = min(anim.settlingDuration, 0.7)
            layer.add(anim, forKey: "spring.\(keyPath)")
        }

        /// Cross-fades a layer's next repaint. Custom-drawn rows change state by
        /// redrawing, which would otherwise snap from one look to the next.
        static func crossfade(_ layer: CALayer?, duration: TimeInterval = 0.18) {
            guard let layer, !reduced else { return }
            let fade = CATransition()
            fade.type = .fade
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(fade, forKey: "crossfade")
        }

        /// Entrance: fade up from slightly below. `delay` staggers siblings.
        static func reveal(_ view: NSView, delay: TimeInterval = 0, distance: CGFloat = 12) {
            guard !reduced, let layer = view.layer else { return }
            let begin = CACurrentMediaTime() + delay

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.32
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

            let slide = CASpringAnimation(keyPath: "transform.translation.y")
            slide.fromValue = view.isFlipped ? distance : -distance
            slide.toValue = 0
            slide.damping = 18
            slide.stiffness = 180
            slide.duration = slide.settlingDuration

            for anim in [fade, slide] as [CAAnimation] {
                anim.beginTime = begin
                anim.fillMode = .backwards
                layer.add(anim, forKey: "reveal.\((anim as? CAPropertyAnimation)?.keyPath ?? "")")
            }
        }

        static func animate(_ duration: TimeInterval, _ body: (NSAnimationContext) -> Void) {
            guard !reduced else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    body(ctx)
                }
                return
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = duration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                ctx.allowsImplicitAnimation = true
                body(ctx)
            }
        }
    }

    // MARK: - Category identity

    /// Stable per-group color: the same category keeps its color across scans.
    static func categoryColor(for id: String) -> NSColor {
        var hash: UInt32 = 2166136261
        for byte in id.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16777619
        }
        return Color.categoryPalette[Int(hash % UInt32(Color.categoryPalette.count))]
    }

    /// SF Symbols rather than the web UI's emoji: the native app should look
    /// like it belongs on the platform, and symbols inherit weight and color.
    static func categorySymbol(for id: String) -> String {
        switch id {
        case "trash": return "trash"
        case "large": return "arrow.up.left.and.arrow.down.right"
        case "duplicates": return "doc.on.doc"
        case "personal": return "house"
        case "universal": return "cpu"
        case "orphans": return "shippingbox.and.arrow.backward"
        case "updater": return "arrow.down.circle"
        case "xcode": return "hammer"
        case "android": return "smartphone"
        case "flutter": return "bird"
        case "node": return "shippingbox"
        case "python": return "chevron.left.forwardslash.chevron.right"
        case "langs": return "gearshape.2"
        case "games": return "gamecontroller"
        case "docker": return "shippingbox.fill"
        case "ide": return "laptopcomputer"
        case "browsers": return "globe"
        case "apps": return "square.grid.2x2"
        case "ai": return "brain"
        case "backups": return "iphone.gen3"
        case "caches-user": return "sparkles"
        case "caches-system": return "desktopcomputer"
        case "projects": return "building.2"
        case "binaries": return "app.badge"
        case "installers": return "opticaldiscdrive"
        default: return "folder"
        }
    }

    static func symbolImage(_ name: String, size: CGFloat, weight: NSFont.Weight = .medium) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let symbolWeight: NSFont.Weight = [.bold, .semibold, .heavy].contains(weight) ? weight : .medium
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: symbolWeight)
        return image.withSymbolConfiguration(config)
    }

    /// `NSColor.set()` before `NSImage.draw` does not tint a template image —
    /// it has to be baked in. Custom-drawn rows need this; NSImageView and
    /// NSButton get the same result for free from `contentTintColor`.
    static func symbolImage(_ name: String,
                            size: CGFloat,
                            weight: NSFont.Weight = .medium,
                            color: NSColor) -> NSImage? {
        guard let base = symbolImage(name, size: size, weight: weight) else { return nil }
        let tinted = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }

    // MARK: - Text helpers

    static func text(_ string: String,
                     font: NSFont,
                     color: NSColor,
                     alignment: NSTextAlignment = .natural) -> NSTextField {
        let field = NSTextField(labelWithString: string)
        field.font = font
        field.textColor = color
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    static func eyebrow(_ string: String) -> NSTextField {
        let field = text(string.uppercased(), font: Font.eyebrow, color: Color.inkTertiary)
        return field
    }

    static func attributed(_ string: String,
                           font: NSFont,
                           color: NSColor,
                           alignment: NSTextAlignment = .natural,
                           truncating: Bool = true) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        if truncating { paragraph.lineBreakMode = .byTruncatingTail }
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }

    static func makePanel(cornerRadius: CGFloat = Radius.large) -> OwlPanel {
        OwlPanel(cornerRadius: cornerRadius)
    }
}

// MARK: - Glass

/// The glass treatment shared by every surface: a top-lit sheen over the fill,
/// a border that is bright along the top edge and fades toward the bottom, and
/// a soft drop shadow. Flat fills with a uniform hairline were what made the
/// dashboard read as a 2000s web admin panel.
final class OwlGlass {
    private weak var host: CALayer?
    private let sheen = CAGradientLayer()
    private let border = CAGradientLayer()
    private let borderMask = CAShapeLayer()
    private let radius: CGFloat
    private let shadow: Bool

    init(host: CALayer?,
         radius: CGFloat,
         fill: NSColor = OwlDesign.Color.panel,
         strokeTint: NSColor = .white,
         strokeStrength: CGFloat = 1,
         shadow: Bool = true) {
        self.host = host
        self.radius = radius
        self.shadow = shadow
        guard let host else { return }
        host.cornerRadius = radius
        host.cornerCurve = .continuous
        host.backgroundColor = fill.cgColor
        host.borderWidth = 0
        host.masksToBounds = false

        sheen.colors = [NSColor.white.withAlphaComponent(0.065).cgColor,
                        NSColor.white.withAlphaComponent(0.0).cgColor]
        // Unflipped layer space: y = 1 is the top edge.
        sheen.startPoint = CGPoint(x: 0.5, y: 1)
        sheen.endPoint = CGPoint(x: 0.5, y: 0.35)
        sheen.cornerRadius = radius
        sheen.cornerCurve = .continuous
        host.insertSublayer(sheen, at: 0)

        borderMask.fillColor = nil
        borderMask.strokeColor = NSColor.black.cgColor
        borderMask.lineWidth = 1
        border.mask = borderMask
        border.startPoint = CGPoint(x: 0.5, y: 1)
        border.endPoint = CGPoint(x: 0.5, y: 0)
        setStroke(tint: strokeTint, strength: strokeStrength)
        host.insertSublayer(border, above: sheen)

        if shadow {
            host.shadowColor = NSColor.black.cgColor
            host.shadowOpacity = 0.32
            host.shadowRadius = 16
            host.shadowOffset = CGSize(width: 0, height: -6)
        }
    }

    func setStroke(tint: NSColor, strength: CGFloat) {
        border.colors = [tint.withAlphaComponent(0.22 * strength).cgColor,
                         tint.withAlphaComponent(0.07 * strength).cgColor,
                         tint.withAlphaComponent(0.04 * strength).cgColor]
        border.locations = [0, 0.45, 1]
    }

    func layout(_ bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheen.frame = bounds
        border.frame = bounds
        borderMask.frame = bounds
        borderMask.path = CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                 cornerWidth: max(radius - 0.5, 0),
                                 cornerHeight: max(radius - 0.5, 0),
                                 transform: nil)
        if shadow {
            host?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        CATransaction.commit()
    }
}

// MARK: - Panel

/// Rounded glass surface. Nested panels should step their radius down, never
/// match the container.
final class OwlPanel: NSView {
    private var glass: OwlGlass!

    init(cornerRadius: CGFloat = OwlDesign.Radius.large,
         fill: NSColor = OwlDesign.Color.panel,
         stroke: NSColor? = OwlDesign.Color.hairline) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        // A tinted stroke (the FDA banner) keeps its hue; the default stays white.
        let tint = (stroke == nil || stroke == OwlDesign.Color.hairline)
            ? NSColor.white
            : (stroke!.withAlphaComponent(1))
        glass = OwlGlass(host: layer,
                         radius: cornerRadius,
                         fill: fill,
                         strokeTint: tint,
                         strokeStrength: stroke == nil ? 0 : (tint == .white ? 1 : 2.4))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        glass.layout(bounds)
    }
}

// MARK: - Button

/// One button type, four intents. Danger is reserved for permanent deletion —
/// moving to Trash is reversible and therefore not red.
final class OwlButton: NSButton {
    enum Variant {
        case primary
        case secondary
        case ghost
        case danger
    }

    /// Matched to the 12pt label's cap height plus a little: at 11pt the
    /// glyph read as undersized next to the text.
    static let symbolSize: CGFloat = 13.5

    var variant: Variant = .secondary { didSet { restyle() } }
    private var hovering = false
    private var pressed = false
    private var tracking: NSTrackingArea?
    private var horizontalPadding: CGFloat = 14
    private var symbolName: String?

    init(_ title: String, variant: Variant = .secondary, symbol: String? = nil) {
        super.init(frame: .zero)
        self.variant = variant
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = OwlDesign.Radius.medium
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        self.title = title
        self.symbolName = symbol
        if let symbol, let image = OwlDesign.symbolImage(symbol, size: OwlButton.symbolSize, weight: .semibold) {
            self.image = image
            imagePosition = .imageLeading
            // Keep the symbol and title as one centred unit. Without this,
            // AppKit pins the image near the leading edge while centring only
            // the title, which made short labels look visibly disconnected.
            imageHugsTitle = true
            imageScaling = .scaleNone
            horizontalPadding = 12
        }
        heightAnchor.constraint(equalToConstant: OwlDesign.Metric.controlHeight).isActive = true
        restyle()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool {
        didSet {
            restyle()
            if isEnabled { updateTransform(animated: false) } else { layer?.shadowOpacity = 0 }
        }
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        size.width += horizontalPadding * 2
        if image != nil { size.width += 20 }
        size.height = OwlDesign.Metric.controlHeight
        return size
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        OwlDesign.Motion.crossfade(layer, duration: 0.15)
        restyle()
        updateTransform()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        OwlDesign.Motion.crossfade(layer, duration: 0.22)
        restyle()
        updateTransform()
    }

    /// AppKit drives this through the button's own tracking loop, so press
    /// feedback stays correct without reimplementing mouse handling.
    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        pressed = flag
        restyle()
        updateTransform()
    }

    override func layout() {
        super.layout()
        let radius = OwlDesign.Radius.medium
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        updateTransform(animated: false)
    }

    /// Hover lifts a primary action a point and lets its glow bloom; a press
    /// sinks every variant slightly, springing back on release.
    private func updateTransform(animated: Bool = true) {
        guard isEnabled else { return }
        let scale: CGFloat = pressed ? 0.955 : 1
        let lift: CGFloat = (hovering && !pressed && variant == .primary) ? 1 : 0
        let target = OwlDesign.Motion.centeredTransform(bounds, scale: scale, lift: lift)
        if animated {
            OwlDesign.Motion.spring(layer, "transform", to: NSValue(caTransform3D: target),
                                    damping: pressed ? 22 : 13, stiffness: pressed ? 520 : 300)
        } else if layer?.animationKeys()?.contains("spring.transform") != true {
            layer?.transform = target
        }
        if variant == .primary {
            let glow: Float = pressed ? 0.25 : (hovering ? 0.62 : 0.38)
            if animated {
                OwlDesign.Motion.spring(layer, "shadowOpacity", to: glow, damping: 20, stiffness: 240)
            } else if layer?.animationKeys()?.contains("spring.shadowOpacity") != true {
                layer?.shadowOpacity = glow
            }
        }
    }

    private var fillColors: [NSColor] = []
    private var strokeColor: NSColor = .clear

    override func draw(_ dirtyRect: NSRect) {
        let radius = OwlDesign.Radius.medium
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if fillColors.count > 1, let gradient = NSGradient(colors: fillColors) {
            gradient.draw(in: path, angle: variant == .primary ? -18 : -90)
        } else if let fill = fillColors.first {
            fill.setFill()
            path.fill()
        }
        if variant == .primary {
            // Inner top highlight: what makes a gradient read as a lit surface
            // rather than a flat sticker.
            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            NSGradient(colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0)])?
                .draw(in: NSRect(x: rect.minX, y: rect.midY, width: rect.width, height: rect.height / 2), angle: -90)
            NSGraphicsContext.restoreGraphicsState()
        }
        if strokeColor.alphaComponent > 0 {
            strokeColor.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        super.draw(dirtyRect)
    }

    private func restyle() {
        let enabled = isEnabled
        let active = enabled && (hovering || pressed)
        let tint: NSColor
        let accent = OwlDesign.Color.accent
        let deep = OwlDesign.Color.accentDeep

        switch variant {
        case .primary:
            tint = .white
            let lighten: CGFloat = active && !pressed ? 0.14 : 0
            let darken: CGFloat = pressed ? 0.14 : 0
            fillColors = [accent, deep].map {
                ($0.blended(withFraction: lighten, of: .white) ?? $0)
                    .blended(withFraction: darken, of: .black) ?? $0
            }
            strokeColor = NSColor.white.withAlphaComponent(0.16)
            layer?.shadowColor = accent.cgColor
            layer?.shadowRadius = 14
            layer?.shadowOffset = CGSize(width: 0, height: -4)
        case .secondary:
            tint = OwlDesign.Color.ink
            fillColors = [NSColor.white.withAlphaComponent(active ? 0.12 : 0.085),
                          NSColor.white.withAlphaComponent(active ? 0.07 : 0.045)]
            strokeColor = NSColor.white.withAlphaComponent(active ? 0.20 : 0.12)
            layer?.shadowOpacity = 0
        case .ghost:
            tint = active ? OwlDesign.Color.ink : OwlDesign.Color.inkSecondary
            fillColors = [NSColor.white.withAlphaComponent(active ? 0.07 : 0)]
            strokeColor = .clear
            layer?.shadowOpacity = 0
        case .danger:
            tint = OwlDesign.Color.risky.blended(withFraction: active ? 0.25 : 0, of: .white) ?? OwlDesign.Color.risky
            fillColors = [OwlDesign.Color.risky.withAlphaComponent(active ? 0.24 : 0.15),
                          OwlDesign.Color.risky.withAlphaComponent(active ? 0.16 : 0.08)]
            strokeColor = OwlDesign.Color.risky.withAlphaComponent(active ? 0.60 : 0.40)
            layer?.shadowOpacity = 0
        }

        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 0
        needsDisplay = true
        contentTintColor = tint
        if let symbolName {
            image = OwlDesign.symbolImage(symbolName, size: OwlButton.symbolSize, weight: .semibold, color: tint)
        }
        attributedTitle = NSAttributedString(
            string: title,
            attributes: OwlDesign.attributed(title,
                                             font: OwlDesign.Font.label,
                                             color: tint,
                                             alignment: .center,
                                             truncating: false))
        alphaValue = enabled ? 1 : 0.42
    }
}

// MARK: - Chip

/// Safety and status labels are text *and* color — never color alone.
final class OwlChip: NSView {
    private var text = ""
    private var tint = OwlDesign.Color.inkSecondary

    init(text: String = "", tint: NSColor = OwlDesign.Color.inkSecondary) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = OwlDesign.Radius.small
        layer?.cornerCurve = .continuous
        configure(text: text, tint: tint)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, tint: NSColor) {
        self.text = text
        self.tint = tint
        layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let width = (text as NSString)
            .size(withAttributes: [.font: OwlDesign.Font.captionStrong]).width
        return NSSize(width: ceil(width) + 16, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        let attrs = OwlDesign.attributed(text,
                                         font: OwlDesign.Font.captionStrong,
                                         color: tint,
                                         alignment: .center)
        (text as NSString).draw(in: NSRect(x: 0, y: 4, width: bounds.width, height: 14),
                                withAttributes: attrs)
    }
}

// MARK: - Safety split bar

/// Proportional bar. Used for the safety split, and for any other
/// part-of-a-whole breakdown (memory pressure, disk composition).
final class OwlSegmentBar: NSView {
    private var segments: [(Double, NSColor)] = []
    var barHeight: CGFloat = 5 { didSet { invalidateIntrinsicContentSize() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: barHeight)
    }

    /// Two segments, not three. Risky items no longer appear in the cleaning
    /// flow at all — they live in the read-only space report — so a red band
    /// here would be advertising something this bar's category cannot act on.
    func configure(safe: Double, caution: Double) {
        configure(segments: [
            (safe, OwlDesign.Color.safe),
            (caution, OwlDesign.Color.caution),
        ])
    }

    /// Fractions currently drawn; they glide toward the new split instead of
    /// jumping, and grow in from zero the first time.
    private var shown: [CGFloat] = []
    private let tween = OwlTween()

    func configure(segments: [(Double, NSColor)]) {
        let total = segments.reduce(0) { $0 + $1.0 }
        let target = segments.map { total > 0 ? CGFloat($0.0 / total) : 0 }
        let from = shown.count == target.count ? shown : Array(repeating: 0, count: target.count)
        self.segments = segments
        guard from != target else { return }
        tween.run(from.allSatisfy({ $0 == 0 }) ? 0.9 : 0.5) { [weak self] t in
            let eased = 1 - pow(1 - t, 3)
            self?.shown = zip(from, target).map { $0 + ($1 - $0) * eased }
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(0.25).setFill()
        track.fill()
        NSColor.white.withAlphaComponent(0.05).setStroke()
        track.lineWidth = 0.5
        track.stroke()

        guard shown.count == segments.count else { return }
        var x = bounds.minX
        for (index, (_, color)) in segments.enumerated() {
            let fraction = shown[index]
            guard fraction > 0 else { continue }
            let width = bounds.width * fraction
            let rect = NSRect(x: x, y: bounds.minY, width: max(width, 2), height: bounds.height)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            // Lit from above: a lighter top edge turns a flat stripe into a bar.
            NSGradient(colors: [color.blended(withFraction: 0.28, of: .white) ?? color,
                                color,
                                color.blended(withFraction: 0.15, of: .black) ?? color])?
                .draw(in: path, angle: -90)
            x += width
        }
    }
}

// MARK: - Tween

/// Short-lived 60 fps driver for values Core Animation cannot animate on its
/// own (drawn bar widths, counting numbers). Stops itself when done, and
/// jumps straight to the end under Reduce Motion.
final class OwlTween {
    private var timer: Timer?
    private var start: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0
    private var step: ((CGFloat) -> Void)?

    func run(_ duration: CFTimeInterval, _ step: @escaping (CGFloat) -> Void) {
        timer?.invalidate()
        timer = nil
        guard !OwlDesign.Motion.reduced, duration > 0 else {
            step(1)
            return
        }
        self.start = CACurrentMediaTime()
        self.duration = duration
        self.step = step
        step(0)
        let created = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(created, forMode: .common)
        timer = created
    }

    private func tick() {
        let t = CGFloat(min(1, (CACurrentMediaTime() - start) / duration))
        step?(t)
        if t >= 1 {
            timer?.invalidate()
            timer = nil
            step = nil
        }
    }

    deinit { timer?.invalidate() }
}

extension OwlDesign {
    /// Splits "↓ 12.6 GB/s" into prefix, number and suffix so a readout can
    /// count between two values while keeping its unit and formatting.
    static func numericParts(_ text: String) -> (prefix: String, number: Double, decimals: Int, suffix: String)? {
        guard let range = text.range(of: #"\d+(\.\d+)?"#, options: .regularExpression),
              let number = Double(text[range]) else { return nil }
        let pieces = text[range].split(separator: ".")
        return (String(text[..<range.lowerBound]), number,
                pieces.count > 1 ? pieces[1].count : 0,
                String(text[range.upperBound...]))
    }
}

// MARK: - Icon chip

/// A category-coloured gradient tile with a white SF Symbol — the same visual
/// as the overview cards' icons, for tiles, rows and empty states.
final class OwlIconChip: NSView {
    private var symbol: String
    private var tint: NSColor
    private let side: CGFloat

    init(symbol: String, tint: NSColor = OwlDesign.Color.accent, side: CGFloat = 26) {
        self.symbol = symbol
        self.tint = tint
        self.side = side
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(symbol: String, tint: NSColor) {
        self.symbol = symbol
        self.tint = tint
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = side * 0.30
        let tile = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGradient(colors: [tint.blended(withFraction: 0.22, of: .white) ?? tint,
                            tint.blended(withFraction: 0.28, of: .black) ?? tint])?
            .draw(in: tile, angle: -90)
        NSColor.white.withAlphaComponent(0.22).setStroke()
        tile.lineWidth = 0.5
        tile.stroke()
        let glyph = side * 0.60
        if let image = OwlDesign.symbolImage(symbol, size: side * 0.50, weight: .semibold, color: .white) {
            let size = image.size
            let scale = min(glyph / max(size.width, 1), glyph / max(size.height, 1), 1)
            let w = size.width * scale, h = size.height * scale
            image.draw(in: NSRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h))
        }
    }
}

// MARK: - Scan progress row

/// Determinate task progress plus an indeterminate shimmer while work is live.
final class OwlProgressRow: NSView {
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    var label = "Ready" { didSet { needsDisplay = true } }
    var detail = "" { didSet { needsDisplay = true } }

    var scanning = false {
        didSet {
            guard scanning != oldValue else { return }
            updateTimer()
        }
    }

    private var phase: CGFloat = 0
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { timer?.invalidate() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 28)
    }

    private func updateTimer() {
        timer?.invalidate()
        timer = nil
        phase = 0
        guard scanning, !OwlDesign.Motion.reduced else {
            needsDisplay = true
            return
        }
        let created = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.phase = (self.phase + 0.016).truncatingRemainder(dividingBy: 1)
            self.needsDisplay = true
        }
        RunLoop.main.add(created, forMode: .common)
        timer = created
    }

    override func draw(_ dirtyRect: NSRect) {
        let labelAttrs = OwlDesign.attributed(label,
                                              font: OwlDesign.Font.caption,
                                              color: OwlDesign.Color.inkSecondary)
        let detailAttrs = OwlDesign.attributed(detail,
                                               font: OwlDesign.Font.data,
                                               color: OwlDesign.Color.inkTertiary,
                                               alignment: .right)
        (label as NSString).draw(in: NSRect(x: 0, y: 13, width: bounds.width - 160, height: 14),
                                 withAttributes: labelAttrs)
        (detail as NSString).draw(in: NSRect(x: bounds.width - 160, y: 13, width: 160, height: 14),
                                  withAttributes: detailAttrs)

        let barRect = NSRect(x: 0, y: 3, width: bounds.width, height: 4)
        OwlDesign.Color.panelSubtle.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 2, yRadius: 2).fill()

        let fillWidth = barRect.width * min(max(fraction, 0), 1)
        if fillWidth > 0 {
            let fillRect = NSRect(x: 0, y: barRect.minY, width: max(fillWidth, 4), height: barRect.height)
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: 2, yRadius: 2)
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = OwlDesign.Color.accentDeep.withAlphaComponent(0.7)
            glow.shadowBlurRadius = 8
            glow.shadowOffset = .zero
            glow.set()
            OwlDesign.Color.accent.setFill()
            fillPath.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGradient(colors: [OwlDesign.Color.accent, OwlDesign.Color.accentDeep, OwlDesign.Color.accentGlow])?
                .draw(in: fillPath, angle: 0)
        }

        guard scanning, !OwlDesign.Motion.reduced else { return }
        // Gradient shimmer rather than a solid block: a hard-edged rectangle
        // sliding over an empty track looks like a rendering glitch.
        let pulseWidth = min(180, barRect.width * 0.28)
        let pulseX = (barRect.width + pulseWidth * 2) * phase - pulseWidth
        let pulseRect = NSRect(x: pulseX, y: barRect.minY, width: pulseWidth, height: barRect.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: barRect, xRadius: 2, yRadius: 2).addClip()
        let shimmer = NSGradient(colors: [
            OwlDesign.Color.accent.withAlphaComponent(0),
            OwlDesign.Color.accent.withAlphaComponent(0.45),
            OwlDesign.Color.accent.withAlphaComponent(0),
        ])
        shimmer?.draw(in: pulseRect, angle: 0)
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Stat tile

/// One number with a label under it. The tool panes are mostly readouts, and
/// a consistent tile keeps them from each inventing their own metric layout.
final class OwlStatTile: NSView {
    private let value = OwlDesign.text("—", font: OwlDesign.Font.metricSmall, color: OwlDesign.Color.ink)
    private let caption = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let detail = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary)
    private let tween = OwlTween()
    private var target = "—"

    private var glass: OwlGlass!

    override func layout() {
        super.layout()
        glass.layout(bounds)
    }

    /// `symbol` adds a coloured chip in the corner; `tint` is its colour.
    init(caption: String, symbol: String? = nil, tint: NSColor = OwlDesign.Color.accent) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        glass = OwlGlass(host: layer, radius: OwlDesign.Radius.large, shadow: false)
        self.caption.stringValue = caption

        let stack = NSStackView(views: [value, self.caption, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        var constraints = [
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OwlDesign.Space.sm),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 72),
        ]
        if let symbol {
            let chip = OwlIconChip(symbol: symbol, tint: tint, side: 24)
            addSubview(chip)
            constraints += [
                chip.topAnchor.constraint(equalTo: topAnchor, constant: OwlDesign.Space.sm),
                chip.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OwlDesign.Space.sm),
                stack.trailingAnchor.constraint(lessThanOrEqualTo: chip.leadingAnchor, constant: -OwlDesign.Space.micro),
            ]
        } else {
            constraints.append(stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -OwlDesign.Space.xs))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// True until a real value lands, so a slower source can fill a tile that
    /// a faster one has not reached yet without clobbering it afterwards.
    private(set) var isPlaceholder = true

    func set(_ text: String, detail: String = "", tint: NSColor = OwlDesign.Color.ink) {
        isPlaceholder = false
        value.textColor = tint
        self.detail.stringValue = detail
        self.detail.isHidden = detail.isEmpty
        guard text != target else { return }
        let previous = value.stringValue
        target = text

        // Count between readings that share a unit; anything else just swaps.
        guard let to = OwlDesign.numericParts(text) else {
            value.stringValue = text
            return
        }
        let from = OwlDesign.numericParts(previous)
        let start = (from?.prefix == to.prefix && from?.suffix == to.suffix) ? from!.number : 0
        guard start != to.number else {
            value.stringValue = text
            return
        }
        tween.run(from == nil ? 0.8 : 0.5) { [weak self] t in
            guard let self else { return }
            if t >= 1 {
                self.value.stringValue = text
                return
            }
            let eased = 1 - pow(1 - t, 3)
            let current = start + (to.number - start) * Double(eased)
            self.value.stringValue = to.prefix + String(format: "%.\(to.decimals)f", current) + to.suffix
        }
    }
}

// MARK: - Section card

/// Titled container for a pane section. Content is supplied by the caller and
/// laid out vertically under the heading.
final class OwlSection: NSView {
    let content = NSStackView()

    private var glass: OwlGlass!

    override func layout() {
        super.layout()
        glass.layout(bounds)
    }

    init(title: String, subtitle: String = "", trailing: NSView? = nil) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        glass = OwlGlass(host: layer, radius: OwlDesign.Radius.panel)

        let heading = OwlDesign.text(title, font: OwlDesign.Font.sectionTitle, color: OwlDesign.Color.ink)
        let sub = NSTextField(wrappingLabelWithString: subtitle)
        sub.font = OwlDesign.Font.caption
        sub.textColor = OwlDesign.Color.inkTertiary
        sub.translatesAutoresizingMaskIntoConstraints = false
        sub.isHidden = subtitle.isEmpty

        let titleColumn = NSStackView(views: [heading, sub])
        titleColumn.orientation = .vertical
        titleColumn.alignment = .leading
        titleColumn.spacing = 2

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        var headerViews: [NSView] = [titleColumn, spacer]
        if let trailing { headerViews.append(trailing) }
        let header = NSStackView(views: headerViews)
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = OwlDesign.Space.sm

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = OwlDesign.Space.xs

        let stack = NSStackView(views: [header, content])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = OwlDesign.Space.sm
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OwlDesign.Space.md),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OwlDesign.Space.md),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: OwlDesign.Space.md),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -OwlDesign.Space.md),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            content.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func clear() {
        content.arrangedSubviews.forEach {
            content.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
    }

    /// Full-width child (rows, bars, wrapped text).
    func add(_ view: NSView) {
        content.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    /// Intrinsically sized child. Stretching a segmented control or a button
    /// to the section width centers its content in a sea of empty chrome.
    func addControl(_ view: NSView) {
        content.addArrangedSubview(view)
    }
}

// MARK: - List row

/// Uniform row for the tool panes: title, secondary line, right-hand value,
/// and up to two trailing controls.
final class OwlListRow: NSView {
    private let title = OwlDesign.text("", font: OwlDesign.Font.rowTitle, color: OwlDesign.Color.ink)
    private let subtitle = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let value = OwlDesign.text("", font: OwlDesign.Font.dataStrong, color: OwlDesign.Color.ink, alignment: .right)
    private let controls = NSStackView()
    private var tracking: NSTrackingArea?
    private var hovering = false

    /// `icon` (an app's own icon) wins over `symbol` (a tinted chip).
    init(title: String,
         subtitle: String = "",
         value: String = "",
         icon: NSImage? = nil,
         symbol: String? = nil,
         tint: NSColor = OwlDesign.Color.accent,
         accessories: [NSView] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = OwlDesign.Radius.medium
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        applyState()

        self.title.stringValue = title
        self.subtitle.stringValue = subtitle
        self.subtitle.isHidden = subtitle.isEmpty
        self.subtitle.lineBreakMode = .byTruncatingMiddle
        self.value.stringValue = value
        self.value.isHidden = value.isEmpty

        let text = NSStackView(views: [self.title, self.subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = OwlDesign.Space.xs
        accessories.forEach { controls.addArrangedSubview($0) }

        var views: [NSView] = []
        if let icon {
            let imageView = NSImageView(image: icon)
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.widthAnchor.constraint(equalToConstant: 28).isActive = true
            imageView.heightAnchor.constraint(equalToConstant: 28).isActive = true
            views.append(imageView)
        } else if let symbol {
            views.append(OwlIconChip(symbol: symbol, tint: tint, side: 26))
        }
        views += [text, spacer, self.value, controls]

        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.sm
        row.setCustomSpacing(OwlDesign.Space.sm - 2, after: views[0])
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OwlDesign.Space.sm),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OwlDesign.Space.sm),
            row.topAnchor.constraint(equalTo: topAnchor, constant: OwlDesign.Space.xs),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -OwlDesign.Space.xs),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private func applyState() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.075 : 0.035).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(hovering ? 0.10 : 0.04).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        animateState()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        animateState()
    }

    private func animateState() {
        guard !OwlDesign.Motion.reduced else { return applyState() }
        CATransaction.begin()
        CATransaction.setAnimationDuration(hovering ? 0.12 : 0.25)
        let from = (layer?.presentation()?.backgroundColor, layer?.presentation()?.borderColor)
        applyState()
        for (key, old) in [("backgroundColor", from.0), ("borderColor", from.1)] {
            let anim = CABasicAnimation(keyPath: key)
            anim.fromValue = old
            anim.duration = hovering ? 0.12 : 0.25
            layer?.add(anim, forKey: key)
        }
        CATransaction.commit()
    }
}

// MARK: - Toggle row

/// Label on the left, switch on the right — the System Settings pattern, in
/// place of a column of stock checkboxes.
final class OwlToggleRow: NSView {
    init(title: String, subtitle: String = "", toggle: NSSwitch) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.controlSize = .small

        let label = OwlDesign.text(title, font: OwlDesign.Font.body, color: OwlDesign.Color.ink)
        let sub = OwlDesign.text(subtitle, font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
        sub.isHidden = subtitle.isEmpty
        let text = NSStackView(views: [label, sub])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)

        let row = NSStackView(views: [text, spacer, toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.sm
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Empty note

/// An empty list's placeholder: a muted chip and one line, centred — rather
/// than a stray grey sentence that looks like a leftover label.
final class OwlEmptyNote: NSView {
    init(symbol: String, text: String, tint: NSColor = OwlDesign.Color.accent) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let chip = OwlIconChip(symbol: symbol, tint: tint, side: 34)
        chip.alphaValue = 0.85
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = OwlDesign.Font.body
        label.textColor = OwlDesign.Color.inkSecondary
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView(views: [chip, label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = OwlDesign.Space.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: OwlDesign.Space.md),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -OwlDesign.Space.md),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Scroller

/// Legacy (always-visible) scrollers paint a light slot that reads as a seam
/// down the right edge of a dark panel. The knob is kept; the slot is not.
final class OwlScroller: NSScroller {
    /// Without this, AppKit treats any NSScroller subclass as legacy-only and
    /// pins a permanent grey bar down the view even when overlay scrollers
    /// are the system setting.
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    /// A slim rounded thumb instead of the stock one, for the legacy-scroller
    /// case (a mouse attached, or "always show scroll bars").
    override func drawKnob() {
        let knob = rect(for: .knob)
        guard knob.height > 0, knob.width > 0 else { return }
        let vertical = bounds.height > bounds.width
        let thickness: CGFloat = 5
        let pill = vertical
            ? NSRect(x: knob.maxX - thickness - 3, y: knob.minY + 3, width: thickness, height: knob.height - 6)
            : NSRect(x: knob.minX + 3, y: knob.maxY - thickness - 3, width: knob.width - 6, height: thickness)
        NSColor.white.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: pill, xRadius: thickness / 2, yRadius: thickness / 2).fill()
    }
}

// MARK: - Flipped container

/// Document view for scrollable lists. AppKit's default bottom-left origin
/// stacks list content upward, which puts the first row at the *bottom* of a
/// scroll view; flipping is what makes a list read top-down.
final class OwlFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Hoverable row base

/// Shared hover/selection plumbing for the sidebar rows and category cards.
class OwlHoverView: NSView {
    var onClick: (() -> Void)?
    private(set) var hovering = false
    private(set) var selected = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSelected(_ value: Bool) {
        guard selected != value else { return }
        selected = value
        applyState()
    }

    /// Subclasses override to paint their rest/hover/selected surfaces.
    func applyState() { needsDisplay = true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        OwlDesign.Motion.crossfade(layer, duration: 0.14)
        applyState()
        hoverChanged()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        OwlDesign.Motion.crossfade(layer, duration: 0.24)
        applyState()
        hoverChanged()
    }

    /// Subclasses override for motion (lift, glow) on top of the repaint.
    func hoverChanged() {}

    /// Acts on mouse-down, as before: a live scan rebuilds these rows several
    /// times a second, and a rebuild between down and up would eat a click
    /// that waited for mouse-up. The press dip is purely visual.
    override func mouseDown(with event: NSEvent) {
        OwlDesign.Motion.spring(layer, "transform",
                                to: NSValue(caTransform3D: OwlDesign.Motion.centeredTransform(bounds, scale: 0.975)),
                                damping: 22, stiffness: 520)
        onClick?()
    }

    override func mouseUp(with event: NSEvent) {
        OwlDesign.Motion.spring(layer, "transform", to: NSValue(caTransform3D: CATransform3DIdentity),
                                damping: 12, stiffness: 300)
        hoverChanged()
    }
}

// MARK: - Aurora background

/// Four large, very soft colour fields that drift on long, out-of-phase loops.
/// Composited by Core Animation — nothing is redrawn per frame — and frozen in
/// place under Reduce Motion.
final class OwlAuroraView: NSView {
    private struct Blob {
        let layer: CAGradientLayer
        let anchor: CGPoint      // unit position in the view
        let scale: CGFloat       // radius as a fraction of the longer side
        let drift: CGSize        // travel as a fraction of the longer side
        let period: CFTimeInterval
    }

    private var blobs: [Blob] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = OwlDesign.Color.page.cgColor
        layer?.masksToBounds = true

        let specs: [(NSColor, CGFloat, CGPoint, CGFloat, CGSize, CFTimeInterval)] = [
            (OwlDesign.Color.accent, 0.34, CGPoint(x: 0.10, y: 0.95), 0.46, CGSize(width: 0.10, height: -0.08), 23),
            (OwlDesign.Color.accentDeep, 0.30, CGPoint(x: 0.92, y: 1.00), 0.48, CGSize(width: -0.12, height: -0.06), 29),
            (OwlDesign.Color.accentGlow, 0.18, CGPoint(x: 0.78, y: 0.12), 0.50, CGSize(width: -0.08, height: 0.10), 31),
            (OwlDesign.Color.category4, 0.16, CGPoint(x: 0.18, y: 0.06), 0.44, CGSize(width: 0.12, height: 0.06), 37),
        ]
        for (color, alpha, anchor, scale, drift, period) in specs {
            let blob = CAGradientLayer()
            blob.type = .radial
            blob.startPoint = CGPoint(x: 0.5, y: 0.5)
            blob.endPoint = CGPoint(x: 1, y: 1)
            blob.colors = [color.withAlphaComponent(alpha).cgColor,
                           color.withAlphaComponent(alpha * 0.45).cgColor,
                           color.withAlphaComponent(0).cgColor]
            blob.locations = [0, 0.4, 1]
            layer?.addSublayer(blob)
            blobs.append(Blob(layer: blob, anchor: anchor, scale: scale, drift: drift, period: period))
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var allowsVibrancy: Bool { false }

    override func layout() {
        super.layout()
        let side = max(bounds.width, bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for blob in blobs {
            let diameter = side * blob.scale * 2
            blob.layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            blob.layer.position = CGPoint(x: bounds.width * blob.anchor.x, y: bounds.height * blob.anchor.y)
        }
        CATransaction.commit()
        startDrift(side: side)
    }

    private var driftSide: CGFloat = 0

    private func startDrift(side: CGFloat) {
        guard !OwlDesign.Motion.reduced, side > 0, abs(side - driftSide) > 40 else { return }
        driftSide = side
        for blob in blobs {
            let dx = side * blob.drift.width
            let dy = side * blob.drift.height
            let move = CAKeyframeAnimation(keyPath: "transform")
            move.values = [
                CATransform3DIdentity,
                CATransform3DScale(CATransform3DMakeTranslation(dx, dy * 0.4, 0), 1.08, 1.08, 1),
                CATransform3DScale(CATransform3DMakeTranslation(dx * 0.3, dy, 0), 0.94, 0.94, 1),
                CATransform3DIdentity,
            ].map { NSValue(caTransform3D: $0) }
            move.keyTimes = [0, 0.35, 0.7, 1]
            move.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 3)
            move.duration = blob.period
            move.repeatCount = .infinity
            blob.layer.add(move, forKey: "drift")
        }
    }
}

// MARK: - Confirmation sheet

/// The app's own confirmation dialog for destructive actions. NSAlert is 260pt
/// wide on current macOS and lays its accessory view out with frames, so a
/// file list attached to it overflowed and painted over the warning text. This
/// sheet is laid out with Auto Layout end to end and speaks the same visual
/// language as the dashboard.
///
/// Keyboard: Esc always cancels. Return confirms only for reversible actions
/// (`.reversible`); a permanent delete has to be clicked.
final class OwlConfirmSheet: NSObject {
    struct Row {
        var symbol: String
        var tint: NSColor
        var title: String
        var detail: String
        var value: String
        var note: String = ""
        var noteTint: NSColor = OwlDesign.Color.inkTertiary
    }

    struct Note {
        var symbol: String
        var tint: NSColor
        var text: String
    }

    /// What the sheet says, recomputed as apps are ticked.
    struct Summary {
        var title: String
        var headline: String
        var canConfirm: Bool
    }

    enum Tone {
        /// Cannot be undone: red badge, danger button, no Return shortcut.
        case destructive
        /// Recoverable (Trash): brand badge, primary button, Return confirms.
        case reversible
    }

    /// Sheets are not retained by AppKit; keep each one alive until it ends.
    private static var live: [OwlConfirmSheet] = []

    private let panel: OwlSheetPanel
    private let completion: (Bool) -> Void
    private weak var parent: NSWindow?
    private var listRows: [NSView] = []
    private var ticked: Set<String> = []
    private var onTick: ((Set<String>) -> Summary)?
    private var applySummary: ((Summary) -> Void)?

    static func present(on window: NSWindow?,
                        tone: Tone,
                        title: String,
                        headline: String,
                        subtitle: String,
                        notes: [Note],
                        rows: [Row],
                        overflow: Int = 0,
                        confirmTitle: String,
                        confirmSymbol: String,
                        apps: [RunningAppChoice] = [],
                        onTick: ((Set<String>) -> Summary)? = nil,
                        completion: @escaping (Bool) -> Void) {
        let sheet = OwlConfirmSheet(tone: tone, title: title, headline: headline, subtitle: subtitle,
                                    notes: notes, rows: rows, overflow: overflow,
                                    confirmTitle: confirmTitle, confirmSymbol: confirmSymbol,
                                    apps: apps, onTick: onTick, completion: completion)
        live.append(sheet)
        sheet.show(on: window)
    }

    private init(tone: Tone, title: String, headline: String, subtitle: String,
                 notes: [Note], rows: [Row], overflow: Int,
                 confirmTitle: String, confirmSymbol: String,
                 apps: [RunningAppChoice], onTick: ((Set<String>) -> Summary)?,
                 completion: @escaping (Bool) -> Void) {
        self.completion = completion
        self.onTick = onTick
        panel = OwlSheetPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 400),
                              styleMask: [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init()
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = OwlDesign.Color.pageRaised
        panel.onCancel = { [weak self] in self?.finish(false) }

        let toneColor = tone == .destructive ? OwlDesign.Color.risky : OwlDesign.Color.accent
        let root = OwlSheetBackground(tint: toneColor)

        // Header ------------------------------------------------------------
        let badge = OwlIconChip(symbol: tone == .destructive ? "trash.fill" : "arrow.uturn.backward.circle.fill",
                                tint: toneColor, side: 52)
        badge.layer?.shadowColor = toneColor.cgColor
        badge.layer?.shadowOpacity = 0.55
        badge.layer?.shadowRadius = 16
        badge.layer?.shadowOffset = CGSize(width: 0, height: -4)
        badge.layer?.masksToBounds = false

        let titleLabel = OwlDesign.text(title, font: NSFont.systemFont(ofSize: 17, weight: .semibold),
                                        color: OwlDesign.Color.ink)
        let headlineLabel = OwlDesign.text(headline,
                                           font: NSFont.monospacedDigitSystemFont(ofSize: 30, weight: .bold),
                                           color: tone == .destructive
                                               ? (OwlDesign.Color.risky.blended(withFraction: 0.25, of: .white) ?? OwlDesign.Color.risky)
                                               : OwlDesign.Color.ink)
        let subtitleLabel = OwlDesign.text(subtitle, font: OwlDesign.Font.label, color: OwlDesign.Color.inkSecondary)
        let headerText = NSStackView(views: [titleLabel, headlineLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 2
        let header = NSStackView(views: [badge, headerText])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = OwlDesign.Space.md

        // Notes ----------------------------------------------------------------
        let notesStack = NSStackView()
        notesStack.orientation = .vertical
        notesStack.alignment = .leading
        notesStack.spacing = 6
        for note in notes {
            notesStack.addArrangedSubview(Self.callout(note))
        }

        // Running apps -----------------------------------------------------------
        let appsStack = NSStackView()
        appsStack.orientation = .vertical
        appsStack.alignment = .leading
        appsStack.spacing = 2
        for app in apps { appsStack.addArrangedSubview(appRow(app)) }
        // A long list of apps must not push the buttons off the screen.
        let appsDocument = OwlFlippedView()
        appsDocument.translatesAutoresizingMaskIntoConstraints = false
        appsStack.translatesAutoresizingMaskIntoConstraints = false
        appsDocument.addSubview(appsStack)
        let appsScroll = NSScrollView()
        appsScroll.translatesAutoresizingMaskIntoConstraints = false
        appsScroll.drawsBackground = false
        appsScroll.borderType = .noBorder
        appsScroll.hasVerticalScroller = true
        appsScroll.verticalScroller = OwlScroller()
        appsScroll.scrollerStyle = .overlay
        appsScroll.documentView = appsDocument
        NSLayoutConstraint.activate([
            appsStack.leadingAnchor.constraint(equalTo: appsDocument.leadingAnchor),
            appsStack.trailingAnchor.constraint(equalTo: appsDocument.trailingAnchor),
            appsStack.topAnchor.constraint(equalTo: appsDocument.topAnchor),
            appsStack.bottomAnchor.constraint(equalTo: appsDocument.bottomAnchor),
            appsDocument.widthAnchor.constraint(equalTo: appsScroll.contentView.widthAnchor),
            appsScroll.heightAnchor.constraint(equalToConstant: min(CGFloat(apps.count) * 42, 210)),
        ])
        for row in appsStack.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: appsStack.widthAnchor).isActive = true
        }

        // Item list ------------------------------------------------------------
        let list = OwlPanel(cornerRadius: OwlDesign.Radius.medium + 2)
        let rowStack = NSStackView()
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 2
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows {
            let view = Self.itemRow(row)
            rowStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
            listRows.append(view)
        }
        if overflow > 0 {
            let more = OwlDesign.text("…and \(overflow) more", font: OwlDesign.Font.caption,
                                      color: OwlDesign.Color.inkTertiary)
            rowStack.addArrangedSubview(more)
        }
        let document = OwlFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rowStack)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.verticalScroller = OwlScroller()
        scroll.scrollerStyle = .overlay
        scroll.documentView = document
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        list.addSubview(scroll)
        let listHeight = min(CGFloat(rows.count) * 44 + (overflow > 0 ? 20 : 0) + 14, 232)
        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 6),
            rowStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -6),
            rowStack.topAnchor.constraint(equalTo: document.topAnchor),
            rowStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            scroll.leadingAnchor.constraint(equalTo: list.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: list.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: list.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: list.bottomAnchor),
            list.heightAnchor.constraint(equalToConstant: listHeight),
        ])

        // Buttons ----------------------------------------------------------------
        let cancel = OwlButton("Cancel", variant: .secondary)
        cancel.target = self
        cancel.action = #selector(cancelPressed)
        cancel.keyEquivalent = "\u{1b}"
        let confirm = OwlButton(confirmTitle,
                                variant: tone == .destructive ? .danger : .primary,
                                symbol: confirmSymbol)
        confirm.target = self
        confirm.action = #selector(confirmPressed)
        if tone == .reversible { confirm.keyEquivalent = "\r" }
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let hint = OwlDesign.text(tone == .destructive ? "esc to cancel" : "esc to cancel · ↩ to confirm",
                                  font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
        let buttons = NSStackView(views: [hint, spacer, cancel, confirm])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = OwlDesign.Space.xs
        confirm.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true

        // Assembly ------------------------------------------------------------
        let column = NSStackView(views: [header] + (notes.isEmpty ? [] : [notesStack])
            + (apps.isEmpty ? [] : [appsScroll]) + [list, buttons])
        applySummary = { summary in
            titleLabel.stringValue = summary.title
            headlineLabel.stringValue = summary.headline
            confirm.isEnabled = summary.canConfirm
        }
        if let onTick { applySummary?(onTick([])) }
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = OwlDesign.Space.md
        column.setCustomSpacing(OwlDesign.Space.lg, after: list)
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        var constraints = [
            root.widthAnchor.constraint(equalToConstant: 540),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: OwlDesign.Space.lg),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -OwlDesign.Space.lg),
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: OwlDesign.Space.lg + 4),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -OwlDesign.Space.lg),
        ]
        for view in column.arrangedSubviews where view !== header {
            constraints.append(view.widthAnchor.constraint(equalTo: column.widthAnchor))
        }
        for callout in notesStack.arrangedSubviews {
            constraints.append(callout.widthAnchor.constraint(equalTo: notesStack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        panel.contentView = root
        root.layoutSubtreeIfNeeded()
        panel.setContentSize(root.fittingSize)
        panel.initialFirstResponder = cancel
    }

    private func show(on window: NSWindow?) {
        parent = window
        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
        // Rows fade up once the sheet has started sliding in.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            for (index, row) in (self?.listRows ?? []).prefix(10).enumerated() {
                OwlDesign.Motion.reveal(row, delay: Double(index) * 0.03, distance: 6)
            }
        }
    }

    @objc private func appToggled(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue else { return }
        if sender.state == .on { ticked.insert(path) } else { ticked.remove(path) }
        if let summary = onTick?(ticked) { applySummary?(summary) }
    }

    private func appRow(_ app: RunningAppChoice) -> NSView {
        let box = NSButton(checkboxWithTitle: "", target: self, action: #selector(appToggled(_:)))
        box.identifier = NSUserInterfaceItemIdentifier(app.path)
        box.isEnabled = app.canQuit
        box.setAccessibilityLabel(app.canQuit ? "Quit and reopen \(app.name)" : "\(app.name), can't be closed from here")
        let icon = NSImageView()
        icon.image = app.icon ?? OwlDesign.symbolImage("app.dashed", size: 16, weight: .regular)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let name = OwlDesign.text(app.canQuit ? "Quit and reopen \(app.name)" : app.name,
                                  font: OwlDesign.Font.rowTitle,
                                  color: app.canQuit ? OwlDesign.Color.ink : OwlDesign.Color.inkSecondary)
        let text = NSStackView(views: [name])
        if let caution = app.caution {
            let detail = OwlDesign.text(caution, font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary)
            detail.lineBreakMode = .byTruncatingTail
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addArrangedSubview(detail)
        }
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let count = app.itemIds.count
        let value = OwlDesign.text("\(count) item\(count == 1 ? "" : "s") · \(formatBytes(app.bytes))",
                                   font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary, alignment: .right)
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [box, icon, text, spacer, value])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.xs
        row.heightAnchor.constraint(equalToConstant: 40).isActive = true
        return row
    }

    @objc private func cancelPressed() { finish(false) }
    @objc private func confirmPressed() { finish(true) }

    private func finish(_ confirmed: Bool) {
        if let parent {
            parent.endSheet(panel)
        } else {
            panel.orderOut(nil)
        }
        completion(confirmed)
        Self.live.removeAll { $0 === self }
    }

    private static func callout(_ note: Note) -> NSView {
        let box = OwlPanel(cornerRadius: OwlDesign.Radius.medium,
                           fill: note.tint.withAlphaComponent(0.10),
                           stroke: note.tint.withAlphaComponent(0.35))
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = OwlDesign.symbolImage(note.symbol, size: 13, weight: .bold)
        icon.contentTintColor = note.tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let label = NSTextField(wrappingLabelWithString: note.text)
        label.font = OwlDesign.Font.label
        label.textColor = OwlDesign.Color.ink
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = OwlDesign.Space.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: OwlDesign.Space.sm),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -OwlDesign.Space.sm),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
        ])
        return box
    }

    private static func itemRow(_ row: Row) -> NSView {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        let chip = OwlIconChip(symbol: row.symbol, tint: row.tint, side: 24)
        let title = OwlDesign.text(row.title, font: OwlDesign.Font.rowTitle, color: OwlDesign.Color.ink)
        var detailText = row.detail
        if !row.note.isEmpty { detailText = "\(row.note)  ·  \(detailText)" }
        let detail = OwlDesign.text(detailText, font: OwlDesign.Font.caption,
                                    color: row.note.isEmpty ? OwlDesign.Color.inkTertiary : row.noteTint)
        detail.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text = NSStackView(views: [title, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let value = OwlDesign.text(row.value, font: OwlDesign.Font.dataStrong, color: OwlDesign.Color.ink,
                                   alignment: .right)
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        value.setContentHuggingPriority(.required, for: .horizontal)
        // Sizes form a right-aligned column, so they can be compared at a glance.
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [chip, text, spacer, value])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = OwlDesign.Space.sm
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            view.heightAnchor.constraint(equalToConstant: 42),
        ])
        return view
    }
}

/// Esc reaches `cancelOperation` even when no button claims it.
private final class OwlSheetPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Dark sheet body with a soft glow of the action's colour behind the header.
private final class OwlSheetBackground: NSView {
    private let glow = CAGradientLayer()

    init(tint: NSColor) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = OwlDesign.Color.pageRaised.cgColor
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        glow.colors = [tint.withAlphaComponent(0.30).cgColor,
                       tint.withAlphaComponent(0.08).cgColor,
                       tint.withAlphaComponent(0).cgColor]
        glow.locations = [0, 0.45, 1]
        layer?.addSublayer(glow)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = CGRect(x: -140, y: bounds.maxY - 230, width: 420, height: 360)
        CATransaction.commit()
    }
}
