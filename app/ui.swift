// Shared AppKit bits.
//
// The popover, the clipboard panel and the break overlay all want the same
// three things: a vibrancy-backed rounded container, a configured label, and a
// hairline separator. These used to live in main.swift when the popover was the
// only client; they moved here once there were three.

import Cocoa
import UserNotifications

// Free function rather than an AppDelegate method: the clipboard manager and
// the break scheduler both need it and neither has a handle on the delegate.
func notify(_ title: String, _ body: String) {
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
}

let ACCENT = NSColor(srgbRed: 0x5b / 255, green: 0x9d / 255, blue: 0xff / 255, alpha: 1)

// Blue under 70% used, orange 70–90%, red at/above the low-resource
// threshold — same alert threshold as the notifications, richer color ramp.
func severityColor(percentUsed: Double, lowThreshold: Double) -> NSColor {
    if percentUsed >= lowThreshold { return .systemRed }
    if percentUsed >= 70 { return .systemOrange }
    return ACCENT
}

func hairline() -> NSView {
    let v = NSView()
    v.translatesAutoresizingMaskIntoConstraints = false
    v.wantsLayer = true
    v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
    v.heightAnchor.constraint(equalToConstant: 1).isActive = true
    return v
}

// masksToBounds is what actually rounds the vibrancy — setting cornerRadius
// alone leaves the material square underneath the clipped layer.
func vibrantContainer(material: NSVisualEffectView.Material, radius: CGFloat) -> NSVisualEffectView {
    let v = NSVisualEffectView()
    v.material = material
    v.blendingMode = .behindWindow
    v.state = .active
    v.wantsLayer = true
    v.layer?.cornerRadius = radius
    v.layer?.masksToBounds = true
    return v
}

func label(_ text: String,
           size: CGFloat = 13,
           weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor,
           mono: Bool = false) -> NSTextField {
    let f = NSTextField(labelWithString: text)
    f.font = mono ? .monospacedSystemFont(ofSize: size, weight: weight)
                  : .systemFont(ofSize: size, weight: weight)
    f.textColor = color
    f.lineBreakMode = .byTruncatingTail
    f.translatesAutoresizingMaskIntoConstraints = false
    return f
}

// "2m ago" / "3h ago" — short enough for a 44pt row's secondary line.
func shortAge(_ epoch: Double) -> String {
    let s = max(0, Date().timeIntervalSince1970 - epoch)
    if s < 60 { return "just now" }
    if s < 3600 { return "\(Int(s / 60))m ago" }
    if s < 86_400 { return "\(Int(s / 3600))h ago" }
    return "\(Int(s / 86_400))d ago"
}

// Every cross-process file the app writes lives here, one writer per file.
// See also the root daemon's /Library/Application Support/Owl Cleaner.
enum OwlPaths {
    static let supportDir: URL = {
        let d = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Owl Cleaner", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static var settings: URL      { supportDir.appendingPathComponent("settings.json") }
    static var clipboard: URL     { supportDir.appendingPathComponent("clipboard.owl") }
    static var clipboardMeta: URL { supportDir.appendingPathComponent("clipboard-meta.json") }
    static var clearRequest: URL  { supportDir.appendingPathComponent("clipboard-clear.request") }
    // The web UI can't open an NSSavePanel, so it asks for one the same way it
    // asks for a clear: drop a marker file the directory watcher picks up.
    static var exportRequest: URL { supportDir.appendingPathComponent("clipboard-export.request") }
    static var importRequest: URL { supportDir.appendingPathComponent("clipboard-import.request") }
    static var copyclipRequest: URL { supportDir.appendingPathComponent("clipboard-copyclip.request") }
}
