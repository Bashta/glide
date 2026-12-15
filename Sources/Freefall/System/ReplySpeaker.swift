import AVFoundation
import Combine

/// Reads the agent's replies aloud when "Speak replies" is on.
///
/// Uses the best installed (non-novelty) voice for the voice locale, or the system language
/// when none is set. Honors the user's Spoken Content / VoiceOver voice and rate when an
/// assistive technology is active.
@MainActor
final class ReplySpeaker {
    private let settings: AppSettings
    private let synthesizer = AVSpeechSynthesizer()
    private var cachedVoice: (language: String, voice: AVSpeechSynthesisVoice?)?
    private var subscriptions: Set<AnyCancellable> = []

    init(settings: AppSettings) {
        self.settings = settings

        // Turning the setting off silences a reply that is already playing.
        settings.$speakReplies
            .removeDuplicates()
            .sink { [weak self] enabled in
                if !enabled { self?.stop() }
            }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.cachedVoice = nil }
            .store(in: &subscriptions)
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    /// Speaks `text`, cutting off anything still being spoken. Does nothing when replies are muted.
    func speak(_ text: String) {
        guard settings.speakReplies else { return }
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }

        stop()
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = voice(for: speechLanguage)
        // A touch quicker than the default: replies are short status lines.
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.1)
        utterance.prefersAssistiveTechnologySettings = true
        synthesizer.speak(utterance)
    }

    func stop() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    // MARK: - Voice selection

    /// BCP-47 language for speech: the voice locale setting, or the system language.
    private var speechLanguage: String {
        let identifier = settings.voiceLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier.isEmpty
            ? AVSpeechSynthesisVoice.currentLanguageCode()
            : identifier.replacingOccurrences(of: "_", with: "-")
    }

    /// The highest-quality installed voice for `language` (exact match first, then the same
    /// base language), skipping novelty and personal voices. Cached per language.
    private func voice(for language: String) -> AVSpeechSynthesisVoice? {
        if let cachedVoice, cachedVoice.language == language { return cachedVoice.voice }

        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice)
        }
        let baseLanguage = Self.baseLanguage(of: language)
        let exact = voices.filter { $0.language.caseInsensitiveCompare(language) == .orderedSame }
        let candidates = exact.isEmpty ? voices.filter { Self.baseLanguage(of: $0.language) == baseLanguage } : exact
        let best = candidates.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)

        cachedVoice = (language, best)
        return best
    }

    private static func baseLanguage(of identifier: String) -> String {
        (identifier.split(separator: "-").first.map(String.init) ?? identifier).lowercased()
    }
}
