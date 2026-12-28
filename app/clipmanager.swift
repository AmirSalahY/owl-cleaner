// Glue between the pasteboard watcher, the store, the hotkey and the panel —
// plus the one genuinely delicate part of the feature: putting focus back
// where it came from and synthesizing ⌘V into it.

import Cocoa
import Carbon.HIToolbox

final class ClipboardManager {
    private let store = ClipboardStore()
    private let watcher = PasteboardWatcher()
    private let panel = ClipboardPanelController()
    private var hotKey: GlobalHotKey?

    // Captured before the panel steals focus, restored before pasting.
    private var previousApp: NSRunningApplication?
    private var promptedForAX = false
    /// The last frontmost app that wasn't us. Opening the panel from the menu
    /// bar can happen while Owl Cleaner itself is frontmost, and pasting "back"
    /// into ourselves goes nowhere.
    private var lastExternalApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    func start() {
        store.load()
        watcher.onCapture = { [weak self] text, app, bundle in
            self?.store.add(text: text, app: app, bundleId: bundle)
        }
        panel.onPaste = { [weak self] in self?.paste($0) }
        panel.onTogglePin = { [weak self] in self?.togglePin($0) }
        panel.onDelete = { [weak self] entry in
            guard let self else { return }
            self.store.delete(entry)
            self.panel.update(entries: self.store.historyEntries())
        }
        panel.onExport = { [weak self] in self?.exportHistory() }
        panel.onImport = { [weak self] in self?.importHistory() }

        // node can't decrypt the store, so "Clear history" arrives as a marker
        // file in the directory we're already watching.
        SettingsStore.shared.onDirectoryChange { [weak self] in self?.consumeRequests() }
        consumeRequests()

        apply(old: nil, new: SettingsStore.shared.current.clipboard)

        let me = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != me {
            lastExternalApp = front
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.processIdentifier != me else { return }
                self?.lastExternalApp = app
        }

        // Load the saved history now rather than on first panel open. Until it
        // loads nothing is written to disk, so a crash lost every copy since
        // launch — and the first panel open had to graft them onto the list.
        DispatchQueue.main.async { [weak self] in self?.store.loadHistoryIfNeeded() }
    }

    func flush() { store.flush() }

    func apply(old: ClipboardSettings?, new: ClipboardSettings) {
        if old?.enabled != new.enabled || hotKey == nil {
            new.enabled ? enable() : disable()
        }
        if let old, old.historySize != new.historySize { store.applyLimits() }
    }

    private func enable() {
        watcher.start()
        guard hotKey == nil else { return }
        let hk = GlobalHotKey(keyCode: UInt32(kVK_ANSI_V),
                              modifiers: UInt32(cmdKey | shiftKey)) { [weak self] in self?.toggle() }
        if hk.register() {
            hotKey = hk
        } else {
            notify("Clipboard shortcut unavailable",
                   "Another app already owns ⌘⇧V. Grant Owl Cleaner Accessibility to take it back.")
        }
    }

    private func disable() {
        watcher.stop()
        hotKey?.unregister()
        hotKey = nil
        if panel.isVisible { panel.hide() }
    }

    /// Also the menu bar entry point.
    func toggle() {
        if panel.isVisible { panel.hide(); return }
        let front = NSWorkspace.shared.frontmostApplication
        let me = ProcessInfo.processInfo.processIdentifier
        previousApp = (front?.processIdentifier == me || front == nil) ? lastExternalApp : front
        panel.show(entries: store.historyEntries())
    }

    private func togglePin(_ entry: ClipEntry) {
        if let reason = store.togglePin(entry) { notify("Can't pin", reason) }
        panel.update(entries: store.historyEntries())
    }

    /// Marker files the web UI drops for things only the native side can do.
    private func consumeRequests() {
        let fm = FileManager.default
        // Take the marker away first: if the action throws or the user cancels
        // a save panel, a leftover marker would re-fire on the next file event.
        if fm.fileExists(atPath: OwlPaths.clearRequest.path) {
            try? fm.removeItem(at: OwlPaths.clearRequest)
            store.clear()
            panel.update(entries: store.historyEntries())
        }
        if fm.fileExists(atPath: OwlPaths.exportRequest.path) {
            try? fm.removeItem(at: OwlPaths.exportRequest)
            exportHistory()
        }
        if fm.fileExists(atPath: OwlPaths.importRequest.path) {
            try? fm.removeItem(at: OwlPaths.importRequest)
            importHistory()
        }
        if fm.fileExists(atPath: OwlPaths.copyclipRequest.path) {
            try? fm.removeItem(at: OwlPaths.copyclipRequest)
            importCopyClip()
        }
    }

    private func importCopyClip() {
        let clip = SettingsStore.shared.current.clipboard
        do {
            let entries = try CopyClipImport.read(limit: clip.historySize, excluding: clip.excludedApps)
            guard !entries.isEmpty else {
                notify("Nothing to import", "CopyClip 2's history is empty, or everything in it is from an excluded app.")
                return
            }
            let added = store.merge(entries)
            panel.update(entries: store.historyEntries())
            OwlLog.info("clipboard", "CopyClip import: \(entries.count) read, \(added) new")
            notify("Imported from CopyClip 2", "\(added) new item\(added == 1 ? "" : "s") of \(entries.count) merged into your history.")
        } catch {
            OwlLog.error("clipboard", "CopyClip import failed: \(error.localizedDescription)")
            notify("Import failed", error.localizedDescription)
        }
    }

    // MARK: - Paste-back

    private func paste(_ entry: ClipEntry) {
        let pb = NSPasteboard.general
        watcher.suppressNextChange()
        pb.clearContents()
        pb.setString(entry.text, forType: .string)
        panel.hide()

        guard SettingsStore.shared.current.clipboard.autoPaste else { previousApp?.activate(); return }

        guard AXIsProcessTrusted() else {
            previousApp?.activate()
            requestAccessibilityOnce()
            return
        }

        guard let target = previousApp, !target.isTerminated,
              target.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            postCommandV()
            return
        }
        target.activate()
        whenFrontmost(target) { [weak self] ok in
            guard ok else {
                OwlLog.warn("clipboard", "focus never returned to \(target.bundleIdentifier ?? "?") — copied only")
                notify("Copied to clipboard", "Couldn't switch back to \(target.localizedName ?? "the previous app"). Press ⌘V to paste.")
                return
            }
            self?.whenModifiersClear { self?.postCommandV() }
        }
    }

    /// Posting ⌘V before the target is really frontmost pastes into the wrong
    /// app, or nowhere at all. Poll rather than guess a delay.
    private func whenFrontmost(_ app: NSRunningApplication, done: @escaping (Bool) -> Void) {
        // Electron apps and apps on another Space can take well over half a
        // second; re-ask for activation once in case the first request was dropped.
        let deadline = Date().addingTimeInterval(1.5)
        var reasked = false
        func tick() {
            if !reasked, Date() > deadline.addingTimeInterval(-1.2) {
                reasked = true
                app.activate()
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                // frontmost flips slightly before the app's key window has
                // taken first responder; one more hop covers that.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { done(true) }
                return
            }
            guard Date() < deadline else { done(false); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: tick)
        }
        tick()
    }

    /// The hotkey fires on key *down*, so ⇧ is usually still physically held
    /// when we get here. macOS merges real modifier state into synthetic
    /// events, so posting now would deliver ⌘⇧V — "Paste and Match Style" in
    /// most editors — no matter what flags we set on our own event.
    private func whenModifiersClear(_ body: @escaping () -> Void) {
        let deadline = Date().addingTimeInterval(0.6)
        func tick() {
            let stuck: CGEventFlags = [.maskShift, .maskAlternate, .maskControl]
            let flags = CGEventSource.flagsState(.combinedSessionState)
            if flags.isDisjoint(with: stuck) || Date() >= deadline { body(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: tick)
        }
        tick()
    }

    private func postCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        // kVK_ANSI_V is 0x09 — a *position* on the keyboard, not the letter.
        // On Dvorak/Colemak that position isn't "v"; the real fix is a reverse
        // map through UCKeyTranslate, which isn't worth it yet.
        let v = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        // .cghidEventTap posts below the session tap, so the event follows the
        // same path a physically typed key does and reaches apps that install
        // their own session-level taps.
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// Nothing is lost without Accessibility — the text is already on the
    /// pasteboard. Say so, once per launch, and only after a real attempt.
    private func requestAccessibilityOnce() {
        notify("Copied to clipboard", "Press ⌘V to paste. Grant Accessibility to let Owl Cleaner paste for you.")
        guard !promptedForAX else { return }
        promptedForAX = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        OwlLog.info("clipboard", "prompted for Accessibility")
    }

    // MARK: - Export / import

    private func exportHistory() {
        panel.hide()
        guard let passphrase = askPassphrase(
            title: "Export clipboard history",
            message: "Choose a passphrase. You'll need it to import this file — it can't be recovered.")
        else { return }

        let save = NSSavePanel()
        save.nameFieldStringValue = "clipboard-history.owl"
        save.allowedContentTypes = []
        save.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard save.runModal() == .OK, let url = save.url else { return }
        do {
            try store.export(to: url, passphrase: passphrase)
            notify("Export complete", "\(store.visibleCount) items written.")
        } catch {
            notify("Export failed", error.localizedDescription)
        }
    }

    private func importHistory() {
        panel.hide()
        let open = NSOpenPanel()
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard open.runModal() == .OK, let url = open.url else { return }
        guard let passphrase = askPassphrase(
            title: "Import clipboard history",
            message: "Enter the passphrase this file was exported with.")
        else { return }

        do {
            let (added, total) = try store.importFrom(url, passphrase: passphrase)
            notify("Import complete", "\(added) new of \(total) items merged.")
        } catch {
            notify("Import failed", error.localizedDescription)
        }
    }

    private func askPassphrase(title: String, message: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty else { return nil }
        return field.stringValue
    }
}
