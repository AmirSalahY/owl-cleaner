// The ⌘⇧V global hotkey.
//
// Carbon's RegisterEventHotKey rather than NSEvent.addGlobalMonitorForEvents,
// for three reasons that all matter here:
//
//  1. It needs no Accessibility grant. A global monitor silently never fires
//     until the process is AX-trusted, which would make the panel unopenable
//     before the grant — even though only auto-paste actually needs it.
//  2. It *consumes* the event. Global monitors are observational only, so
//     ⌘⇧V would open our panel and still reach VS Code / Slack, both of which
//     bind it.
//  3. It works while the app is .accessory and not frontmost, which is the
//     normal state for this LSUIElement app.
//
// The one thing Carbon can't do is take a combination another app registered
// first (eventHotKeyExistsErr). For that case only, we fall back to a narrowly
// scoped CGEventTap, which sits ahead of every application. That needs
// Accessibility — already required for auto-paste, so it costs nothing new.

import Cocoa
import Carbon.HIToolbox

final class GlobalHotKey {
    // The Carbon handler converts to an EventHandlerUPP — a C function pointer
    // — so it cannot capture anything. Actions live in a static registry keyed
    // by the hot key id instead.
    private static var actions: [UInt32: () -> Void] = [:]
    private static var handler: EventHandlerRef?
    private static var nextID: UInt32 = 1

    private var ref: EventHotKeyRef?
    private var id: UInt32 = 0
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?

    /// True when we fell back to the event tap because Carbon refused.
    private(set) var usingTap = false

    let keyCode: UInt32
    let carbonModifiers: UInt32
    private let action: () -> Void

    /// - keyCode: a virtual key code, e.g. `UInt32(kVK_ANSI_V)`.
    /// - modifiers: a Carbon mask, e.g. `UInt32(cmdKey | shiftKey)`.
    init(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.keyCode = keyCode
        self.carbonModifiers = modifiers
        self.action = action
    }

    deinit { unregister() }

    @discardableResult
    func register() -> Bool {
        unregister()
        Self.installHandlerIfNeeded()

        let hotKeyID = EventHotKeyID(signature: OSType(0x4F_57_4C_43),  // 'OWLC'
                                     id: Self.nextID)
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, carbonModifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &newRef)
        if status == noErr, let newRef {
            id = hotKeyID.id
            ref = newRef
            Self.nextID += 1
            Self.actions[id] = action
            OwlLog.info("hotkey", "registered via Carbon")
            return true
        }

        // -9878 is eventHotKeyExistsErr: someone else owns this combination.
        OwlLog.warn("hotkey", "RegisterEventHotKey failed (OSStatus \(status)) — trying event tap")
        return installTap()
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        Self.actions[id] = nil
        id = 0
        removeTap()
    }

    // MARK: - Carbon

    private static func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            // Carbon's application target delivers on the main thread.
            GlobalHotKey.actions[hotKeyID.id]?()
            return noErr
        }, 1, &spec, nil, &handler)
    }

    // MARK: - Event tap fallback

    private func installTap() -> Bool {
        guard AXIsProcessTrusted() else {
            OwlLog.error("hotkey", "event tap needs Accessibility — hotkey unavailable")
            return false
        }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        // The callback is a C function pointer, so `self` travels as userInfo.
        let this = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,     // ahead of every application
            options: .defaultTap,           // .defaultTap can swallow events
            eventsOfInterest: CGEventMask(mask),
            callback: { proxy, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let hk = Unmanaged<GlobalHotKey>.fromOpaque(userInfo).takeUnretainedValue()
                return hk.handleTap(proxy: proxy, type: type, event: event)
            },
            userInfo: this)
        else {
            OwlLog.error("hotkey", "CGEvent.tapCreate failed — hotkey unavailable")
            return false
        }

        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port
        tapSource = src
        usingTap = true
        OwlLog.info("hotkey", "registered via event tap (another app owns the Carbon hotkey)")
        return true
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
        usingTap = false
    }

    private func handleTap(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system silently disables a tap whose callback ran long. Without
        // re-enabling here, the hotkey dies mid-session with no clue why.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            OwlLog.warn("hotkey", "event tap was disabled — re-enabled")
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        guard code == keyCode, matches(event.flags) else { return Unmanaged.passUnretained(event) }

        // The tap runs on the main run loop, but hop anyway: doing UI work
        // inside the callback is what gets a tap timed out and disabled.
        DispatchQueue.main.async { [action] in action() }
        return nil     // swallow it, exactly as Carbon would
    }

    private func matches(_ flags: CGEventFlags) -> Bool {
        let want: [(UInt32, CGEventFlags)] = [
            (UInt32(cmdKey), .maskCommand), (UInt32(shiftKey), .maskShift),
            (UInt32(optionKey), .maskAlternate), (UInt32(controlKey), .maskControl),
        ]
        for (carbon, cg) in want where flags.contains(cg) != (carbonModifiers & carbon != 0) {
            return false
        }
        return true
    }
}
