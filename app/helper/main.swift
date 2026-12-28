// owl-battery — the privileged half of charge control.
//
// Runs as root from a LaunchDaemon. Everything that writes the SMC lives
// here; the app and the Node dashboard only ever read status and write a
// config file. That split exists because SMC writes need root and the app
// does not, and because the daemon has to keep enforcing a limit long after
// the user has closed the window.
//
// Apple Silicon has no "stop at N%" register — no equivalent of Intel's
// BCLM. The only primitive is a binary charge gate, so a percentage limit is
// necessarily a polling loop that opens and closes that gate around the
// target, with hysteresis so it doesn't chatter at the boundary.
//
// Safety rule that outranks every feature here: if this process is stopping
// for any reason, the gate goes back to "charging allowed". A tool that dies
// holding the gate shut leaves a Mac that cannot charge, and Apple Silicon
// has no SMC reset to recover with.

import Foundation
import IOKit.ps

let SUPPORT_DIR = "/Library/Application Support/Owl Cleaner"
let CONFIG_PATH = "\(SUPPORT_DIR)/battery.json"
let STATUS_PATH = "\(SUPPORT_DIR)/battery-status.json"

// Absolute floor for force-discharge, independent of whatever target the user
// picked. Draining a Mac on AC is the one operation here whose failure mode is
// worse than "won't charge" — it's "ran flat while you thought it was
// charging" — so it gets a hard stop the UI cannot override.
let DISCHARGE_FLOOR = 20

// The daemon runs a copy of this binary from a root-owned location rather
// than from wherever the .app happens to sit — a LaunchDaemon pointed at a
// user-writable path is a privilege-escalation hole.
// Request inbox. The daemon already runs as root, so privileged work belongs
// here rather than in an osascript prompt per action — that's the difference
// between authorising once at install and typing a password every time you
// nudge a slider.
//
// The directory is root:admin 0775 and this file root:admin 0664, so any
// admin user can drop a request but standard users cannot. Everything read
// from it is range-checked below: the daemon accepts a charge limit and a
// couple of flags, never a command to run.
let REQUEST_PATH = "\(SUPPORT_DIR)/request.json"

let INSTALLED_BIN = "\(SUPPORT_DIR)/owl-battery"
let DAEMON_LABEL = "com.owlcleaner.battery"
let PLIST_PATH = "/Library/LaunchDaemons/\(DAEMON_LABEL).plist"

@discardableResult
func run(_ exe: String, _ argv: [String]) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = argv
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
}

// ---------------------------------------------------------------- model ----

struct Config: Codable {
    var enabled = false
    var limit = 80              // stop charging at this %
    var hysteresis = 3          // resume charging once limit-hysteresis is hit
    var forceDischarge = false  // drain on AC (CHIE) — deliberately opt-in

    static let disabled = Config()
}

struct Status: Codable {
    var soc: Int
    var charging: Bool
    var pluggedIn: Bool
    var gateClosed: Bool        // true = we are currently inhibiting charge
    var capability: String      // "tahoe" | "legacy" | "none"
    var enabled: Bool
    var limit: Int
    var hysteresis: Int
    var updatedAt: Double
    var lastError: String?
    // The gate is shut but nothing is running to reopen it. SIGKILL can't be
    // trapped, so a daemon that gets -9'd leaves exactly this state: a Mac
    // that silently refuses to charge. Surfacing it is the difference between
    // a puzzling hardware fault and a one-click fix.
    var stale: Bool = false
    var discharging: Bool = false
    // Echo of the last request's id. This, not the request file being written,
    // is what tells the app its change was actually applied.
    var lastRequestId: String?
    var pid: Int32?
}

/// What launchd says about the daemon. "Loaded" is not "running": a job stuck
/// in a crash loop is loaded, and reporting that as healthy is what let a dead
/// service claim to be enforcing a limit.
struct DaemonHealth {
    var state: String           // "running" | "failing" | "stopped" | "not installed"
    var pid: Int?
    var lastExit: Int?
}

func daemonHealth() -> DaemonHealth {
    let r = run("/bin/launchctl", ["print", "system/\(DAEMON_LABEL)"])
    guard r.code == 0 else { return DaemonHealth(state: "not installed") }
    // Job-level fields are indented by exactly one tab; nested blocks reuse
    // names like "state", so match on that rather than anywhere in the text.
    func field(_ name: String) -> String? {
        let prefix = "\t\(name) = "
        return r.out.components(separatedBy: "\n").first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
    }
    func int(_ name: String) -> Int? {
        field(name).flatMap { Int($0.prefix { $0.isNumber || $0 == "-" }) }
    }
    let pid = int("pid")
    let lastExit = int("last exit code")
    let state: String
    if field("state") == "running", pid != nil { state = "running" }
    else if let e = lastExit, e != 0 { state = "failing" }
    else { state = "stopped" }
    return DaemonHealth(state: state, pid: pid, lastExit: lastExit)
}

func daemonRunning() -> Bool { daemonHealth().state == "running" }

/// Errors go to stderr: that is the only stream osascript's `do shell script`
/// shows the user when a command fails.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write("owl-battery: \(message)\n".data(using: .utf8)!)
    exit(1)
}

// Which SMC key set this firmware speaks. Probed at runtime rather than
// inferred from the macOS version — the transition happened in firmware, so
// two Macs on the same OS can differ.
enum Capability: String {
    case tahoe, legacy
    case none       // the SMC answered: this firmware has no charge-gate key
    case unknown    // the SMC could not be read, so nothing can be concluded
}

// Every key this tool ever sets, with the value that means "restricting".
private let RESTRICTING_KEYS: [(key: String, on: UInt8)] = [
    ("CHIE", 0x08), ("CH0I", 0x01),                 // force-discharge
    ("CHTE", 0x01), ("CH0B", 0x02), ("CH0C", 0x02), // charge inhibit
]

// ----------------------------------------------------------------- gate ----

final class Gate {
    let smc = SMC()
    private(set) var capability: Capability = .unknown

    // `.none` triggers removal of the service, so only conclude it from the
    // SMC's explicit "no such key". Any other failure throws instead.
    func open() throws {
        try smc.open()
        _ = try smc.read("#KEY")
        if try has("CHTE") { capability = .tahoe }
        else if try has("CH0B") { capability = .legacy }
        else { capability = .none }
    }

    private func has(_ key: String) throws -> Bool {
        do { _ = try smc.read(key); return true }
        catch SMCError.keyNotFound { return false }
    }

    /// Clear everything that could be blocking charge, whatever the detected
    /// capability: a macOS update can remove the gate key while leaving
    /// force-discharge behind. Absent keys are fine — nothing to clear.
    func releaseAll() -> Bool {
        var ok = true
        for (key, on) in RESTRICTING_KEYS {
            do {
                let v = try smc.read(key)
                guard v.bytes.first == on else { continue }
                try smc.write(key, [UInt8](repeating: 0, count: v.bytes.count))
                if try smc.read(key).bytes.first == on { ok = false }
            } catch SMCError.keyNotFound {
                continue
            } catch {
                ok = false
            }
        }
        return ok
    }

    func isDischarging() -> Bool {
        capability == .tahoe
            ? (try? smc.read("CHIE"))?.bytes.first == 0x08
            : (try? smc.read("CH0I"))?.bytes.first == 0x01
    }

    func close() { smc.close() }

    /// `inhibit == true` stops charging; `false` allows it.
    func setInhibit(_ inhibit: Bool) throws {
        switch capability {
        case .tahoe:
            try smc.write("CHTE", inhibit ? [0x01, 0x00, 0x00, 0x00] : [0x00, 0x00, 0x00, 0x00])
        case .legacy:
            let v: [UInt8] = inhibit ? [0x02] : [0x00]
            try smc.write("CH0B", v)
            try smc.write("CH0C", v)
        case .none, .unknown:
            throw SMCError.keyNotFound("no charge-gate key on this Mac")
        }
    }

    func isInhibited() -> Bool {
        switch capability {
        case .tahoe:  return (try? smc.read("CHTE"))?.bytes.first == 0x01
        case .legacy: return (try? smc.read("CH0B"))?.bytes.first == 0x02
        case .none, .unknown: return false
        }
    }

    // Force-discharge runs the Mac off battery while plugged in. It is the
    // sharpest edge in this file: if it sticks on, the battery drains to
    // empty with the charger connected. Never left set on shutdown.
    func setForceDischarge(_ on: Bool) throws {
        guard capability == .tahoe else {
            let v: [UInt8] = on ? [0x01] : [0x00]
            try smc.write("CH0I", v)
            return
        }
        try smc.write("CHIE", on ? [0x08] : [0x00])
    }
}

// --------------------------------------------------------------- battery ----

func readBattery() -> (soc: Int, charging: Bool, plugged: Bool)? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
    p.arguments = ["-rn", "AppleSmartBattery"]
    let pipe = Pipe()
    p.standardOutput = pipe
    guard (try? p.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let s = String(data: data, encoding: .utf8) ?? ""
    guard let r = s.range(of: "\"CurrentCapacity\" = (\\d+)", options: .regularExpression),
          let soc = Int((String(s[r]).components(separatedBy: "= ").last ?? "").trimmingCharacters(in: .whitespaces))
    else { return nil }
    return (soc, s.contains("\"IsCharging\" = Yes"), s.contains("\"ExternalConnected\" = Yes"))
}

// ------------------------------------------------------------------ io -----

func loadConfig() -> Config {
    guard let d = FileManager.default.contents(atPath: CONFIG_PATH),
          let c = try? JSONDecoder().decode(Config.self, from: d) else { return .disabled }
    return c
}

func writeConfig(_ c: Config) throws {
    try FileManager.default.createDirectory(atPath: SUPPORT_DIR, withIntermediateDirectories: true)
    let d = try JSONEncoder().encode(c)
    try d.write(to: URL(fileURLWithPath: CONFIG_PATH), options: .atomic)
    // The dashboard runs as the user and needs to read this back.
    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: CONFIG_PATH)
}

func writeStatus(_ s: Status) {
    guard let d = try? JSONEncoder().encode(s) else { return }
    try? FileManager.default.createDirectory(atPath: SUPPORT_DIR, withIntermediateDirectories: true)
    try? d.write(to: URL(fileURLWithPath: STATUS_PATH), options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: STATUS_PATH)
}

// ------------------------------------------------------------- shutdown ----

var gGate: Gate?
var gReleased = false

// The one invariant: never exit holding the gate shut.
@discardableResult
func releaseGate() -> Bool {
    guard !gReleased, let gate = gGate else { return true }
    gReleased = true
    for _ in 0..<5 {
        if gate.releaseAll() { return true }
        usleep(200_000)
    }
    FileHandle.standardError.write("owl-battery: FAILED to release charge gate\n".data(using: .utf8)!)
    return false
}

// What an unprivileged caller is allowed to ask for. Deliberately data, not
// commands: every field is validated against a fixed range before it reaches
// the config, so the worst a compromised client can do is set a legal charge
// limit.
struct Request: Codable {
    var id: String?             // echoed back in Status.lastRequestId
    var limit: Int?
    var hysteresis: Int?
    var enabled: Bool?
    var forceDischarge: Bool?
    var purgeMemory: Bool?
}

var gLastRequestId: String?

func applyPendingRequest() throws {
    let fm = FileManager.default
    guard fm.fileExists(atPath: REQUEST_PATH), let d = fm.contents(atPath: REQUEST_PATH) else { return }
    // Consume it whatever happens — a malformed request must not be retried
    // forever on every tick.
    defer { try? fm.removeItem(atPath: REQUEST_PATH) }
    guard let r = try? JSONDecoder().decode(Request.self, from: d) else { return }

    var cfg = loadConfig()
    if let l = r.limit, (20...100).contains(l) {
        cfg.limit = l
        cfg.enabled = l < 100
    }
    if let h = r.hysteresis, (1...20).contains(h) { cfg.hysteresis = h }
    if let e = r.enabled { cfg.enabled = e }
    if let f = r.forceDischarge { cfg.forceDischarge = f }
    defer { if let id = r.id, id.count <= 64 { gLastRequestId = id } }
    try writeConfig(cfg)

    if r.purgeMemory == true { run("/usr/sbin/purge", []) }
}

// One enforcement pass: read the config and the battery, decide whether the
// gate should be shut, and make it so. Global rather than a closure because
// the IOKit power-source callback is a C function pointer and can't capture.
func enforceTick() {
    guard let gate = gGate else { return }
    var err: String?
    do { try applyPendingRequest() } catch { err = "couldn't save the request: \(error)" }
    let cfg = loadConfig()
    guard let b = readBattery() else { return }

    var wantInhibit = false
    // Only meaningful on AC: there is nothing to inhibit on battery, and
    // holding the gate shut while unplugged is pointless risk.
    if cfg.enabled && b.plugged {
        let closed = gate.isInhibited()
        // Hysteresis band: close at the limit, reopen only after falling
        // `hysteresis` points below it. Without this the gate flaps every
        // poll once the battery parks at the boundary.
        if b.soc >= cfg.limit { wantInhibit = true }
        else if b.soc <= cfg.limit - cfg.hysteresis { wantInhibit = false }
        else { wantInhibit = closed }
    }

    // Force-discharge drains toward the limit while on AC — the only way to
    // come *down* to a limit you set after already charging past it. Rails:
    // AC only, never below the floor, and self-clearing so a forgotten toggle
    // can't drain the machine days later.
    var wantDischarge = false
    if cfg.enabled && cfg.forceDischarge && b.plugged {
        wantDischarge = b.soc > cfg.limit && b.soc > DISCHARGE_FLOOR
        if !wantDischarge {
            var done = cfg
            done.forceDischarge = false
            try? writeConfig(done)
        }
    }

    do {
        if gate.isInhibited() != wantInhibit { try gate.setInhibit(wantInhibit) }
        if gate.isDischarging() != wantDischarge { try gate.setForceDischarge(wantDischarge) }
    } catch { err = "\(error)" }

    writeStatus(Status(soc: b.soc, charging: b.charging, pluggedIn: b.plugged,
                       gateClosed: gate.isInhibited(), capability: gate.capability.rawValue,
                       enabled: cfg.enabled, limit: cfg.limit, hysteresis: cfg.hysteresis,
                       updatedAt: Date().timeIntervalSince1970, lastError: err,
                       stale: false, discharging: wantDischarge,
                       lastRequestId: gLastRequestId, pid: getpid()))
}

// -------------------------------------------------------------- commands ----

func requireRoot() {
    guard getuid() == 0 else {
        fail("must run as root")
    }
}

func requireSupported() {
    let gate = Gate()
    do { try gate.open() } catch { fail("cannot read the SMC: \(error)") }
    defer { gate.close() }
    if gate.capability == .none { fail("charge limiting is not supported on this Mac") }
}

// launchd appends to this file forever and nothing rotates it.
let LOG_PATH = "/var/log/owl-battery.log"
let LOG_MAX_BYTES: off_t = 1_000_000

func capLog() {
    var st = stat()
    guard fstat(STDERR_FILENO, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
          st.st_size > LOG_MAX_BYTES else { return }
    ftruncate(STDERR_FILENO, 0)
    lseek(STDERR_FILENO, 0, SEEK_SET)
}

func removeServiceFiles() {
    for p in [PLIST_PATH, INSTALLED_BIN, REQUEST_PATH] { try? FileManager.default.removeItem(atPath: p) }
    var cfg = loadConfig()
    cfg.enabled = false
    cfg.forceDischarge = false
    try? writeConfig(cfg)
}

let args = Array(CommandLine.arguments.dropFirst())
let command = args.first ?? "status"

switch command {

// Read-only. Safe for the app to shell out to as the logged-in user.
case "status":
    let gate = Gate()
    try? gate.open()
    let b = readBattery()
    let cfg = loadConfig()
    let closed = gate.isInhibited()
    let st = Status(soc: b?.soc ?? -1, charging: b?.charging ?? false, pluggedIn: b?.plugged ?? false,
                    gateClosed: closed, capability: gate.capability.rawValue,
                    // A saved limit nothing can enforce is not an active limit.
                    enabled: cfg.enabled && gate.capability != .none,
                    limit: cfg.limit, hysteresis: cfg.hysteresis,
                    updatedAt: Date().timeIntervalSince1970, lastError: nil,
                    stale: closed && !daemonRunning())
    gate.close()
    let enc = JSONEncoder()
    enc.outputFormatting = .prettyPrinted
    print(String(data: (try? enc.encode(st)) ?? Data(), encoding: .utf8) ?? "{}")

case "capability":
    let gate = Gate()
    try? gate.open()
    print(gate.capability.rawValue)
    gate.close()

case "set-limit":
    requireRoot()
    guard let pct = Int(args.dropFirst().first ?? ""), (20...100).contains(pct) else {
        fail("usage: owl-battery set-limit <20-100> [hysteresis]")
    }
    requireSupported()
    var cfg = loadConfig()
    cfg.limit = pct
    cfg.enabled = pct < 100
    // Optional second arg is the sailing band: how far below the limit the
    // charge is allowed to drift before charging resumes. 1 keeps it pinned
    // near the limit; a wider band means fewer charge cycles, which is the
    // whole point of sailing.
    if let h = Int(args.dropFirst(2).first ?? ""), (1...20).contains(h) { cfg.hysteresis = h }
    try writeConfig(cfg)
    print("limit set to \(pct)% (enabled=\(cfg.enabled), sail band \(cfg.hysteresis))")

case "discharge":
    requireRoot()
    let on = (args.dropFirst().first ?? "on") != "off"
    var cfg = loadConfig()
    guard !on || cfg.enabled else {
        fail("set a charge limit first — there is nothing to discharge toward")
    }
    if on {
        requireSupported()
        guard daemonRunning() else { fail("the charge service isn't running, so nothing would stop the discharge") }
    }
    if on, let b = readBattery() {
        guard b.plugged else { fail("force-discharge only runs on AC power") }
        guard b.soc > cfg.limit else { fail("already at or below the \(cfg.limit)% limit") }
        guard b.soc > DISCHARGE_FLOOR else { fail("battery too low (floor is \(DISCHARGE_FLOOR)%)") }
    }
    cfg.forceDischarge = on
    try writeConfig(cfg)
    if !on {
        // Don't wait for the daemon's next tick to stop draining.
        let gate = Gate()
        try? gate.open()
        if gate.isDischarging() { try? gate.setForceDischarge(false) }
        gate.close()
    }
    print("force-discharge \(on ? "on — draining to \(cfg.limit)%" : "off")")

case "disable":
    requireRoot()
    var cfg = loadConfig()
    cfg.enabled = false
    cfg.forceDischarge = false
    try writeConfig(cfg)
    // Don't wait for the daemon's next tick to start charging again.
    let gate = Gate()
    try? gate.open()
    gGate = gate
    if !releaseGate() { fail("couldn't re-enable charging") }
    gate.close()
    print("charge limiting disabled; charging re-enabled")

// Emergency: usable even if the daemon is gone or wedged.
case "restore":
    requireRoot()
    let gate = Gate()
    try gate.open()
    gGate = gate
    if !releaseGate() { fail("couldn't re-enable charging") }
    print("charge gate released (capability=\(gate.capability.rawValue))")
    gate.close()

case "install":
    requireRoot()
    requireSupported()
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().standardizedFileURL.path
    let fm = FileManager.default
    do {
        try fm.createDirectory(atPath: SUPPORT_DIR, withIntermediateDirectories: true)
        if selfPath != INSTALLED_BIN {
            if fm.fileExists(atPath: INSTALLED_BIN) { try fm.removeItem(atPath: INSTALLED_BIN) }
            try fm.copyItem(atPath: selfPath, toPath: INSTALLED_BIN)
        }
        // root:wheel, not writable by anyone else — launchd refuses to load a
        // daemon whose program is group/world-writable, and rightly so.
        try fm.setAttributes([.posixPermissions: 0o755, .ownerAccountID: 0, .groupOwnerAccountID: 0],
                             ofItemAtPath: INSTALLED_BIN)
        // root:admin 0775 on the directory — admins can drop a request file
        // without authenticating again, while the binary itself stays
        // root-owned 0755 and therefore not replaceable by them.
        try? fm.setAttributes([.posixPermissions: 0o775, .ownerAccountID: 0, .groupOwnerAccountID: 80],
                              ofItemAtPath: SUPPORT_DIR)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>Label</key><string>\(DAEMON_LABEL)</string>
          <key>ProgramArguments</key>
          <array><string>\(INSTALLED_BIN)</string><string>daemon</string></array>
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key>
          <dict><key>SuccessfulExit</key><false/></dict>
          <key>ThrottleInterval</key><integer>30</integer>
          <key>StandardErrorPath</key><string>\(LOG_PATH)</string>
        </dict>
        </plist>
        """
        try plist.write(toFile: PLIST_PATH, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0],
                             ofItemAtPath: PLIST_PATH)

        // bootout first so "install" doubles as "reinstall/upgrade".
        run("/bin/launchctl", ["bootout", "system/\(DAEMON_LABEL)"])
        let r = run("/bin/launchctl", ["bootstrap", "system", PLIST_PATH])
        guard r.code == 0 else {
            fail("launchctl bootstrap failed (\(r.code)): \(r.out)")
        }
        print("daemon installed and running (\(DAEMON_LABEL))")
    } catch {
        fail("install failed: \(error)")
    }

case "uninstall":
    requireRoot()
    run("/bin/launchctl", ["bootout", "system/\(DAEMON_LABEL)"])
    // Release the gate before removing the binary that knows how to release
    // it — otherwise an uninstall can strand the Mac unable to charge.
    let gate = Gate()
    if (try? gate.open()) != nil {
        gGate = gate
        // Leave the files in place so `restore` can be tried again.
        if !releaseGate() { fail("couldn't re-enable charging, so the service files were kept") }
        gate.close()
    }
    removeServiceFiles()
    try? FileManager.default.removeItem(atPath: LOG_PATH)
    print("daemon uninstalled; charging re-enabled")

case "daemon-status":
    // First line is the state word callers match on; the second is detail.
    let h = daemonHealth()
    print(h.state)
    print("pid=\(h.pid.map(String.init) ?? "-") last-exit=\(h.lastExit.map(String.init) ?? "-")")

case "daemon":
    requireRoot()
    capLog()
    let gate = Gate()
    do { try gate.open() } catch { fail("cannot open SMC: \(error)") }
    gGate = gate

    // Runs at every boot, so this is also the re-check after a macOS update.
    // Exit 0: launchd only restarts this job after a failure.
    guard gate.capability != .none else {
        let released = releaseGate()
        removeServiceFiles()
        let b = readBattery()
        writeStatus(Status(soc: b?.soc ?? -1, charging: b?.charging ?? false, pluggedIn: b?.plugged ?? false,
                           gateClosed: false, capability: Capability.none.rawValue,
                           enabled: false, limit: 100, hysteresis: loadConfig().hysteresis,
                           updatedAt: Date().timeIntervalSince1970,
                           lastError: released ? nil : "couldn't re-enable charging"))
        FileHandle.standardError.write("owl-battery: no charge-gate key on this Mac; service removed\n".data(using: .utf8)!)
        exit(0)
    }

    signal(SIGTERM) { _ in releaseGate(); exit(0) }
    signal(SIGINT) { _ in releaseGate(); exit(0) }
    atexit { releaseGate() }

    // SIGKILL and power loss can't be trapped, so the gate may already be shut
    // from a previous life. Open it before entering the loop: the loop will
    // re-close it within one tick if the limit still calls for that, and this
    // way a crash can never leave charging blocked indefinitely.
    _ = gate.releaseAll()

    enforceTick()

    // React the moment the adapter is plugged in rather than up to 20s later
    // — otherwise the battery keeps charging past the limit until the next
    // poll. Same IOKit power-source notification the menu bar tile uses.
    let onPowerChange: IOPowerSourceCallbackType = { _ in enforceTick() }
    if let src = IOPSNotificationCreateRunLoopSource(onPowerChange, nil)?.takeRetainedValue() {
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .defaultMode)
    }

    // Backstop poll: charge level drifts without any power-source event, and
    // the config can change under us while nothing is being plugged or
    // unplugged.
    let timer = Timer(timeInterval: 20, repeats: true) { _ in enforceTick() }
    RunLoop.current.add(timer, forMode: .default)

    // The inbox gets its own fast tick: a request is a direct user action and
    // should land immediately, unlike charge drift which the 20s pass covers.
    let inbox = Timer(timeInterval: 2, repeats: true) { _ in
        if FileManager.default.fileExists(atPath: REQUEST_PATH) { enforceTick() }
    }
    RunLoop.current.add(inbox, forMode: .default)
    RunLoop.current.run()

default:
    print("""
    owl-battery — charge control helper

      status            read battery + gate state as JSON (no root)
      capability        which SMC key set this Mac speaks
      daemon-status     is the enforcement daemon running?
      set-limit <pct>   set charge limit 20-100 [sail band] (root)
      discharge on|off  drain toward the limit while on AC (root)
      disable           turn limiting off, re-enable charging (root)
      install           install + start the LaunchDaemon (root)
      uninstall         stop + remove it, re-enable charging (root)
      restore           emergency: release the gate (root)
      daemon            run the enforcement loop (root, LaunchDaemon)
    """)
}
