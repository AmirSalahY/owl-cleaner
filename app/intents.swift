// Shortcuts actions, vended via App Intents.
//
// This is how AlDente gets "Set Charge Limit" into the Shortcuts action list —
// an app declares AppIntent types and Shortcuts discovers them from a
// Metadata.appintents bundle. Ours drive the SMC gate through the owl-battery
// helper, exactly as the dashboard does.
//
// Deliberately read-only. A "Set Owl Charge Limit" action used to live here,
// but it sat one row from Apple's "Set Battery Charge Limit" and AlDente's
// "Set Charge Limit" in the same picker — users built shortcuts against the
// wrong one and silently set the wrong limit. Setting belongs in the app,
// where there is only one control.
//
// What these CANNOT do is set macOS's own charge limit — that lives behind
// com.apple.private.iokit.soc-limit, which only Apple can issue. Apple's own
// "Set Battery Charge Limit" action remains the only route to it.

import AppIntents
import Foundation

// Shortcuts renders this as the failure reason. Without a real Error type
// carrying a message, every failure surfaces as "an internal error occurred",
// which tells the user (and us) nothing.
struct OwlIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    init(_ m: String) {
        message = m
        // Log at the throw site: Shortcuts collapses anything it doesn't
        // understand into "an internal error occurred", so the message often
        // never reaches the user.
        OwlLog.error("intents", m)
    }
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

// Prefer the installed root-owned copy — once the daemon exists that's the
// binary actually enforcing the limit, and it survives the .app moving.
func helperPath() throws -> String {
    let candidates = [
        "/Library/Application Support/Owl Cleaner/owl-battery",
        Bundle.main.bundlePath + "/Contents/Resources/owl-battery",
    ]
    guard let p = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        throw OwlIntentError("Owl Cleaner's charge helper isn't installed. Looked in: \(candidates.joined(separator: ", "))")
    }
    OwlLog.info("intents", "helper resolved: \(p)")
    return p
}

@discardableResult
func runHelper(_ argv: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: try helperPath())
    p.arguments = argv
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { throw OwlIntentError("Couldn't run the charge helper: \(error.localizedDescription)") }
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    OwlLog.info("intents", "helper \(argv.joined(separator: " ")) -> exit \(p.terminationStatus), \(out.count) bytes")
    guard p.terminationStatus == 0 else {
        throw OwlIntentError(out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? "The charge helper failed (exit \(p.terminationStatus))." : out)
    }
    return out
}

// `status` needs no privilege, so the read-only actions go straight to the
// helper rather than depending on the daemon having written a status file.
func chargeStatus() throws -> [String: Any] {
    let out = try runHelper(["status"])
    guard let d = out.data(using: .utf8),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
        throw OwlIntentError("Couldn't read the battery status.")
    }
    return j
}

@available(macOS 13.0, *)
struct GetChargeLimitIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Owl Charge Limit"
    static var description = IntentDescription("Read the battery charge limit Owl Cleaner is enforcing.")

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        OwlLog.info("intents", "perform: Get Owl Charge Limit")
        let s = try chargeStatus()
        let enabled = (s["enabled"] as? Bool) ?? false
        let limit = (s["limit"] as? Int) ?? 100
        let value = enabled ? limit : 100
        // The value stays a plain Int so it can feed arithmetic downstream;
        // the dialog is what carries the unit when a human runs the action.
        return .result(value: value, dialog: enabled
                       ? "Owl charge limit is \(value)%"
                       : "Owl charge limiting is off (charges to 100%)")
    }
}

@available(macOS 13.0, *)
struct GetBatteryChargeIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Owl Battery Charge"
    static var description = IntentDescription("Current battery percentage, as Owl Cleaner sees it.")

    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        OwlLog.info("intents", "perform: Get Owl Battery Charge")
        guard let soc = try chargeStatus()["soc"] as? Int, soc >= 0 else {
            throw OwlIntentError("Couldn't read the battery level.")
        }
        return .result(value: soc, dialog: "Battery is at \(soc)%")
    }
}
