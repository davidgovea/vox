import AppKit
@preconcurrency import AVFoundation
import ApplicationServices
import Foundation

@main
@MainActor
final class VoxAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var recentSubmenu: NSMenu?
    private var livePreviewSubmenu: NSMenu?
    private var config: VoxConfig = .default
    private var hotkeyMonitor: HotkeyMonitor?
    private var permissionPollTimer: Timer?
    private let recorder = AudioRecorder()
    private let liveTranscriber = LiveTranscriber()
    private let audioMuter = SystemAudioMuter()
    private let history = HistoryStore()
    private let hud = HUDPanelController()
    private var asrClient: ASRClient?
    private var activeTarget: ResolvedTarget?
    private var sessionToken: UUID?

    static func main() {
        let app = NSApplication.shared
        let delegate = VoxAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        VoxLog.info("Vox launching (pid=\(ProcessInfo.processInfo.processIdentifier))")
        config = VoxConfig.loadOrCreate()
        asrClient = ASRClient(config: config.asr)

        setupMenuBar()
        hud.prepare()
        setupRecorder()
        requestPermissionsIfNeeded()
        startHotkeyMonitor()
    }

    func applicationWillTerminate(_ notification: Notification) {
        audioMuter.restore()
        permissionPollTimer?.invalidate()
        hotkeyMonitor?.stop()
        asrClient?.shutdown()
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Vox")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.delegate = self

        let status = NSMenuItem(title: "Ready · Hold \(hotkeyDisplayName())", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        self.statusMenuItem = status

        menu.addItem(.separator())

        let recentItem = NSMenuItem(title: "Recent Dictations", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        recentItem.submenu = submenu
        menu.addItem(recentItem)
        self.recentSubmenu = submenu

        let previewItem = NSMenuItem(title: "Live Preview", action: nil, keyEquivalent: "")
        let previewMenu = NSMenu()
        previewItem.submenu = previewMenu
        menu.addItem(previewItem)
        self.livePreviewSubmenu = previewMenu

        menu.addItem(.separator())
        menu.addItem(withTitle: "Open Config…", action: #selector(openConfig), keyEquivalent: ",")
        menu.addItem(withTitle: "Reload Config", action: #selector(reloadConfig), keyEquivalent: "r")
        menu.addItem(withTitle: "Open Clips Folder", action: #selector(openClipsFolder), keyEquivalent: "o")
        menu.addItem(withTitle: "Open Log…", action: #selector(openLog), keyEquivalent: "l")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Warm ASR Model Now", action: #selector(warmModel), keyEquivalent: "")
        menu.addItem(withTitle: "Unload ASR Model", action: #selector(unloadModel), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Vox", action: #selector(quitApp), keyEquivalent: "q")

        for item in menu.items where item.action != nil {
            item.target = self
        }

        item.menu = menu
        self.statusItem = item
        rebuildRecentMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildRecentMenu()
        rebuildLivePreviewMenu()
    }

    private func rebuildLivePreviewMenu() {
        guard let submenu = livePreviewSubmenu else { return }
        submenu.removeAllItems()

        let current = config.livePreview ?? .local
        let options: [(VoxConfig.LivePreviewMode, String)] = [
            (.local, "Local MLX (100% offline)"),
            (.apple, "Apple On-Device (zero extra RAM)"),
            (.off, "Off (waveform only)"),
        ]
        for (mode, title) in options {
            let item = NSMenuItem(title: title, action: #selector(selectLivePreviewMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.state = (mode == current) ? .on : .off
            item.target = self
            submenu.addItem(item)
        }
    }

    private func rebuildRecentMenu() {
        guard let submenu = recentSubmenu else { return }
        submenu.removeAllItems()

        let entries = history.all()
        if entries.isEmpty {
            let empty = NSMenuItem(title: "No dictations yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
            return
        }

        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm"

        for entry in entries.prefix(12) {
            let stamp = timeFormatter.string(from: entry.timestamp)
            let preview: String
            if let text = entry.transcript, !text.isEmpty {
                let clipped = text.count > 42 ? String(text.prefix(42)) + "…" : text
                preview = "\"\(clipped)\""
            } else {
                preview = URL(fileURLWithPath: entry.clipPath).lastPathComponent
            }

            let row = NSMenuItem(title: "\(stamp) · \(entry.targetLabel) · \(preview)", action: nil, keyEquivalent: "")
            let entryMenu = NSMenu()

            let copyPathItem = NSMenuItem(title: "Copy Audio Path", action: #selector(copyHistoryPath(_:)), keyEquivalent: "")
            copyPathItem.representedObject = entry.clipPath
            copyPathItem.target = self
            entryMenu.addItem(copyPathItem)

            if let transcript = entry.transcript, !transcript.isEmpty {
                let copyTextItem = NSMenuItem(title: "Copy Transcript", action: #selector(copyHistoryTranscript(_:)), keyEquivalent: "")
                copyTextItem.representedObject = transcript
                copyTextItem.target = self
                entryMenu.addItem(copyTextItem)
            } else {
                let transcribeItem = NSMenuItem(title: "Transcribe & Copy Text", action: #selector(transcribeHistoryEntry(_:)), keyEquivalent: "")
                transcribeItem.representedObject = entry
                transcribeItem.target = self
                entryMenu.addItem(transcribeItem)
            }

            let revealItem = NSMenuItem(title: "Reveal Clip in Finder", action: #selector(revealHistoryClip(_:)), keyEquivalent: "")
            revealItem.representedObject = entry.clipPath
            revealItem.target = self
            entryMenu.addItem(revealItem)

            row.submenu = entryMenu
            submenu.addItem(row)
        }
    }

    private func setupRecorder() {
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in
                self?.hud.state.pushLevel(level)
            }
        }
        let transcriber = self.liveTranscriber
        recorder.onAudioBuffer = { buffer in
            transcriber.append(buffer)
        }
    }

    private func requestPermissionsIfNeeded() {
        // Microphone permission
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                if !granted {
                    VoxLog.info("Microphone permission denied.")
                }
            }
        case .denied, .restricted:
            VoxLog.info("Microphone permission denied. Enable in System Settings -> Privacy & Security -> Microphone.")
        case .authorized:
            break
        @unknown default:
            break
        }

        // On-device Speech Recognition (only if Apple preview mode is selected)
        if config.livePreview == .apple {
            LiveTranscriber.requestPermissionIfNeeded()
        }

        // Accessibility permission (needed for CGEventTap + Cmd+V injection)
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted {
            statusMenuItem?.title = "Waiting for Accessibility permission…"
        }
    }

    private func startHotkeyMonitor() {
        let monitor = HotkeyMonitor(config: config.hotkey)
        monitor.onHoldStart = { [weak self] in
            Task { @MainActor in
                self?.beginDictation()
            }
        }
        monitor.onHoldEnd = { [weak self] in
            Task { @MainActor in
                self?.finishDictation()
            }
        }
        monitor.onCancel = { [weak self] in
            Task { @MainActor in
                self?.cancelDictation()
            }
        }

        if monitor.start() {
            permissionPollTimer?.invalidate()
            permissionPollTimer = nil
            self.hotkeyMonitor = monitor
            statusMenuItem?.title = "Ready · Hold \(hotkeyDisplayName())"
        } else {
            statusMenuItem?.title = "Waiting for Accessibility permission…"
            hud.showError("Enable Accessibility for Vox", autoHideAfter: 4.0)
            startPermissionPolling()
        }
    }

    private func startPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AXIsProcessTrusted() {
                    self.permissionPollTimer?.invalidate()
                    self.permissionPollTimer = nil
                    self.startHotkeyMonitor()
                    if self.hotkeyMonitor != nil {
                        self.hud.showDone("Vox Ready · Hold \(self.hotkeyDisplayName())")
                    }
                }
            }
        }
    }

    private func beginDictation() {
        let token = UUID()
        self.sessionToken = token

        // 1. Capture frontmost app instantaneously (<1ms) and show HUD immediately — no waiting on herdr or audio init.
        let baseContext = TargetRouter.captureFrontmostAppOnly()
        let initialTarget = TargetRouter.resolve(context: baseContext, config: config)
        self.activeTarget = initialTarget

        let initialLabel = (baseContext.bundleId == "com.mitchellh.ghostty") ? "Ghostty…" : initialTarget.label
        hud.showRecording(targetLabel: initialLabel)

        // 2. Mute system output audio while recording so music/podcasts don't bleed into the mic.
        if config.muteAudioWhileRecording ?? true {
            audioMuter.muteIfNeeded()
        }

        // 3. Start recording + live preview immediately.
        let previewMode = config.livePreview ?? .local
        liveTranscriber.start(mode: previewMode, asrClient: asrClient) { [weak self] partial in
            Task { @MainActor in
                self?.hud.state.liveText = partial
            }
        }

        do {
            _ = try recorder.start(clipsDirectory: config.expandedClipsURL, format: config.audioFormat)
        } catch {
            audioMuter.restore()
            _ = liveTranscriber.stop()
            self.activeTarget = nil
            self.sessionToken = nil
            hud.showError("Mic error: \(error.localizedDescription)")
            return
        }

        // 4. Resolve herdr pane asynchronously (~20ms) so the HUD never stalls on a subprocess.
        if baseContext.bundleId == "com.mitchellh.ghostty" {
            let currentConfig = self.config
            Task.detached(priority: .userInitiated) { [weak self] in
                let enriched = TargetRouter.enrichWithHerdr(baseContext)
                let resolved = TargetRouter.resolve(context: enriched, config: currentConfig)
                await MainActor.run {
                    guard let self, self.sessionToken == token else { return }
                    self.activeTarget = resolved
                    self.hud.state.targetLabel = resolved.label
                    if resolved.needsASR {
                        self.asrClient?.prewarm()
                    }
                }
            }
        } else if initialTarget.needsASR {
            asrClient?.prewarm()
        }
    }

    private func cancelDictation() {
        sessionToken = nil
        audioMuter.restore()
        _ = liveTranscriber.stop()
        recorder.cancel()
        activeTarget = nil
        hud.hide()
    }

    private func finishDictation() {
        sessionToken = nil
        audioMuter.restore()
        let livePreview = liveTranscriber.stop()

        guard let target = activeTarget else {
            recorder.cancel()
            hud.hide()
            return
        }
        activeTarget = nil

        let clipURL: URL
        let duration: TimeInterval
        do {
            (clipURL, duration) = try recorder.stop()
        } catch {
            hud.showError("Stop error: \(error.localizedDescription)")
            return
        }

        if duration < 0.25 {
            try? FileManager.default.removeItem(at: clipURL)
            hud.hide()
            return
        }

        switch target.action.type {
        case .audioPath:
            let rendered = Injector.renderTemplate(target.action.template, path: clipURL.path)
            Injector.pasteText(rendered, autoSubmit: target.action.autoSubmit ?? false)
            history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
            hud.showDone("Attached · \(target.label)")

        case .audioFilePaste:
            Injector.pasteAudioFile(clipURL, autoSubmit: target.action.autoSubmit ?? false)
            history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
            hud.showDone("Attached · \(target.label)")

        case .command:
            if let cmd = target.action.command, !cmd.isEmpty {
                Injector.runCommand(cmd, path: clipURL.path)
                history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
                hud.showDone("Sent · \(target.label)")
            } else {
                hud.showError("No command configured for \(target.ruleId)")
            }

        case .transcribe:
            hud.showTranscribing(targetLabel: target.label)
            guard let asrClient else {
                hud.showError("ASR client unavailable")
                return
            }
            let autoSubmit = target.action.autoSubmit ?? false
            let entry = history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
            Task {
                do {
                    let result = try await asrClient.transcribe(audioURL: clipURL)
                    await MainActor.run {
                        if result.text.isEmpty {
                            self.hud.showDone("No speech detected")
                        } else {
                            self.history.updateTranscript(id: entry.id, transcript: result.text)
                            Injector.pasteText(result.text, autoSubmit: autoSubmit)
                            self.hud.showDone("Pasted · \(result.elapsedMs)ms")
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.hud.showError(error.localizedDescription, autoHideAfter: 3.5)
                    }
                }
            }
        }
    }

    private func hotkeyDisplayName() -> String {
        switch config.hotkey.key {
        case .rightOption: return "Right ⌥"
        case .leftOption: return "Left ⌥"
        case .eitherOption: return "⌥"
        }
    }

    @objc private func copyHistoryPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        hud.showDone("Copied audio path")
    }

    @objc private func copyHistoryTranscript(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        hud.showDone("Copied transcript")
    }

    @objc private func transcribeHistoryEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry, let asrClient else { return }
        hud.showTranscribing(targetLabel: "Transcribing clip…")
        let clipURL = URL(fileURLWithPath: entry.clipPath)
        Task {
            do {
                let result = try await asrClient.transcribe(audioURL: clipURL)
                await MainActor.run {
                    if !result.text.isEmpty {
                        self.history.updateTranscript(id: entry.id, transcript: result.text)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result.text, forType: .string)
                        self.hud.showDone("Copied transcript · \(result.elapsedMs)ms")
                    } else {
                        self.hud.showDone("No speech detected")
                    }
                }
            } catch {
                await MainActor.run {
                    self.hud.showError(error.localizedDescription, autoHideAfter: 3.0)
                }
            }
        }
    }

    @objc private func revealHistoryClip(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func selectLivePreviewMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = VoxConfig.LivePreviewMode(rawValue: raw) else { return }
        config.livePreview = mode
        config.save()
        if mode == .apple {
            LiveTranscriber.requestPermissionIfNeeded()
        }
        rebuildLivePreviewMenu()
        hud.showDone("Live Preview: \(mode.rawValue)")
    }

    @objc private func openConfig() {
        _ = VoxConfig.loadOrCreate()
        let configURL = VoxConfig.defaultConfigURL
        let zedURL = URL(fileURLWithPath: "/Applications/Zed.app")
        if FileManager.default.fileExists(atPath: zedURL.path) {
            let openConfig = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([configURL], withApplicationAt: zedURL, configuration: openConfig)
        } else {
            NSWorkspace.shared.open(configURL)
        }
    }

    @objc private func reloadConfig() {
        config = VoxConfig.loadOrCreate()
        hotkeyMonitor?.updateConfig(config.hotkey)
        asrClient?.updateConfig(config.asr)
        statusMenuItem?.title = "Ready · Hold \(hotkeyDisplayName())"
        hud.showDone("Config reloaded")
    }

    @objc private func openClipsFolder() {
        let dir = config.expandedClipsURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func openLog() {
        let logURL = VoxLog.logURL
        let zedURL = URL(fileURLWithPath: "/Applications/Zed.app")
        if FileManager.default.fileExists(atPath: zedURL.path) {
            NSWorkspace.shared.open([logURL], withApplicationAt: zedURL, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(logURL)
        }
    }

    @objc private func warmModel() {
        asrClient?.prewarm()
        hud.showDone("Warming \(config.asr.model.split(separator: "/").last ?? "model")")
    }

    @objc private func unloadModel() {
        asrClient?.unload()
        hud.showDone("Model unloaded")
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
