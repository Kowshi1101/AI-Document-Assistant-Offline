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

    private var recording: SpeechRecording?
    /// What was already typed before the mic was tapped; speech is added after it.
    private var prefix = ""
    private var heardSomething = false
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
        self.onText = onText
        do {
            recording = try SpeechRecording(recognizer: recognizer) { [weak self] update in
                Task { @MainActor in self?.handle(update) }
            }
            isListening = true
        } catch {
            message = "Could not start the microphone: \(error.localizedDescription)"
        }
    }

    func stop() {
        recording?.stop()
        recording = nil
        onText = nil
        isListening = false
    }

    private func handle(_ update: SpeechUpdate) {
        guard isListening else { return }
        if !update.text.isEmpty {
            heardSomething = true
            onText?(Self.joined(prefix, update.text))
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

    init(recognizer: SFSpeechRecognizer, onUpdate: @escaping @Sendable (SpeechUpdate) -> Void) throws {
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
                failed: error != nil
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
