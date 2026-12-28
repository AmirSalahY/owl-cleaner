// Owl Cleaner — native wrapper.
//
// Native AppKit shell around the zero-dependency Node scanner backend. The
// point of this wrapper is TCC identity: when the user grants Full Disk Access
// to "Owl Cleaner" in System Settings, the node child process spawned here
// inherits that grant (TCC attributes the responsible process), so the scanner
// can see Safari/Mail/backups without the user touching terminal permissions.
//
// Lifecycle: spawn node with PORT=0, read "LISTENING <port>" from its stdout,
// show a native dashboard backed by http://127.0.0.1:<port>, SIGTERM the child
// on quit.
//
// Menu bar: a persistent NSStatusItem (icon only, to survive notch clipping)
// opens a glass NSPopover with live memory/disk meters and action buttons.
// Closing the window releases the dashboard controller; the status item and
// node server keep running until the user actually quits from the popover/menu.

import Cocoa
import UserNotifications
import Darwin
import IOKit.ps

let LOW_MEM_USED_PERCENT = 90.0   // % of RAM in use
let LOW_DISK_FREE_PERCENT = 10.0  // % of disk still free
let LOW_BATTERY_PERCENT = 20.0    // % of charge left

// ACCENT, hairline(), severityColor() and notify() live in ui.swift — the
// clipboard panel and the break overlay use them too.

// ---- small AppKit helpers for the glass popover ---------------------------

// A circular progress ring (background track + sweep arc), drawn by hand
// since AppKit has no vibrancy-friendly ring control. Sweeps clockwise from
// the top, like the Storage rings in System Settings.
final class RingGauge: NSView {
    // Redraw only on a real change: at 5Hz over the break overlay's
    // behind-window blur, a no-op needsDisplay still costs a re-composite.
    var progress: CGFloat = 0 { didSet { if abs(progress - oldValue) > 0.0005 { needsDisplay = true } } }
    var tint: NSColor = ACCENT { didSet { needsDisplay = true } }
    private var tween: Timer?

    // Layer-backed, so a repaint of the arc doesn't drag the NSVisualEffectView
    // underneath it through another blur pass — that read as flicker.
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    // Ease the arc to its new value instead of snapping. The tiles refresh on
    // a 5s timer, and an instant jump reads as a rendering glitch rather than
    // a measurement changing.
    func setProgress(_ target: CGFloat, animated: Bool) {
        tween?.invalidate()
        let clamped = min(max(target, 0), 1)
        guard animated, abs(clamped - progress) > 0.005 else { progress = clamped; return }

        let start = progress
        let delta = clamped - start
        let duration: CGFloat = 0.45
        let began = Date()
        tween = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let e = min(CGFloat(Date().timeIntervalSince(began)) / duration, 1)
            let eased = 1 - pow(1 - e, 3)   // easeOutCubic
            self.progress = start + delta * eased
            if e >= 1 { t.invalidate() }
        }
        // The popover runs a modal-ish run loop while open; without this the
        // tween freezes the moment the user is actually looking at it.
        if let tween { RunLoop.main.add(tween, forMode: .common) }
    }
    override func draw(_ dirtyRect: NSRect) {
        let lineWidth: CGFloat = 5
        let rect = bounds.insetBy(dx: lineWidth / 2 + 1, dy: lineWidth / 2 + 1)
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        OwlDesign.Color.panelSubtle.setStroke()
        track.stroke()

        let clamped = min(max(progress, 0), 1)
        guard clamped > 0 else { return }
        let start: CGFloat = 90
        let end = start - clamped * 360
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        tint.setStroke()
        arc.stroke()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    var window: NSWindow?
    var dashboard: NativeDashboardViewController?
    var server: Process?
    var serverStarting = false
    var loaded = false
    var port: Int?
    var pendingHash = ""
    let nativeToken = UUID().uuidString
    var serverReadyCallbacks: [() -> Void] = []
    var litePollsRemaining = 0

    // ---- menu bar meter ------------------------------------------------------
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    var localPopoverMonitor: Any?
    var globalPopoverMonitor: Any?
    var statsVC: StatsViewController!
    var statsTimer: Timer?
    var wasLowMemory = false
    var wasLowDisk = false
    var wasLowBattery = false

    // ---- clipboard history & break reminders --------------------------------
    let clipboard = ClipboardManager()
    let breaks = BreakScheduler()

    // ---- node discovery: bundled runtime first, Homebrew/system fallbacks --

    func findNode() -> String? {
        var candidates: [String] = []
        if let res = Bundle.main.resourcePath {
            candidates.append(res + "/node")
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
        ])
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    func fail(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Owl Cleaner could not start"
        alert.informativeText = message
        alert.runModal()
        NSApp.terminate(nil)
    }

    // ---- app lifecycle ------------------------------------------------------

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before anything else: both features must work with the window closed
        // and long before the node child is up, so neither can wait on it.
        SettingsStore.shared.start()
        SettingsStore.shared.onChange = { [weak self] old, new in
            self?.clipboard.apply(old: old.clipboard, new: new.clipboard)
            self?.breaks.apply(old: old.breaks, new: new.breaks)
        }
        clipboard.start()
        breaks.start()

        setupStatusItem()
        requestNotificationPermission()
        showMenuBarTipIfNeeded()
        checkChargeSupport()
        refreshStats()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refreshStats() }
    }

    func startServerIfNeeded() {
        guard server == nil, !serverStarting else { return }
        guard let res = Bundle.main.resourcePath,
              FileManager.default.fileExists(atPath: res + "/server/server.js") else {
            fail("The bundled server files are missing. Re-download the app.")
            return
        }
        guard let node = findNode() else {
            fail("No Node.js runtime found. The bundled runtime is missing and no system Node was found at /opt/homebrew/bin/node or /usr/local/bin/node.")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: node)
        proc.arguments = [res + "/server/server.js"]
        proc.currentDirectoryURL = URL(fileURLWithPath: res + "/server")
        var env = ProcessInfo.processInfo.environment
        env["PORT"] = "0"          // ephemeral: never collide with a manual ./run.sh
        env["APP_MODE"] = "1"      // switches FDA onboarding wording in the UI
        env["NATIVE_TOKEN"] = nativeToken
        proc.environment = env

        serverStarting = true
        loaded = false
        port = nil
        OwlLog.info("server", "spawning \(node) \(res)/server/server.js")

        let out = Pipe()
        proc.standardOutput = out
        // Was FileHandle.standardError, which for a GUI app goes nowhere — so
        // a node crash produced "exited before it was ready" and no reason.
        // Keep the last chunk so the failure message can quote it.
        let errPipe = Pipe()
        proc.standardError = errPipe
        var lastStderr = ""
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            guard let chunk = String(data: handle.availableData, encoding: .utf8),
                  !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            lastStderr = chunk
            OwlLog.error("server", "stderr: \(chunk.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        var buffer = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self, !self.loaded else { return }
            guard let chunk = String(data: handle.availableData, encoding: .utf8), !chunk.isEmpty else { return }
            buffer += chunk
            for line in buffer.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 2, parts[0] == "LISTENING", let port = Int(parts[1]) {
                    self.loaded = true
                    self.serverStarting = false
                    self.port = port
                    OwlLog.info("server", "ready on port \(port)")
                    out.fileHandleForReading.readabilityHandler = nil
                    DispatchQueue.main.async {
                        if self.window != nil, self.dashboard == nil {
                            self.installDashboard(port: port)
                        }
                        let callbacks = self.serverReadyCallbacks
                        self.serverReadyCallbacks = []
                        callbacks.forEach { $0() }
                    }
                    return
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            guard let self else { return }
            OwlLog.info("server", "node exited with status \(p.terminationStatus), loaded=\(self.loaded)")
            DispatchQueue.main.async {
                let failedBeforeReady = self.serverStarting || !self.loaded
                self.serverStarting = false
                self.server = nil
                self.loaded = false
                self.port = nil
                guard failedBeforeReady else { return }
                let detail = lastStderr.trimmingCharacters(in: .whitespacesAndNewlines)
                self.fail(detail.isEmpty
                    ? "The local server exited before it was ready (status \(p.terminationStatus)). See ~/Library/Logs/Owl Cleaner/app.log"
                    : "The local server exited before it was ready: \(detail)")
            }
        }

        do { try proc.run() } catch {
            OwlLog.error("server", "spawn failed: \(error.localizedDescription)")
            serverStarting = false
            fail("Could not launch the local server: \(error.localizedDescription)")
            return
        }
        server = proc

        // watchdog: if the LISTENING line never arrives, bail out
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.serverStarting, !self.loaded else { return }
            OwlLog.error("server", "watchdog: no LISTENING line after 15s")
            self.fail("The local server did not start within 15 seconds. See ~/Library/Logs/Owl Cleaner/app.log")
        }
    }

    func withServerReady(_ body: @escaping () -> Void) {
        if loaded, port != nil {
            body()
        } else {
            serverReadyCallbacks.append(body)
            startServerIfNeeded()
        }
    }

    func buildWindow() {
        guard window == nil else { return }
        let frame = NSRect(x: 0, y: 0, width: 1240, height: 860)
        let win = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        win.title = "Owl Cleaner"
        // The sidebar material runs the full height of the window, so the
        // titlebar is transparent and the dashboard reserves its own strip for
        // the traffic lights instead of sitting under an opaque bar.
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.appearance = NSAppearance(named: .darkAqua)
        win.minSize = NSSize(width: 880, height: 620)
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.setFrameAutosaveName("OwlCleanerMain")

        win.backgroundColor = OwlDesign.Color.page
        window = win

        if let port { installDashboard(port: port) }

        win.center()
        setDockVisible(true)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // The bundle ships LSUIElement, so the app starts as a menu bar resident:
    // no Dock icon, no bounce, nothing left behind in the Dock when the window
    // is closed but the server and the meter are still running.
    //
    // Pure .accessory would be wrong while the window IS open, though — an
    // accessory app has no main menu, so the policy tracks the window instead
    // of the process while the native dashboard is open.
    func setDockVisible(_ visible: Bool) {
        let want: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        guard NSApp.activationPolicy() != want else { return }
        NSApp.setActivationPolicy(want)
        OwlLog.info("app", "activation policy -> \(visible ? "regular" : "accessory")")
    }

    func installDashboard(port: Int) {
        guard let window else { return }
        let vc = NativeDashboardViewController(port: port, nativeToken: nativeToken)
        window.contentViewController = vc
        dashboard = vc
        // The popover deep-links into Battery and Settings; the hash it set is
        // the pane to open once the dashboard exists.
        if !pendingHash.isEmpty {
            vc.show(hash: pendingHash)
            pendingHash = ""
        }
    }

    func showWindow(hash: String = "") {
        popover.close()
        pendingHash = hash
        if window == nil { buildWindow() }
        guard let window else { return }
        startServerIfNeeded()
        let promoted = NSApp.activationPolicy() != .regular
        setDockVisible(true)
        // A just-promoted accessory app is not yet eligible to be frontmost in
        // this runloop turn: activating immediately leaves the window ordered
        // in but behind whatever was in front. One hop lets AppKit finish the
        // transition first.
        let front = {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        if promoted { DispatchQueue.main.async(execute: front) } else { front() }
        if let port, loaded, dashboard == nil {
            installDashboard(port: port)
        } else if let dashboard, !pendingHash.isEmpty {
            dashboard.show(hash: pendingHash)
            pendingHash = ""
        }
    }

    func releaseDashboardWindow() {
        window?.contentViewController = nil
        window?.delegate = nil
        dashboard = nil
        window = nil
        setDockVisible(false)
    }

    // closing the red button releases the dashboard controller; the app (and
    // its menu bar meter) keeps running so memory/disk are still tracked in
    // the background
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        releaseDashboardWindow()
        return false
    }

    // Miniaturizing to the Dock and then dropping the Dock icon would strand
    // the window in a tile nobody can click, so hide instead of minimize.
    func windowDidMiniaturize(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            win.deminiaturize(nil)
            win.orderOut(nil)
        }
        releaseDashboardWindow()
    }

    // Clicking the (temporary) Dock icon brings the window back rather than
    // doing nothing, matching what every other document-less app does.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        server?.terminate()   // SIGTERM; node exits promptly
        clipboard.flush()     // writes are debounced — don't lose the last ones
    }

    // ---- menu bar meter ------------------------------------------------------

    // The app icon (app/icon.png) is a fully-opaque colored square, so a
    // template render of it is just a solid blob — there's no line-art
    // silhouette to extract. A "broom" glyph is the closest monochrome
    // stand-in for the same idea, and renders correctly at menu bar size.
    func menuBarIcon() -> NSImage? {
        let img = NSImage(systemSymbolName: "broom", accessibilityDescription: "Owl Cleaner")
            ?? NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Owl Cleaner")
        img?.isTemplate = true
        return img
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Icon-only (no title text) keeps the item as narrow as possible —
        // on notched MacBooks, wide items are the ones that get pushed into
        // the clipped/hidden zone behind the camera housing.
        statusItem.button?.image = menuBarIcon()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))
        // Remembers where the user drags it, so a one-time Cmd-drag to the
        // right of the notch/other icons sticks across relaunches — the only
        // real lever an app has over its menu bar position; macOS gives no
        // API to jump ahead of other apps' icons.
        statusItem.autosaveName = "OwlCleanerStatusItem"
        statusItem.behavior = .removalAllowed

        statsVC = StatsViewController()
        statsVC.buttonHandlers = [
            "purge": { [weak self] in self?.purgeMemory() },
            "clean": { [weak self] in self?.quickScan() },
            "open": { [weak self] in self?.showWindow() },
            // The limit lives in the Status pane — the popover is too narrow
            // for a slider, so this deep-links rather than duplicating it.
            // The limit lives in the Battery pane now.
            "charge": { [weak self] in self?.showWindow(hash: "battery") },
            "clipboard": { [weak self] in
                // Close the popover first, or it eats the panel's key window.
                self?.popover.close()
                self?.clipboard.toggle()
            },
            "break": { [weak self] in
                self?.popover.close()
                self?.breaks.beginBreak()
            },
            "settings": { [weak self] in self?.showWindow(hash: "settings") },
        ]
        statsVC.limitHandler = { [weak self] pct in self?.setChargeLimit(pct) }

        popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = statsVC
    }

    @objc func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.close()
        } else {
            refreshStats()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            installPopoverOutsideClickMonitors()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removePopoverOutsideClickMonitors()
    }

    func installPopoverOutsideClickMonitors() {
        removePopoverOutsideClickMonitors()
        localPopoverMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            let popoverWindow = self.popover.contentViewController?.view.window
            let statusWindow = self.statusItem.button?.window
            if event.window !== popoverWindow && event.window !== statusWindow {
                self.popover.close()
            }
            return event
        }
        globalPopoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.popover.isShown else { return }
                self.popover.close()
            }
        }
    }

    func removePopoverOutsideClickMonitors() {
        if let localPopoverMonitor { NSEvent.removeMonitor(localPopoverMonitor) }
        if let globalPopoverMonitor { NSEvent.removeMonitor(globalPopoverMonitor) }
        localPopoverMonitor = nil
        globalPopoverMonitor = nil
    }

    func purgeMemory() {
        let script = "do shell script \"/usr/sbin/purge\" with administrator privileges " +
            "with prompt \"Owl Cleaner wants to free inactive memory (purge).\""
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshStats() }
        }
        try? proc.run()
    }

    func serverURL(_ path: String) -> URL? {
        guard let port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    func nativePost(_ path: String, completion: ((Bool) -> Void)? = nil) {
        guard let url = serverURL(path) else { completion?(false); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(nativeToken, forHTTPHeaderField: "X-Native-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        URLSession.shared.dataTask(with: req) { _, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            DispatchQueue.main.async { completion?(ok) }
        }.resume()
    }

    func quickScan() {
        statsVC.showScan(.running(done: 0, total: 0))
        withServerReady { [weak self] in
            guard let self else { return }
            self.nativePost("/api/scan/start") { ok in
                guard ok else {
                    self.statsVC.showScan(.failed("Open the app and try there."))
                    return
                }
                self.litePollsRemaining = 360
                self.fetchLiteState()
            }
        }
    }

    func fetchLiteState() {
        guard let url = serverURL("/api/state") else { return }
        // The server refuses reads without the token as well. Missing it here
        // left Quick Scan stuck on "No scan yet".
        var request = URLRequest(url: url)
        request.setValue(nativeToken, forHTTPHeaderField: "x-native-token")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self, let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            DispatchQueue.main.async {
                self.updateLiteScan(root)
                let scan = root["scan"] as? [String: Any]
                if scan?["status"] as? String == "scanning", self.litePollsRemaining > 0 {
                    self.litePollsRemaining -= 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.fetchLiteState() }
                }
            }
        }.resume()
    }

    func updateLiteScan(_ state: [String: Any]) {
        let scan = state["scan"] as? [String: Any]
        let totals = state["totals"] as? [String: Any]
        func bytes(_ key: String) -> Double { (totals?[key] as? NSNumber)?.doubleValue ?? 0 }
        switch scan?["status"] as? String {
        case "scanning":
            statsVC.showScan(.running(done: scan?["tasksDone"] as? Int ?? 0, total: scan?["tasksTotal"] as? Int ?? 0))
        case "done":
            // The same two figures the dashboard shows.
            let safe = bytes("autoSelect")
            statsVC.showScan(.results(safe: safe, review: max(0, bytes("reclaim") + bytes("cost") - safe)))
        case "cancelled":
            statsVC.showScan(.failed("It was cancelled."))
        default:
            statsVC.showScan(.idle)
        }
    }

    func fmtBytes(_ n: Int) -> String {
        let v = Double(n)
        if v >= 1_073_741_824 { return String(format: "%.1f GB", v / 1_073_741_824) }
        if v >= 1_048_576 { return String(format: "%.0f MB", v / 1_048_576) }
        if v >= 1024 { return String(format: "%.0f KB", v / 1024) }
        return "\(n) B"
    }

    // ---- stats: memory (Mach host stats) + disk (volume resource keys) -----

    func memoryUsedPercent() -> Double? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pageSize = UInt64(vm_kernel_page_size)
        let used = UInt64(stats.active_count + stats.wire_count + stats.compressor_page_count) * pageSize
        let total = ProcessInfo.processInfo.physicalMemory
        guard total > 0 else { return nil }
        return Double(used) / Double(total) * 100
    }

    func diskFreeStats() -> (freeGB: Double, totalGB: Double, percentFree: Double)? {
        let url = FileManager.default.homeDirectoryForCurrentUser
        guard let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
              let avail = vals.volumeAvailableCapacityForImportantUsage,
              let total = vals.volumeTotalCapacity, total > 0 else { return nil }
        let freeGB = Double(avail) / 1_073_741_824
        let totalGB = Double(total) / 1_073_741_824
        return (freeGB, totalGB, freeGB / totalGB * 100)
    }

    // Goes through the server rather than writing the daemon's request file
    // from here: the server waits for the daemon to confirm, and falls back to
    // the admin prompt when it doesn't.
    func setChargeLimit(_ pct: Int) {
        withServerReady { [weak self] in
            guard let self, let url = self.serverURL("/api/charge-limit") else { return }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 90   // may be waiting on the password prompt
            req.setValue(self.nativeToken, forHTTPHeaderField: "X-Native-Token")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["limit": pct])
            URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
                let body = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                let failure = error?.localizedDescription ?? body?["error"] as? String
                DispatchQueue.main.async {
                    if let failure {
                        OwlLog.error("charge", "limit \(pct)% not set: \(failure)")
                        notify("Charge limit not set", failure)
                    } else if let message = body?["message"] as? String {
                        notify("Charge limit", message)
                    }
                    self?.refreshStats()
                }
            }.resume()
        }
    }

    // A macOS update can take away the SMC key the charge service needs. Tell
    // the user once per OS version if the service is installed but useless.
    func checkChargeSupport() {
        guard let helper = Bundle.main.path(forResource: "owl-battery", ofType: nil) else { return }
        DispatchQueue.global(qos: .utility).async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: helper)
            proc.arguments = ["capability"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            guard (try? proc.run()) != nil else { return }
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            proc.waitUntilExit()
            guard out.trimmingCharacters(in: .whitespacesAndNewlines) == "none" else { return }

            let installed = FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/com.owlcleaner.battery.plist")
            // The service removes itself at boot, leaving this behind.
            let status = FileManager.default.contents(atPath: "/Library/Application Support/Owl Cleaner/battery-status.json")
                .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let selfRemoved = status?["capability"] as? String == "none"
            guard installed || selfRemoved else { return }

            let key = "OwlChargeUnsupportedNotified"
            let os = ProcessInfo.processInfo.operatingSystemVersionString
            let marker = "\(os) \(installed)"
            guard UserDefaults.standard.string(forKey: key) != marker else { return }
            UserDefaults.standard.set(marker, forKey: key)
            DispatchQueue.main.async {
                notify("Charge limiting has stopped working",
                       installed
                           ? "This version of macOS no longer supports it. Open Battery in Owl Cleaner to remove the service."
                           : "This version of macOS no longer supports it, so the charge service was removed.")
            }
        }
    }

    // IOKit's power-source API needs no entitlement and no elevation to read,
    // so the menu bar tile can poll it on the same 5s timer as everything
    // else. Returns nil on machines with no internal battery.
    func batteryStats() -> (percent: Double, charging: Bool, pluggedIn: Bool, minutesRemaining: Int?)? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = desc[kIOPSCurrentCapacityKey] as? Double,
                  let max = desc[kIOPSMaxCapacityKey] as? Double, max > 0 else { continue }
            let charging = desc[kIOPSIsChargingKey] as? Bool ?? false
            // Both time keys use -1 for "still calculating" right after a
            // power-source change; treat that as unknown rather than showing it.
            let raw = (charging ? desc[kIOPSTimeToFullChargeKey] : desc[kIOPSTimeToEmptyKey]) as? Int ?? -1
            return (
                percent: current / max * 100,
                charging: charging,
                pluggedIn: (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue,
                minutesRemaining: raw > 0 ? raw : nil
            )
        }
        return nil
    }

    /// A nudge, never an automatic clean. Counts from the last finished scan
    /// (lib/trends.js writes the file) or, if later, the last reminder.
    func remindIfDue(now: Date = Date()) {
        let care = SettingsStore.shared.current.care
        guard care.reminderEnabled else { return }
        let key = "lastScanReminder"
        let history = OwlPaths.supportDir.appendingPathComponent("scan-history.json")
        let scanned = (try? FileManager.default.attributesOfItem(atPath: history.path))?[.modificationDate] as? Date
        guard let last = [scanned, UserDefaults.standard.object(forKey: key) as? Date].compactMap({ $0 }).max() else {
            UserDefaults.standard.set(now, forKey: key) // start counting from today
            return
        }
        guard now.timeIntervalSince(last) >= Double(care.reminderDays) * 86_400 else { return }
        UserDefaults.standard.set(now, forKey: key)
        notify("Time for a scan", "It's been a while. Open Owl Cleaner to see what can be cleaned.")
    }

    func refreshStats() {
        remindIfDue()
        let memPercent = memoryUsedPercent()
        let disk = diskFreeStats()
        let battery = batteryStats()

        if let memPercent {
            let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
            statsVC.memory.set(percent: memPercent, detail: "of \(Int(total.rounded())) GB",
                               tint: severityColor(percentUsed: memPercent, lowThreshold: LOW_MEM_USED_PERCENT))
        }
        if let disk {
            let used = 100 - disk.percentFree
            statsVC.disk.set(percent: used, detail: String(format: "%.0f GB free", disk.freeGB),
                             tint: severityColor(percentUsed: used, lowThreshold: 100 - LOW_DISK_FREE_PERCENT))
        }

        // Keep the popover's limit picker in step with what the daemon reports.
        if let d = FileManager.default.contents(atPath: "/Library/Application Support/Owl Cleaner/battery-status.json"),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            statsVC.showLimit(j["limit"] as? Int ?? 100, enabled: j["enabled"] as? Bool ?? false)
        }

        statsVC.showBattery(battery != nil)
        if let battery {
            let detail: String
            if let mins = battery.minutesRemaining {
                let text = mins >= 60 ? "\(mins / 60)h \(mins % 60)m" : "\(mins)m"
                detail = battery.charging ? "\(text) to full" : "\(text) left"
            } else {
                detail = battery.charging ? "charging" : battery.pluggedIn ? "plugged in" : "on battery"
            }
            // Inverted: for charge, a low number is the bad one.
            statsVC.battery.set(percent: battery.percent, detail: detail,
                                tint: severityColor(percentUsed: 100 - battery.percent, lowThreshold: 100 - LOW_BATTERY_PERCENT))
        }

        // Only nag when actually running off the battery — sitting at 15% on
        // AC while it charges back up is not a problem worth a notification.
        let lowBattery = battery.map { $0.percent <= LOW_BATTERY_PERCENT && !$0.pluggedIn } ?? false
        if lowBattery && !wasLowBattery {
            notify("Battery is running low", "\(Int((battery?.percent ?? 0).rounded()))% remaining — time to plug in.")
        }
        wasLowBattery = lowBattery

        let lowMemory = (memPercent ?? 0) >= LOW_MEM_USED_PERCENT
        let lowDisk = (disk?.percentFree ?? 100) <= LOW_DISK_FREE_PERCENT
        let low = lowMemory || lowDisk

        if low {
            let alertImg = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Owl Cleaner")
            alertImg?.isTemplate = true
            statusItem.button?.image = alertImg
            statusItem.button?.contentTintColor = .systemRed
        } else {
            statusItem.button?.image = menuBarIcon()
            statusItem.button?.contentTintColor = nil
        }

        if lowMemory && !wasLowMemory {
            notify("Memory is running low", "Owl Cleaner can free up inactive memory — click the menu bar icon.")
        }
        if lowDisk && !wasLowDisk {
            notify("Disk space is running low", "Open Owl Cleaner to find things safe to delete.")
        }
        wasLowMemory = lowMemory
        wasLowDisk = lowDisk
    }

    // ---- notifications --------------------------------------------------------

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // macOS has no API for an app to jump ahead of other menu bar icons —
    // Cmd-drag is the only way a user can move one. Nudge once, then rely on
    // statusItem.autosaveName to remember wherever they drop it.
    func showMenuBarTipIfNeeded() {
        let key = "OwlCleanerMenuBarTipShown"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            notify("Quick tip", "Cmd-drag the Owl Cleaner icon in the menu bar to move it next to the clock for one-tap access.")
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)

// minimal main menu so ⌘Q/⌘W/⌘C/⌘V work as expected
let mainMenu = NSMenu()
let appItem = NSMenuItem()
mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "About Owl Cleaner", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
appMenu.addItem(NSMenuItem.separator())
appMenu.addItem(withTitle: "Hide Owl Cleaner", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
appMenu.addItem(withTitle: "Quit Owl Cleaner", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu

let editItem = NSMenuItem()
mainMenu.addItem(editItem)
let editMenu = NSMenu(title: "Edit")
editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
editMenu.addItem(NSMenuItem.separator())
// Routed by responder chain to whichever view owns a search field, so the
// dashboard picks it up without main.swift needing a reference to it.
editMenu.addItem(withTitle: "Find",
                 action: #selector(NSResponder.performTextFinderAction(_:)),
                 keyEquivalent: "f")
editItem.submenu = editMenu

let windowItem = NSMenuItem()
mainMenu.addItem(windowItem)
let windowMenu = NSMenu(title: "Window")
windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
windowItem.submenu = windowMenu
app.mainMenu = mainMenu

app.run()
