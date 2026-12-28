// User settings, shared with the web UI through a JSON file.
//
// node writes ~/Library/Application Support/Owl Cleaner/settings.json, Swift
// reads it. One writer per file is what keeps this race-free — the same shape
// as the battery daemon's request.json/battery-status.json pair.
//
// Two things are deliberate here:
//
//  - The decoders are hand-written with decodeIfPresent. The synthesized
//    Codable init fails the *whole* decode on one missing key, so a
//    hand-edited file or an older version would silently reset every setting.
//
//  - The watcher watches the *directory*, not the file. An atomic write is a
//    rename, which swaps the inode; a DispatchSource holding the file's fd
//    fires .rename once and then watches a dead inode forever.

import Foundation

private func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }

struct ClipboardSettings: Codable, Equatable {
    var enabled = true
    var historySize = 1000
    var pageSize = 8
    var ignoreConcealed = true
    var ignorePrivateBrowsing = true
    var excludedApps: [String] = []     // bundle identifiers
    var autoPaste = true

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled         = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        historySize     = clamp(try c.decodeIfPresent(Int.self, forKey: .historySize) ?? 1000, 10, 5000)
        pageSize        = clamp(try c.decodeIfPresent(Int.self, forKey: .pageSize) ?? 8, 3, 20)
        ignoreConcealed = try c.decodeIfPresent(Bool.self, forKey: .ignoreConcealed) ?? true
        ignorePrivateBrowsing = try c.decodeIfPresent(Bool.self, forKey: .ignorePrivateBrowsing) ?? true
        excludedApps    = try c.decodeIfPresent([String].self, forKey: .excludedApps) ?? []
        autoPaste       = try c.decodeIfPresent(Bool.self, forKey: .autoPaste) ?? true
    }
}

struct BreakSettings: Codable, Equatable {
    var enabled = false
    var intervalMinutes = 50
    var durationSeconds = 300
    var skippable = true
    var customMessage = ""      // empty => random quote
    var pauseWhenIdle = true
    var allDisplays = true

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled         = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        intervalMinutes = clamp(try c.decodeIfPresent(Int.self, forKey: .intervalMinutes) ?? 50, 1, 240)
        durationSeconds = clamp(try c.decodeIfPresent(Int.self, forKey: .durationSeconds) ?? 300, 5, 3600)
        skippable       = try c.decodeIfPresent(Bool.self, forKey: .skippable) ?? true
        customMessage   = String((try c.decodeIfPresent(String.self, forKey: .customMessage) ?? "").prefix(200))
        pauseWhenIdle   = try c.decodeIfPresent(Bool.self, forKey: .pauseWhenIdle) ?? true
        allDisplays     = try c.decodeIfPresent(Bool.self, forKey: .allDisplays) ?? true
    }
}

struct CareSettings: Codable, Equatable {
    var reminderEnabled = false
    var reminderDays = 14

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        reminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .reminderEnabled) ?? false
        reminderDays    = clamp(try c.decodeIfPresent(Int.self, forKey: .reminderDays) ?? 14, 1, 90)
    }
}

struct Settings: Codable, Equatable {
    var version = 1
    var clipboard = ClipboardSettings()
    var breaks = BreakSettings()
    var care = CareSettings()

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        version   = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        clipboard = try c.decodeIfPresent(ClipboardSettings.self, forKey: .clipboard) ?? ClipboardSettings()
        breaks    = try c.decodeIfPresent(BreakSettings.self, forKey: .breaks) ?? BreakSettings()
        care      = try c.decodeIfPresent(CareSettings.self, forKey: .care) ?? CareSettings()
    }
}

final class SettingsStore {
    static let shared = SettingsStore()

    private(set) var current = Settings()
    var onChange: ((_ old: Settings, _ new: Settings) -> Void)?

    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var debounce: DispatchWorkItem?
    private var dirHandlers: [() -> Void] = []

    /// Also called on every other change in the support directory — used by the
    /// clipboard store to notice node's clear-request marker file.
    func onDirectoryChange(_ h: @escaping () -> Void) { dirHandlers.append(h) }

    func start() {
        reload(notify: false)
        // Log what we actually came up with, every launch. "next break in 25
        // min" only tells you about one field, and only when breaks are on.
        OwlLog.info("settings", "clipboard: enabled=\(current.clipboard.enabled) "
            + "history=\(current.clipboard.historySize) page=\(current.clipboard.pageSize) "
            + "excluded=\(current.clipboard.excludedApps.count) · breaks: "
            + "enabled=\(current.breaks.enabled) every=\(current.breaks.intervalMinutes)m "
            + "for=\(current.breaks.durationSeconds)s")

        fd = open(OwlPaths.supportDir.path, O_EVTONLY)
        guard fd >= 0 else {
            OwlLog.error("settings", "cannot watch support dir: errno \(errno)")
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend],
            queue: .main)
        s.setEventHandler { [weak self] in self?.schedule() }
        s.setCancelHandler { [weak self] in
            if let fd = self?.fd, fd >= 0 { close(fd) }
            self?.fd = -1
        }
        s.resume()
        source = s
        OwlLog.info("settings", "watching \(OwlPaths.supportDir.path)")
    }

    // One atomic rename produces several vnode events; coalesce them.
    private func schedule() {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reload(notify: true)
            self.dirHandlers.forEach { $0() }
        }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func reload(notify: Bool) {
        guard let data = try? Data(contentsOf: OwlPaths.settings) else {
            // Distinguishable in the log from "loaded and happened to match the
            // defaults" — otherwise a settings file that vanished looks exactly
            // like a normal launch, which is impossible to diagnose after the
            // fact. node seeds the file, so this should only ever be first run.
            if notify { OwlLog.warn("settings", "settings.json is gone — using defaults") }
            return
        }
        guard let next = try? JSONDecoder().decode(Settings.self, from: data) else {
            OwlLog.warn("settings", "unparseable settings.json — keeping current values")
            return
        }
        guard next != current else { return }
        let old = current
        current = next
        OwlLog.info("settings", "reloaded")
        if notify { onChange?(old, next) }
    }
}
