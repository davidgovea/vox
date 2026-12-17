import AppKit
import ApplicationServices
import Foundation

public enum FocusedFieldReader {
    private static let terminalBundleIds: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "dev.warp.warp-stable",
        "com.github.wez.wezterm",
        "org.alacritty",
    ]

    private static let editableRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
    ]

    public static func isTerminal(_ context: TargetContext) -> Bool {
        if context.herdrPaneId != nil {
            return true
        }
        if let bundleId = context.bundleId?.lowercased(), terminalBundleIds.contains(bundleId) {
            return true
        }
        return false
    }

    /// Reads the current text of the focused editable UI element via macOS Accessibility.
    /// Returns `nil` for terminals (whose AX text may include prior scrollback) or when
    /// the focused control does not expose readable text.
    @MainActor
    public static func readFocusedText(for context: TargetContext) -> String? {
        if isTerminal(context) {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let focusErr = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard focusErr == .success, let focusedRef else {
            return nil
        }
        let element = focusedRef as! AXUIElement

        var roleRef: CFTypeRef?
        let role = (AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success)
            ? (roleRef as? String)
            : nil

        var settable = DarwinBoolean(false)
        let isValueSettable = (AXUIElementIsAttributeSettable(
            element,
            kAXValueAttribute as CFString,
            &settable
        ) == .success) && settable.boolValue

        if let role, !editableRoles.contains(role), !isValueSettable {
            return nil
        }

        var valueRef: CFTypeRef?
        let valueErr = AXUIElementCopyAttributeValue(
            element,
            kAXValueAttribute as CFString,
            &valueRef
        )
        guard valueErr == .success, let text = valueRef as? String else {
            return nil
        }
        return text
    }
}

@MainActor
public final class TranscriptionTagTracker {
    public struct TargetKey: Hashable, Sendable {
        public let bundleId: String
        public let detail: String

        public init(context: TargetContext) {
            self.bundleId = (context.bundleId ?? context.appName ?? "").lowercased()
            if let paneId = context.herdrPaneId, !paneId.isEmpty {
                self.detail = "pane:\(paneId)"
            } else {
                self.detail = "win:\(context.windowTitle ?? "")"
            }
        }
    }

    private var taggedTargets: Set<TargetKey> = []
    private let fieldTextReader: @MainActor (TargetContext) -> String?

    public init(fieldTextReader: @escaping @MainActor (TargetContext) -> String? = FocusedFieldReader.readFocusedText) {
        self.fieldTextReader = fieldTextReader
    }

    public func prepareText(
        _ transcript: String,
        target: ResolvedTarget,
        config: VoxConfig,
        autoSubmit: Bool
    ) -> String {
        guard TargetRouter.shouldIncludeTranscriptionTag(for: target, config: config) else {
            return transcript
        }

        let tag = config.effectiveTranscriptionTagText
        guard !tag.isEmpty else {
            return transcript
        }

        if transcript.contains(tag) {
            return transcript
        }

        let key = TargetKey(context: target.context)

        if let existingFieldText = fieldTextReader(target.context) {
            if existingFieldText.contains(tag) {
                if autoSubmit {
                    taggedTargets.remove(key)
                } else {
                    taggedTargets.insert(key)
                }
                return transcript
            }
            if autoSubmit {
                taggedTargets.remove(key)
            } else {
                taggedTargets.insert(key)
            }
            return "\(tag) \(transcript)"
        }

        if taggedTargets.contains(key) {
            if autoSubmit {
                taggedTargets.remove(key)
            }
            return transcript
        }

        if !autoSubmit {
            taggedTargets.insert(key)
        }
        return "\(tag) \(transcript)"
    }

    public func handleSubmitKey(frontmostBundleId: String?) {
        guard !taggedTargets.isEmpty else { return }
        guard let bundleId = frontmostBundleId?.lowercased(), !bundleId.isEmpty else {
            taggedTargets.removeAll()
            return
        }
        taggedTargets = taggedTargets.filter { $0.bundleId != bundleId }
    }

    public func reset() {
        taggedTargets.removeAll()
    }
}
