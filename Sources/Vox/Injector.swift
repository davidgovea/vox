import AppKit
import ApplicationServices
import Carbon
import Foundation

public enum Injector {
    @MainActor
    public static func pasteText(_ text: String, autoSubmit: Bool = false) {
        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        sendCommandV()

        if autoSubmit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                sendReturnKey()
            }
        }

        let restoreDelay = autoSubmit ? 0.35 : 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            restorePasteboard(pasteboard, items: saved)
        }
    }

    @MainActor
    public static func pasteAudioFile(_ fileURL: URL, autoSubmit: Bool = false) {
        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)

        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL])

        sendCommandV()

        if autoSubmit {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                sendReturnKey()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            restorePasteboard(pasteboard, items: saved)
        }
    }

    public static func renderTemplate(_ template: String?, path: String) -> String {
        let tmpl = template ?? "{{path}}"
        return tmpl.replacingOccurrences(of: "{{path}}", with: path)
    }

    public static func runCommand(_ template: [String], path: String) {
        guard let executable = template.first else { return }
        let args = template.dropFirst().map { $0.replacingOccurrences(of: "{{path}}", with: path) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: VoxConfig.expandTilde(executable))
        process.arguments = args
        try? process.run()
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let vKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_V)
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func sendReturnKey() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let returnKey: CGKeyCode = CGKeyCode(kVK_Return)
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: false)
        else { return }
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private static func restorePasteboard(_ pasteboard: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        guard !items.isEmpty else { return }
        pasteboard.clearContents()
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}
