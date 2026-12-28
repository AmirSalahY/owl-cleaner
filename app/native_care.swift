// The care side of the dashboard: the disk bar on the home screen, and the
// Security, Quick Clean and Slim Apps panes.

import Cocoa

extension OwlAPI {
    /// POST whose failure matters to the user. The plain `post` treats an HTTP
    /// error as success; this one hands back the server's message. The long
    /// timeout covers admin password prompts and slow checks.
    func action(_ path: String, body: [String: Any] = [:],
                completion: @escaping (_ error: String?, _ reply: [String: Any]) -> Void) {
        var req = request(path)
        req.httpMethod = "POST"
        req.timeoutInterval = 900
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, response, error in
            let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            let ok = (response as? HTTPURLResponse).map { $0.statusCode < 300 } ?? false
            let message = ok ? nil : (reply["error"] as? String ?? error?.localizedDescription ?? "It didn't work. Try again.")
            DispatchQueue.main.async { completion(message, reply) }
        }.resume()
    }
}

// MARK: - Disk bar

/// The whole disk as one bar with a clickable legend.
final class OwlDiskBar: NSView {
    struct Segment {
        let id: String
        let title: String
        let bytes: Double
        let color: NSColor
        var clickable = true
        var hint = ""
    }

    var onSelect: ((String) -> Void)?

    private final class Bar: NSView {
        var segments: [Segment] = []
        var shown: [CGFloat] = []
        var onSelect: ((String) -> Void)?
        private let tween = OwlTween()

        func set(_ next: [Segment]) {
            let total = max(next.reduce(0) { $0 + $1.bytes }, 1)
            // Anything non-zero stays visible: a floor, paid for by the rest.
            let floor: CGFloat = 0.008
            let raw = next.map { CGFloat($0.bytes / total) }
            let small = raw.filter { $0 > 0 && $0 < floor }
            let scale = (1 - floor * CGFloat(small.count)) / max(1 - small.reduce(0, +), 0.0001)
            let target = raw.map { $0 <= 0 ? 0 : $0 < floor ? floor : $0 * scale }
            let from = shown.count == target.count ? shown : target.map { _ in 0 }
            segments = next
            needsDisplay = true
            guard from != target else { return }
            guard !OwlDesign.Motion.reduced else { shown = target; return }
            tween.run(0.6) { [weak self] t in
                let eased = 1 - pow(1 - t, 3)
                self?.shown = zip(from, target).map { $0 + ($1 - $0) * eased }
                self?.needsDisplay = true
            }
        }

        private func rects() -> [NSRect] {
            var x: CGFloat = 0
            return shown.map { f in
                defer { x += bounds.width * f }
                return NSRect(x: x, y: 0, width: bounds.width * f, height: bounds.height)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            let clip = NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9)
            clip.addClip()
            NSColor.white.withAlphaComponent(0.05).setFill()
            bounds.fill()
            guard shown.count == segments.count else { return }
            for (rect, segment) in zip(rects(), segments) where rect.width > 0 {
                segment.color.setFill()
                NSRect(x: rect.minX, y: 0, width: max(rect.width - 2, 2), height: rect.height).fill()
            }
        }

        override func mouseDown(with event: NSEvent) {
            let x = convert(event.locationInWindow, from: nil).x
            guard let i = rects().firstIndex(where: { $0.minX <= x && x < $0.maxX }),
                  i < segments.count, segments[i].clickable else { return }
            onSelect?(segments[i].id)
        }
    }

    private let bar = Bar()
    private let legend = NSStackView()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.onSelect = { [weak self] in self?.onSelect?($0) }
        legend.orientation = .horizontal
        legend.alignment = .top
        legend.distribution = .fillProportionally
        legend.spacing = OwlDesign.Space.md
        legend.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        addSubview(legend)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 30),
            legend.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: OwlDesign.Space.sm),
            legend.leadingAnchor.constraint(equalTo: leadingAnchor),
            legend.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            legend.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ segments: [Segment]) {
        bar.set(segments)
        legend.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for segment in segments {
            let button = NSButton(title: "", target: self, action: #selector(pick(_:)))
            button.isBordered = false
            button.identifier = NSUserInterfaceItemIdentifier(segment.id)
            button.toolTip = segment.hint.isEmpty ? nil : segment.hint
            button.alignment = .left
            button.setAccessibilityLabel("\(segment.title), \(formatBytes(segment.bytes))")
            if !segment.clickable { button.refusesFirstResponder = true }
            let swatch = NSImage(size: NSSize(width: 14, height: 10), flipped: false) { _ in
                segment.color.setFill()
                NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 10, height: 10), xRadius: 3, yRadius: 3).fill()
                return true
            }
            button.image = swatch
            button.imagePosition = .imageLeading
            let text = NSMutableAttributedString(
                string: segment.title + "  ",
                attributes: [.font: OwlDesign.Font.label, .foregroundColor: OwlDesign.Color.inkSecondary])
            text.append(NSAttributedString(
                string: formatBytes(segment.bytes),
                attributes: [.font: OwlDesign.Font.data, .foregroundColor: OwlDesign.Color.ink]))
            button.attributedTitle = text
            legend.addArrangedSubview(button)
        }
    }

    @objc private func pick(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              bar.segments.first(where: { $0.id == id })?.clickable == true else { return }
        onSelect?(id)
    }
}

// MARK: - Navigation tile

/// A home-screen shortcut to a tool: what it is, and its current state.
final class OwlNavTile: OwlHoverView {
    private let chip: OwlIconChip
    private let detail = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary)
    private let symbol: String
    private let name: String

    init(title: String, symbol: String) {
        self.symbol = symbol
        name = title
        chip = OwlIconChip(symbol: symbol, tint: OwlDesign.Color.accent, side: 32)
        super.init(frame: .zero)
        layer?.cornerRadius = OwlDesign.Radius.large
        layer?.borderWidth = 1
        let label = OwlDesign.text(title, font: OwlDesign.Font.sectionTitle, color: OwlDesign.Color.ink)
        for field in [label, detail] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = NSStackView(views: [label, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        let row = NSStackView(views: [chip, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.sm
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OwlDesign.Space.md),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -OwlDesign.Space.sm),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 68),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        applyState()
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ text: String, tint: NSColor) {
        detail.stringValue = text
        chip.configure(symbol: symbol, tint: tint)
        setAccessibilityLabel("\(name), \(text)")
    }

    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func applyState() {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(hovering ? 0.095 : 0.055).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(hovering ? 0.18 : 0.08).cgColor
    }
}

// MARK: - Detail row

/// A finding: title, a wrapping explanation, and optional buttons. The plain
/// list row truncates, and an explanation that is cut off explains nothing.
final class OwlFindingRow: NSView {
    init(title: String, detail: String, path: String = "", symbol: String, tint: NSColor, accessories: [NSView] = []) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = OwlDesign.Radius.medium
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.035).cgColor

        let name = OwlDesign.text(title, font: OwlDesign.Font.rowTitle, color: OwlDesign.Color.ink)
        let body = NSTextField(wrappingLabelWithString: detail)
        body.font = OwlDesign.Font.caption
        body.textColor = OwlDesign.Color.inkSecondary
        body.isHidden = detail.isEmpty
        let where_ = OwlDesign.text(path, font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
        where_.lineBreakMode = .byTruncatingMiddle
        where_.toolTip = path
        where_.isHidden = path.isEmpty
        let text = NSStackView(views: [name, body, where_])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for field in [name, body, where_] {
            field.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        }
        let chip = OwlIconChip(symbol: symbol, tint: tint, side: 26)
        let buttons = NSStackView(views: accessories)
        buttons.orientation = .horizontal
        buttons.spacing = OwlDesign.Space.xs
        for view in [chip, text, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: OwlDesign.Space.sm),
            chip.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: OwlDesign.Space.sm),
            text.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -OwlDesign.Space.sm),
            text.topAnchor.constraint(equalTo: topAnchor, constant: OwlDesign.Space.xs),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -OwlDesign.Space.xs),
            body.widthAnchor.constraint(equalTo: text.widthAnchor),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -OwlDesign.Space.sm),
            buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        if accessories.isEmpty { buttons.widthAnchor.constraint(equalToConstant: 0).isActive = true }
        // Stack views have their own hugging, separate from the view's.
        buttons.setHuggingPriority(.required, for: .horizontal)
        text.setHuggingPriority(.init(1), for: .horizontal)
        for field in [name, body, where_] { field.setContentHuggingPriority(.init(1), for: .horizontal) }
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Closure-backed button, so list rows can capture what they act on.
final class OwlActionButton: NSObject {
    static func make(_ title: String, variant: OwlButton.Variant = .secondary, symbol: String? = nil,
                     _ handler: @escaping (OwlButton) -> Void) -> OwlButton {
        let button = OwlButton(title, variant: variant, symbol: symbol)
        let target = OwlActionButton(handler)
        button.target = target
        button.action = #selector(fire(_:))
        objc_setAssociatedObject(button, &key, target, .OBJC_ASSOCIATION_RETAIN)
        return button
    }
    private static var key: UInt8 = 0
    private let handler: (OwlButton) -> Void
    private init(_ handler: @escaping (OwlButton) -> Void) { self.handler = handler }
    @objc private func fire(_ sender: NSButton) { if let b = sender as? OwlButton { handler(b) } }
}

// MARK: - Security

final class OwlSecurityPane: OwlPane {
    private struct Check: Decodable { let title: String; let status: String; let detail: String?; let url: String? }
    private struct AppFinding: Decodable { let name: String; let path: String; let level: String; let reasons: [String] }
    private struct Outdated: Decodable { let name: String; let installed: String?; let latest: String? }
    private struct Apps: Decodable { let total: Int; let flagged: [AppFinding]; let outdated: [Outdated]; let brewAvailable: Bool }
    private struct StartupItem: Decodable {
        let file: String?; let name: String; let scope: String; let disabled: Bool; let label: String
        let program: String; let signedBy: String?; let level: String; let reasons: [String]
    }
    private struct Startup: Decodable { let items: [StartupItem]; let unreadable: [String] }
    private struct Vulnerability: Decodable {
        let name: String; let version: String; let ecosystem: String; let severity: String
        let summary: String; let url: String; let count: Int; let fixed: String?; let projects: [String]
    }
    private struct Deps: Decodable {
        let lockfiles: Int; let packages: Int; let skipped: Int; let unreadable: Int; let missingDetails: Int
        let findings: [Vulnerability]
    }
    private struct Response: Decodable {
        let checked: Bool; let running: Bool; let error: String?
        let mac: [Check]?; let apps: Apps?; let startup: Startup?
        let deps: Deps?; let depsRunning: Bool; let online: Bool
    }

    private let recheck = OwlButton("Check Again", variant: .secondary, symbol: "arrow.clockwise")
    private let depsButton = OwlButton("Check Projects", variant: .secondary)
    private let onlineSwitch = NSSwitch()
    private let macSection: OwlSection
    private let startupSection = OwlSection(title: "Startup items",
        subtitle: "Everything that starts by itself. A flag means it's worth a look, not that it's harmful.")
    private let appsSection = OwlSection(title: "Apps", subtitle: "Signatures, Intel-only apps and Homebrew updates")
    private let depsSection: OwlSection
    private let depsResults = NSStackView()
    private let depsError = NSTextField(wrappingLabelWithString: "")
    private var showAllStartup = false
    private var last: Response?

    override init(api: OwlAPI) {
        macSection = OwlSection(title: "This Mac", subtitle: "Built-in protections", trailing: recheck)
        depsSection = OwlSection(title: "Project vulnerabilities",
                                 subtitle: "Known security problems in the packages your projects use",
                                 trailing: depsButton)
        super.init(api: api)
        recheck.target = self
        recheck.action = #selector(runCheck)
        depsButton.target = self
        depsButton.action = #selector(runDeps)
        onlineSwitch.target = self
        onlineSwitch.action = #selector(toggleOnline)
        depsSection.add(OwlToggleRow(title: "Check online with OSV.dev",
                                     subtitle: "Sends package names and versions. Never your code, project names or paths.",
                                     toggle: onlineSwitch))
        depsError.font = OwlDesign.Font.caption
        depsError.textColor = OwlDesign.Color.risky
        depsError.isHidden = true
        depsSection.add(depsError)
        depsResults.orientation = .vertical
        depsResults.alignment = .leading
        depsResults.spacing = OwlDesign.Space.xs
        depsSection.add(depsResults)
        for section in [macSection, startupSection, appsSection, depsSection] { add(section) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { reload() }

    /// Also called by the dashboard when the server reports progress.
    func reload() {
        api.get("api/security", as: Response.self) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let r):
                self.last = r
                self.render(r)
                if !r.checked && !r.running && r.error == nil { self.runCheck() }
            case .failure:
                self.macSection.clear()
                self.macSection.add(self.note("Couldn't load the security check. Try Check Again."))
            }
        }
    }

    @objc private func runCheck() {
        recheck.isEnabled = false
        recheck.title = "Checking…"
        api.action("api/security/run") { [weak self] _, _ in self?.reload() }
    }

    @objc private func toggleOnline() {
        let on = onlineSwitch.state == .on
        api.action("api/settings", body: ["settings": ["care": ["onlineVulnCheck": on]]]) { [weak self] error, _ in
            if error != nil { self?.onlineSwitch.state = on ? .off : .on }
            self?.depsButton.isEnabled = self?.onlineSwitch.state == .on
        }
    }

    @objc private func runDeps() {
        depsButton.isEnabled = false
        depsButton.title = "Checking…"
        depsError.isHidden = true
        api.action("api/security/deps") { [weak self] error, _ in
            self?.depsError.stringValue = error ?? ""
            self?.depsError.isHidden = error == nil
            self?.reload()
        }
    }

    private static func look(_ level: String) -> (String, NSColor) {
        switch level {
        case "bad", "critical", "high": return ("exclamationmark.triangle.fill", OwlDesign.Color.risky)
        case "warn", "medium": return ("exclamationmark.circle.fill", OwlDesign.Color.caution)
        case "ok": return ("checkmark", OwlDesign.Color.safe)
        default: return ("info.circle.fill", OwlDesign.Color.category6)
        }
    }

    private func finder(_ path: String) -> OwlButton {
        OwlActionButton.make("Show in Finder", variant: .ghost) { _ in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    private func render(_ r: Response) {
        recheck.isEnabled = !r.running
        recheck.title = r.running ? "Checking…" : "Check Again"

        macSection.clear()
        if let error = r.error { macSection.add(note("The check stopped early: \(error)")) }
        if let checks = r.mac {
            for c in checks {
                let (symbol, tint) = Self.look(c.status)
                var buttons: [NSView] = []
                if let link = c.url, let url = URL(string: link) {
                    buttons = [OwlActionButton.make("Open Settings") { _ in NSWorkspace.shared.open(url) }]
                }
                macSection.add(OwlFindingRow(title: c.title, detail: c.detail ?? "", symbol: symbol, tint: tint, accessories: buttons))
            }
        } else {
            macSection.add(note("Checking this Mac…"))
        }

        renderStartup(r.startup)
        renderApps(r.apps)

        onlineSwitch.state = r.online ? .on : .off
        depsButton.isEnabled = r.online && !r.depsRunning
        depsButton.title = r.depsRunning ? "Checking…" : "Check Projects"
        renderDeps(r)
    }

    private func renderStartup(_ startup: Startup?) {
        startupSection.clear()
        guard let startup else { startupSection.add(note("Checking startup items…")); return }
        let flagged = startup.items.filter { $0.level != "ok" && !$0.disabled }
        let quiet = startup.items.count - flagged.count
        if flagged.isEmpty {
            startupSection.add(OwlEmptyNote(symbol: "checkmark", text: "Nothing unusual starts by itself.", tint: OwlDesign.Color.safe))
        }
        for item in showAllStartup ? startup.items : flagged {
            let scope: String
            switch item.scope {
            case "system": scope = "Runs with full system access"
            case "all-users": scope = "Starts for every user"
            case "cron": scope = "Scheduled with cron"
            default: scope = "Starts for you"
            }
            var facts = item.reasons
            facts.append(scope + (item.signedBy.map { ", signed by \($0)" } ?? "") + ".")
            var buttons: [NSView] = []
            if let file = item.file {
                buttons.append(finder(file))
                if item.scope == "user" {
                    buttons.append(OwlActionButton.make(item.disabled ? "Turn On" : "Turn Off") { [weak self] button in
                        button.isEnabled = false
                        self?.api.action("api/launchagents/toggle", body: ["file": item.name, "enable": item.disabled]) { error, _ in
                            if let error { self?.report("Couldn't change \(item.label): \(error)", in: self!.startupSection); return }
                            self?.runCheck()
                        }
                    })
                }
            }
            let (symbol, tint) = Self.look(item.disabled ? "off" : item.level)
            startupSection.add(OwlFindingRow(title: item.label + (item.disabled ? " (off)" : ""),
                                             detail: facts.joined(separator: " "), path: item.program,
                                             symbol: symbol, tint: tint, accessories: buttons))
        }
        if quiet > 0 {
            startupSection.addControl(OwlActionButton.make(
                showAllStartup ? "Show Flagged Only" : "Show \(quiet) Other Startup Item\(quiet == 1 ? "" : "s")", variant: .ghost
            ) { [weak self] _ in
                guard let self else { return }
                self.showAllStartup.toggle()
                self.renderStartup(self.last?.startup)
            })
        }
        if flagged.contains(where: { $0.scope == "system" || $0.scope == "all-users" }) {
            startupSection.add(note("System-wide items need an admin password to change. The cleanest way to remove one is its app's own uninstaller."))
        }
        for dir in startup.unreadable { startupSection.add(note("Couldn't read \(dir).")) }
    }

    private func renderApps(_ apps: Apps?) {
        appsSection.clear()
        guard let apps else { appsSection.add(note("Checking apps. This takes a few seconds…")); return }
        if apps.flagged.isEmpty {
            appsSection.add(OwlEmptyNote(symbol: "checkmark", text: "All \(apps.total) apps are signed and intact.", tint: OwlDesign.Color.safe))
        }
        for app in apps.flagged {
            let (symbol, tint) = Self.look(app.level)
            appsSection.add(OwlFindingRow(title: app.name, detail: app.reasons.joined(separator: " "),
                                          symbol: symbol, tint: tint, accessories: [finder(app.path)]))
        }
        if !apps.outdated.isEmpty {
            let names = apps.outdated.prefix(6).map { "\($0.name) \($0.latest ?? "")" }.joined(separator: ", ")
            let more = apps.outdated.count > 6 ? " and \(apps.outdated.count - 6) more" : ""
            let copy = OwlActionButton.make("Copy Command") { button in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew upgrade", forType: .string)
                button.title = "Copied"
            }
            appsSection.add(OwlFindingRow(
                title: "\(apps.outdated.count) Homebrew update\(apps.outdated.count == 1 ? "" : "s")",
                detail: "\(names)\(more). Run brew upgrade in Terminal to install them.",
                symbol: "arrow.up.circle.fill", tint: OwlDesign.Color.category1, accessories: [copy]))
        }
        appsSection.add(note("Updates are only checked for apps and tools installed with Homebrew."))
    }

    private func renderDeps(_ r: Response) {
        depsResults.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func put(_ view: NSView) {
            depsResults.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: depsResults.widthAnchor).isActive = true
        }
        guard let deps = r.deps else {
            if r.depsRunning { put(note("Checking your projects…")) }
            return
        }
        if deps.findings.isEmpty {
            put(OwlEmptyNote(symbol: "checkmark", text: deps.lockfiles == 0
                ? "No supported lockfiles found in your home folder."
                : "No known vulnerabilities in \(deps.packages) packages.", tint: OwlDesign.Color.safe))
        } else {
            put(note("\(deps.findings.count) of \(deps.packages) packages have known problems, across \(deps.lockfiles) lockfiles."))
        }
        for f in deps.findings.prefix(100) {
            let (symbol, tint) = Self.look(f.severity)
            let severity = f.severity == "unknown" ? "Severity not rated" : f.severity.capitalized
            let fix = f.fixed.map { "Update to \($0) or later." } ?? "No single version fixes everything yet."
            let more = f.count > 1 ? " Plus \(f.count - 1) more." : ""
            put(OwlFindingRow(title: "\(f.name) \(f.version)",
                              detail: "\(severity): \(f.summary)\(more) \(fix)",
                              path: f.projects.joined(separator: ", "), symbol: symbol, tint: tint,
                              accessories: [OwlActionButton.make("Details", variant: .ghost) { _ in
                                  if let url = URL(string: f.url) { NSWorkspace.shared.open(url) }
                              }]))
        }
        var gaps: [String] = []
        if deps.findings.count > 100 { gaps.append("Showing the 100 most serious.") }
        if deps.skipped > 0 { gaps.append("\(deps.skipped) lockfiles were over the limit and not checked.") }
        if deps.unreadable > 0 { gaps.append("\(deps.unreadable) lockfiles couldn't be read.") }
        if deps.missingDetails > 0 { gaps.append("Details for \(deps.missingDetails) advisories couldn't be loaded.") }
        if !gaps.isEmpty { put(note(gaps.joined(separator: " "))) }
    }
}

// MARK: - Quick Clean

final class OwlQuickCleanPane: OwlPane {
    private struct Snapshots: Decodable { let count: Int? }
    private let purgeableTile = OwlStatTile(caption: "macOS can remove by itself", symbol: "internaldrive", tint: OwlDesign.Color.category4)
    private let snapshotTile = OwlStatTile(caption: "local Time Machine snapshots", symbol: "clock.arrow.circlepath", tint: OwlDesign.Color.category1)

    /// Space macOS would hand back when something important needs it.
    static func purgeableBytes() -> Double {
        let url = URL(fileURLWithPath: "/System/Volumes/Data")
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
              let now = v.volumeAvailableCapacity, let important = v.volumeAvailableCapacityForImportantUsage else { return 0 }
        return max(0, Double(important) - Double(now))
    }

    override init(api: OwlAPI) {
        super.init(api: api)
        add(tileRow([purgeableTile, snapshotTile]))

        let space = OwlSection(title: "Free up space")
        task(in: space, "Release snapshots", "Asks macOS to drop local Time Machine snapshots. Backups on your backup disk stay.",
             symbol: "clock.arrow.circlepath", button: "Release", path: "api/maintenance/snapshots", admin: true)
        task(in: space, "Clear crash reports", "Permanently deletes old crash and diagnostic reports.",
             symbol: "doc.text", button: "Clear", path: "api/maintenance/difflogs")
        add(space)

        let fix = OwlSection(title: "Fix and refresh")
        task(in: fix, "Flush DNS", "Fixes sites that won't load after a network or VPN change.",
             symbol: "network", button: "Flush", path: "api/maintenance/network", admin: true)
        task(in: fix, "Restart Finder and Dock", "Fixes stuck icons and windows. Finder windows close.",
             symbol: "dock.rectangle", button: "Restart", path: "api/maintenance/dock")
        task(in: fix, "Rebuild Spotlight", "Fixes missing search results. Search is incomplete until it finishes.",
             symbol: "magnifyingglass", button: "Rebuild", path: "api/maintenance/spotlight", admin: true)
        task(in: fix, "Rebuild \"Open With\" menu", "Fixes duplicate or wrong apps in the menu.",
             symbol: "square.grid.2x2", button: "Rebuild", path: "api/maintenance/lsregister")
        task(in: fix, "Rebuild font cache", "Fixes garbled or missing fonts.",
             symbol: "textformat", button: "Rebuild", path: "api/maintenance/fontcache")
        add(fix)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { refreshTiles() }

    private func refreshTiles() {
        purgeableTile.set(formatBytes(Self.purgeableBytes()))
        api.get("api/snapshots", as: Snapshots.self) { [weak self] result in
            let count = (try? result.get())?.count
            self?.snapshotTile.set(count.map(String.init) ?? "Unknown")
        }
    }

    private func task(in section: OwlSection, _ title: String, _ detail: String, symbol: String,
                      button: String, path: String, admin: Bool = false) {
        let status = OwlDesign.text("", font: OwlDesign.Font.captionStrong, color: OwlDesign.Color.safe)
        let action = OwlActionButton.make(button) { [weak self] sender in
            sender.isEnabled = false
            status.stringValue = "Working…"
            status.textColor = OwlDesign.Color.inkSecondary
            self?.api.action(path) { error, reply in
                sender.isEnabled = true
                if let error {
                    let cancelled = error.hasPrefix("Cancelled")
                    status.stringValue = cancelled ? "Cancelled" : "Failed"
                    status.toolTip = error
                    status.textColor = cancelled ? OwlDesign.Color.inkSecondary : OwlDesign.Color.risky
                    if !cancelled { self?.report("\(title): \(error)", in: section) }
                } else {
                    let bytes = reply["bytes"] as? Double
                    status.stringValue = bytes.map { $0 > 0 ? "Freed \(formatBytes($0))" : "Nothing to free" } ?? "Done"
                    status.textColor = OwlDesign.Color.safe
                }
                self?.refreshTiles()
            }
        }
        section.add(OwlFindingRow(title: title, detail: detail + (admin ? " Asks for an admin password." : ""),
                                  symbol: symbol, tint: OwlDesign.Color.accent, accessories: [status, action]))
    }
}

// MARK: - Slim Apps

final class OwlSlimPane: OwlPane {
    private struct Item: Decodable { let id: String; let name: String; let path: String; let bytes: Double; let status: String; let error: String? }
    private struct Skipped: Decodable { let name: String; let path: String; let bytes: Double; let reason: String }
    private struct Response: Decodable { let scan: String; let items: [Item]; let skipped: [Skipped] }

    private let canSlim = OwlSection(title: "Can slim",
        subtitle: "These carry code for a different kind of Mac processor. Removing it doesn't change how the app works.")
    private let leaveAlone = OwlSection(title: "Leave alone", subtitle: "Universal apps that shouldn't be changed, and why")
    private var messages: [String: String] = [:]

    override init(api: OwlAPI) {
        super.init(api: api)
        add(canSlim)
        add(leaveAlone)
        add(note("Each app is slimmed on a copy first. The copy only replaces the app if its signature is still valid. Updating the app brings the full version back."))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { reload() }

    func reload() {
        api.get("api/universal", as: Response.self) { [weak self] result in
            guard let self, case .success(let r) = result else { return }
            self.canSlim.clear()
            self.leaveAlone.clear()
            if r.items.isEmpty {
                let text = r.scan == "scanning" ? "Looking through your apps…"
                    : r.scan == "idle" ? "Run a scan to find apps you can slim."
                    : "No apps to slim."
                self.canSlim.add(OwlEmptyNote(symbol: "cpu", text: text))
            }
            for item in r.items.sorted(by: { $0.bytes > $1.bytes }) { self.canSlim.add(self.row(item)) }
            self.leaveAlone.isHidden = r.skipped.isEmpty
            for app in r.skipped.sorted(by: { $0.name < $1.name }) {
                self.leaveAlone.add(OwlListRow(title: app.name, subtitle: app.reason, value: formatBytes(app.bytes),
                                               icon: NSWorkspace.shared.icon(forFile: app.path)))
            }
        }
    }

    private func row(_ item: Item) -> NSView {
        let icon = NSWorkspace.shared.icon(forFile: item.path)
        if item.status == "thinned" {
            return OwlListRow(title: item.name, subtitle: messages[item.id] ?? "Slimmed", icon: icon)
        }
        let button = OwlActionButton.make(item.status == "thinning" ? "Slimming…" : "Slim") { [weak self] sender in
            guard let self else { return }
            sender.isEnabled = false
            sender.title = "Slimming…"
            self.api.action("api/thin", body: ["id": item.id]) { error, _ in
                self.messages[item.id] = error ?? "Slimmed, \(formatBytes(item.bytes)) freed"
                self.reload()
            }
        }
        button.isEnabled = item.status != "thinning"
        return OwlListRow(title: item.name, subtitle: messages[item.id] ?? item.error ?? "Quit it before slimming.",
                          value: formatBytes(item.bytes), icon: icon, accessories: [button])
    }
}
