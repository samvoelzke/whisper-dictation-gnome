import AppKit
import ApplicationServices

/// Puts text where the cursor is (GNOME: wl-copy + ydotool; here: NSPasteboard + ⌘V via CGEvent).
enum TextInserter {
    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    /// Clipboard managers with their own history. Restoring the old clipboard after a paste would
    /// push the fresh dictation down their list – so restore is skipped while one runs.
    static let clipboardManagers = ["maccy", "raycast", "com.wiheads.paste", "pastebot", "flycut", "copyclip",
                                    "alfred", "clipy", "pasteapp", "copyless", "unclutter"]

    static var clipboardManagerRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            let id = (app.bundleIdentifier ?? "").lowercased()
            return clipboardManagers.contains { id.contains($0) }
        }
    }

    /// Returns false if the text only landed in the clipboard.
    @discardableResult
    static func insert(_ text: String, mode: PasteMode, restoreClipboard: Bool) async -> Bool {
        if mode != .clipboard && !hasAccessibility { copy(text); return false }
        switch mode {
        case .clipboard:
            copy(text)
            return false
        case .type:
            typeText(text)
            return true
        case .paste:
            let pb = NSPasteboard.general
            let restore = restoreClipboard && !clipboardManagerRunning
            let saved = restore ? snapshot(pb) : []
            copy(text)
            let marker = pb.changeCount
            try? await Task.sleep(for: .milliseconds(80))
            postKey(9, flags: .maskCommand)
            if restore, !saved.isEmpty {
                try? await Task.sleep(for: .milliseconds(400))
                if pb.changeCount == marker { put(saved, to: pb) }
            }
            return true
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Selected text of the focused element (AX), falling back to ⌘C (restoring the clipboard).
    static func selectedText() async -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: AnyObject?
        if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
           let element = focused {
            var selected: AnyObject?
            if AXUIElementCopyAttributeValue(element as! AXUIElement, kAXSelectedTextAttribute as CFString, &selected) == .success,
               let text = selected as? String, !text.isEmpty {
                return text
            }
        }
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let before = pb.changeCount
        postKey(8, flags: .maskCommand) // C
        try? await Task.sleep(for: .milliseconds(180))
        guard pb.changeCount != before, let text = pb.string(forType: .string), !text.isEmpty else { return nil }
        put(saved, to: pb)
        return text
    }

    static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func typeText(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            let chunk = Array(units[index..<min(index + 16, units.count)])
            index += chunk.count
            for keyDown in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
                chunk.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                event.post(tap: .cghidEventTap)
            }
            usleep(4_000)
        }
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let data = item.data(forType: type) { dict[type] = data } }
            return dict
        }
    }

    private static func put(_ items: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        pb.writeObjects(items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict { item.setData(data, forType: type) }
            return item
        })
    }
}
