import AVFoundation
import Foundation
import Speech

/// Errors thrown by `SpeechListener.start()`.
enum SpeechListenerError: LocalizedError {
    case speechRecognitionDenied
    case speechRecognitionRestricted
    case microphoneDenied
    case microphoneRestricted
    case recognizerUnavailable(language: String)
    case noInputDevice
    case audioEngineFailed(String)

    var errorDescription: String? {
        switch self {
        case .speechRecognitionDenied:
            return "Freefall isn't allowed to use Speech Recognition. Turn it on in System Settings > Privacy & Security > Speech Recognition."
        case .speechRecognitionRestricted:
            return "Speech recognition is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .microphoneDenied:
            return "Freefall isn't allowed to use the microphone. Turn it on in System Settings > Privacy & Security > Microphone."
        case .microphoneRestricted:
            return "Microphone access is restricted on this Mac (for example by Screen Time or a configuration profile)."
        case .recognizerUnavailable(let language):
            return "Speech recognition for \(language) isn't available right now. Check your internet connection, or download the language under System Settings > Keyboard > Dictation."
        case .noInputDevice:
            return "No microphone was found. Connect one or choose an input device in System Settings > Sound."
        case .audioEngineFailed(let detail):
            return "Couldn't start the microphone: \(detail)"
        }
    }
}

/// Live dictation that commits on short pauses.
///
/// One `AVAudioEngine` input tap runs for the whole listening session and feeds whichever
/// `SFSpeechAudioBufferRecognitionRequest` is current. Words are reported through `onPartial`
/// as they arrive; once no new words have arrived for `AppSettings.voiceCommitPause` seconds,
/// the text so far goes to `onUtterance` and a fresh recognition task starts immediately, so
/// the user can keep talking while Freefall already works on the first part.
///
/// Recognition tasks are also replaced transparently (keeping the words heard so far) when a
/// task ends on its own, fails with a recoverable error, or nears the ~1 minute per-task
/// limit. Audio route changes restart the engine. All callbacks run on the main actor.
@MainActor
final class SpeechListener: SpeechListening {

    var onPartial: ((String) -> Void)?
    var onUtterance: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?

    private(set) var isListening = false

    private enum Tuning {
        /// Look for a quiet moment to replace the task after this long...
        static let rotationAfter: TimeInterval = 50
        /// ...and replace it regardless after this long (the service caps tasks at about a minute).
        static let forcedRotationAfter: TimeInterval = 57
        /// A task that fails this soon without producing any text counts as a rapid failure.
        static let rapidFailureWindow: TimeInterval = 1.0
        /// After this many rapid failures in a row, give up and report the error.
        static let maxRapidFailures = 4
        /// After this many rapid failures with on-device recognition, retry with server recognition.
        static let onDeviceFallbackFailures = 2
        static let engineRestartAttempts = 4
        static let engineRestartDelay: Duration = .milliseconds(300)
        /// Lower bound for the commit pause, whatever the setting says.
        static let minimumCommitPause: TimeInterval = 0.25
        /// Speech energy this recent means the user is mid-word and the recognizer hasn't caught up.
        static let voiceHoldWindow: TimeInterval = 0.25
        /// Longest a commit is held for audible speech, so steady background noise can't block it.
        static let maxCommitHold: TimeInterval = 1.2
    }

    private let settings: AppSettings
    private let engine = AVAudioEngine()

    private var recognizer: SFSpeechRecognizer?
    private var audioSink: SpeechAudioSink?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    // nonisolated(unsafe) only so `deinit` can clean these up; all other access is on the main actor.
    nonisolated(unsafe) private var task: SFSpeechRecognitionTask?
    nonisolated(unsafe) private var configurationObserver: NSObjectProtocol?

    /// Identifies the current recognition task. Bumped whenever a task is replaced or listening
    /// stops, so late callbacks from abandoned tasks are ignored.
    private var generation = 0
    /// Bumped by `start()` and `stop()` so an earlier `start()` still awaiting authorization gives up.
    private var startToken = 0
    /// Cleared if on-device recognition keeps failing (e.g. the language model isn't downloaded).
    private var preferOnDevice = true
    private var taskStartedAt: TimeInterval = 0
    private var taskHasResult = false
    private var rapidFailures = 0

    /// Words from earlier tasks in this utterance (kept across transparent restarts).
    private var carriedText = ""
    /// The current task's latest transcription.
    private var taskText = ""
    private var lastDeliveredPartial = ""
    /// `uncommittedText` reduced to letters and digits; only changes here count as new speech.
    private var lastNormalizedText = ""

    private var commitTimer: Task<Void, Never>?
    private var rotationTimer: Task<Void, Never>?
    private var restartTimer: Task<Void, Never>?
    private var engineRestartTimer: Task<Void, Never>?

    init(settings: AppSettings) {
        self.settings = settings
    }

    deinit {
        // The engine stops when it is deallocated; the recognition task would otherwise run on
        // until the service times it out.
        task?.cancel()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // MARK: - SpeechListening

    /// Asks for Speech Recognition and Microphone access if the user hasn't decided yet, then
    /// starts listening. Throws `SpeechListenerError` if access is denied or no recognizer or
    /// microphone is available. Returns without listening if `stop()` (or another `start()`)
    /// was called while waiting for the user to answer a permission prompt.
    func start() async throws {
        guard !isListening else { return }
        startToken &+= 1
        let token = startToken

        switch await SystemAuthorization.requestSpeechRecognition() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.speechRecognitionRestricted
        default: throw SpeechListenerError.speechRecognitionDenied
        }
        switch await SystemAuthorization.requestMicrophone() {
        case .authorized: break
        case .restricted: throw SpeechListenerError.microphoneRestricted
        default: throw SpeechListenerError.microphoneDenied
        }
        guard token == startToken, !isListening, !Task.isCancelled else { return }

        let recognizer = try makeRecognizer()
        try startAudioEngine()

        self.recognizer = recognizer
        preferOnDevice = true
        rapidFailures = 0
        isListening = true
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartAudioEngine(attempt: 1) }
        }
        beginRecognitionTask()
    }

    func stop() {
        startToken &+= 1
        guard isListening else { return }
        isListening = false
        generation &+= 1

        for timer in [commitTimer, rotationTimer, restartTimer, engineRestartTimer] { timer?.cancel() }
        commitTimer = nil
        rotationTimer = nil
        restartTimer = nil
        engineRestartTimer = nil

        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioSink?.setRequest(nil)
        audioSink = nil
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        recognizer = nil

        let hadPartial = !lastDeliveredPartial.isEmpty
        resetTranscript()
        if hadPartial { onPartial?("") }
        onLevel?(0)
    }

    /// Stops listening, first sending whatever was heard but not yet committed. Use this when
    /// the user turns the microphone off, so words spoken just before aren't lost.
    func stopAndCommit() {
        let pending = isListening ? uncommittedText : ""
        stop()
        if !pending.isEmpty { onUtterance?(pending) }
    }

    // MARK: - Setup

    private func makeRecognizer() throws -> SFSpeechRecognizer {
        let identifier = settings.voiceLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferred = identifier.isEmpty ? Locale.current : Locale(identifier: identifier)
        let candidates = [SFSpeechRecognizer(locale: preferred), SFSpeechRecognizer(locale: Locale(identifier: "en-US"))]
        if let recognizer = candidates.compactMap({ $0 }).first(where: \.isAvailable) {
            return recognizer
        }
        let language = Locale.current.localizedString(forIdentifier: preferred.identifier) ?? preferred.identifier
        throw SpeechListenerError.recognizerUnavailable(language: language)
    }

    /// Installs the input tap (with a fresh sink) and starts the engine.
    private func startAudioEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw SpeechListenerError.noInputDevice }

        let sink = SpeechAudioSink(levelHandler: Self.levelHandler(for: self))
        input.removeTap(onBus: 0)
        // nil format: tap in the bus's current format, which avoids a format-mismatch exception
        // if the device changes between reading the format and installing the tap.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tapBlock(feeding: sink))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw SpeechListenerError.audioEngineFailed(error.localizedDescription)
        }
        audioSink = sink
    }

    /// Handles `AVAudioEngineConfigurationChange` (input device or sample rate changed): the
    /// engine has stopped itself, so reinstall the tap for the new format and start again.
    private func restartAudioEngine(attempt: Int) {
        engineRestartTimer?.cancel()
        engineRestartTimer = nil
        guard isListening else { return }

        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioSink?.setRequest(nil)
        audioSink = nil
        do {
            try startAudioEngine()
            // The audio format may have changed; give recognition a fresh request in the new format.
            carryOverAndRestartTask()
        } catch {
            guard attempt < Tuning.engineRestartAttempts else {
                fail(with: Self.message(for: error))
                return
            }
            // Right after a route change the new device can briefly report no format; retry shortly.
            engineRestartTimer = Task { [weak self] in
                try? await Task.sleep(for: Tuning.engineRestartDelay)
                guard !Task.isCancelled else { return }
                self?.restartAudioEngine(attempt: attempt + 1)
            }
        }
    }

    // MARK: - Recognition tasks

    /// Replaces the current recognition task with a fresh one fed by the running tap.
    private func beginRecognitionTask() {
        restartTimer?.cancel()
        restartTimer = nil
        rotationTimer?.cancel()
        rotationTimer = nil
        guard isListening, let recognizer else { return }

        generation &+= 1
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = preferOnDevice && recognizer.supportsOnDeviceRecognition
        request.addsPunctuation = true
        request.taskHint = .dictation

        let previousRequest = self.request
        let previousTask = self.task
        // Point the tap at the new request before tearing down the old one so no audio is dropped.
        audioSink?.setRequest(request)
        self.request = request
        self.task = recognizer.recognitionTask(with: request,
                                               resultHandler: Self.resultHandler(for: self, generation: generation))
        previousRequest?.endAudio()
        previousTask?.cancel()

        taskText = ""
        taskStartedAt = ProcessInfo.processInfo.systemUptime
        taskHasResult = false
        scheduleRotation()
    }

    /// Starts a new task without committing: what was heard so far is kept and prefixed to the
    /// new task's text, so the restart is invisible to the user. A pending commit stays scheduled.
    private func carryOverAndRestartTask() {
        carriedText = uncommittedText
        taskText = ""
        beginRecognitionTask()
    }

    private func handleRecognition(generation: Int, text: String?, isFinal: Bool, failure: SpeechTaskFailure?) {
        guard isListening, generation == self.generation else { return }
        if let text {
            taskHasResult = true
            rapidFailures = 0
            updateTaskText(text)
            guard isListening else { return } // A callback may have stopped listening.
        }
        if isFinal {
            carryOverAndRestartTask()
        } else if let failure {
            handleTaskFailure(failure)
        }
    }

    private func updateTaskText(_ text: String) {
        taskText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = uncommittedText
        if full != lastDeliveredPartial {
            lastDeliveredPartial = full
            onPartial?(full)
        }
        // Punctuation and capitalization that the recognizer adds after the fact are not new
        // speech and must not push the commit back.
        let normalized = full.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalized != lastNormalizedText else { return }
        lastNormalizedText = normalized
        if normalized.isEmpty {
            commitTimer?.cancel()
            commitTimer = nil
        } else {
            scheduleCommit()
        }
    }

    private func handleTaskFailure(_ failure: SpeechTaskFailure) {
        let age = ProcessInfo.processInfo.systemUptime - taskStartedAt
        if !taskHasResult && age < Tuning.rapidFailureWindow {
            rapidFailures += 1
        } else {
            rapidFailures = 0
        }

        let onDevice = request?.requiresOnDeviceRecognition == true
        if onDevice && (failure.isOnDeviceModelProblem || rapidFailures >= Tuning.onDeviceFallbackFailures) {
            // Give server recognition a full set of attempts of its own.
            preferOnDevice = false
            rapidFailures = 0
        } else if failure.isFatal
                    || rapidFailures >= Tuning.maxRapidFailures
                    || SFSpeechRecognizer.authorizationStatus() != .authorized
                    || recognizer?.isAvailable != true {
            fail(with: "Speech recognition stopped: \(failure.message)")
            return
        }

        // Recoverable (no speech for a while, a dropped connection, ...): restart, keeping the
        // words heard so far, and back off a little if failures keep coming.
        carriedText = uncommittedText
        taskText = ""
        let delay = Double(max(0, rapidFailures - 1)) * 0.25
        guard delay > 0 else {
            beginRecognitionTask()
            return
        }
        audioSink?.setRequest(nil)
        restartTimer?.cancel()
        restartTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.beginRecognitionTask()
        }
    }

    // MARK: - Commit and rotation

    private var uncommittedText: String {
        if carriedText.isEmpty { return taskText }
        if taskText.isEmpty { return carriedText }
        return carriedText + " " + taskText
    }

    private func scheduleCommit() {
        commitTimer?.cancel()
        let pause = max(Tuning.minimumCommitPause, settings.voiceCommitPause)
        commitTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(pause))
            // Partial results lag the audio. If the microphone still hears speech, the user has
            // started the next words and committing now would cut them; wait for their partials
            // (which reschedule this timer) or for real quiet.
            let holdUntil = ProcessInfo.processInfo.systemUptime + Tuning.maxCommitHold
            while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < holdUntil, self?.isHearingSpeech == true {
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled else { return }
            self?.commitUncommittedText()
        }
    }

    private var isHearingSpeech: Bool {
        audioSink?.heardVoice(within: Tuning.voiceHoldWindow) ?? false
    }

    /// The user paused: send what they said and start listening for the next part right away.
    private func commitUncommittedText() {
        commitTimer = nil
        guard isListening else { return }
        let text = uncommittedText
        guard !text.isEmpty else { return }
        resetTranscript()
        beginRecognitionTask()
        onUtterance?(text)
        onPartial?("")
    }

    /// Replaces the task before the service's per-task limit, preferably while the user is quiet
    /// so no words are cut; forced shortly before the limit.
    private func scheduleRotation() {
        rotationTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.rotationAfter))
            while !Task.isCancelled {
                guard let rotate = self?.shouldRotateTask else { return }
                if rotate {
                    self?.carryOverAndRestartTask()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// A forced rotation can drop the last fraction of a second of audio the old task hadn't
    /// transcribed yet, which is why a quiet moment is preferred.
    private var shouldRotateTask: Bool {
        let age = ProcessInfo.processInfo.systemUptime - taskStartedAt
        return age >= Tuning.forcedRotationAfter || (uncommittedText.isEmpty && !isHearingSpeech)
    }

    private func resetTranscript() {
        commitTimer?.cancel()
        commitTimer = nil
        carriedText = ""
        taskText = ""
        lastDeliveredPartial = ""
        lastNormalizedText = ""
    }

    private func fail(with message: String) {
        stop()
        onError?(message)
    }

    private func deliverLevel(_ level: Float) {
        guard isListening else { return }
        onLevel?(level)
    }

    private static func message(for error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Callback factories
    //
    // Built in nonisolated contexts so the closures don't inherit main-actor isolation: the tap
    // runs on an audio thread, and recognition results arrive on the recognizer's queue.

    nonisolated private static func tapBlock(feeding sink: SpeechAudioSink) -> AVAudioNodeTapBlock {
        { buffer, _ in sink.consume(buffer) }
    }

    nonisolated private static func levelHandler(for listener: SpeechListener) -> @Sendable (Float) -> Void {
        { [weak listener] level in
            // SpeechAudioSink always calls this on the main queue.
            MainActor.assumeIsolated { listener?.deliverLevel(level) }
        }
    }

    nonisolated private static func resultHandler(
        for listener: SpeechListener, generation: Int
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { [weak listener] result, error in
            guard let listener else { return }
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { SpeechTaskFailure($0 as NSError) }
            let deliver: @MainActor @Sendable () -> Void = {
                listener.handleRecognition(generation: generation, text: text, isFinal: isFinal, failure: failure)
            }
            // The recognizer's queue is the main queue by default; avoid an extra hop when it is.
            if Thread.isMainThread {
                MainActor.assumeIsolated(deliver)
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated(deliver) }
            }
        }
    }
}

/// A recognition error reduced to plain values that can cross threads.
private struct SpeechTaskFailure: Sendable {
    let domain: String
    let code: Int
    let message: String

    init(_ error: NSError) {
        domain = error.domain
        code = error.code
        message = error.localizedDescription
    }

    /// Siri and Dictation are turned off in System Settings; retrying can't help.
    var isFatal: Bool { domain == "kLSRErrorDomain" && code == 201 }

    /// The on-device speech model is missing or failed to load; server recognition may still work.
    var isOnDeviceModelProblem: Bool { domain == "kLSRErrorDomain" && (code == 102 || code == 300) }
}

/// Bridges the audio tap thread and the main actor: holds the request the tap currently feeds,
/// turns captured buffers into a smoothed 0...1 input level at about 20 Hz, and keeps a simple
/// voice-activity signal (energy well above an adaptive noise floor).
private final class SpeechAudioSink: @unchecked Sendable {
    /// Seconds between level updates.
    private static let levelInterval: TimeInterval = 0.05
    /// How far above the noise floor (on the 0...1 level scale, ~7.5 dB) counts as voice.
    private static let voiceMargin: Float = 0.15
    /// Per-window rate at which the noise floor creeps up toward louder steady noise.
    private static let noiseFloorRise: Float = 0.01

    private let levelHandler: @Sendable (Float) -> Void
    private let lock = NSLock()
    // Guarded by `lock`.
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var smoothedLevel: Float = 0
    private var lastLevelDue: TimeInterval = 0
    private var noiseFloor: Float?
    private var lastVoiceTime: TimeInterval = -.infinity

    init(levelHandler: @escaping @Sendable (Float) -> Void) {
        self.levelHandler = levelHandler
    }

    func setRequest(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    /// True if a buffer within the last `interval` seconds contained voice-level energy.
    func heardVoice(within interval: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - lastVoiceTime < interval
    }

    /// Called on the tap's thread for every captured buffer.
    func consume(_ buffer: AVAudioPCMBuffer) {
        let windows = Self.windowLevels(of: buffer)
        let now = ProcessInfo.processInfo.systemUptime
        var updates: [(delay: TimeInterval, level: Float)] = []

        lock.lock()
        let request = self.request
        // macOS usually delivers ~100 ms buffers; each is split into 50 ms windows whose levels
        // are spread out over time, so the meter moves at ~20 Hz instead of ~10 Hz.
        for (index, raw) in windows.enumerated() {
            // The floor follows quiet windows down at once and louder steady noise up slowly.
            let floor = noiseFloor.map { raw < $0 ? raw : $0 + (raw - $0) * Self.noiseFloorRise } ?? raw
            noiseFloor = floor
            if raw > floor + Self.voiceMargin { lastVoiceTime = now }
            // Fast attack, slower release: the meter jumps with speech and settles gently.
            smoothedLevel += (raw - smoothedLevel) * (raw > smoothedLevel ? 0.6 : 0.25)
            let due = now + Double(index) * Self.levelInterval
            if due - lastLevelDue >= Self.levelInterval * 0.9 {
                lastLevelDue = due
                updates.append((due - now, smoothedLevel))
            }
        }
        lock.unlock()

        request?.append(buffer)

        let handler = levelHandler
        for update in updates {
            let level = update.level
            if update.delay <= 0 {
                DispatchQueue.main.async { handler(level) }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + update.delay) { handler(level) }
            }
        }
    }

    /// RMS level of each ~50 ms window of the first channel, mapped to 0...1.
    private static func windowLevels(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channels = buffer.floatChannelData, buffer.format.channelCount > 0 else { return [] }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return [] }
        let samples = channels[0]
        let windowFrames = max(1, Int(buffer.format.sampleRate * levelInterval))

        var levels: [Float] = []
        levels.reserveCapacity(frames / windowFrames + 1)
        var start = 0
        while start < frames {
            let end = min(frames, start + windowFrames)
            var sumOfSquares: Float = 0
            for i in start..<end { sumOfSquares += samples[i] * samples[i] }
            levels.append(normalizedLevel(rms: (sumOfSquares / Float(end - start)).squareRoot()))
            start = end
        }
        return levels
    }

    /// Maps RMS amplitude onto a -50...0 dBFS scale, which follows perceived loudness: room
    /// noise sits near 0 and normal speech lands around the middle.
    private static func normalizedLevel(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        return min(1, max(0, (20 * log10(rms) + 50) / 50))
    }
}
