import AppKit

/// A key that can be bound: a preset or any captured key (GNOME: `code:N:label`).
nonisolated struct HotkeySpec: Codable, Hashable, Sendable, Identifiable {
    var keyCode: UInt16
    var label: String

    var id: UInt16 { keyCode }

    static let rightControl = HotkeySpec(keyCode: 62, label: "⌃ rechts")
    static let rightOption = HotkeySpec(keyCode: 61, label: "⌥ rechts")
    /// Default: right Command – on every Mac keyboard (MacBooks have no right Control), not used by
    /// macOS unless chosen as the system dictation shortcut, and free in Claude (double-tap ⌥) and ChatGPT (⌥ Space).
    static let rightCommand = HotkeySpec(keyCode: 54, label: "⌘ rechts")
    static let presets: [HotkeySpec] = [
        rightCommand,
        rightOption,
        .init(keyCode: 59, label: "⌃ links"),
        rightControl,
        .init(keyCode: 58, label: "⌥ links"),
        .init(keyCode: 63, label: "fn / Globus"),
        .init(keyCode: 100, label: "F8"),
        .init(keyCode: 101, label: "F9"),
        .init(keyCode: 109, label: "F10"),
    ]

    var modifierFlag: NSEvent.ModifierFlags? {
        switch keyCode {
        case 54, 55: .command
        case 56, 60: .shift
        case 58, 61: .option
        case 59, 62: .control
        case 63: .function
        default: nil
        }
    }

    static func label(for event: NSEvent) -> String {
        let names: [UInt16: String] = [
            54: "⌘ rechts", 55: "⌘ links", 56: "⇧ links", 60: "⇧ rechts", 58: "⌥ links", 61: "⌥ rechts",
            59: "⌃ links", 62: "⌃ rechts", 63: "fn / Globus",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15",
            106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
            49: "Leertaste", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        ]
        if let name = names[event.keyCode] { return name }
        if event.type == .keyDown, let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
            return chars.uppercased()
        }
        return "Taste \(event.keyCode)"
    }
}

/// Global key watcher – the macOS counterpart of the evdev listener in the GNOME daemon.
///  * Double-tap: two releases within the window toggle. Any other non-modifier key resets.
///  * Push-to-talk: hold to record; holds shorter than 0.25 s are normal shortcuts and discarded.
///  * Optional second/third keys: AI toggle and command mode (double-tap each).
final class HotkeyMonitor {
    enum Action { case toggle, pttStart, pttStop, pttCancel, llmToggle, command, escape }
    var onAction: ((Action) -> Void)?
    /// When set, the next key press is captured instead of handled (settings → "Taste erfassen").
    var captureHandler: ((HotkeySpec?) -> Void)?

    static let pttMinHold: TimeInterval = 0.25

    private var globalMonitor: Any?
    private var localMonitor: Any?

    private struct TapState {
        var isDown = false
        var pressedAt: TimeInterval = 0
        var lastRelease: TimeInterval?
        var interrupted = false
    }
    private var states: [UInt16: TapState] = [:]

    private var config: AppConfig { ConfigStore.shared.config }

    func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { _ = self?.handle(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let swallow = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return swallow ? nil : event
        }
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private var bindings: [(HotkeySpec, Action)] {
        var list: [(HotkeySpec, Action)] = [(config.hotkey, .toggle)]
        if let k = config.llmToggleKey, k.keyCode != config.hotkey.keyCode { list.append((k, .llmToggle)) }
        if let k = config.commandKey, k.keyCode != config.hotkey.keyCode { list.append((k, .command)) }
        return list
    }

    /// Returns true if the event should be swallowed (only during key capture).
    private func handle(_ event: NSEvent) -> Bool {
        if let capture = captureHandler {
            switch event.type {
            case .keyDown:
                captureHandler = nil
                capture(event.keyCode == 53 ? nil : HotkeySpec(keyCode: event.keyCode, label: HotkeySpec.label(for: event)))
                return true
            case .flagsChanged:
                let spec = HotkeySpec(keyCode: event.keyCode, label: HotkeySpec.label(for: event))
                if let flag = spec.modifierFlag, event.modifierFlags.contains(flag) {
                    captureHandler = nil
                    capture(spec)
                    return true
                }
                return false
            default:
                return false
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        switch event.type {
        case .flagsChanged:
            guard let binding = bindings.first(where: { $0.0.keyCode == event.keyCode }),
                  let flag = binding.0.modifierFlag else {
                // Another modifier: marks a held hotkey as "used as modifier" but doesn't reset timers.
                for key in states.keys where states[key]?.isDown == true { states[key]?.interrupted = true }
                return false
            }
            event.modifierFlags.contains(flag) ? press(binding, now: now) : release(binding, now: now)
        case .keyDown:
            if event.keyCode == 53 { onAction?(.escape) }
            if let binding = bindings.first(where: { $0.0.keyCode == event.keyCode && $0.0.modifierFlag == nil }) {
                if !event.isARepeat { press(binding, now: now) }
            } else {
                // Any other key: resets double-tap timers and marks held hotkeys as shortcuts.
                for key in states.keys {
                    states[key]?.lastRelease = nil
                    if states[key]?.isDown == true { states[key]?.interrupted = true }
                }
            }
        case .keyUp:
            if let binding = bindings.first(where: { $0.0.keyCode == event.keyCode && $0.0.modifierFlag == nil }) {
                release(binding, now: now)
            }
        default:
            break
        }
        return false
    }

    private func press(_ binding: (HotkeySpec, Action), now: TimeInterval) {
        let code = binding.0.keyCode
        // Pressing one hotkey clears the timers of the others.
        for key in states.keys where key != code { states[key]?.lastRelease = nil }
        var state = states[code] ?? TapState()
        state.isDown = true
        state.pressedAt = now
        state.interrupted = false
        states[code] = state
        if binding.1 == .toggle && config.hotkeyMode == .pushToTalk {
            onAction?(.pttStart)
        }
    }

    private func release(_ binding: (HotkeySpec, Action), now: TimeInterval) {
        let code = binding.0.keyCode
        guard var state = states[code], state.isDown else { return }
        state.isDown = false
        let held = now - state.pressedAt

        if binding.1 == .toggle && config.hotkeyMode == .pushToTalk {
            states[code] = state
            onAction?(held < Self.pttMinHold || state.interrupted ? .pttCancel : .pttStop)
            return
        }

        let window = Double(max(150, config.doubleTapWindowMs)) / 1000
        if state.interrupted || held > max(window, 0.5) {
            state.lastRelease = nil
        } else if let last = state.lastRelease, now - last <= window {
            state.lastRelease = nil
            states[code] = state
            onAction?(binding.1)
            return
        } else {
            state.lastRelease = now
        }
        states[code] = state
    }
}
