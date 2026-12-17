import ApplicationServices
import Foundation
import Testing
@testable import Vox

@Test func routesGhosttyHerdrCodexToAudioPath() {
    let config = VoxConfig.default
    let ctx = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "codex",
        herdrPaneId: "w4:p1A"
    )
    let resolved = TargetRouter.resolve(context: ctx, config: config)
    #expect(resolved.ruleId == "ghostty-herdr-codex")
    #expect(resolved.action.type == .audioPath)
    #expect(!resolved.needsASR)
}

@Test func routesGhosttyHerdrAgyToAudioPath() {
    let config = VoxConfig.default
    let ctx = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "agy",
        herdrPaneId: "w4:p19"
    )
    let resolved = TargetRouter.resolve(context: ctx, config: config)
    #expect(resolved.ruleId == "ghostty-herdr-agy")
    #expect(resolved.action.type == .audioPath)
    #expect(!resolved.needsASR)
}

@Test func routesGhosttyPlainShellToTranscribe() {
    let config = VoxConfig.default
    let ctx = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: nil,
        herdrPaneId: "w4:p18"
    )
    let resolved = TargetRouter.resolve(context: ctx, config: config)
    #expect(resolved.ruleId == "default")
    #expect(resolved.action.type == .transcribe)
    #expect(resolved.needsASR)
}

@Test func routesCodexDesktopToAudioFilePaste() {
    let config = VoxConfig.default
    let ctx = TargetContext(
        bundleId: "com.openai.codex",
        appName: "Codex"
    )
    let resolved = TargetRouter.resolve(context: ctx, config: config)
    #expect(resolved.ruleId == "codex-desktop")
    #expect(resolved.action.type == .audioFilePaste)
    #expect(!resolved.needsASR)
}

@Test func disablesRawAudioRoutingWhenToggledOff() {
    var config = VoxConfig.default
    config.rawAudioSendingEnabled = false

    let agyCtx = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "agy",
        herdrPaneId: "w4:p19"
    )
    let agyResolved = TargetRouter.resolve(context: agyCtx, config: config)
    #expect(agyResolved.ruleId == "default")
    #expect(agyResolved.action.type == .transcribe)
    #expect(agyResolved.needsASR)

    let codexDesktopCtx = TargetContext(
        bundleId: "com.openai.codex",
        appName: "Codex"
    )
    let codexResolved = TargetRouter.resolve(context: codexDesktopCtx, config: config)
    #expect(codexResolved.ruleId == "default")
    #expect(codexResolved.action.type == .transcribe)
}

@Test func stripsJSONLineCommentsInConfig() throws {
    let jsonc = """
    {
      // comment line
      "clipsDirectory": "~/.local/share/vox/clips",
      "audioFormat": "wav",
      "hotkey": { "key": "rightOption", "holdThresholdMs": 70 },
      "asr": { "model": "UsefulSensors/moonshine-base", "idleUnloadSeconds": 1800, "prewarmOnKeyDown": true },
      "rules": [
        // commented out rule
      ],
      "defaultAction": { "type": "transcribe" }
    }
    """
    let cleaned = VoxConfig.stripJSONLineComments(Data(jsonc.utf8))
    let decoded = try JSONDecoder().decode(VoxConfig.self, from: cleaned)
    #expect(decoded.rules.isEmpty)
    #expect(decoded.asr.model == "UsefulSensors/moonshine-base")
}

@Test func parsesHerdrFocusedPaneJSON() {
    let json = """
    {
      "id": "cli:pane:list",
      "result": {
        "panes": [
          {"pane_id": "w4:p1", "focused": false, "agent": "codex", "cwd": "/tmp"},
          {"pane_id": "w4:p2", "focused": true, "agent": "agy", "cwd": "/Users/david/Developer/vox"}
        ]
      }
    }
    """
    let pane = HerdrClient.parseFocusedPane(from: Data(json.utf8))
    #expect(pane?.paneId == "w4:p2")
    #expect(pane?.agent == "agy")
    #expect(pane?.focused == true)
}

@Test func rendersPathTemplate() {
    #expect(Injector.renderTemplate(nil, path: "/tmp/a.wav") == "/tmp/a.wav")
    #expect(Injector.renderTemplate("@{{path}}", path: "/tmp/a.wav") == "@/tmp/a.wav")
}

@Test func persistsAndUpdatesHistoryEntries() throws {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("vox-history-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let store = HistoryStore(url: tmp, maxEntries: 2)
    let first = store.add(targetLabel: "agy · audio", clipPath: "/tmp/1.wav", transcript: "hello")
    _ = store.add(targetLabel: "Codex · audio", clipPath: "/tmp/2.wav", transcript: nil)
    store.updateTranscript(id: first.id, transcript: "hello world")

    let reloaded = HistoryStore(url: tmp, maxEntries: 2)
    #expect(reloaded.all().count == 2)
    #expect(reloaded.all()[0].clipPath == "/tmp/2.wav")
    #expect(reloaded.all()[1].transcript == "hello world")
}

@Test func matchesTranscriptionTagOnlyForAgentTargetsByDefault() {
    var config = VoxConfig.default
    config.rawAudioSendingEnabled = false

    let claudePane = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "claude",
        herdrPaneId: "w1:p1"
    )
    let claudeTarget = TargetRouter.resolve(context: claudePane, config: config)
    #expect(TargetRouter.shouldIncludeTranscriptionTag(for: claudeTarget, config: config))

    let plainShell = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: nil,
        herdrPaneId: "w1:p2"
    )
    let shellTarget = TargetRouter.resolve(context: plainShell, config: config)
    #expect(!TargetRouter.shouldIncludeTranscriptionTag(for: shellTarget, config: config))

    let antigravityApp = TargetContext(
        bundleId: "com.google.antigravity",
        appName: "Antigravity"
    )
    let agyAppTarget = TargetRouter.resolve(context: antigravityApp, config: config)
    #expect(TargetRouter.shouldIncludeTranscriptionTag(for: agyAppTarget, config: config))

    let slackApp = TargetContext(
        bundleId: "com.tinyspeck.slackmacgap",
        appName: "Slack"
    )
    let slackTarget = TargetRouter.resolve(context: slackApp, config: config)
    #expect(!TargetRouter.shouldIncludeTranscriptionTag(for: slackTarget, config: config))

    config.transcriptionTag = VoxConfig.TranscriptionTagConfig(enabled: false)
    #expect(!TargetRouter.shouldIncludeTranscriptionTag(for: claudeTarget, config: config))
    #expect(!TargetRouter.shouldIncludeTranscriptionTag(for: agyAppTarget, config: config))
}

@Test func needsHerdrLookupWhenTranscriptionTagTargetsHerdrAgents() {
    var config = VoxConfig.default
    config.rawAudioSendingEnabled = false
    let ghostty = TargetContext(bundleId: "com.mitchellh.ghostty", appName: "Ghostty")

    #expect(TargetRouter.needsHerdrLookup(for: ghostty, config: config))

    config.transcriptionTag = VoxConfig.TranscriptionTagConfig(enabled: false)
    #expect(!TargetRouter.needsHerdrLookup(for: ghostty, config: config))
}

@Test @MainActor func deduplicatesTranscriptionTagUsingFocusedFieldText() {
    @MainActor final class FieldBox {
        var text: String? = ""
    }

    var config = VoxConfig.default
    config.transcriptionTag = VoxConfig.TranscriptionTagConfig(enabled: true, text: "[voice]")

    let field = FieldBox()
    let tracker = TranscriptionTagTracker(fieldTextReader: { _ in field.text })

    let ctx = TargetContext(bundleId: "com.anthropic.claudefordesktop", appName: "Claude")
    let target = TargetRouter.resolve(context: ctx, config: config)

    let first = tracker.prepareText("fix the bug", target: target, config: config, autoSubmit: false)
    #expect(first == "[voice] fix the bug")

    // Simulate field now containing the pasted tag + text.
    field.text = "[voice] fix the bug "
    let second = tracker.prepareText("and add tests", target: target, config: config, autoSubmit: false)
    #expect(second == "and add tests")

    // Simulate user submitting/clearing the field (even via mouse click).
    field.text = ""
    let third = tracker.prepareText("next prompt", target: target, config: config, autoSubmit: false)
    #expect(third == "[voice] next prompt")
}

@Test @MainActor func deduplicatesTranscriptionTagAcrossTerminalPanesUntilSubmit() {
    var config = VoxConfig.default
    config.rawAudioSendingEnabled = false
    config.transcriptionTag = VoxConfig.TranscriptionTagConfig(enabled: true, text: "[voice]")

    // Terminals return nil from AX field reader.
    let tracker = TranscriptionTagTracker(fieldTextReader: { _ in nil })

    let paneA = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "agy",
        herdrPaneId: "w1:pA"
    )
    let paneB = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "claude",
        herdrPaneId: "w1:pB"
    )
    let targetA = TargetRouter.resolve(context: paneA, config: config)
    let targetB = TargetRouter.resolve(context: paneB, config: config)

    #expect(tracker.prepareText("first part", target: targetA, config: config, autoSubmit: false) == "[voice] first part")
    #expect(tracker.prepareText("second part", target: targetA, config: config, autoSubmit: false) == "second part")

    // Different herdr pane still gets the tag.
    #expect(tracker.prepareText("other pane", target: targetB, config: config, autoSubmit: false) == "[voice] other pane")

    // Submitting in Ghostty resets tracking so next dictation gets the tag again.
    tracker.handleSubmitKey(frontmostBundleId: "com.mitchellh.ghostty")
    #expect(tracker.prepareText("fresh turn", target: targetA, config: config, autoSubmit: false) == "[voice] fresh turn")

    // autoSubmit should not leave the pane marked as tagged.
    tracker.handleSubmitKey(frontmostBundleId: "com.mitchellh.ghostty")
    #expect(tracker.prepareText("one shot", target: targetA, config: config, autoSubmit: true) == "[voice] one shot")
    #expect(tracker.prepareText("next shot", target: targetA, config: config, autoSubmit: false) == "[voice] next shot")
}

@Test func rendersAudioPathWithTranscriptAnnotation() {
    #expect(
        Injector.renderTemplate("{{path}}", path: "/tmp/a.wav", transcript: "fix the\nbug") ==
        "/tmp/a.wav [transcript for log/search; use attached audio as ground truth: fix the bug]"
    )
    #expect(
        Injector.renderTemplate("{{path}} ({{transcript}})", path: "/tmp/a.wav", transcript: "hello\nworld") ==
        "/tmp/a.wav (hello world)"
    )
    #expect(
        Injector.renderTemplate("{{path}}", path: "/tmp/a.wav", transcript: "   ") ==
        "/tmp/a.wav"
    )
}

@Test func prewarmsASRForRawAudioWhenAnnotationEnabled() {
    var config = VoxConfig.default
    let ctx = TargetContext(
        bundleId: "com.mitchellh.ghostty",
        appName: "Ghostty",
        herdrAgent: "agy",
        herdrPaneId: "w1:p1"
    )
    let target = TargetRouter.resolve(context: ctx, config: config)
    #expect(target.action.type == .audioPath)
    #expect(TargetRouter.shouldPrewarmASR(for: target, config: config))

    config.annotateRawAudioWithTranscript = false
    #expect(!TargetRouter.shouldPrewarmASR(for: target, config: config))
}

@Test func doubleTapRightOptionEntersAndExitsStickyMode() {
    var sm = HotkeyStateMachine(config: VoxConfig.HotkeyConfig(key: .rightOption, holdThresholdMs: 70, doubleTapSticky: true, doubleTapWindowMs: 350))
    let opt = HotkeyStateMachine.rightOptionKeyCode

    // Tap 1 (50ms, shorter than hold threshold)
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 1.00) == [.scheduleHold(delayMs: 70)])
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: [], now: 1.05) == [.cancelPendingHold])
    #expect(!sm.activeRecording)

    // Tap 2 within 350ms -> enters sticky recording immediately
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 1.20) == [.cancelPendingHold, .startRecording(sticky: true)])
    #expect(sm.stickyRecording)
    #expect(sm.activeRecording)

    // Releasing Tap 2 keeps recording active
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: [], now: 1.26) == [.cancelPendingHold])
    #expect(sm.stickyRecording)
    #expect(sm.activeRecording)

    // Tapping Right Option again stops sticky recording
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 5.00) == [.cancelPendingHold, .endRecording])
    #expect(!sm.stickyRecording)
    #expect(!sm.activeRecording)

    // Releasing the stop tap does not re-trigger anything
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: [], now: 5.06) == [.cancelPendingHold])
}

@Test func doubleTapWorksEvenIfFirstTapSlightlyExceedsHoldThreshold() {
    var sm = HotkeyStateMachine(config: VoxConfig.HotkeyConfig(key: .rightOption, holdThresholdMs: 70, doubleTapSticky: true, doubleTapWindowMs: 350))
    let opt = HotkeyStateMachine.rightOptionKeyCode

    // Tap 1 lasts 100ms (> 70ms threshold, <= 240ms short tap cutoff)
    _ = sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 1.00)
    #expect(sm.handleHoldTimerFired() == [.startRecording(sticky: false)])
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: [], now: 1.10) == [.cancelPendingHold, .cancelRecording])

    // Tap 2 within window still enters sticky mode
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 1.25) == [.cancelPendingHold, .startRecording(sticky: true)])
    #expect(sm.stickyRecording)

    // Escape cancels sticky recording
    #expect(sm.handleKeyDown(keyCode: HotkeyStateMachine.escapeKeyCode, flags: [], now: 2.00) == [.cancelPendingHold, .cancelRecording])
    #expect(!sm.stickyRecording)
    #expect(!sm.activeRecording)
}

@Test func holdRightOptionAndTapRightControlTriggersRepair() {
    var sm = HotkeyStateMachine(config: VoxConfig.HotkeyConfig(key: .rightOption, holdThresholdMs: 70))
    let opt = HotkeyStateMachine.rightOptionKeyCode
    let rctrl = HotkeyStateMachine.rightControlKeyCode

    // Case 1: Hold Right Option past threshold, then tap Right Control
    _ = sm.handleFlagsChanged(keyCode: opt, flags: .maskAlternate, now: 1.00)
    #expect(sm.handleHoldTimerFired() == [.startRecording(sticky: false)])
    #expect(sm.handleFlagsChanged(keyCode: rctrl, flags: [.maskAlternate, .maskControl], now: 1.20) == [.cancelPendingHold, .cancelRecording, .repairLast])
    #expect(!sm.activeRecording)
    // Releasing both keys should not trigger endRecording
    #expect(sm.handleFlagsChanged(keyCode: rctrl, flags: [.maskAlternate], now: 1.25) == [])
    #expect(sm.handleFlagsChanged(keyCode: opt, flags: [], now: 1.30) == [.cancelPendingHold])

    // Case 2: Synthetic keyDown events are ignored
    #expect(sm.handleKeyDown(keyCode: HotkeyStateMachine.returnKeyCode, flags: [], now: 2.00, isSynthetic: true) == [])
    #expect(sm.handleKeyDown(keyCode: HotkeyStateMachine.returnKeyCode, flags: [], now: 2.05, isSynthetic: false) == [.submitKey, .userTyping])
}

@Test func chunksUTF16WithoutSplittingSurrogatePairs() {
    let text = "hello 🚀 world! 👋🏽"
    let chunks = Injector.utf16Chunks(from: text, maxCodeUnits: 8)
    #expect(!chunks.isEmpty)
    for chunk in chunks {
        #expect(chunk.count <= 8)
        // Reconstructing each chunk individually must succeed with zero invalid surrogates.
        let decoded = String(utf16CodeUnits: chunk, count: chunk.count)
        #expect(!decoded.isEmpty)
    }
    let rejoined = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
    #expect(rejoined == text)
    #expect(Injector.sanitizeForTerminalTyping("line1\nline2\r\nline3") == "line1 line2 line3")
}

@Test func detectsTerminalTargetsForTypedInjection() {
    #expect(FocusedFieldReader.isTerminal(TargetContext(bundleId: "com.mitchellh.ghostty", appName: "Ghostty")))
    #expect(FocusedFieldReader.isTerminal(TargetContext(bundleId: "com.apple.Terminal", appName: "Terminal")))
    #expect(FocusedFieldReader.isTerminal(TargetContext(bundleId: "unknown", herdrPaneId: "w1:p1")))
    #expect(!FocusedFieldReader.isTerminal(TargetContext(bundleId: "com.anthropic.claudefordesktop", appName: "Claude")))
}
