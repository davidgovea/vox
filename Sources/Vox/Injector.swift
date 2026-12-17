import AppKit
import ApplicationServices
import Carbon
import Foundation

public enum Injector {
    /// Marker placed on synthetic CGEvents posted by Vox so HotkeyMonitor ignores them.
    public static let syntheticEventMarker: Int64 = 0x564F_5801

    private static let typingQueue = DispatchQueue(label: "dev.vox.typing", qos: .userInteractive)

    /// Inserts transcribed text using typed Unicode keystrokes in terminals (avoiding
    /// bracketed paste pills / prompt-injection flags in Claude Code, Codex, agy, OpenCode)
    /// and standard `Cmd+V` paste in GUI apps.
    @MainActor
    public static func insertText(_ text: String, context: TargetContext, autoSubmit: Bool = false) {
        if FocusedFieldReader.isTerminal(context) {
            typeText(sanitizeForTerminalTyping(text), autoSubmit: autoSubmit)
        } else {
            pasteText(text, autoSubmit: autoSubmit)
        }
    }

    /// Sends text as synthetic Unicode keyboard events (no clipboard touch, no bracketed paste).
    @MainActor
    public static func typeText(_ text: String, autoSubmit: Bool = false) {
        let chunks = utf16Chunks(from: text, maxCodeUnits: 8)
        typingQueue.async {
            let source = CGEventSource(stateID: .combinedSessionState)
            for chunk in chunks {
                guard
                    let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                    let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else { continue }
                chunk.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    keyDown.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                    keyUp.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
                }
                keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
                keyDown.post(tap: .cghidEventTap)
                keyUp.post(tap: .cghidEventTap)
                usleep(1200)
            }
            if autoSubmit {
                usleep(40_000)
                sendReturnKey()
            }
        }
    }

    public static func sanitizeForTerminalTyping(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// Splits a string into UTF-16 chunks of at most `maxCodeUnits` without splitting surrogate pairs.
    public static func utf16Chunks(from text: String, maxCodeUnits: Int = 8) -> [[UniChar]] {
        let limit = max(2, maxCodeUnits)
        var chunks: [[UniChar]] = []
        var current: [UniChar] = []
        current.reserveCapacity(limit)

        for scalar in text.unicodeScalars {
            let units = Array(scalar.utf16)
            if !current.isEmpty && current.count + units.count > limit {
                chunks.append(current)
                current = []
                current.reserveCapacity(limit)
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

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

    @MainActor
    public static func pasteAudioFileAndText(_ fileURL: URL, text: String, autoSubmit: Bool = false) {
        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)

        pasteboard.clearContents()
        pasteboard.writeObjects([fileURL as NSURL])
        sendCommandV()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            sendCommandV()

            if autoSubmit {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    sendReturnKey()
                }
            }
        }

        let restoreDelay = autoSubmit ? 0.65 : 0.55
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
            restorePasteboard(pasteboard, items: saved)
        }
    }

    /// Deletes `deleteCount` characters behind the cursor via synthetic Backspaces, then inserts `replacement`.
    @MainActor
    public static func replaceTrailingText(
        deleteCount: Int,
        with replacement: String,
        context: TargetContext? = nil,
        useTypedInsertion: Bool = false
    ) {
        let shouldType = useTypedInsertion || (context.map { FocusedFieldReader.isTerminal($0) } ?? false)
        if shouldType {
            let textToType = sanitizeForTerminalTyping(replacement)
            sendBackspaces(count: deleteCount)
            let typeDelay = min(0.18, max(0.04, Double(deleteCount) * 0.0005))
            DispatchQueue.main.asyncAfter(deadline: .now() + typeDelay) {
                typeText(textToType, autoSubmit: false)
            }
            return
        }

        let pasteboard = NSPasteboard.general
        let saved = snapshotPasteboard(pasteboard)

        sendBackspaces(count: deleteCount)

        // Give the target app/terminal a brief moment to process the backspaces before Cmd+V.
        let pasteDelay = min(0.18, max(0.04, Double(deleteCount) * 0.0005))
        DispatchQueue.main.asyncAfter(deadline: .now() + pasteDelay) {
            pasteboard.clearContents()
            pasteboard.setString(replacement, forType: .string)
            sendCommandV()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                restorePasteboard(pasteboard, items: saved)
            }
        }
    }

    public static func formatRawAudioTranscriptAnnotation(_ transcript: String) -> String? {
        let cleaned = transcript
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        return "[transcript for log/search; use attached audio as ground truth: \(cleaned)]"
    }

    public static func renderTemplate(_ template: String?, path: String, transcript: String? = nil) -> String {
        let tmpl = template ?? "{{path}}"
        let withPath = tmpl.replacingOccurrences(of: "{{path}}", with: path)
        if tmpl.contains("{{transcript}}") {
            let cleaned = (transcript ?? "")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return withPath.replacingOccurrences(of: "{{transcript}}", with: cleaned)
        }
        if let transcript, let annotation = formatRawAudioTranscriptAnnotation(transcript) {
            return "\(withPath) \(annotation)"
        }
        return withPath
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
        keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func sendBackspaces(count: Int) {
        guard count > 0 else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let deleteKey: CGKeyCode = CGKeyCode(kVK_Delete)
        for _ in 0..<count {
            guard
                let keyDown = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: true),
                let keyUp = CGEvent(keyboardEventSource: source, virtualKey: deleteKey, keyDown: false)
            else { continue }
            keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
    }

    private static func sendReturnKey() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let returnKey: CGKeyCode = CGKeyCode(kVK_Return)
        guard
            let keyDown = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: true),
            let keyUp = CGEvent(keyboardEventSource: source, virtualKey: returnKey, keyDown: false)
        else { return }
        keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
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
