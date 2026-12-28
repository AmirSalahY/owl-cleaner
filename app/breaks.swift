// Break reminders: a full-screen overlay on every display, above the menu bar
// and the Dock.
//
// Two things are load-bearing here:
//
//  - The window level is CGShieldingWindowLevel(), a *function* returning
//    whatever the current top level is, rather than the fixed .screenSaver
//    constant. It stays correct across OS versions.
//
//  - The schedule is a target Date ticked against, not a long Timer. A Timer
//    set for 50 minutes doesn't fire during sleep and then fires once, late,
//    with no way to know how much wall time actually passed.
//
// What a non-skippable break honestly can't stop: Force Quit from Activity
// Monitor, kill from a terminal, logging out, or closing the lid. It's a firm
// nudge, not a lock — and taking custody of every keystroke with a system-wide
// event tap would be a far worse trade than letting someone escape.

import Cocoa

final class BreakOverlayWindow: NSPanel {
    // Only the window on the pointer's screen takes key, so keystrokes land in
    // a dead end instead of the user's editor.
    private let takesKey: Bool
    override var canBecomeKey: Bool { takesKey }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen, takesKey: Bool) {
        self.takesKey = takesKey
        // screen.frame, not visibleFrame — visibleFrame excludes exactly the
        // menu bar and Dock we're here to cover.
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        setFrame(screen.frame, display: true)
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        isOpaque = false
        backgroundColor = .clear
        isMovable = false
        hidesOnDeactivate = false
        isExcludedFromWindowsMenu = true
        ignoresMouseEvents = false
        animationBehavior = .none
        // .canJoinAllSpaces or ⌃→ escapes the break outright; .fullScreenAuxiliary
        // covers another app's full-screen Space, which is a Space of its own.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }
}

final class BreakScheduler {
    private var windows: [BreakOverlayWindow] = []
    private var ring: RingGauge?
    private var countdownLabel: NSTextField?

    private var tickTimer: Timer?
    private var countdownTimer: Timer?
    private var nextBreakAt: Date?
    private var endsAt: Date?
    private var breakActive = false
    private var screenLocked = false
    private var lastQuote = -1
    private var restorePolicy: NSApplication.ActivationPolicy?
    private var message = ""
    private var author = ""     // empty for a custom message

    private var settings: BreakSettings { SettingsStore.shared.current.breaks }

    // MARK: - Lifecycle

    func start() {
        let t = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t

        let wc = NSWorkspace.shared.notificationCenter
        wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            OwlLog.info("breaks", "woke — re-evaluating schedule")
            self?.tick()
        }
        wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // A break that "ran" behind a closed lid didn't happen.
            self?.endBreak()
        }
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = true
        }
        dc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = false
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.breakActive else { return }
                // Rebuild rather than diff: NSScreen objects are recreated on
                // reconfiguration and localizedName isn't unique for identical
                // monitors. endsAt is preserved, so the countdown continues.
                OwlLog.info("breaks", "displays changed — rebuilding overlays")
                self.teardownWindows()
                self.buildWindows()
        }

        reschedule()
    }

    func apply(old: BreakSettings?, new: BreakSettings) {
        // Only enabled/interval touch the schedule — editing the message must
        // not silently restart the user's countdown.
        guard old == nil || old!.enabled != new.enabled || old!.intervalMinutes != new.intervalMinutes else { return }
        if !new.enabled && breakActive { endBreak() }
        reschedule()
    }

    private func reschedule() {
        guard settings.enabled else { nextBreakAt = nil; return }
        nextBreakAt = Date().addingTimeInterval(Double(settings.intervalMinutes) * 60)
        OwlLog.info("breaks", "next break in \(settings.intervalMinutes) min")
    }

    private func tick() {
        guard settings.enabled, !breakActive, !screenLocked else { return }
        guard let due = nextBreakAt else { reschedule(); return }

        // Someone who has been away already took the break. Don't ambush them
        // with an overlay the moment they sit back down. Keep a real "away"
        // floor so short test breaks don't reschedule forever while the user
        // is simply waiting for the reminder to appear.
        let awayThreshold = max(Double(settings.durationSeconds), 120)
        if settings.pauseWhenIdle, idleSeconds() >= awayThreshold {
            nextBreakAt = Date().addingTimeInterval(Double(settings.intervalMinutes) * 60)
            OwlLog.info("breaks", "user was idle — pushed the next break out")
            return
        }
        if Date() >= due { beginBreak() }
    }

    private func idleSeconds() -> Double {
        // kCGAnyInputEventType. The initialiser has been known to fail on some
        // SDKs; "0 = never idle" degrades gracefully rather than crashing.
        guard let any = CGEventType(rawValue: ~UInt32(0)) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    // MARK: - The break itself

    /// Also the menu bar's "Take a Break Now".
    func beginBreak() {
        guard !breakActive else { return }
        breakActive = true
        endsAt = Date().addingTimeInterval(Double(settings.durationSeconds))
        pickMessage()

        if !settings.skippable {
            restorePolicy = NSApp.activationPolicy()
            // presentationOptions are ignored for an .accessory app.
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            // No menu-bar/Dock options: an invalid combination raises an
            // NSException, which Swift can't catch. The shielding-level window
            // already covers both.
            NSApp.presentationOptions = [.disableProcessSwitching, .disableHideApplication, .disableForceQuit]
        }

        buildWindows()

        // 5Hz, not 1Hz: a one-second timer drifts off the whole-second boundary
        // and then shows the same number twice or skips one outright. The label
        // is only touched when the text actually changes, so the extra ticks
        // cost a comparison; the ring gets a smooth sweep out of them.
        let t = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.updateCountdown() }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        countdownTimer = t
        updateCountdown()
        OwlLog.info("breaks", "break started for \(settings.durationSeconds)s")
    }

    @objc func endBreak() {
        guard breakActive else { return }
        breakActive = false
        countdownTimer?.invalidate()
        countdownTimer = nil
        endsAt = nil
        teardownWindows()

        NSApp.presentationOptions = []
        if let restorePolicy {
            NSApp.setActivationPolicy(restorePolicy)
            self.restorePolicy = nil
        }
        reschedule()
    }

    private func updateCountdown() {
        // Always compute from endsAt — decrementing a counter drifts and breaks
        // outright if a tick is dropped.
        guard let endsAt else { return }
        let left = endsAt.timeIntervalSinceNow
        guard left > 0 else { endBreak(); return }
        // ceil, so the display starts at the full duration and counts through
        // 1 before hitting 0 — truncating would drop the first second.
        let secs = Int(ceil(left - 0.001))
        let text = String(format: "%d:%02d", secs / 60, secs % 60)
        if let countdownLabel, countdownLabel.stringValue != text { countdownLabel.stringValue = text }
        let total = Double(settings.durationSeconds)
        ring?.setProgress(CGFloat(max(0, left) / max(total, 1)), animated: false)
    }

    private func pickMessage() {
        let custom = settings.customMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard custom.isEmpty else { message = custom; author = ""; return }
        var i = Int.random(in: 0 ..< breakQuotes.count)
        // Never the same quote twice running — it reads as a bug.
        if i == lastQuote { i = (i + 1) % breakQuotes.count }
        lastQuote = i
        message = breakQuotes[i].text
        author = breakQuotes[i].author
    }

    /// Quote plus attribution, as a stack the overlay can drop straight in.
    /// The longest quote in the list runs ~150 characters, so this wraps to
    /// four lines rather than truncating.
    private func quoteBlock(size: CGFloat, width: CGFloat) -> NSStackView {
        let text = label("\u{201C}\(message)\u{201D}", size: size, weight: .semibold)
        text.alignment = .center
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 4
        text.preferredMaxLayoutWidth = width
        text.widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true

        let views: [NSView]
        if author.isEmpty {
            views = [text]
        } else {
            let by = label("— \(author)", size: size * 0.5, weight: .medium, color: .secondaryLabelColor)
            by.alignment = .center
            views = [text, by]
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        return stack
    }

    // MARK: - Windows

    private func buildWindows() {
        let mouse = NSEvent.mouseLocation
        let availableScreens = NSScreen.screens
        let cursorScreen = availableScreens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? availableScreens.first
        let screens = settings.allDisplays ? availableScreens : [cursorScreen].compactMap { $0 }

        for screen in screens {
            let primary = screen === cursorScreen
            let w = BreakOverlayWindow(screen: screen, takesKey: primary)
            w.contentView = primary ? primaryContent() : secondaryContent()
            w.orderFrontRegardless()
            if primary { w.makeKey() }
            windows.append(w)
        }
    }

    private func teardownWindows() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        ring = nil
        countdownLabel = nil
    }

    private func primaryContent() -> NSView {
        let effect = vibrantContainer(material: .fullScreenUI, radius: 0)
        effect.alphaValue = 0.94

        let gauge = RingGauge()
        gauge.tint = ACCENT
        gauge.progress = 1
        gauge.translatesAutoresizingMaskIntoConstraints = false
        ring = gauge

        let count = label("", size: 30, weight: .semibold)
        count.alignment = .center
        // Proportional digits change width every second, so the number visibly
        // shuffles inside the ring. Monospaced digits keep it still.
        count.font = .monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
        countdownLabel = count

        let ringBox = NSView()
        ringBox.translatesAutoresizingMaskIntoConstraints = false
        ringBox.addSubview(gauge)
        ringBox.addSubview(count)

        let stack = NSStackView(views: [ringBox, quoteBlock(size: 34, width: 900)])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 34
        stack.translatesAutoresizingMaskIntoConstraints = false

        if settings.skippable {
            let skip = NSButton(title: "", target: self, action: #selector(endBreak))
            skip.isBordered = false
            skip.attributedTitle = NSAttributedString(string: "Skip this break", attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .font: NSFont.systemFont(ofSize: 13),
            ])
            stack.addArrangedSubview(skip)
        }

        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            gauge.widthAnchor.constraint(equalToConstant: 150),
            gauge.heightAnchor.constraint(equalToConstant: 150),
            gauge.topAnchor.constraint(equalTo: ringBox.topAnchor),
            gauge.bottomAnchor.constraint(equalTo: ringBox.bottomAnchor),
            gauge.leadingAnchor.constraint(equalTo: ringBox.leadingAnchor),
            gauge.trailingAnchor.constraint(equalTo: ringBox.trailingAnchor),
            count.centerXAnchor.constraint(equalTo: gauge.centerXAnchor),
            count.centerYAnchor.constraint(equalTo: gauge.centerYAnchor),
            stack.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
        ])
        return effect
    }

    private func secondaryContent() -> NSView {
        let effect = vibrantContainer(material: .fullScreenUI, radius: 0)
        effect.alphaValue = 0.94
        let block = quoteBlock(size: 28, width: 760)
        block.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(block)
        NSLayoutConstraint.activate([
            block.centerXAnchor.constraint(equalTo: effect.centerXAnchor),
            block.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
        ])
        return effect
    }
}
