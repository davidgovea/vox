import AppKit
@preconcurrency import AVFoundation
import ApplicationServices
import Foundation

@main
@MainActor
final class VoxAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private struct LastPasteRecord {
        let clipURL: URL
        var pastedText: String
        var transcriptText: String
        let target: ResolvedTarget
        let historyEntryId: UUID
        let prependedTag: String?
        let isRawAudioPath: Bool
        let targetKey: TranscriptionTagTracker.TargetKey
        var userTypedSincePaste: Bool
    }

    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?
    private var recentSubmenu: NSMenu?
    private var livePreviewSubmenu: NSMenu?
    private var rawAudioMenuItem: NSMenuItem?
    private var annotateRawAudioMenuItem: NSMenuItem?
    private var transcriptionTagMenuItem: NSMenuItem?
    private var doubleTapStickyMenuItem: NSMenuItem?
    private var config: VoxConfig = .default
    private var hotkeyMonitor: HotkeyMonitor?
    private var permissionPollTimer: Timer?
    private let recorder = AudioRecorder()
    private let liveTranscriber = LiveTranscriber()
    private let audioMuter = SystemAudioMuter()
    private let history = HistoryStore()
    private let transcriptionTagTracker = TranscriptionTagTracker()
    private let hud = HUDPanelController()
    private var asrClient: ASRClient?
    private var activeTarget: ResolvedTarget?
    private var sessionToken: UUID?
    private var lastPaste: LastPasteRecord?
    private var isRepairing = false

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

        let rawAudioItem = NSMenuItem(
            title: "Send Raw Audio to Agents",
            action: #selector(toggleRawAudioSending),
            keyEquivalent: ""
        )
        rawAudioItem.state = config.isRawAudioSendingEnabled ? .on : .off
        menu.addItem(rawAudioItem)
        self.rawAudioMenuItem = rawAudioItem

        let annotateRawAudioItem = NSMenuItem(
            title: "Annotate Raw Audio with Transcript",
            action: #selector(toggleAnnotateRawAudio),
            keyEquivalent: ""
        )
        annotateRawAudioItem.state = config.isAnnotateRawAudioWithTranscriptEnabled ? .on : .off
        menu.addItem(annotateRawAudioItem)
        self.annotateRawAudioMenuItem = annotateRawAudioItem

        let tagItem = NSMenuItem(
            title: "Tag Voice Transcriptions for Agents",
            action: #selector(toggleTranscriptionTag),
            keyEquivalent: ""
        )
        tagItem.state = config.isTranscriptionTagEnabled ? .on : .off
        menu.addItem(tagItem)
        self.transcriptionTagMenuItem = tagItem

        let stickyItem = NSMenuItem(
            title: "Double-Tap Option for Sticky Dictation",
            action: #selector(toggleDoubleTapSticky),
            keyEquivalent: ""
        )
        stickyItem.state = config.hotkey.isDoubleTapStickyEnabled ? .on : .off
        menu.addItem(stickyItem)
        self.doubleTapStickyMenuItem = stickyItem

        menu.addItem(withTitle: "Repair Last Dictation (⌥ + Right ⌃)", action: #selector(triggerRepairLastFromMenu), keyEquivalent: "")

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
        rawAudioMenuItem?.state = config.isRawAudioSendingEnabled ? .on : .off
        annotateRawAudioMenuItem?.state = config.isAnnotateRawAudioWithTranscriptEnabled ? .on : .off
        transcriptionTagMenuItem?.state = config.isTranscriptionTagEnabled ? .on : .off
        doubleTapStickyMenuItem?.state = config.hotkey.isDoubleTapStickyEnabled ? .on : .off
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
        monitor.onHoldStart = { [weak self] sticky in
            Task { @MainActor in
                self?.beginDictation(sticky: sticky)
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
        monitor.onRepairLast = { [weak self] in
            Task { @MainActor in
                self?.repairLastDictation()
            }
        }
        monitor.onSubmitKey = { [weak self] in
            Task { @MainActor in
                let bundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                self?.transcriptionTagTracker.handleSubmitKey(frontmostBundleId: bundleId)
                self?.lastPaste?.userTypedSincePaste = true
            }
        }
        monitor.onUserTyping = { [weak self] in
            Task { @MainActor in
                self?.lastPaste?.userTypedSincePaste = true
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

    private func beginDictation(sticky: Bool = false) {
        let token = UUID()
        self.sessionToken = token

        // 1. Capture frontmost app instantaneously (<1ms) and show HUD immediately — no waiting on herdr or audio init.
        let baseContext = TargetRouter.captureFrontmostAppOnly()
        let initialTarget = TargetRouter.resolve(context: baseContext, config: config)
        self.activeTarget = initialTarget

        let needsHerdrLookup = TargetRouter.needsHerdrLookup(for: baseContext, config: config)
        let initialLabel = needsHerdrLookup ? "Ghostty…" : initialTarget.label
        hud.showRecording(targetLabel: initialLabel, sticky: sticky)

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
        if needsHerdrLookup {
            let currentConfig = self.config
            Task.detached(priority: .userInitiated) { [weak self] in
                let enriched = TargetRouter.enrichWithHerdr(baseContext)
                let resolved = TargetRouter.resolve(context: enriched, config: currentConfig)
                await MainActor.run {
                    guard let self, self.sessionToken == token else { return }
                    self.activeTarget = resolved
                    self.hud.state.targetLabel = resolved.label
                    if TargetRouter.shouldPrewarmASR(for: resolved, config: currentConfig) {
                        self.asrClient?.prewarm()
                    }
                }
            }
        } else if TargetRouter.shouldPrewarmASR(for: initialTarget, config: config) {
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
            let autoSubmit = target.action.autoSubmit ?? false
            if config.isAnnotateRawAudioWithTranscriptEnabled, let asrClient {
                hud.showTranscribing(targetLabel: target.label)
                let entry = history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
                Task {
                    do {
                        let result = try await asrClient.transcribe(audioURL: clipURL)
                        await MainActor.run {
                            VoxLog.info("Audio+transcript done: clip=\(clipURL.lastPathComponent) dur=\(String(format: "%.1f", duration))s chars=\(result.text.count) elapsed=\(result.elapsedMs)ms")
                            if !result.text.isEmpty {
                                self.history.updateTranscript(id: entry.id, transcript: result.text)
                            }
                            let rendered = Injector.renderTemplate(
                                target.action.template,
                                path: clipURL.path,
                                transcript: result.text
                            )
                            Injector.pasteText(rendered, autoSubmit: autoSubmit)
                            if !autoSubmit {
                                self.lastPaste = LastPasteRecord(
                                    clipURL: clipURL,
                                    pastedText: rendered,
                                    transcriptText: result.text,
                                    target: target,
                                    historyEntryId: entry.id,
                                    prependedTag: nil,
                                    isRawAudioPath: true,
                                    targetKey: TranscriptionTagTracker.TargetKey(context: target.context),
                                    userTypedSincePaste: false
                                )
                            } else {
                                self.lastPaste = nil
                            }
                            self.hud.showDone("Attached · \(result.elapsedMs)ms")
                        }
                    } catch {
                        await MainActor.run {
                            VoxLog.info("Audio+transcript fallback (ASR error): clip=\(clipURL.lastPathComponent) err=\(error.localizedDescription)")
                            let rendered = Injector.renderTemplate(target.action.template, path: clipURL.path)
                            Injector.pasteText(rendered, autoSubmit: autoSubmit)
                            self.hud.showDone("Attached · \(target.label)")
                        }
                    }
                }
            } else {
                let rendered = Injector.renderTemplate(target.action.template, path: clipURL.path)
                Injector.pasteText(rendered, autoSubmit: autoSubmit)
                history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
                hud.showDone("Attached · \(target.label)")
            }

        case .audioFilePaste:
            let autoSubmit = target.action.autoSubmit ?? false
            if config.isAnnotateRawAudioWithTranscriptEnabled, let asrClient {
                hud.showTranscribing(targetLabel: target.label)
                let entry = history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
                Task {
                    do {
                        let result = try await asrClient.transcribe(audioURL: clipURL)
                        await MainActor.run {
                            VoxLog.info("AudioFile+transcript done: clip=\(clipURL.lastPathComponent) dur=\(String(format: "%.1f", duration))s chars=\(result.text.count) elapsed=\(result.elapsedMs)ms")
                            if !result.text.isEmpty {
                                self.history.updateTranscript(id: entry.id, transcript: result.text)
                            }
                            if let annotation = Injector.formatRawAudioTranscriptAnnotation(result.text) {
                                Injector.pasteAudioFileAndText(clipURL, text: annotation, autoSubmit: autoSubmit)
                            } else {
                                Injector.pasteAudioFile(clipURL, autoSubmit: autoSubmit)
                            }
                            self.hud.showDone("Attached · \(result.elapsedMs)ms")
                        }
                    } catch {
                        await MainActor.run {
                            VoxLog.info("AudioFile+transcript fallback (ASR error): clip=\(clipURL.lastPathComponent) err=\(error.localizedDescription)")
                            Injector.pasteAudioFile(clipURL, autoSubmit: autoSubmit)
                            self.hud.showDone("Attached · \(target.label)")
                        }
                    }
                }
            } else {
                Injector.pasteAudioFile(clipURL, autoSubmit: autoSubmit)
                history.add(targetLabel: target.label, clipPath: clipURL.path, transcript: livePreview)
                hud.showDone("Attached · \(target.label)")
            }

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
                        VoxLog.info("Transcribe done: clip=\(clipURL.lastPathComponent) dur=\(String(format: "%.1f", duration))s chunks=\(result.chunks) chars=\(result.text.count) elapsed=\(result.elapsedMs)ms")
                        if result.text.isEmpty {
                            self.hud.showDone("No speech detected · clip saved")
                        } else {
                            self.history.updateTranscript(id: entry.id, transcript: result.text)
                            let textToPaste = self.transcriptionTagTracker.prepareText(
                                result.text,
                                target: target,
                                config: self.config,
                                autoSubmit: autoSubmit
                            )
                            let tag = self.config.effectiveTranscriptionTagText
                            let prependedTag = (!tag.isEmpty && textToPaste.hasPrefix("\(tag) ") && !result.text.hasPrefix("\(tag) "))
                                ? tag
                                : nil
                            let insertedText = FocusedFieldReader.isTerminal(target.context)
                                ? Injector.sanitizeForTerminalTyping(textToPaste)
                                : textToPaste
                            Injector.insertText(insertedText, context: target.context, autoSubmit: autoSubmit)
                            if !autoSubmit {
                                self.lastPaste = LastPasteRecord(
                                    clipURL: clipURL,
                                    pastedText: insertedText,
                                    transcriptText: result.text,
                                    target: target,
                                    historyEntryId: entry.id,
                                    prependedTag: prependedTag,
                                    isRawAudioPath: false,
                                    targetKey: TranscriptionTagTracker.TargetKey(context: target.context),
                                    userTypedSincePaste: false
                                )
                            } else {
                                self.lastPaste = nil
                            }
                            let doneVerb = FocusedFieldReader.isTerminal(target.context) ? "Typed" : "Pasted"
                            self.hud.showDone("\(doneVerb) · \(result.elapsedMs)ms")
                        }
                    }
                } catch {
                    await MainActor.run {
                        VoxLog.info("Transcribe error: clip=\(clipURL.lastPathComponent) err=\(error.localizedDescription)")
                        self.hud.showError(error.localizedDescription, autoHideAfter: 3.5)
                    }
                }
            }
        }
    }

    private func repairLastDictation() {
        guard !isRepairing else { return }
        guard let record = lastPaste, FileManager.default.fileExists(atPath: record.clipURL.path) else {
            hud.showError("Nothing to repair", autoHideAfter: 1.8)
            return
        }
        guard let asrClient else {
            hud.showError("ASR client unavailable")
            return
        }

        isRepairing = true
        let repairModel = config.asr.effectiveRepairModel
        let repairLabel = shortModelName(repairModel)
        hud.showTranscribing(targetLabel: "Repairing · \(repairLabel)")

        let primaryModel = config.asr.model

        Task {
            defer {
                Task { @MainActor in
                    self.isRepairing = false
                }
            }
            do {
                let result = try await asrClient.transcribe(audioURL: record.clipURL, modelOverride: repairModel)

                let postContextBase = await MainActor.run {
                    TargetRouter.captureFrontmostAppOnly()
                }
                let currentContext: TargetContext
                if postContextBase.bundleId == "com.mitchellh.ghostty" {
                    currentContext = await Task.detached(priority: .userInitiated) {
                        TargetRouter.enrichWithHerdr(postContextBase)
                    }.value
                } else {
                    currentContext = postContextBase
                }

                await MainActor.run {
                    VoxLog.info("Repair done (\(repairModel)): clip=\(record.clipURL.lastPathComponent) chars=\(result.text.count) elapsed=\(result.elapsedMs)ms load=\(result.loadMs)ms")
                    guard !result.text.isEmpty else {
                        self.hud.showDone("Repair returned empty")
                        return
                    }

                    let repairedPastedText: String
                    if record.isRawAudioPath {
                        repairedPastedText = Injector.renderTemplate(
                            record.target.action.template,
                            path: record.clipURL.path,
                            transcript: result.text
                        )
                    } else if let tag = record.prependedTag {
                        repairedPastedText = "\(tag) \(result.text)"
                    } else {
                        repairedPastedText = result.text
                    }

                    self.history.updateTranscript(id: record.historyEntryId, transcript: result.text)

                    if repairedPastedText == record.pastedText {
                        self.hud.showDone("Already matches · \(repairLabel)")
                        return
                    }

                    let currentKey = TranscriptionTagTracker.TargetKey(context: currentContext)
                    let sameTarget = (currentKey == record.targetKey)
                    let latestRecord = self.lastPaste
                    let untouched = (latestRecord?.clipURL == record.clipURL) && !(latestRecord?.userTypedSincePaste ?? true)

                    let canReplaceInPlace: Bool
                    if !sameTarget || !untouched {
                        canReplaceInPlace = false
                    } else if let fieldText = FocusedFieldReader.readFocusedText(for: currentContext) {
                        canReplaceInPlace = fieldText.hasSuffix(record.pastedText)
                    } else {
                        // Terminal / AX-unreadable field: safe because same pane/window and zero keystrokes since paste.
                        canReplaceInPlace = true
                    }

                    if canReplaceInPlace {
                        let useTyped = !record.isRawAudioPath && FocusedFieldReader.isTerminal(currentContext)
                        let finalReplacement = useTyped
                            ? Injector.sanitizeForTerminalTyping(repairedPastedText)
                            : repairedPastedText
                        Injector.replaceTrailingText(
                            deleteCount: record.pastedText.count,
                            with: finalReplacement,
                            context: currentContext,
                            useTypedInsertion: useTyped
                        )
                        self.lastPaste?.pastedText = finalReplacement
                        self.lastPaste?.transcriptText = result.text
                        self.lastPaste?.userTypedSincePaste = false
                        self.hud.showDone("Repaired · \(repairLabel) · \(result.elapsedMs)ms")
                    } else {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(repairedPastedText, forType: .string)
                        self.hud.showDone("Repaired (copied · input changed)", autoHideAfter: 2.0)
                    }
                }

                // Swap back to the lightweight primary model in the background so RAM returns to normal.
                if repairModel != primaryModel {
                    asrClient.prewarm()
                }
            } catch {
                await MainActor.run {
                    VoxLog.info("Repair error: clip=\(record.clipURL.lastPathComponent) err=\(error.localizedDescription)")
                    self.hud.showError("Repair failed: \(error.localizedDescription)", autoHideAfter: 3.0)
                }
            }
        }
    }

    private func shortModelName(_ model: String) -> String {
        let last = model.split(separator: "/").last.map(String.init) ?? model
        if last.localizedCaseInsensitiveContains("parakeet") { return "Parakeet" }
        if last.localizedCaseInsensitiveContains("qwen3-asr") { return "Qwen3-ASR" }
        if last.localizedCaseInsensitiveContains("moonshine") { return "Moonshine" }
        if last.localizedCaseInsensitiveContains("whisper") { return "Whisper" }
        return last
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

    @objc private func toggleRawAudioSending() {
        let next = !config.isRawAudioSendingEnabled
        config.rawAudioSendingEnabled = next
        config.save()
        rawAudioMenuItem?.state = next ? .on : .off
        hud.showDone(next ? "Raw Audio to Agents: On" : "Raw Audio: Off (Always Transcribe)")
    }

    @objc private func toggleAnnotateRawAudio() {
        let next = !config.isAnnotateRawAudioWithTranscriptEnabled
        config.annotateRawAudioWithTranscript = next
        config.save()
        annotateRawAudioMenuItem?.state = next ? .on : .off
        hud.showDone(next ? "Raw Audio Transcript Annotation: On" : "Raw Audio Transcript Annotation: Off")
    }

    @objc private func toggleTranscriptionTag() {
        let next = !config.isTranscriptionTagEnabled
        var tagConfig = config.transcriptionTag ?? VoxConfig.TranscriptionTagConfig()
        tagConfig.enabled = next
        config.transcriptionTag = tagConfig
        config.save()
        if !next {
            transcriptionTagTracker.reset()
        }
        transcriptionTagMenuItem?.state = next ? .on : .off
        hud.showDone(next ? "Voice Tag for Agents: On" : "Voice Tag for Agents: Off")
    }

    @objc private func toggleDoubleTapSticky() {
        let next = !config.hotkey.isDoubleTapStickyEnabled
        config.hotkey.doubleTapSticky = next
        config.save()
        hotkeyMonitor?.updateConfig(config.hotkey)
        doubleTapStickyMenuItem?.state = next ? .on : .off
        hud.showDone(next ? "Double-Tap Sticky: On" : "Double-Tap Sticky: Off")
    }

    @objc private func triggerRepairLastFromMenu() {
        repairLastDictation()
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
        transcriptionTagTracker.reset()
        annotateRawAudioMenuItem?.state = config.isAnnotateRawAudioWithTranscriptEnabled ? .on : .off
        transcriptionTagMenuItem?.state = config.isTranscriptionTagEnabled ? .on : .off
        doubleTapStickyMenuItem?.state = config.hotkey.isDoubleTapStickyEnabled ? .on : .off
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
