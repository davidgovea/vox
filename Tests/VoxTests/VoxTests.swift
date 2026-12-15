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
