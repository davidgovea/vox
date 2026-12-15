import AppKit
import Foundation

public struct TargetContext: Sendable, Equatable {
    public let bundleId: String?
    public let appName: String?
    public let windowTitle: String?
    public let herdrAgent: String?
    public let herdrPaneId: String?
    public let herdrCwd: String?

    public init(
        bundleId: String? = nil,
        appName: String? = nil,
        windowTitle: String? = nil,
        herdrAgent: String? = nil,
        herdrPaneId: String? = nil,
        herdrCwd: String? = nil
    ) {
        self.bundleId = bundleId
        self.appName = appName
        self.windowTitle = windowTitle
        self.herdrAgent = herdrAgent
        self.herdrPaneId = herdrPaneId
        self.herdrCwd = herdrCwd
    }
}

public struct ResolvedTarget: Sendable, Equatable {
    public let ruleId: String
    public let label: String
    public let action: VoxConfig.TargetAction
    public let context: TargetContext

    public var needsASR: Bool {
        action.type == .transcribe
    }
}

public enum TargetRouter {
    public static func resolve(context: TargetContext, config: VoxConfig) -> ResolvedTarget {
        for rule in config.rules {
            if matches(rule.match, context: context) {
                return ResolvedTarget(
                    ruleId: rule.id,
                    label: rule.label,
                    action: rule.action,
                    context: context
                )
            }
        }
        let modelShort = shortModelName(config.asr.model)
        return ResolvedTarget(
            ruleId: "default",
            label: "Text · \(modelShort)",
            action: config.defaultAction,
            context: context
        )
    }

    public static func matches(_ match: VoxConfig.TargetMatch, context: TargetContext) -> Bool {
        if let expectedBundle = match.bundleId {
            guard context.bundleId?.lowercased() == expectedBundle.lowercased() else {
                return false
            }
        }
        if let expectedApp = match.appNameContains {
            guard let appName = context.appName,
                  appName.localizedCaseInsensitiveContains(expectedApp) else {
                return false
            }
        }
        if let expectedAgent = match.herdrAgent {
            guard context.herdrAgent?.lowercased() == expectedAgent.lowercased() else {
                return false
            }
        }
        if let expectedTitle = match.windowTitleContains {
            guard let title = context.windowTitle,
                  title.localizedCaseInsensitiveContains(expectedTitle) else {
                return false
            }
        }
        return true
    }

    @MainActor
    public static func captureFrontmostAppOnly() -> TargetContext {
        let app = NSWorkspace.shared.frontmostApplication
        return TargetContext(
            bundleId: app?.bundleIdentifier,
            appName: app?.localizedName,
            windowTitle: focusedWindowTitle(for: app?.processIdentifier),
            herdrAgent: nil,
            herdrPaneId: nil,
            herdrCwd: nil
        )
    }

    public static func enrichWithHerdr(_ base: TargetContext) -> TargetContext {
        guard base.bundleId == "com.mitchellh.ghostty",
              let pane = HerdrClient.focusedPane() else {
            return base
        }
        return TargetContext(
            bundleId: base.bundleId,
            appName: base.appName,
            windowTitle: base.windowTitle,
            herdrAgent: pane.agent,
            herdrPaneId: pane.paneId,
            herdrCwd: pane.cwd
        )
    }

    @MainActor
    public static func captureFrontmostContext() -> TargetContext {
        enrichWithHerdr(captureFrontmostAppOnly())
    }

    private static func focusedWindowTitle(for pid: pid_t?) -> String? {
        guard let pid else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        var focusedWindow: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindow)
        guard err == .success, let window = focusedWindow else { return nil }
        var titleValue: CFTypeRef?
        let titleErr = AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &titleValue)
        guard titleErr == .success, let title = titleValue as? String else { return nil }
        return title
    }

    private static func shortModelName(_ model: String) -> String {
        let last = model.split(separator: "/").last.map(String.init) ?? model
        if last.localizedCaseInsensitiveContains("parakeet") { return "Parakeet" }
        if last.localizedCaseInsensitiveContains("qwen3-asr") { return "Qwen3-ASR" }
        if last.localizedCaseInsensitiveContains("moonshine") { return "Moonshine" }
        if last.localizedCaseInsensitiveContains("whisper") { return "Whisper" }
        return last
    }
}
