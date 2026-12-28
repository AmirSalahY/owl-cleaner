// Native tool panes: everything in the dashboard that is not disk cleanup.
//
// The web UI has eight sections; the native dashboard shipped only Cleanup.
// This file is the other seven — Memory, Battery, Status, Performance,
// Uninstaller, History and Settings — built from the same design primitives
// as the cleanup screen and driven by the same local server.
//
// Live numbers come from the `status` SSE event the server already broadcasts
// every two seconds, so none of these panes polls on its own; the lists that
// are not in that event (processes, apps, login items, history) load on show.

import Cocoa
import ServiceManagement

// MARK: - API client

/// Shared by the dashboard and every pane. POSTs carry the native token; the
/// server accepts it in place of the browser's session token.
final class OwlAPI {
    let baseURL: URL
    let nativeToken: String

    init(port: Int, nativeToken: String) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.nativeToken = nativeToken
    }

    /// Every /api request carries the native token, GETs included. GETs used
    /// to rely on host/origin checks alone, which was tolerable only while the
    /// browser dashboard needed unauthenticated access to the same routes.
    func request(_ path: String) -> URLRequest {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        if !nativeToken.isEmpty {
            req.setValue(nativeToken, forHTTPHeaderField: "x-native-token")
        }
        return req
    }

    func get<T: Decodable>(_ path: String, as type: T.Type, completion: @escaping (Result<T, Error>) -> Void) {
        URLSession.shared.dataTask(with: request(path)) { data, _, error in
            if let error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            do {
                let decoded = try JSONDecoder().decode(T.self, from: data ?? Data())
                DispatchQueue.main.async { completion(.success(decoded)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }.resume()
    }

    @discardableResult
    func post(_ path: String,
              body: [String: Any] = [:],
              completion: ((Result<Data, Error>) -> Void)? = nil) -> URLSessionDataTask {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue(nativeToken, forHTTPHeaderField: "x-native-token")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let task = URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async {
                if let error { completion?(.failure(error)) }
                else { completion?(.success(data ?? Data())) }
            }
        }
        task.resume()
        return task
    }
}

// MARK: - Shared wire types

struct OwlDisk: Decodable {
    let total: Double
    let free: Double
    let vol: String?
}

struct OwlVMStat: Decodable {
    let pageSize: Double?
    let free: Double?
    let active: Double?
    let inactive: Double?
    let speculative: Double?
    let wired: Double?
    let compressed: Double?
    let purgeable: Double?
    let total: Double?

    var used: Double { (active ?? 0) + (wired ?? 0) + (compressed ?? 0) }
    var cached: Double { (inactive ?? 0) + (speculative ?? 0) + (purgeable ?? 0) }
}

struct OwlBatteryInfo: Decodable {
    let percent: Double?
    let charging: Bool?
    let pluggedIn: Bool?
    let fullyCharged: Bool?
    let cycleCount: Int?
    let health: Double?
    let minutesRemaining: Int?
    let temperature: Double?
    let failure: Bool?
}

struct OwlChargeInfo: Decodable {
    let limit: Int?
    let enabled: Bool?
    let soc: Int?
    let pluggedIn: Bool?
    let charging: Bool?
    let discharging: Bool?
    let capability: String?
    let gateClosed: Bool?
    let stale: Bool?
}

struct OwlNativeCharge: Decodable {
    let steps: [Int]?
    let available: [Int]?
    let ready: Bool?
}

struct OwlNetRate: Decodable {
    let iface: String?
    let rxBps: Double?
    let txBps: Double?
}

/// Payload of the server's two-second `status` broadcast.
struct OwlStatus: Decodable {
    let cpu: Double?
    let vm: OwlVMStat?
    let disk: OwlDisk?
    let net: OwlNetRate?
    let battery: OwlBatteryInfo?
    let charge: OwlChargeInfo?
    let chargeDaemon: String?
    let native: OwlNativeCharge?
}

// MARK: - Pane base

/// A scrollable column of sections. Panes load their lists in `didAppear` and
/// take live values through `apply(status:)`.
class OwlPane: NSView {
    let api: OwlAPI
    let column = NSStackView()
    private let scroll = NSScrollView()

    init(api: OwlAPI) {
        self.api = api
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = OwlDesign.Space.sm
        column.translatesAutoresizingMaskIntoConstraints = false

        let document = OwlFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            column.topAnchor.constraint(equalTo: document.topAnchor),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.verticalScroller = OwlScroller()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ view: NSView) {
        column.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    /// Row of equal-width stat tiles.
    func tileRow(_ tiles: [OwlStatTile]) -> NSView {
        let row = NSStackView(views: tiles)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fillEqually
        row.spacing = OwlDesign.Space.xs
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    func note(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = OwlDesign.Font.caption
        field.textColor = OwlDesign.Color.inkTertiary
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    /// Sections cascade in when the pane comes on screen; a row of stat
    /// tiles staggers tile by tile.
    func animateIn() {
        var delay: TimeInterval = 0
        for view in column.arrangedSubviews where !view.isHidden {
            if let row = view as? NSStackView, row.arrangedSubviews.allSatisfy({ $0 is OwlStatTile }) {
                for tile in row.arrangedSubviews {
                    OwlDesign.Motion.reveal(tile, delay: delay, distance: 14)
                    delay += 0.04
                }
            } else {
                OwlDesign.Motion.reveal(view, delay: delay, distance: 14)
                delay += 0.06
            }
        }
    }

    /// Freshly loaded list rows fade up in sequence. Capped, so a 200-row
    /// list does not take seconds to finish arriving.
    func cascade(_ section: OwlSection) {
        for (index, row) in section.content.arrangedSubviews.prefix(14).enumerated() {
            OwlDesign.Motion.reveal(row, delay: Double(index) * 0.03, distance: 8)
        }
    }

    /// Called each time the pane becomes the visible one.
    func didAppear() {}

    /// Live values from the server's status broadcast.
    func apply(status: OwlStatus) {}

    /// Reports a failed action without stealing focus with a modal.
    func report(_ message: String, in section: OwlSection) {
        section.add(note(message))
    }
}

// MARK: - Memory

final class OwlMemoryPane: OwlPane {
    private struct Process: Decodable {
        let name: String
        let pid: Int
        let rssBytes: Double
        let command: String?
    }

    private struct MemoryResponse: Decodable {
        let vm: OwlVMStat?
        let top: [Process]?
    }

    private let usedTile = OwlStatTile(caption: "In use", symbol: "memorychip", tint: OwlDesign.Color.accent)
    private let cachedTile = OwlStatTile(caption: "Cached / reclaimable", symbol: "arrow.3.trianglepath", tint: OwlDesign.Color.category4)
    private let compressedTile = OwlStatTile(caption: "Compressed", symbol: "arrow.down.right.and.arrow.up.left", tint: OwlDesign.Color.category2)
    private let totalTile = OwlStatTile(caption: "Installed", symbol: "cpu", tint: OwlDesign.Color.category6)
    private let breakdown = OwlSegmentBar()
    private let legend = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let purgeButton = OwlButton("Free inactive memory", variant: .secondary)
    private let processSection = OwlSection(title: "Top memory use", subtitle: "Largest resident processes right now")

    override init(api: OwlAPI) {
        super.init(api: api)

        breakdown.barHeight = 10
        breakdown.translatesAutoresizingMaskIntoConstraints = false
        purgeButton.target = self
        purgeButton.action = #selector(purge)

        let pressure = OwlSection(title: "Memory pressure",
                                  subtitle: "How this Mac is using its RAM right now",
                                  trailing: purgeButton)
        pressure.add(breakdown)
        pressure.add(legend)
        pressure.add(note("\"Free RAM\" is not a meaningful number on macOS — unused memory is wasted memory, so the system keeps it full of cache. Freeing inactive memory drops that cache and it refills within minutes, usually with no lasting benefit. Quitting a specific memory-hungry process below is the change that actually sticks."))
        breakdown.heightAnchor.constraint(equalToConstant: 10).isActive = true

        add(tileRow([usedTile, cachedTile, compressedTile, totalTile]))
        add(pressure)
        add(processSection)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { reloadProcesses() }

    override func apply(status: OwlStatus) {
        guard let vm = status.vm, let total = vm.total, total > 0 else { return }
        usedTile.set(formatBytes(vm.used), detail: "\(Int(vm.used / total * 100))% of installed")
        cachedTile.set(formatBytes(vm.cached), detail: "freeable on demand")
        compressedTile.set(formatBytes(vm.compressed ?? 0), detail: "held in compressed form")
        totalTile.set(formatBytes(total))

        breakdown.configure(segments: [
            (vm.wired ?? 0, OwlDesign.Color.serious),
            (vm.active ?? 0, OwlDesign.Color.accent),
            (vm.compressed ?? 0, OwlDesign.Color.category2),
            (vm.cached, OwlDesign.Color.hairlineStrong),
            (vm.free ?? 0, OwlDesign.Color.panelSunken),
        ])
        legend.stringValue = "Wired \(formatBytes(vm.wired ?? 0))   ·   Active \(formatBytes(vm.active ?? 0))   ·   Compressed \(formatBytes(vm.compressed ?? 0))   ·   Cached \(formatBytes(vm.cached))   ·   Free \(formatBytes(vm.free ?? 0))"
    }

    private func reloadProcesses() {
        api.get("api/memory", as: MemoryResponse.self) { [weak self] result in
            guard let self else { return }
            self.processSection.clear()
            switch result {
            case .success(let response):
                // `top` returns in its own order; the pane is about the
                // biggest consumers, so rank them.
                let ranked = (response.top ?? []).sorted { $0.rssBytes > $1.rssBytes }
                for process in ranked.prefix(15) {
                    // Real apps show their own icon; helpers and daemons get a chip.
                    // Only apps with UI (Dock or menu bar) have a meaningful icon; XPC services and
                    // daemons report a generic document glyph.
                    let running = NSRunningApplication(processIdentifier: pid_t(process.pid))
                    let icon = (running?.activationPolicy ?? .prohibited) != .prohibited ? running?.icon : nil
                    self.processSection.add(OwlListRow(title: process.name,
                                                       subtitle: "pid \(process.pid)",
                                                       value: formatBytes(process.rssBytes),
                                                       icon: icon,
                                                       symbol: "gearshape.fill",
                                                       tint: OwlDesign.Color.category6))
                }
                self.cascade(self.processSection)
            case .failure(let error):
                self.processSection.add(self.note("Could not read process list: \(error.localizedDescription)"))
            }
        }
    }

    @objc private func purge() {
        purgeButton.isEnabled = false
        purgeButton.title = "Freeing…"
        api.post("api/memory/purge") { [weak self] _ in
            guard let self else { return }
            self.purgeButton.isEnabled = true
            self.purgeButton.title = "Free inactive memory"
            self.reloadProcesses()
        }
    }
}

// MARK: - Battery

final class OwlBatteryPane: OwlPane {
    private struct ChargeResponse: Decodable {
        let charge: OwlChargeInfo?
        let helper: Bool?
        let daemon: String?
        let native: OwlNativeCharge?
    }

    private let levelTile = OwlStatTile(caption: "Charge", symbol: "battery.75percent", tint: OwlDesign.Color.safe)
    private let healthTile = OwlStatTile(caption: "Health", symbol: "heart.fill", tint: OwlDesign.Color.category5)
    private let cyclesTile = OwlStatTile(caption: "Cycles", symbol: "arrow.clockwise", tint: OwlDesign.Color.accent)
    private let remainingTile = OwlStatTile(caption: "Time remaining", symbol: "clock.fill", tint: OwlDesign.Color.category3)
    private let limitSection = OwlSection(title: "Charge limit",
                                          subtitle: "Holding a laptop below 100% is the single biggest lever on battery lifespan")
    private let limitControl = NSSegmentedControl()
    private let limitStatus = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let daemonSection = OwlSection(title: "Background enforcement",
                                           subtitle: "A helper re-applies the limit after sleep, reboots and firmware resets")
    private let daemonStatus = OwlDesign.text("", font: OwlDesign.Font.label, color: OwlDesign.Color.inkSecondary)
    private let daemonButton = OwlButton("Install helper", variant: .secondary)
    private let dischargeButton = OwlButton("Force discharge", variant: .secondary)
    private let restoreButton = OwlButton("Restore defaults", variant: .ghost)
    private let unsupported = OwlDesign.text("This Mac has no battery.",
                                             font: OwlDesign.Font.body,
                                             color: OwlDesign.Color.inkTertiary)

    private var steps: [Int] = [80, 85, 90, 95, 100]
    private var currentLimit: Int?
    private var daemonInstalled = false
    private var limitNotice: String?
    private var discharging = false

    override init(api: OwlAPI) {
        super.init(api: api)

        limitControl.segmentStyle = .rounded
        limitControl.trackingMode = .selectOne
        limitControl.target = self
        limitControl.action = #selector(limitChanged)
        limitControl.translatesAutoresizingMaskIntoConstraints = false
        rebuildLimitSegments()

        limitSection.addControl(limitControl)
        limitSection.add(limitStatus)
        limitSection.add(note("100% turns the limit off. The firmware only accepts whole steps, so the app offers the ones this Mac reports as available."))

        daemonButton.target = self
        daemonButton.action = #selector(toggleDaemon)
        dischargeButton.target = self
        dischargeButton.action = #selector(toggleDischarge)
        restoreButton.target = self
        restoreButton.action = #selector(restoreDefaults)

        let daemonRow = NSStackView(views: [daemonStatus, daemonButton, dischargeButton, restoreButton])
        daemonRow.orientation = .horizontal
        daemonRow.alignment = .centerY
        daemonRow.spacing = OwlDesign.Space.xs
        daemonSection.addControl(daemonRow)

        unsupported.isHidden = true

        add(tileRow([levelTile, healthTile, cyclesTile, remainingTile]))
        add(unsupported)
        add(limitSection)
        add(daemonSection)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { reloadCharge() }

    override func apply(status: OwlStatus) {
        guard let battery = status.battery, let percent = battery.percent else {
            unsupported.isHidden = false
            limitSection.isHidden = true
            daemonSection.isHidden = true
            return
        }
        unsupported.isHidden = true
        limitSection.isHidden = false
        daemonSection.isHidden = false

        let charging = battery.charging == true
        let plugged = battery.pluggedIn == true
        let state = charging ? "charging" : (plugged ? "on power, held" : "on battery")
        levelTile.set("\(Int(percent))%", detail: state,
                      tint: percent < 20 && !plugged ? OwlDesign.Color.risky : OwlDesign.Color.ink)

        if let health = battery.health {
            healthTile.set(String(format: "%.0f%%", health),
                           detail: battery.failure == true ? "service recommended" : "of design capacity",
                           tint: health < 80 ? OwlDesign.Color.caution : OwlDesign.Color.ink)
        }
        if let cycles = battery.cycleCount {
            cyclesTile.set("\(cycles)")
        }
        if let minutes = battery.minutesRemaining, minutes > 0, !charging {
            remainingTile.set("\(minutes / 60)h \(minutes % 60)m", detail: "at the current rate")
        } else {
            remainingTile.set(charging ? "—" : "—", detail: charging ? "while charging" : "estimating")
        }

        applyCharge(status.charge, daemon: status.chargeDaemon, native: status.native)
    }

    private func applyCharge(_ charge: OwlChargeInfo?, daemon: String?, native: OwlNativeCharge?) {
        // Battery tiles normally come from the status broadcast, but that is
        // up to two seconds away when the pane first opens. /api/charge knows
        // the state of charge, so at least one tile is populated immediately.
        if let soc = charge?.soc, levelTile.isPlaceholder {
            levelTile.set("\(soc)%", detail: charge?.pluggedIn == true ? "on power" : "on battery")
        }
        if let available = native?.available, !available.isEmpty, available != steps {
            steps = available
            rebuildLimitSegments()
        }
        // "none" is the SMC saying this firmware has no charge-gate key. The
        // only limit left is macOS's own, if its shortcuts are set up.
        let supported = charge?.capability != "none"
        let nativeReady = native?.available?.isEmpty == false
        limitControl.isEnabled = supported || nativeReady
        // Stopping has to stay possible whatever the hardware reports.
        dischargeButton.isEnabled = supported || charge?.discharging == true

        currentLimit = (charge?.enabled == true) ? charge?.limit : (supported ? 100 : nil)
        // With no Owl limit and no way to read macOS's, claim nothing.
        if currentLimit == nil { limitControl.selectedSegment = -1 }
        if let currentLimit, let index = steps.firstIndex(of: currentLimit) {
            limitControl.selectedSegment = index
        }
        discharging = charge?.discharging == true
        dischargeButton.title = discharging ? "Stop discharging" : "Force discharge"

        if let limitNotice {
            limitStatus.stringValue = limitNotice
        } else if !supported {
            limitStatus.stringValue = nativeReady
                ? "Owl Cleaner can't limit charging on this Mac. These buttons set macOS's own limit instead."
                : "Owl Cleaner can't limit charging on this Mac. Use System Settings > Battery to set macOS's own limit."
        } else if charge?.enabled == true, let limit = charge?.limit {
            limitStatus.stringValue = charge?.gateClosed == true
                ? "Holding at \(limit)% — charging is gated off right now."
                : "Limit set to \(limit)%."
        } else {
            limitStatus.stringValue = "No limit — this Mac charges to 100%."
        }

        daemonInstalled = ["running", "failing", "stopped"].contains(daemon ?? "")
        daemonButton.title = daemonInstalled ? "Remove helper" : "Install helper"
        daemonButton.isHidden = !supported && !daemonInstalled
        if !supported {
            daemonStatus.stringValue = daemonInstalled
                ? "The helper no longer works on this Mac. You can remove it."
                : "Not supported on this Mac."
        } else if daemon == "failing" {
            daemonStatus.stringValue = "The helper keeps stopping. Remove it, then install it again."
        } else {
            daemonStatus.stringValue = "Helper: \(daemon ?? "unknown")"
        }
    }

    /// Shows the outcome of an action. The status broadcast redraws the label
    /// every two seconds, so the notice has to outlive a few of those.
    private func showOutcome(_ result: Result<Data, Error>) {
        struct Outcome: Decodable { let error: String?; let message: String? }
        let notice: String?
        switch result {
        case .failure(let error): notice = error.localizedDescription
        case .success(let data):
            // OwlAPI.post reports HTTP errors as success with an error body.
            let outcome = try? JSONDecoder().decode(Outcome.self, from: data)
            notice = outcome?.error ?? outcome?.message
        }
        limitNotice = notice
        if notice != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
                guard let self, self.limitNotice == notice else { return }
                self.limitNotice = nil
            }
        }
        reloadCharge()
    }

    private func rebuildLimitSegments() {
        limitControl.segmentCount = steps.count
        for (index, step) in steps.enumerated() {
            limitControl.setLabel("\(step)%", forSegment: index)
            limitControl.setWidth(58, forSegment: index)
        }
    }

    private func reloadCharge() {
        api.get("api/charge", as: ChargeResponse.self) { [weak self] result in
            guard let self, case .success(let response) = result else { return }
            self.applyCharge(response.charge, daemon: response.daemon, native: response.native)
        }
    }

    @objc private func limitChanged() {
        let index = limitControl.selectedSegment
        guard index >= 0, index < steps.count else { return }
        limitNotice = "Setting the limit…"
        limitStatus.stringValue = "Setting the limit…"
        api.post("api/charge-limit", body: ["limit": steps[index]]) { [weak self] result in
            self?.showOutcome(result)
        }
    }

    @objc private func toggleDaemon() {
        daemonButton.isEnabled = false
        api.post("api/charge-daemon", body: ["install": !daemonInstalled]) { [weak self] result in
            self?.daemonButton.isEnabled = true
            self?.showOutcome(result)
        }
    }

    @objc private func toggleDischarge() {
        api.post("api/charge-discharge", body: ["on": !discharging]) { [weak self] result in
            self?.showOutcome(result)
        }
    }

    @objc private func restoreDefaults() {
        api.post("api/charge-restore") { [weak self] result in
            self?.showOutcome(result)
        }
    }
}

// MARK: - Status

final class OwlStatusPane: OwlPane {
    private let cpuTile = OwlStatTile(caption: "CPU", symbol: "cpu", tint: OwlDesign.Color.accent)
    private let memoryTile = OwlStatTile(caption: "Memory in use", symbol: "memorychip", tint: OwlDesign.Color.category2)
    private let diskTile = OwlStatTile(caption: "Disk free", symbol: "internaldrive", tint: OwlDesign.Color.category4)
    private let networkTile = OwlStatTile(caption: "Network", symbol: "wifi", tint: OwlDesign.Color.category3)
    private let cpuValue = OwlDesign.text("", font: OwlDesign.Font.data, color: OwlDesign.Color.inkSecondary, alignment: .right)
    private let memoryValue = OwlDesign.text("", font: OwlDesign.Font.data, color: OwlDesign.Color.inkSecondary, alignment: .right)
    private let diskValue = OwlDesign.text("", font: OwlDesign.Font.data, color: OwlDesign.Color.inkSecondary, alignment: .right)
    private let cpuBar = OwlSegmentBar()
    private let memoryBar = OwlSegmentBar()
    private let diskBar = OwlSegmentBar()
    private let liveSection = OwlSection(title: "Live", subtitle: "Updated every two seconds by the local scanner")
    private let batterySection = OwlSection(title: "Battery", subtitle: "")

    override init(api: OwlAPI) {
        super.init(api: api)
        for (bar, label, readout) in [(cpuBar, "Processor", cpuValue), (memoryBar, "Memory", memoryValue), (diskBar, "Disk", diskValue)] {
            bar.barHeight = 8
            let title = OwlDesign.text(label, font: OwlDesign.Font.label, color: OwlDesign.Color.inkSecondary)
            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let heading = NSStackView(views: [title, spacer, readout])
            heading.orientation = .horizontal
            let group = NSStackView(views: [heading, bar])
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 6
            liveSection.add(group)
            bar.heightAnchor.constraint(equalToConstant: 8).isActive = true
            bar.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
            heading.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
        }
        add(tileRow([cpuTile, memoryTile, diskTile, networkTile]))
        add(liveSection)
        add(batterySection)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func apply(status: OwlStatus) {
        if let cpu = status.cpu {
            cpuTile.set("\(Int(cpu))%",
                        tint: cpu >= 85 ? OwlDesign.Color.risky : (cpu >= 60 ? OwlDesign.Color.caution : OwlDesign.Color.ink))
            cpuBar.configure(segments: [(cpu, OwlDesign.Color.accent), (100 - cpu, .clear)])
            cpuValue.stringValue = "\(Int(cpu))%"
        }
        if let vm = status.vm, let total = vm.total, total > 0 {
            memoryTile.set(formatBytes(vm.used), detail: "\(Int(vm.used / total * 100))% of \(formatBytes(total))")
            memoryBar.configure(segments: [
                (vm.used, OwlDesign.Color.category2),
                (vm.cached, OwlDesign.Color.category2.withAlphaComponent(0.35)),
                (vm.free ?? 0, .clear),
            ])
            memoryValue.stringValue = "\(Int(vm.used / total * 100))% · \(formatBytes(vm.used)) used"
        }
        if let disk = status.disk, disk.total > 0 {
            let used = max(disk.total - disk.free, 0)
            diskTile.set(formatBytes(disk.free), detail: "of \(formatBytes(disk.total))",
                         tint: disk.free / disk.total < 0.1 ? OwlDesign.Color.risky : OwlDesign.Color.ink)
            diskBar.configure(segments: [(used, OwlDesign.Color.category4), (disk.free, .clear)])
            diskValue.stringValue = "\(Int(used / disk.total * 100))% · \(formatBytes(disk.free)) free"
        }
        if let net = status.net {
            networkTile.set("↓ \(formatRate(net.rxBps ?? 0))", detail: "↑ \(formatRate(net.txBps ?? 0)) on \(net.iface ?? "—")")
        } else {
            networkTile.set("—", detail: "no throughput yet")
        }

        batterySection.clear()
        guard let battery = status.battery, let percent = battery.percent else {
            batterySection.add(OwlEmptyNote(symbol: "powerplug.fill", text: "This Mac has no battery.",
                                            tint: OwlDesign.Color.category6))
            return
        }
        batterySection.add(OwlListRow(title: "Charge",
                                      subtitle: battery.charging == true ? "charging" : (battery.pluggedIn == true ? "on power" : "on battery"),
                                      value: "\(Int(percent))%",
                                      symbol: battery.charging == true ? "battery.100percent.bolt" : "battery.75percent",
                                      tint: OwlDesign.Color.safe))
        if let health = battery.health {
            batterySection.add(OwlListRow(title: "Health",
                                          subtitle: "\(battery.cycleCount ?? 0) cycles",
                                          value: String(format: "%.0f%%", health),
                                          symbol: "heart.fill",
                                          tint: OwlDesign.Color.category5))
        }
        if let temperature = battery.temperature {
            batterySection.add(OwlListRow(title: "Temperature", value: String(format: "%.1f °C", temperature),
                                          symbol: "thermometer.medium", tint: OwlDesign.Color.category3))
        }
    }
}

// MARK: - Performance

final class OwlPerformancePane: OwlPane {
    private struct LoginItem: Decodable {
        let name: String
        let path: String?
    }

    private struct LoginItems: Decodable { let items: [LoginItem]? }

    private struct LaunchAgent: Decodable {
        let file: String
        let label: String?
        let program: String?
        let disabled: Bool?
        let running: Bool?
        let appPath: String?
    }

    private struct LaunchAgents: Decodable { let items: [LaunchAgent]? }

    private let loginSection = OwlSection(title: "Login items", subtitle: "Apps macOS launches when you sign in")
    private let agentSection = OwlSection(title: "Launch agents", subtitle: "Background jobs installed by apps you have run")
    override init(api: OwlAPI) {
        super.init(api: api)

        add(loginSection)
        add(agentSection)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() {
        reloadLoginItems()
        reloadLaunchAgents()
    }

    private func reloadLoginItems() {
        api.get("api/loginitems", as: LoginItems.self) { [weak self] result in
            guard let self else { return }
            self.loginSection.clear()
            guard case .success(let response) = result, let items = response.items, !items.isEmpty else {
                self.loginSection.add(OwlEmptyNote(symbol: "checkmark", text: "No login items — nothing launches when you sign in.",
                                                   tint: OwlDesign.Color.safe))
                return
            }
            for item in items {
                let remove = OwlButton("Remove", variant: .secondary)
                remove.target = self
                remove.action = #selector(self.removeLoginItem(_:))
                remove.identifier = NSUserInterfaceItemIdentifier(item.name)
                self.loginSection.add(OwlListRow(title: item.name,
                                                 subtitle: item.path ?? "",
                                                 icon: item.path.map { NSWorkspace.shared.icon(forFile: $0) },
                                                 symbol: "person.crop.circle.fill",
                                                 tint: OwlDesign.Color.category1,
                                                 accessories: [remove]))
            }
            self.cascade(self.loginSection)
        }
    }

    private func reloadLaunchAgents() {
        api.get("api/launchagents", as: LaunchAgents.self) { [weak self] result in
            guard let self else { return }
            self.agentSection.clear()
            guard case .success(let response) = result, let items = response.items, !items.isEmpty else {
                self.agentSection.add(OwlEmptyNote(symbol: "checkmark", text: "No user launch agents.",
                                                   tint: OwlDesign.Color.safe))
                return
            }
            for item in items {
                let disabled = item.disabled == true
                let toggle = OwlButton(disabled ? "Enable" : "Disable", variant: .secondary)
                toggle.target = self
                toggle.action = #selector(self.toggleAgent(_:))
                toggle.identifier = NSUserInterfaceItemIdentifier(item.file)
                let state = disabled ? "disabled" : (item.running == true ? "running" : "enabled")
                self.agentSection.add(OwlListRow(title: item.label ?? item.file,
                                                 subtitle: "\(state) · \(item.program ?? item.file)",
                                                 icon: item.appPath.map { NSWorkspace.shared.icon(forFile: $0) },
                                                 symbol: disabled ? "pause.fill" : "gearshape.2.fill",
                                                 tint: disabled ? OwlDesign.Color.category6 : OwlDesign.Color.category2,
                                                 accessories: [toggle]))
            }
            self.cascade(self.agentSection)
        }
    }

    @objc private func removeLoginItem(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        sender.isEnabled = false
        api.post("api/loginitems/remove", body: ["name": name]) { [weak self] _ in
            self?.reloadLoginItems()
        }
    }

    @objc private func toggleAgent(_ sender: NSButton) {
        guard let file = sender.identifier?.rawValue else { return }
        let enable = sender.title == "Enable"
        sender.isEnabled = false
        api.post("api/launchagents/toggle", body: ["file": file, "enable": enable]) { [weak self] _ in
            self?.reloadLaunchAgents()
        }
    }

}

// MARK: - Uninstaller

final class OwlUninstallerPane: OwlPane {
    private struct App: Decodable {
        let name: String
        let path: String
        let bundleId: String
        let version: String?
    }

    private struct Apps: Decodable { let apps: [App]? }

    private struct Leftover: Decodable {
        let path: String
        let display: String
        let bytes: Double
        let isApp: Bool?
    }

    private struct Leftovers: Decodable {
        let items: [Leftover]?
        let total: Double?
    }

    private let search = NSSearchField()
    private let listSection = OwlSection(title: "Installed apps", subtitle: "Removes the app plus the support files it leaves behind")
    private var apps: [App] = []

    override init(api: OwlAPI) {
        super.init(api: api)
        search.placeholderString = "Filter apps"
        search.translatesAutoresizingMaskIntoConstraints = false
        search.target = self
        search.action = #selector(filterChanged)
        search.font = OwlDesign.Font.body

        add(search)
        add(listSection)
        search.heightAnchor.constraint(equalToConstant: OwlDesign.Metric.controlHeight).isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() {
        guard apps.isEmpty else { return }
        api.get("api/apps", as: Apps.self) { [weak self] result in
            guard let self else { return }
            if case .success(let response) = result { self.apps = response.apps ?? [] }
            self.rebuildList()
            self.cascade(self.listSection)
        }
    }

    @objc private func filterChanged() { rebuildList() }

    private func rebuildList() {
        listSection.clear()
        let needle = search.stringValue.lowercased()
        let matches = apps
            .filter { needle.isEmpty || $0.name.lowercased().contains(needle) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        guard !matches.isEmpty else {
            listSection.add(OwlEmptyNote(symbol: apps.isEmpty ? "hourglass" : "magnifyingglass",
                                         text: apps.isEmpty ? "Loading installed apps…" : "No app matches \"\(search.stringValue)\"."))
            return
        }
        for app in matches {
            let button = OwlButton("Uninstall…", variant: .secondary)
            button.target = self
            button.action = #selector(uninstall(_:))
            button.identifier = NSUserInterfaceItemIdentifier(app.bundleId)
            listSection.add(OwlListRow(title: app.name,
                                       subtitle: (app.version?.isEmpty == false) ? "Version \(app.version!)" : app.bundleId,
                                       icon: NSWorkspace.shared.icon(forFile: app.path),
                                       accessories: [button]))
        }
    }

    @objc private func uninstall(_ sender: NSButton) {
        guard let bundleId = sender.identifier?.rawValue,
              let app = apps.first(where: { $0.bundleId == bundleId }) else { return }
        sender.isEnabled = false
        // Show what will go *before* asking: the leftovers are the whole point
        // of uninstalling here rather than dragging the app to the Trash.
        api.post("api/apps/leftovers",
                 body: ["path": app.path, "bundleId": app.bundleId, "name": app.name]) { [weak self] result in
            sender.isEnabled = true
            guard let self else { return }
            guard case .success(let data) = result,
                  let response = try? JSONDecoder().decode(Leftovers.self, from: data),
                  let items = response.items, !items.isEmpty else {
                self.presentError("Could not inspect \(app.name).")
                return
            }
            self.confirmUninstall(app: app, items: items, total: response.total ?? 0)
        }
    }

    private func confirmUninstall(app: App, items: [Leftover], total: Double) {
        let rows = items.sorted { $0.bytes > $1.bytes }.prefix(200).map { item in
            OwlConfirmSheet.Row(symbol: item.isApp == true ? "app.fill" : "folder.fill",
                                tint: item.isApp == true ? OwlDesign.Color.accent : OwlDesign.Color.category6,
                                title: (item.display as NSString).lastPathComponent,
                                detail: item.display,
                                value: formatBytes(item.bytes))
        }
        OwlConfirmSheet.present(
            on: window,
            tone: .reversible,
            title: "Uninstall \(app.name)?",
            headline: formatBytes(total),
            subtitle: "\(items.count) location\(items.count == 1 ? "" : "s") move to the Trash, where you can still put them back.",
            notes: [],
            rows: Array(rows),
            overflow: max(0, items.count - 200),
            confirmTitle: "Move to Trash",
            confirmSymbol: "trash"
        ) { [weak self] confirmed in
            guard confirmed, let self else { return }
            self.api.post("api/apps/uninstall",
                          body: ["path": app.path, "bundleId": app.bundleId, "name": app.name, "mode": "trash"]) { [weak self] _ in
                guard let self else { return }
                self.apps.removeAll { $0.bundleId == app.bundleId }
                self.rebuildList()
            }
        }
    }

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.runModal()
    }
}

// MARK: - History

final class OwlHistoryPane: OwlPane {
    private struct Entry: Decodable {
        let time: String?
        let action: String?
        let name: String?
        let ok: Bool?
        let bytes: Double?
        let mode: String?
    }

    private struct History: Decodable { let items: [Entry]? }

    private struct Undoable: Decodable { let id: String; let at: Double; let name: String; let bytes: Double }
    private struct UndoList: Decodable { let items: [Undoable] }

    private let undoSection = OwlSection(title: "In the Trash", subtitle: "Items you can still put back where they were")
    private let undoStatus = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkSecondary)
    private let section: OwlSection
    private let refresh = OwlButton("Refresh", variant: .secondary)

    override init(api: OwlAPI) {
        section = OwlSection(title: "Recent operations",
                             subtitle: "Kept locally, never uploaded",
                             trailing: refresh)
        super.init(api: api)
        refresh.target = self
        refresh.action = #selector(reload)
        undoSection.isHidden = true
        add(undoSection)
        add(section)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func didAppear() { reload() }

    private func reloadUndo() {
        api.get("api/undo", as: UndoList.self) { [weak self] result in
            guard let self, case .success(let list) = result else { return }
            self.undoSection.clear()
            self.undoSection.isHidden = list.items.isEmpty && self.undoStatus.stringValue.isEmpty
            if !self.undoStatus.stringValue.isEmpty { self.undoSection.add(self.undoStatus) }
            for item in list.items {
                let button = OwlActionButton.make("Put Back", symbol: "arrow.uturn.backward") { [weak self] sender in
                    sender.isEnabled = false
                    self?.api.action("api/undo", body: ["id": item.id]) { error, reply in
                        let partial = (reply["blocked"] as? Int ?? 0) > 0
                        self?.undoStatus.stringValue = error
                            ?? (partial ? "Put back \(item.name), except parts that already exist again."
                                        : "Put back \(item.name). Rescan to see it in the list.")
                        self?.reload()
                    }
                }
                self.undoSection.add(OwlListRow(title: item.name, subtitle: Self.ago(Date(timeIntervalSince1970: item.at / 1000)),
                                                value: formatBytes(item.bytes), symbol: "trash.fill",
                                                tint: OwlDesign.Color.category1, accessories: [button]))
            }
        }
    }

    @objc private func reload() {
        reloadUndo()
        api.get("api/history", as: History.self) { [weak self] result in
            guard let self else { return }
            self.section.clear()
            guard case .success(let response) = result, let items = response.items, !items.isEmpty else {
                self.section.add(OwlEmptyNote(symbol: "clock.arrow.circlepath",
                                              text: "Nothing yet. Deletions, purges and uninstalls all land here."))
                return
            }
            for entry in items.prefix(200) {
                var subtitle = Self.relativeTime(entry.time)
                if let mode = entry.mode { subtitle += " · \(mode == "trash" ? "moved to Trash" : "deleted permanently")" }
                if entry.ok == false { subtitle += " · failed" }
                let failed = entry.ok == false
                self.section.add(OwlListRow(title: entry.name ?? (entry.action ?? "operation"),
                                            subtitle: "\(entry.action ?? "") \(subtitle)",
                                            value: entry.bytes.map { formatBytes($0) } ?? "",
                                            symbol: failed ? "exclamationmark.triangle.fill"
                                                : (entry.mode == "trash" ? "trash.fill" : "checkmark"),
                                            tint: failed ? OwlDesign.Color.risky
                                                : (entry.mode == "trash" ? OwlDesign.Color.category1 : OwlDesign.Color.safe)))
            }
            self.cascade(self.section)
        }
    }

    private static let parser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func relativeTime(_ iso: String?) -> String {
        guard let iso, let date = parser.date(from: iso) else { return "" }
        return ago(date)
    }

    private static func ago(_ date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }
}

// MARK: - Settings

final class OwlSettingsPane: OwlPane {
    private struct ClipboardSettings: Codable {
        var enabled: Bool?
        var historySize: Int?
        var pageSize: Int?
        var ignoreConcealed: Bool?
        var ignorePrivateBrowsing: Bool?
        var autoPaste: Bool?
        var excludedApps: [String]?
    }

    private struct BreakSettings: Codable {
        var enabled: Bool?
        var intervalMinutes: Int?
        var durationSeconds: Int?
        var skippable: Bool?
        var customMessage: String?
        var pauseWhenIdle: Bool?
        var allDisplays: Bool?
    }

    private struct CareSettings: Codable {
        var onlineVulnCheck: Bool?
        var reminderEnabled: Bool?
        var reminderDays: Int?
        var ignoredPaths: [String]?
        var hiddenSuggestions: [String]?
    }

    private struct Settings: Codable {
        var version: Int?
        var clipboard: ClipboardSettings?
        var breaks: BreakSettings?
        var care: CareSettings?
    }

    private struct SettingsResponse: Decodable {
        let settings: Settings?
    }

    private let launchAtLogin = NSSwitch()
    private let loginItemStatus = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let loginItemSettings = OwlButton("Manage Login Items", variant: .secondary)
    private let clipboardEnabled = NSSwitch()
    private let clipboardAutoPaste = NSSwitch()
    private let clipboardConcealed = NSSwitch()
    private let clipboardPrivate = NSSwitch()
    private let historySize = NSTextField()
    private let breaksEnabled = NSSwitch()
    private let breaksSkippable = NSSwitch()
    private let breaksIdle = NSSwitch()
    private let breaksAllDisplays = NSSwitch()
    private let breakInterval = NSTextField()
    private let breakDuration = NSTextField()
    private let reminderEnabled = NSSwitch()
    private let reminderDays = NSTextField()
    private let hiddenNote = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)
    private let resetHidden = OwlButton("Suggest Everything Again", variant: .secondary)
    private let saveButton = OwlButton("Save changes", variant: .primary)
    private let saveStatus = OwlDesign.text("", font: OwlDesign.Font.caption, color: OwlDesign.Color.inkTertiary)

    private var loaded = Settings()

    override init(api: OwlAPI) {
        super.init(api: api)

        let general = OwlSection(title: "General", subtitle: "Choose when Owl Cleaner runs")
        launchAtLogin.target = self
        launchAtLogin.action = #selector(toggleLaunchAtLogin)
        loginItemSettings.target = self
        loginItemSettings.action = #selector(openLoginItemSettings)
        general.add(OwlToggleRow(title: "Open Owl Cleaner at login", toggle: launchAtLogin))
        general.add(loginItemStatus)
        general.addControl(loginItemSettings)

        let clipboard = OwlSection(title: "Clipboard", subtitle: "History lives on this Mac only")
        for (toggle, title) in [(clipboardEnabled, "Keep a clipboard history"), (clipboardAutoPaste, "Paste on selection"),
                                (clipboardConcealed, "Skip password-manager copies"), (clipboardPrivate, "Skip private browsing windows")] {
            clipboard.add(OwlToggleRow(title: title, toggle: toggle))
        }
        clipboard.add(field(historySize, label: "Entries to keep"))

        let breaks = OwlSection(title: "Breaks", subtitle: "A short full-screen pause on a timer")
        for (toggle, title) in [(breaksEnabled, "Remind me to take breaks"), (breaksSkippable, "Let me skip a break"),
                                (breaksIdle, "Skip the break if I am already away"), (breaksAllDisplays, "Cover every display")] {
            breaks.add(OwlToggleRow(title: title, toggle: toggle))
        }
        breaks.add(field(breakInterval, label: "Every (minutes)"))
        breaks.add(field(breakDuration, label: "For (seconds)"))

        let care = OwlSection(title: "Cleaning", subtitle: "Reminders only. Nothing is ever cleaned automatically.")
        care.add(OwlToggleRow(title: "Remind me to scan", toggle: reminderEnabled))
        care.add(field(reminderDays, label: "Days since the last scan"))
        care.add(hiddenNote)
        resetHidden.target = self
        resetHidden.action = #selector(resetSuggestions)
        care.addControl(resetHidden)

        let permissions = OwlSection(title: "Permissions",
                                     subtitle: "Owl Cleaner asks for these only when a feature needs them")
        let fda = OwlButton("Full Disk Access", variant: .secondary)
        fda.target = self
        fda.action = #selector(openFDA)
        let accessibility = OwlButton("Accessibility", variant: .secondary)
        accessibility.target = self
        accessibility.action = #selector(openAccessibility)
        let permissionRow = NSStackView(views: [fda, accessibility])
        permissionRow.orientation = .horizontal
        permissionRow.spacing = OwlDesign.Space.xs
        permissions.addControl(permissionRow)
        permissions.add(note("Full Disk Access lets the scanner see caches inside app containers. Accessibility is only used for paste-on-selection in the clipboard panel."))

        saveButton.target = self
        saveButton.action = #selector(save)
        let saveRow = NSStackView(views: [saveButton, saveStatus])
        saveRow.orientation = .horizontal
        saveRow.alignment = .centerY
        saveRow.spacing = OwlDesign.Space.sm
        saveRow.translatesAutoresizingMaskIntoConstraints = false

        add(general)
        add(care)
        add(clipboard)
        add(breaks)
        add(permissions)
        add(saveRow)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func field(_ input: NSTextField, label: String) -> NSView {
        input.font = OwlDesign.Font.data
        input.alignment = .right
        input.bezelStyle = .roundedBezel
        input.translatesAutoresizingMaskIntoConstraints = false
        let caption = OwlDesign.text(label, font: OwlDesign.Font.body, color: OwlDesign.Color.inkSecondary)
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [caption, spacer, input])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = OwlDesign.Space.sm
        row.translatesAutoresizingMaskIntoConstraints = false
        input.widthAnchor.constraint(equalToConstant: 90).isActive = true
        return row
    }

    override func didAppear() {
        refreshLoginItemStatus()
        api.get("api/settings", as: SettingsResponse.self) { [weak self] result in
            guard let self, case .success(let response) = result, let settings = response.settings else { return }
            self.loaded = settings
            let clip = settings.clipboard
            self.clipboardEnabled.state = (clip?.enabled ?? true) ? .on : .off
            self.clipboardAutoPaste.state = (clip?.autoPaste ?? false) ? .on : .off
            self.clipboardConcealed.state = (clip?.ignoreConcealed ?? false) ? .on : .off
            self.clipboardPrivate.state = (clip?.ignorePrivateBrowsing ?? true) ? .on : .off
            self.historySize.stringValue = String(clip?.historySize ?? 5000)

            let brk = settings.breaks
            self.breaksEnabled.state = (brk?.enabled ?? false) ? .on : .off
            self.breaksSkippable.state = (brk?.skippable ?? true) ? .on : .off
            self.breaksIdle.state = (brk?.pauseWhenIdle ?? true) ? .on : .off
            self.breaksAllDisplays.state = (brk?.allDisplays ?? true) ? .on : .off
            self.breakInterval.stringValue = String(brk?.intervalMinutes ?? 30)
            self.breakDuration.stringValue = String(brk?.durationSeconds ?? 20)
            self.reminderEnabled.state = (settings.care?.reminderEnabled ?? false) ? .on : .off
            self.reminderDays.stringValue = String(settings.care?.reminderDays ?? 14)
            self.showHiddenCount()
            self.saveStatus.stringValue = ""
        }
    }

    private func showHiddenCount() {
        let count = (loaded.care?.ignoredPaths?.count ?? 0) + (loaded.care?.hiddenSuggestions?.count ?? 0)
        hiddenNote.stringValue = count == 0 ? "You haven't hidden any suggestions."
            : "\(count) hidden suggestion\(count == 1 ? "" : "s")"
        resetHidden.isHidden = count == 0
    }

    @objc private func resetSuggestions() {
        api.action("api/suggestions/reset") { [weak self] error, _ in
            guard let self else { return }
            if let error { self.hiddenNote.stringValue = error; return }
            self.loaded.care?.ignoredPaths = []
            self.loaded.care?.hiddenSuggestions = []
            self.showHiddenCount()
        }
    }

    private func refreshLoginItemStatus(error: Error? = nil) {
        let service = SMAppService.mainApp
        launchAtLogin.state = service.status == .enabled ? .on : .off

        if let error {
            loginItemStatus.stringValue = "Could not update the login item: \(error.localizedDescription)"
            loginItemStatus.textColor = OwlDesign.Color.risky
            return
        }

        loginItemStatus.textColor = OwlDesign.Color.inkTertiary
        switch service.status {
        case .enabled:
            loginItemStatus.stringValue = "Owl Cleaner will stay available in the menu bar after you sign in."
        case .requiresApproval:
            // Keep the checkbox on: the app is registered, but macOS has held
            // it for the user's explicit approval in Login Items.
            launchAtLogin.state = .on
            loginItemStatus.stringValue = "Approval is required in System Settings before Owl Cleaner can open automatically."
        case .notRegistered:
            loginItemStatus.stringValue = "Owl Cleaner will not open automatically."
        case .notFound:
            loginItemStatus.stringValue = "Move Owl Cleaner to Applications before enabling this option."
        @unknown default:
            loginItemStatus.stringValue = "Login-item status is unavailable."
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        launchAtLogin.isEnabled = false
        defer { launchAtLogin.isEnabled = true }

        do {
            if launchAtLogin.state == .on {
                try service.register()
            } else {
                try service.unregister()
            }
            refreshLoginItemStatus()
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            refreshLoginItemStatus(error: error)
        }
    }

    @objc private func openLoginItemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func save() {
        var settings = loaded
        var clip = settings.clipboard ?? ClipboardSettings()
        clip.enabled = clipboardEnabled.state == .on
        clip.autoPaste = clipboardAutoPaste.state == .on
        clip.ignoreConcealed = clipboardConcealed.state == .on
        clip.ignorePrivateBrowsing = clipboardPrivate.state == .on
        clip.historySize = Int(historySize.stringValue) ?? clip.historySize
        settings.clipboard = clip

        var brk = settings.breaks ?? BreakSettings()
        brk.enabled = breaksEnabled.state == .on
        brk.skippable = breaksSkippable.state == .on
        brk.pauseWhenIdle = breaksIdle.state == .on
        brk.allDisplays = breaksAllDisplays.state == .on
        brk.intervalMinutes = Int(breakInterval.stringValue) ?? brk.intervalMinutes
        brk.durationSeconds = Int(breakDuration.stringValue) ?? brk.durationSeconds
        settings.breaks = brk

        // Only what this screen edits: the rest of `care` changes elsewhere,
        // and sending the copy loaded earlier would undo it.
        settings.care = CareSettings(reminderEnabled: reminderEnabled.state == .on, reminderDays: Int(reminderDays.stringValue))

        guard let encoded = try? JSONEncoder().encode(settings),
              let object = try? JSONSerialization.jsonObject(with: encoded) else { return }

        saveButton.isEnabled = false
        saveStatus.stringValue = "Saving…"
        api.post("api/settings", body: ["settings": object]) { [weak self] result in
            guard let self else { return }
            self.saveButton.isEnabled = true
            if case .success = result {
                let hidden = self.loaded.care
                self.loaded = settings
                self.loaded.care?.ignoredPaths = hidden?.ignoredPaths
                self.loaded.care?.hiddenSuggestions = hidden?.hiddenSuggestions
                self.saveStatus.stringValue = "Saved. The app picks this up immediately."
            } else {
                self.saveStatus.stringValue = "Could not save settings."
            }
        }
    }

    @objc private func openFDA() { api.post("api/settings/fda") }
    @objc private func openAccessibility() { api.post("api/settings/accessibility") }
}

// MARK: - Formatting

/// Shared by the dashboard and the panes; tabular-friendly so columns of
/// numbers line up on the same digit count.
func formatBytes(_ bytes: Double) -> String {
    let value = max(bytes, 0)
    if value >= 1024 * 1024 * 1024 {
        return String(format: "%.1f GB", value / 1024 / 1024 / 1024)
    }
    if value >= 1024 * 1024 {
        return String(format: "%.0f MB", value / 1024 / 1024)
    }
    if value >= 1024 {
        return String(format: "%.0f KB", value / 1024)
    }
    return "\(Int(value)) B"
}

func formatRate(_ bytesPerSecond: Double) -> String {
    formatBytes(bytesPerSecond) + "/s"
}

// MARK: - Space report ("Big & Yours")

/// A suggested command from the server's `commands` list, joined to an item by
/// `commandKey`.
struct OwlCommand: Decodable {
    let key: String?
    let title: String
    let cmd: String
    let desc: String
}

/// The read-only half of the product. Everything the classifier puts in the
/// `owned` tier — VMs, device backups, Xcode archives, emulators, chat history,
/// big personal media, root-owned system logs — is shown here with its full
/// size and path, and with no checkbox anywhere in this file. That absence is
/// the feature: these are "do you still want this thing you own" decisions, not
/// cleaning decisions, and for most of them the honest action is the tool that
/// owns the data (`docker system prune -a` beats rm -rf'ing Docker.raw).
///
/// Unlike every other pane this one does not fetch. Its data already arrives on
/// the dashboard's SSE `items` stream, so the dashboard pushes it in through
/// `apply(rows:scanning:)`.
final class OwlSpaceReportPane: OwlPane {
    struct Row {
        let id: String
        let group: String
        let groupTitle: String
        let name: String
        let display: String
        let bytes: Double
        let ageDays: Double?
        let command: OwlCommand?
    }

    private let totalTile = OwlStatTile(caption: "In files you own", symbol: "person.crop.square.fill", tint: OwlDesign.Color.category2)
    private let countTile = OwlStatTile(caption: "Items", symbol: "square.stack.3d.up.fill", tint: OwlDesign.Color.category3)
    private var sections: [NSView] = []
    private let onReveal: (String) -> Void
    private var commandByButton: [ObjectIdentifier: String] = [:]
    private var revealByButton: [ObjectIdentifier: String] = [:]

    init(api: OwlAPI, onReveal: @escaping (String) -> Void) {
        self.onReveal = onReveal
        super.init(api: api)
        add(tileRow([totalTile, countTile]))
        add(
            note(
                "Nothing here is ever deleted by Owl Cleaner. These are your own "
                    + "files, or root-owned system data. Review them yourself — and "
                    + "where a tool owns the data, the command it offers is safer "
                    + "than removing the folder."
            )
        )
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(rows: [Row], scanning: Bool) {
        totalTile.set(formatBytes(rows.reduce(0) { $0 + $1.bytes }))
        countTile.set(scanning ? "\(rows.count)…" : "\(rows.count)")

        for view in sections {
            column.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        sections = []
        commandByButton = [:]
        revealByButton = [:]

        // Biggest group first, so whatever is actually eating the disk reads
        // first.
        let grouped = Dictionary(grouping: rows, by: \.group)
        let ordered = grouped.sorted {
            $0.value.reduce(0) { $0 + $1.bytes } > $1.value.reduce(0) { $0 + $1.bytes }
        }

        for (_, groupRows) in ordered {
            let total = groupRows.reduce(0) { $0 + $1.bytes }
            let section = OwlSection(
                title: groupRows.first?.groupTitle ?? "",
                subtitle: formatBytes(total)
            )
            for row in groupRows.sorted(by: { $0.bytes > $1.bytes }) {
                section.add(buildRow(row))
            }
            add(section)
            sections.append(section)
        }
    }

    private func buildRow(_ row: Row) -> NSView {
        var meta = [formatBytes(row.bytes)]
        if let age = row.ageDays, let text = formatAge(age) { meta.append(text) }
        meta.append(row.display)

        let title = OwlDesign.text(row.name, font: OwlDesign.Font.body, color: OwlDesign.Color.ink)
        let detail = OwlDesign.text(
            meta.joined(separator: "  ·  "),
            font: OwlDesign.Font.caption,
            color: OwlDesign.Color.inkTertiary
        )
        detail.lineBreakMode = .byTruncatingMiddle

        let textColumn = NSStackView(views: [title, detail])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 2

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let reveal = OwlButton("Reveal", variant: .ghost, symbol: "folder")
        reveal.target = self
        reveal.action = #selector(revealRow(_:))
        revealByButton[ObjectIdentifier(reveal)] = row.id

        let chip = OwlIconChip(symbol: OwlDesign.categorySymbol(for: row.group),
                               tint: OwlDesign.categoryColor(for: row.group),
                               side: 26)
        var views: [NSView] = [chip, textColumn, spacer, reveal]
        if let command = row.command {
            let copy = OwlButton("Copy command", variant: .secondary, symbol: "terminal")
            copy.target = self
            copy.action = #selector(copyCommand(_:))
            copy.toolTip = "\(command.cmd)\n\n\(command.desc)"
            commandByButton[ObjectIdentifier(copy)] = command.cmd
            views.append(copy)
        }

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = OwlDesign.Space.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    @objc private func revealRow(_ sender: NSButton) {
        guard let id = revealByButton[ObjectIdentifier(sender)] else { return }
        onReveal(id)
    }

    @objc private func copyCommand(_ sender: NSButton) {
        guard let cmd = commandByButton[ObjectIdentifier(sender)] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        sender.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { sender.title = "Copy command" }
    }
}

/// "today" / "12 d" / "7 mo" / "2.1 y" — the same buckets the web dashboard
/// used, so the two never disagreed about what "old" means.
func formatAge(_ days: Double) -> String? {
    if days < 0 { return nil }
    if days < 1 { return "today" }
    if days < 30 { return "\(Int(days)) d" }
    if days < 365 { return "\(Int(days / 30)) mo" }
    return String(format: "%.1f y", days / 365)
}
