import AppKit
import SwiftUI

@MainActor
public final class HUDState: ObservableObject {
    public enum Phase: Equatable {
        case hidden
        case recording
        case transcribing
        case done(String)
        case error(String)
    }

    @Published public var phase: Phase = .hidden
    @Published public var targetLabel: String = ""
    @Published public var levels: [CGFloat] = Array(repeating: 0.12, count: 14)

    public func pushLevel(_ level: Float) {
        let clamped = max(0.10, min(1.0, CGFloat(level)))
        var next = levels
        next.removeFirst()
        next.append(clamped)
        levels = next
    }

    public func resetLevels() {
        levels = Array(repeating: 0.12, count: 14)
    }
}

private struct HUDPillView: View {
    @ObservedObject var state: HUDState

    var body: some View {
        HStack(spacing: 10) {
            statusIcon
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            if state.phase == .recording {
                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(Array(state.levels.enumerated()), id: \.offset) { _, lvl in
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 2.5, height: max(4, lvl * 20))
                            .animation(.linear(duration: 0.06), value: lvl)
                    }
                }
                .frame(height: 22)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.82))
                .overlay(
                    Capsule()
                        .strokeBorder(borderColor.opacity(0.55), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch state.phase {
        case .recording:
            Circle()
                .fill(Color.red)
                .frame(width: 9, height: 9)
        case .transcribing:
            ProgressView()
                .controlSize(.small)
                .tint(.amberAccent)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.system(size: 13))
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 13))
        case .hidden:
            EmptyView()
        }
    }

    private var titleText: String {
        switch state.phase {
        case .recording: return state.targetLabel.isEmpty ? "Recording" : state.targetLabel
        case .transcribing: return "Transcribing…"
        case .done(let msg): return msg
        case .error(let msg): return msg
        case .hidden: return ""
        }
    }

    private var subtitleText: String {
        switch state.phase {
        case .recording: return "Release Option to send · Esc to cancel"
        case .transcribing: return state.targetLabel
        default: return ""
        }
    }

    private var borderColor: Color {
        switch state.phase {
        case .recording: return .red
        case .transcribing: return .orange
        case .done: return .green
        case .error: return .orange
        case .hidden: return .clear
        }
    }
}

private extension Color {
    static let amberAccent = Color(red: 1.0, green: 0.75, blue: 0.25)
}

@MainActor
public final class HUDPanelController {
    public let state = HUDState()
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    public init() {}

    public func showRecording(targetLabel: String) {
        hideWorkItem?.cancel()
        state.resetLevels()
        state.targetLabel = targetLabel
        state.phase = .recording
        presentPanel()
    }

    public func showTranscribing(targetLabel: String) {
        hideWorkItem?.cancel()
        state.targetLabel = targetLabel
        state.phase = .transcribing
        presentPanel()
    }

    public func showDone(_ message: String, autoHideAfter: TimeInterval = 1.1) {
        hideWorkItem?.cancel()
        state.phase = .done(message)
        presentPanel()
        scheduleHide(after: autoHideAfter)
    }

    public func showError(_ message: String, autoHideAfter: TimeInterval = 2.4) {
        hideWorkItem?.cancel()
        state.phase = .error(message)
        presentPanel()
        scheduleHide(after: autoHideAfter)
    }

    public func hide() {
        hideWorkItem?.cancel()
        state.phase = .hidden
        panel?.orderOut(nil)
    }

    private func scheduleHide(after seconds: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func presentPanel() {
        let panel = ensurePanel()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let size = CGSize(width: 340, height: 54)
            let x = visible.midX - size.width / 2
            let y = visible.minY + 36
            panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        }
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDPillView(state: state))
        self.panel = panel
        return panel
    }
}
