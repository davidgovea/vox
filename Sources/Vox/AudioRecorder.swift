@preconcurrency import AVFoundation
import Foundation

public enum AudioRecorderError: Error, LocalizedError {
    case alreadyRecording
    case invalidInputFormat
    case converterCreationFailed
    case noActiveRecording

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "Recorder is already active"
        case .invalidInputFormat: return "Microphone input format is invalid (0 channels or 0 Hz)"
        case .converterCreationFailed: return "Failed to create 16kHz mono audio converter"
        case .noActiveRecording: return "No active recording to stop"
        }
    }
}

public final class AudioRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private var currentURL: URL?
    private var startedAt: Date?

    public var onLevel: (@Sendable (Float) -> Void)?
    public var onAudioBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?

    public init() {}

    public func start(clipsDirectory: URL, format: VoxConfig.AudioFormat) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        guard engine == nil else {
            throw AudioRecorderError.alreadyRecording
        }

        try FileManager.default.createDirectory(at: clipsDirectory, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let suffix = String(UUID().uuidString.prefix(4)).lowercased()
        let ext = format == .m4a ? "m4a" : "wav"
        let outputURL = clipsDirectory.appendingPathComponent("\(stamp)_\(suffix).\(ext)")

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            throw AudioRecorderError.invalidInputFormat
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw AudioRecorderError.converterCreationFailed
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioRecorderError.converterCreationFailed
        }

        let fileSettings: [String: Any]
        if format == .m4a {
            fileSettings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ]
        } else {
            fileSettings = targetFormat.settings
        }

        let audioFile = try AVAudioFile(
            forWriting: outputURL,
            settings: fileSettings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )

        let levelCallback = self.onLevel
        let bufferCallback = self.onAudioBuffer
        let writeLock = NSLock()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            if let levelCallback {
                let rms = Self.computeRMS(buffer: buffer)
                levelCallback(rms)
            }

            let ratio = targetFormat.sampleRate / inputFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var error: NSError?
            var didProvide = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if didProvide {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didProvide = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, converted.frameLength > 0 else { return }
            bufferCallback?(converted)
            writeLock.lock()
            defer { writeLock.unlock() }
            try? audioFile.write(from: converted)
        }

        engine.prepare()
        try engine.start()

        self.engine = engine
        self.audioFile = audioFile
        self.currentURL = outputURL
        self.startedAt = Date()
        return outputURL
    }

    public func stop() throws -> (url: URL, duration: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }

        guard let engine, let url = currentURL, let startedAt else {
            throw AudioRecorderError.noActiveRecording
        }

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        self.engine = nil
        self.audioFile = nil
        self.currentURL = nil
        self.startedAt = nil

        return (url, Date().timeIntervalSince(startedAt))
    }

    public func cancel() {
        lock.lock()
        defer { lock.unlock() }

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        let urlToDelete = currentURL

        self.engine = nil
        self.audioFile = nil
        self.currentURL = nil
        self.startedAt = nil

        if let urlToDelete {
            try? FileManager.default.removeItem(at: urlToDelete)
        }
    }

    private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }

        var sum: Float = 0
        if let channelData = buffer.floatChannelData {
            let samples = channelData[0]
            for i in 0..<frames {
                let s = samples[i]
                sum += s * s
            }
        } else if let channelData = buffer.int16ChannelData {
            let samples = channelData[0]
            let scale: Float = 1.0 / Float(Int16.max)
            for i in 0..<frames {
                let s = Float(samples[i]) * scale
                sum += s * s
            }
        } else {
            return 0
        }

        let rms = sqrt(sum / Float(frames))
        guard rms > 1e-6 else { return 0 }
        // Sensitive dBFS mapping tuned for clean studio/USB mics (-58 dB floor -> -26 dB peak)
        let db = 20.0 * log10(rms)
        let normalized = min(1.0, max(0.0, (db + 58.0) / 32.0))
        return powf(normalized, 0.8)
    }
}
