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

        public init(key: Key = .rightOption, holdThresholdMs: Int = 70) {
            self.key = key
            self.holdThresholdMs = holdThresholdMs
        }
    }

    public struct ASRConfig: Codable, Sendable, Equatable {
        public var model: String
        public var idleUnloadSeconds: Int
        public var prewarmOnKeyDown: Bool
        public var workerDir: String?
        public var uvPath: String?

        public init(
            model: String = "UsefulSensors/moonshine-base",
            idleUnloadSeconds: Int = 1800,
            prewarmOnKeyDown: Bool = true,
            workerDir: String? = nil,
            uvPath: String? = nil
        ) {
            self.model = model
            self.idleUnloadSeconds = idleUnloadSeconds
            self.prewarmOnKeyDown = prewarmOnKeyDown
            self.workerDir = workerDir
            self.uvPath = uvPath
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

        public init(
            type: Kind,
            template: String? = nil,
            command: [String]? = nil,
            autoSubmit: Bool? = nil
        ) {
            self.type = type
            self.template = template
            self.command = command
            self.autoSubmit = autoSubmit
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
            hotkey: HotkeyConfig(key: .rightOption, holdThresholdMs: 70),
            asr: ASRConfig(
                model: "UsefulSensors/moonshine-base",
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

    public static func loadOrCreate(at url: URL = defaultConfigURL) -> VoxConfig {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            do {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                return try decoder.decode(VoxConfig.self, from: data)
            } catch {
                fputs("[vox] Failed to parse \(url.path): \(error). Using defaults.\n", stderr)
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
