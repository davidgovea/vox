@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

public final class LiveTranscriber: @unchecked Sendable {
    private let lock = NSLock()
    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latestText: String = ""
    private var mode: VoxConfig.LivePreviewMode = .off

    // Local MLX chunked preview state
    private var pcmSamples: [Int16] = []
    private var localTimer: DispatchSourceTimer?
    private var localInFlight = false
    private var localOnPartial: (@Sendable (String) -> Void)?
    private weak var asrClient: ASRClient?
    private let previewTempURL: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("vox-live-preview.wav")

    private static let float16kFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    public init(locale: Locale = Locale(identifier: "en-US")) {
        self.recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
    }

    public static func requestPermissionIfNeeded() {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { status in
                VoxLog.info("Speech recognition authorization: \(status.rawValue)")
            }
        }
    }

    public func start(
        mode: VoxConfig.LivePreviewMode,
        asrClient: ASRClient?,
        onPartial: @escaping @Sendable (String) -> Void
    ) {
        lock.lock()
        stopLocked()
        self.mode = mode
        self.latestText = ""
        self.pcmSamples.removeAll(keepingCapacity: true)
        self.asrClient = asrClient
        self.localOnPartial = onPartial
        lock.unlock()

        switch mode {
        case .off:
            return
        case .apple:
            startApple(onPartial: onPartial)
        case .local:
            startLocal(asrClient: asrClient)
        }
    }

    private func startApple(onPartial: @escaping @Sendable (String) -> Void) {
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized else {
            VoxLog.info("LiveTranscriber(apple) skipped: auth=\(auth.rawValue)")
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            VoxLog.info("LiveTranscriber(apple) skipped: recognizer unavailable")
            return
        }

        lock.lock()
        defer { lock.unlock() }

        VoxLog.info("LiveTranscriber(apple) starting (onDevice=\(recognizer.supportsOnDeviceRecognition))")

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        req.addsPunctuation = true

        self.request = req
        self.task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                self.lock.lock()
                self.latestText = text
                self.lock.unlock()
                onPartial(text)
            }
            if let error {
                let ns = error as NSError
                if ns.code != 216 && ns.code != 301 {
                    VoxLog.info("LiveTranscriber(apple) error: domain=\(ns.domain) code=\(ns.code) \(ns.localizedDescription)")
                }
            }
        }
    }

    private func startLocal(asrClient: ASRClient?) {
        guard let asrClient else { return }
        asrClient.prewarm()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.75, repeating: 0.75)
        timer.setEventHandler { [weak self] in
            self?.runLocalPass()
        }
        lock.lock()
        self.localTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func runLocalPass() {
        lock.lock()
        guard mode == .local, !localInFlight, pcmSamples.count >= 6_400, let client = asrClient else {
            lock.unlock()
            return
        }
        // Snapshot the last 12 seconds (192,000 samples @ 16 kHz) so inference stays fast (<200ms).
        let maxSamples = 16_000 * 12
        let snapshot: [Int16]
        if pcmSamples.count > maxSamples {
            snapshot = Array(pcmSamples.suffix(maxSamples))
        } else {
            snapshot = pcmSamples
        }
        let callback = localOnPartial
        localInFlight = true
        lock.unlock()

        guard Self.writeWav(samples: snapshot, to: previewTempURL) else {
            lock.lock()
            localInFlight = false
            lock.unlock()
            return
        }

        let tempURL = previewTempURL
        Task { [weak self] in
            defer {
                self?.lock.withLock {
                    self?.localInFlight = false
                }
            }
            if let res = try? await client.transcribe(audioURL: tempURL), !res.text.isEmpty {
                let stillActive: Bool = self?.lock.withLock {
                    guard self?.mode == .local else { return false }
                    self?.latestText = res.text
                    return true
                } ?? false
                if stillActive {
                    callback?(res.text)
                }
            }
        }
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let currentMode = mode
        let req = request
        if currentMode == .local, let int16Ptr = buffer.int16ChannelData {
            let count = Int(buffer.frameLength)
            let slice = UnsafeBufferPointer(start: int16Ptr[0], count: count)
            pcmSamples.append(contentsOf: slice)
        }
        lock.unlock()

        if currentMode == .apple, let req {
            if let boosted = Self.toBoostedFloat32(buffer, gain: 10.0) {
                req.append(boosted)
            } else {
                req.append(buffer)
            }
        }
    }

    public func stop() -> String {
        lock.lock()
        defer { lock.unlock() }
        let final = latestText
        stopLocked()
        return final
    }

    private func stopLocked() {
        mode = .off
        localTimer?.cancel()
        localTimer = nil
        localInFlight = false
        localOnPartial = nil
        pcmSamples.removeAll(keepingCapacity: false)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    /// Converts 16kHz mono Int16 PCM to Float32 with gentle gain + soft clip so Apple's
    /// on-device VAD reliably triggers on low-gain studio/USB microphones.
    private static func toBoostedFloat32(_ buffer: AVAudioPCMBuffer, gain: Float) -> AVAudioPCMBuffer? {
        guard let int16Ptr = buffer.int16ChannelData else { return nil }
        let frames = buffer.frameLength
        guard frames > 0, let out = AVAudioPCMBuffer(pcmFormat: float16kFormat, frameCapacity: frames) else {
            return nil
        }
        out.frameLength = frames
        guard let dst = out.floatChannelData?[0] else { return nil }
        let src = int16Ptr[0]
        let scale: Float = gain / Float(Int16.max)
        for i in 0..<Int(frames) {
            let v = Float(src[i]) * scale
            dst[i] = max(-0.98, min(0.98, v))
        }
        return out
    }

    private static func writeWav(samples: [Int16], to url: URL) -> Bool {
        let dataSize = UInt32(samples.count * 2)
        let sampleRate: UInt32 = 16_000
        let byteRate: UInt32 = sampleRate * 2
        var header = Data(capacity: 44 + Int(dataSize))
        header.append(contentsOf: "RIFF".utf8)
        header.append(littleEndian: 36 + dataSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1)) // PCM
        header.append(littleEndian: UInt16(1)) // mono
        header.append(littleEndian: sampleRate)
        header.append(littleEndian: byteRate)
        header.append(littleEndian: UInt16(2)) // block align
        header.append(littleEndian: UInt16(16)) // bits per sample
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: dataSize)
        samples.withUnsafeBytes { raw in
            header.append(contentsOf: raw)
        }
        do {
            try header.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
