import Foundation

public struct VoxConfig: Codable, Sendable, Equatable {
    public enum LivePreviewMode: String, Codable, Sendable, Equatable {
        case apple
        case local
        case off
    }

    public var clipsDirectory: String
    public var audioFormat: AudioFormat
    public var livePreview: LivePreviewMode?
    public var muteAudioWhileRecording: Bool?
    public var rawAudioSendingEnabled: Bool?
    public var annotateRawAudioWithTranscript: Bool?
    public var transcriptionTag: TranscriptionTagConfig?
    public var hotkey: HotkeyConfig
    public var asr: ASRConfig
    public var rules: [TargetRule]
    public var defaultAction: TargetAction

    public enum AudioFormat: String, Codable, Sendable, Equatable {
        case wav
        case m4a
    }

    public struct HotkeyConfig: Codable, Sendable, Equatable {
        public enum Key: String, Codable, Sendable, Equatable {
            case rightOption
            case leftOption
            case eitherOption
        }

        public var key: Key
        public var holdThresholdMs: Int
        public var doubleTapSticky: Bool?
        public var doubleTapWindowMs: Int?

        public init(
            key: Key = .rightOption,
            holdThresholdMs: Int = 70,
            doubleTapSticky: Bool? = true,
            doubleTapWindowMs: Int? = 350
        ) {
            self.key = key
            self.holdThresholdMs = holdThresholdMs
            self.doubleTapSticky = doubleTapSticky
            self.doubleTapWindowMs = doubleTapWindowMs
        }

        public var isDoubleTapStickyEnabled: Bool {
            doubleTapSticky ?? true
        }

        public var effectiveDoubleTapWindowMs: Int {
            max(150, doubleTapWindowMs ?? 350)
        }
    }

    public struct ASRConfig: Codable, Sendable, Equatable {
        public static let defaultRepairModel = "mlx-community/parakeet-tdt-0.6b-v3"

        public var model: String
        public var repairModel: String?
        public var idleUnloadSeconds: Int
        public var prewarmOnKeyDown: Bool
        public var workerDir: String?
        public var uvPath: String?

        public init(
            model: String = "UsefulSensors/moonshine-base",
            repairModel: String? = ASRConfig.defaultRepairModel,
            idleUnloadSeconds: Int = 1800,
            prewarmOnKeyDown: Bool = true,
            workerDir: String? = nil,
            uvPath: String? = nil
        ) {
            self.model = model
            self.repairModel = repairModel
            self.idleUnloadSeconds = idleUnloadSeconds
            self.prewarmOnKeyDown = prewarmOnKeyDown
            self.workerDir = workerDir
            self.uvPath = uvPath
        }

        public var effectiveRepairModel: String {
            if let repairModel, !repairModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return repairModel
            }
            return Self.defaultRepairModel
        }
    }

    public struct TargetMatch: Codable, Sendable, Equatable {
        public var bundleId: String?
        public var appNameContains: String?
        public var herdrAgent: String?
        public var windowTitleContains: String?

        public init(
            bundleId: String? = nil,
            appNameContains: String? = nil,
            herdrAgent: String? = nil,
            windowTitleContains: String? = nil
        ) {
            self.bundleId = bundleId
            self.appNameContains = appNameContains
            self.herdrAgent = herdrAgent
            self.windowTitleContains = windowTitleContains
        }
    }

    public struct TargetAction: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable, Equatable {
            case audioPath = "audio_path"
            case audioFilePaste = "audio_file_paste"
            case transcribe = "transcribe"
            case command = "command"
        }

        public var type: Kind
        public var template: String?
        public var command: [String]?
        public var autoSubmit: Bool?
        public var includeTranscriptionTag: Bool?

        public init(
            type: Kind,
            template: String? = nil,
            command: [String]? = nil,
            autoSubmit: Bool? = nil,
            includeTranscriptionTag: Bool? = nil
        ) {
            self.type = type
            self.template = template
            self.command = command
            self.autoSubmit = autoSubmit
            self.includeTranscriptionTag = includeTranscriptionTag
        }
    }

    public struct TranscriptionTagConfig: Codable, Sendable, Equatable {
        public static let defaultText = "[voice-transcribed; please interpret phonetic quirks generously]"

        public static let defaultTargets: [TargetMatch] = [
            TargetMatch(bundleId: "com.mitchellh.ghostty", herdrAgent: "*"),
            TargetMatch(appNameContains: "Codex"),
            TargetMatch(appNameContains: "Claude"),
            TargetMatch(appNameContains: "Antigravity"),
        ]

        public var enabled: Bool
        public var text: String
        public var targets: [TargetMatch]?

        public init(
            enabled: Bool = true,
            text: String = TranscriptionTagConfig.defaultText,
            targets: [TargetMatch]? = nil
        ) {
            self.enabled = enabled
            self.text = text
            self.targets = targets
        }
    }

    public struct TargetRule: Codable, Sendable, Equatable {
        public var id: String
        public var label: String
        public var match: TargetMatch
        public var action: TargetAction

        public init(id: String, label: String, match: TargetMatch, action: TargetAction) {
            self.id = id
            self.label = label
            self.match = match
            self.action = action
        }
    }

    public static let defaultConfigURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/vox/config.json")
    }()

    public static var `default`: VoxConfig {
        VoxConfig(
            clipsDirectory: "~/.local/share/vox/clips",
            audioFormat: .wav,
            livePreview: .local,
            muteAudioWhileRecording: true,
            rawAudioSendingEnabled: true,
            annotateRawAudioWithTranscript: true,
            transcriptionTag: TranscriptionTagConfig(),
            hotkey: HotkeyConfig(key: .rightOption, holdThresholdMs: 70, doubleTapSticky: true, doubleTapWindowMs: 350),
            asr: ASRConfig(
                model: "UsefulSensors/moonshine-base",
                repairModel: ASRConfig.defaultRepairModel,
                idleUnloadSeconds: 1800,
                prewarmOnKeyDown: true,
                workerDir: nil,
                uvPath: nil
            ),
            rules: [
                TargetRule(
                    id: "ghostty-herdr-codex",
                    label: "Codex · audio",
                    match: TargetMatch(bundleId: "com.mitchellh.ghostty", herdrAgent: "codex"),
                    action: TargetAction(type: .audioPath, template: "{{path}}")
                ),
                TargetRule(
                    id: "ghostty-herdr-agy",
                    label: "agy · audio",
                    match: TargetMatch(bundleId: "com.mitchellh.ghostty", herdrAgent: "agy"),
                    action: TargetAction(type: .audioPath, template: "{{path}}")
                ),
                TargetRule(
                    id: "codex-desktop",
                    label: "Codex Desktop · audio",
                    match: TargetMatch(appNameContains: "Codex"),
                    action: TargetAction(type: .audioFilePaste)
                ),
            ],
            defaultAction: TargetAction(type: .transcribe)
        )
    }

    public var expandedClipsURL: URL {
        URL(fileURLWithPath: Self.expandTilde(clipsDirectory), isDirectory: true)
    }

    public static func expandTilde(_ path: String) -> String {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(suffix).path
        }
        return path
    }

    public var isRawAudioSendingEnabled: Bool {
        rawAudioSendingEnabled ?? true
    }

    public var isAnnotateRawAudioWithTranscriptEnabled: Bool {
        annotateRawAudioWithTranscript ?? true
    }

    public var isTranscriptionTagEnabled: Bool {
        transcriptionTag?.enabled ?? true
    }

    public var effectiveTranscriptionTagText: String {
        let trimmed = (transcriptionTag?.text ?? TranscriptionTagConfig.defaultText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed
    }

    public var effectiveTranscriptionTagTargets: [TargetMatch] {
        transcriptionTag?.targets ?? TranscriptionTagConfig.defaultTargets
    }

    public static func stripJSONLineComments(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        var out = ""
        out.reserveCapacity(text.count)
        var inString = false
        var escaped = false
        var inLineComment = false
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            let nextIdx = text.index(after: idx)
            if inLineComment {
                if ch == "\n" {
                    inLineComment = false
                    out.append(ch)
                }
                idx = nextIdx
                continue
            }
            if inString {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                idx = nextIdx
                continue
            }
            if ch == "\"" {
                inString = true
                out.append(ch)
                idx = nextIdx
                continue
            }
            if ch == "/", nextIdx < text.endIndex, text[nextIdx] == "/" {
                inLineComment = true
                idx = text.index(after: nextIdx)
                continue
            }
            out.append(ch)
            idx = nextIdx
        }
        return Data(out.utf8)
    }

    public static func loadOrCreate(at url: URL = defaultConfigURL) -> VoxConfig {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            do {
                let raw = try Data(contentsOf: url)
                let cleaned = stripJSONLineComments(raw)
                let decoder = JSONDecoder()
                return try decoder.decode(VoxConfig.self, from: cleaned)
            } catch {
                VoxLog.info("Failed to parse \(url.path): \(error). Using defaults.")
                return .default
            }
        }

        let config = VoxConfig.default
        config.save(to: url)
        return config
    }

    public func save(to url: URL = defaultConfigURL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(self)
            try data.write(to: url, options: .atomic)
        } catch {
            fputs("[vox] Failed to write config to \(url.path): \(error)\n", stderr)
        }
    }
}
