import AVFAudio
import Speech

/**
 * Search's microphone: hears what to search for with the system's speech recogniser, as upstream's Apple app
 * and the Android TV app do. The page asks (`voice-search`), hears the words as they come (`voice-hearing`)
 * and the end (`voice-result`), or stops it (`voice-cancel`).
 */
@MainActor
final class VoiceSearch {
    /// How long without a new word ends it, and the longest it listens.
    private static let pause: TimeInterval = 1.8
    private static let longest: TimeInterval = 15

    private struct NoMicrophone: LocalizedError {
        let errorDescription: String? = "there is no microphone"
    }

    private struct Listening {
        let audio = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        let before: (category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)
        var task: SFSpeechRecognitionTask?
        var words: String?
        var ending: Timer?
    }

    /// Whether this device has a recogniser for its language, which shows Search's microphone (`voice`).
    nonisolated static var available: Bool { SFSpeechRecognizer() != nil }

    private let send: ([String: Any]) -> Void
    private let recognizer = SFSpeechRecognizer()
    private var listening: Listening?

    init(send: @escaping ([String: Any]) -> Void) {
        self.send = send
    }

    func handle(_ type: String) -> Bool {
        switch type {
        case "voice-search": ask()
        case "voice-cancel": cancel()
        default: return false
        }
        return true
    }

    func cancel() {
        if listening != nil { finish(nil) }
    }

    private func ask() {
        Task {
            guard await Self.mayListen() else { return finish(nil, error: "failed") }
            do { try listen() } catch {
                AppLog.warn("voice", error.localizedDescription)
                finish(nil, error: "failed")
            }
        }
    }

    nonisolated private static func mayListen() async -> Bool {
        let speech = await withCheckedContinuation { answer in
            SFSpeechRecognizer.requestAuthorization { answer.resume(returning: $0) }
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    private func listen() throws {
        guard listening == nil, let recognizer else { return }
        let session = AVAudioSession.sharedInstance()
        var listening = Listening(before: (session.category, session.mode, session.categoryOptions))
        listening.request.shouldReportPartialResults = true
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true)
        let input = listening.audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0 else { throw NoMicrophone() }
        // The system hears on threads of its own.
        input.installTap(onBus: 0, bufferSize: 1024, format: format) {
            @Sendable [weak self, request = listening.request] buffer, _ in
            request.append(buffer)
            let level = buffer.level
            DispatchQueue.main.async { self?.hearing(level: level) }
        }
        listening.task = recognizer.recognitionTask(with: listening.request) { @Sendable [weak self] result, error in
            DispatchQueue.main.async { self?.heard(result, error) }
        }
        self.listening = listening
        listening.audio.prepare()
        try listening.audio.start()
        endSoon(after: Self.longest)
        hearing(level: 0)
    }

    private func hearing(level: Double?) {
        guard let listening else { return }
        var message: [String: Any] = ["type": "voice-hearing", "text": listening.words ?? NSNull()]
        if let level { message["level"] = level }
        send(message)
    }

    private func heard(_ result: SFSpeechRecognitionResult?, _ error: Error?) {
        guard listening != nil else { return }
        if let result {
            let words = result.bestTranscription.formattedString
            if result.isFinal { return finish(words) }
            guard words != listening?.words else { return }
            listening?.words = words
            hearing(level: nil)
            endSoon(after: Self.pause)
        } else if error != nil {
            finish(listening?.words)
        }
    }

    private func endSoon(after wait: TimeInterval) {
        listening?.ending?.invalidate()
        listening?.ending = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.finish(self.listening?.words, error: self.listening?.words == nil ? "no-speech" : nil)
            }
        }
    }

    private func finish(_ words: String?, error: String? = nil) {
        if let listening {
            self.listening = nil
            listening.ending?.invalidate()
            listening.audio.stop()
            listening.audio.inputNode.removeTap(onBus: 0)
            listening.request.endAudio()
            listening.task?.cancel()
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            // Back to the player's category, which the app sets once at launch.
            try? session.setCategory(listening.before.category, mode: listening.before.mode, options: listening.before.options)
        }
        var message: [String: Any] = ["type": "voice-result", "text": words ?? NSNull()]
        if let error { message["error"] = error }
        send(message)
    }
}

extension AVAudioPCMBuffer {
    /// How loud it is, from 0 to 1.
    fileprivate var level: Double {
        guard let samples = floatChannelData?[0], frameLength > 0 else { return 0 }
        let power = (0..<Int(frameLength)).reduce(0.0) { $0 + Double(samples[$1] * samples[$1]) } / Double(frameLength)
        return min(max((10 * log10(max(power, 1e-10)) + 50) / 40, 0), 1)
    }
}
