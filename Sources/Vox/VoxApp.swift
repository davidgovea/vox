import AppKit
@preconcurrency import AVFoundation
import ApplicationServices
import Foundation

@main
@MainActor
final class VoxAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var config: VoxConfig = .default
    private var hotkeyMonitor: HotkeyMonitor?
    private var permissionPollTimer: Timer?
    private let recorder = AudioRecorder()
    private let hud = HUDPanelController()
    private var asrClient: ASRClient?
    private var activeTarget: ResolvedTarget?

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
        setupRecorder()
        requestPermissionsIfNeeded()
        startHotkeyMonitor()
    }

    func applicationWillTerminate(_ notification: Notification) {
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
        let status = NSMenuItem(title: "Ready · Hold \(hotkeyDisplayName())", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        self.statusMenuItem = status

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
    }

    private func setupRecorder() {
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in
                self?.hud.state.pushLevel(level)
            }
        }
    }

    private func requestPermissionsIfNeeded() {
        // Microphone permission
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                if !granted {
                    fputs("[vox] Microphone permission denied.\n", stderr)
                }
            }
        case .denied, .restricted:
            fputs("[vox] Microphone permission denied. Enable in System Settings -> Privacy & Security -> Microphone.\n", stderr)
        case .authorized:
            break
        @unknown default:
            break
        }

        // Accessibility permission (needed for CGEventTap + Cmd+V injection)
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted {
            statusMenuItem?.title = "Accessibility permission required"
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
        let context = TargetRouter.captureFrontmostContext()
        let target = TargetRouter.resolve(context: context, config: config)
        self.activeTarget = target

        // Pre-warm local ASR in parallel while user speaks — ONLY when text transcription is needed.
        if target.needsASR {
            asrClient?.prewarm()
        }

        do {
            _ = try recorder.start(clipsDirectory: config.expandedClipsURL, format: config.audioFormat)
            hud.showRecording(targetLabel: target.label)
        } catch {
            self.activeTarget = nil
            hud.showError("Mic error: \(error.localizedDescription)")
        }
    }

    private func cancelDictation() {
        recorder.cancel()
        activeTarget = nil
        hud.hide()
    }

    private func finishDictation() {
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
            hud.showDone("Attached · \(target.label)")

        case .audioFilePaste:
            Injector.pasteAudioFile(clipURL, autoSubmit: target.action.autoSubmit ?? false)
            hud.showDone("Attached · \(target.label)")

        case .command:
            if let cmd = target.action.command, !cmd.isEmpty {
                Injector.runCommand(cmd, path: clipURL.path)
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
            Task {
                do {
                    let result = try await asrClient.transcribe(audioURL: clipURL)
                    await MainActor.run {
                        if result.text.isEmpty {
                            self.hud.showDone("No speech detected")
                        } else {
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
