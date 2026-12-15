import AVFoundation
import Observation
import Speech

/// Speech-to-text for the question box. Recognition is forced to run on this
/// iPhone, so the user's voice is never sent to a server and it works offline.
@Observable
final class SpeechInput {
    private(set) var isListening = false
    /// Why speaking did not work, shown under the question box.
    private(set) var message: String?
    /// True when microphone or speech access is turned off, so the view can
    /// offer a button to the app's page in Settings.
    private(set) var needsSettings = false
    /// How loud the voice is right now, 0 (silent) to 1 (loud), smoothed for animation.
    private(set) var level: Float = 0
    /// Recent loudness, oldest first, for the moving waveform.
    private(set) var levels = Array(repeating: Float(0), count: SpeechInput.waveformBars)

    static let waveformBars = 24

    private var recording: SpeechRecording?
    /// What was already typed before the mic was tapped; speech is added after it.
    private var prefix = ""
    private var heardSomething = false
    private var transcript = Transcript()
    private var onText: ((String) -> Void)?

    func toggle(currentText: String, onText: @escaping (String) -> Void) async {
        if isListening {
            stop()
        } else {
            await start(currentText: currentText, onText: onText)
        }
    }

    func start(currentText: String, onText: @escaping (String) -> Void) async {
        guard !isListening else { return }
        message = nil
        needsSettings = false

        if case .denied(let reason) = await SpeechRecording.requestAccess() {
            message = reason
            needsSettings = true
            return
        }
        guard let recognizer = SpeechRecording.recognizer() else {
            message = "Speaking a question is not available on this iPhone."
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            let language = Locale.current.localizedString(forIdentifier: recognizer.locale.identifier) ?? recognizer.locale.identifier
            message = "This iPhone can't turn \(language) speech into text offline yet. Turn on Dictation in Settings › General › Keyboard, wait for it to download, then try again."
            return
        }
        guard recognizer.isAvailable else {
            message = "Speech to text is busy right now. Try again in a moment."
            return
        }

        prefix = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        heardSomething = false
        transcript = Transcript()
        self.onText = onText
        do {
            recording = try SpeechRecording(recognizer: recognizer, onLevel: { [weak self] loudness in
                Task { @MainActor in self?.hear(loudness) }
            }, onUpdate: { [weak self] update in
                Task { @MainActor in self?.handle(update) }
            })
            isListening = true
        } catch {
            message = "Could not start the microphone: \(error.localizedDescription)"
        }
    }

    /// Hides an old "didn't catch that" note once the user moves on.
    func clearMessage() {
        message = nil
        needsSettings = false
    }

    func stop() {
        recording?.stop()
        recording = nil
        onText = nil
        isListening = false
        level = 0
        levels = Array(repeating: 0, count: Self.waveformBars)
    }

    /// Rises quickly when the voice gets louder and falls slowly, so the
    /// animation follows speech without flickering.
    private func hear(_ loudness: Float) {
        guard isListening else { return }
        level = Self.smoothed(level, loudness)
        levels.removeFirst()
        levels.append(level)
    }

    nonisolated static func smoothed(_ current: Float, _ new: Float) -> Float {
        new > current ? current * 0.3 + new * 0.7 : current * 0.8 + new * 0.2
    }

    private func handle(_ update: SpeechUpdate) {
        guard isListening else { return }
        if !update.text.isEmpty {
            heardSomething = true
        }
        if !update.text.isEmpty || update.sentenceEnded {
            onText?(Self.joined(prefix, transcript.add(update.text, sentenceEnded: update.sentenceEnded)))
        }
        if update.failed && !heardSomething {
            message = "Didn't catch that. Tap the mic and speak again."
        }
        if update.isFinal || update.failed {
            stop()
        }
    }

    /// The typed text followed by the spoken text, with one space between.
    nonisolated static func joined(_ typed: String, _ spoken: String) -> String {
        let spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty { return spoken }
        if spoken.isEmpty { return typed }
        return typed + " " + spoken
    }
}

/// One piece of recognised speech.
nonisolated struct SpeechUpdate: Sendable {
    let text: String
    let isFinal: Bool
    let failed: Bool
    /// The speaker paused and the recogniser closed this sentence.
    var sentenceEnded = false
}

/// Everything said since the mic was tapped. After a pause the recogniser
/// starts again with only the new sentence, so earlier sentences are kept
/// here instead of being lost.
nonisolated struct Transcript {
    /// Sentences that are finished.
    private var done = ""
    /// The sentence being spoken now; the recogniser may still change it.
    private var current = ""
    /// The last sentence moved to `done`, so it is not added twice if the
    /// recogniser sends it again.
    private var lastDone = ""

    var text: String { SpeechInput.joined(done, current) }

    /// Adds one recogniser result and returns the whole text so far.
    mutating func add(_ result: String, sentenceEnded: Bool = false) -> String {
        var result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        // Some recognisers repeat the finished sentence at the start of the next result.
        if !lastDone.isEmpty, current.isEmpty, result.lowercased().hasPrefix(lastDone.lowercased()) {
            result = String(result.dropFirst(lastDone.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !result.isEmpty {
            if Self.isNewSentence(after: current, next: result) {
                finishCurrent()
            }
            current = result
        }
        if sentenceEnded {
            finishCurrent()
        }
        return text
    }

    private mutating func finishCurrent() {
        guard !current.isEmpty else { return }
        done = SpeechInput.joined(done, current)
        lastDone = current
        current = ""
    }

    /// True when the recogniser dropped what it had and began a new sentence:
    /// the new result is shorter and starts with a different word. A result
    /// that only corrects the end of the same sentence keeps its first word.
    static func isNewSentence(after current: String, next: String) -> Bool {
        guard !current.isEmpty else { return false }
        guard next.count < current.count else { return false }
        return firstWord(current) != firstWord(next)
    }

    private static func firstWord(_ text: String) -> String {
        let word = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        return word.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

/// The microphone and recognition task for one spoken question. Kept off the
/// main actor because the audio tap and recognition callbacks run on
/// background threads.
nonisolated final class SpeechRecording: @unchecked Sendable {
    enum Access: Sendable {
        case granted
        case denied(String)
    }

    enum Failure: LocalizedError {
        case noMicrophone
        var errorDescription: String? { "No microphone was found." }
    }

    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?

    /// Asks for the microphone first, then for speech recognition. iOS shows
    /// each prompt only once; after that the answer is read from Settings.
    static func requestAccess() async -> Access {
        guard await AVAudioApplication.requestRecordPermission() else {
            return .denied("Microphone access is off for DocMate. Turn it on in Settings to speak your question.")
        }
        let status = await withCheckedContinuation { (done: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) }
        }
        guard status == .authorized else {
            return .denied("Speech Recognition is off for DocMate. Turn it on in Settings to speak your question.")
        }
        return .granted
    }

    /// The phone's own language if it can be recognised offline, else US English.
    static func recognizer() -> SFSpeechRecognizer? {
        let choices = [SFSpeechRecognizer(locale: Locale.current), SFSpeechRecognizer(locale: Locale(identifier: "en-US"))].compactMap { $0 }
        return choices.first(where: \.supportsOnDeviceRecognition) ?? choices.first
    }

    /// Loudness of one audio buffer: 0 at -50 dB or quieter, 1 at full volume.
    static func loudness(of samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(samples.count)).squareRoot()
        let decibels = 20 * log10(max(rms, 0.000_01))
        return min(1, max(0, (decibels + 50) / 50))
    }

    init(recognizer: SFSpeechRecognizer,
         onLevel: @escaping @Sendable (Float) -> Void,
         onUpdate: @escaping @Sendable (SpeechUpdate) -> Void) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw Failure.noMicrophone
        }
        let request = self.request
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            if let channel = buffer.floatChannelData?[0] {
                onLevel(Self.loudness(of: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }

        task = recognizer.recognitionTask(with: request) { result, error in
            onUpdate(SpeechUpdate(
                text: result?.bestTranscription.formattedString ?? "",
                isFinal: result?.isFinal ?? false,
                failed: error != nil,
                sentenceEnded: result?.speechRecognitionMetadata != nil
            ))
        }
    }

    func stop() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()
        task?.cancel()
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
