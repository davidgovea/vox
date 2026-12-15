@preconcurrency import AVFoundation
import Foundation
@preconcurrency import Speech

public final class LiveTranscriber: @unchecked Sendable {
    private let lock = NSLock()
    private let recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latestText: String = ""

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

    public func start(onPartial: @escaping @Sendable (String) -> Void) {
        let auth = SFSpeechRecognizer.authorizationStatus()
        guard auth == .authorized else {
            VoxLog.info("LiveTranscriber skipped: auth=\(auth.rawValue)")
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            VoxLog.info("LiveTranscriber skipped: recognizer unavailable (nil=\(recognizer == nil))")
            return
        }

        lock.lock()
        defer { lock.unlock() }

        stopLocked()
        latestText = ""
        VoxLog.info("LiveTranscriber starting (onDevice=\(recognizer.supportsOnDeviceRecognition))")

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
                // Ignore intentional cancellation (code 216 / 301)
                if ns.code != 216 && ns.code != 301 {
                    VoxLog.info("LiveTranscriber error: domain=\(ns.domain) code=\(ns.code) \(ns.localizedDescription)")
                }
            }
        }
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = self.request
        lock.unlock()
        req?.append(buffer)
    }

    public func stop() -> String {
        lock.lock()
        defer { lock.unlock() }
        let final = latestText
        stopLocked()
        return final
    }

    private func stopLocked() {
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
