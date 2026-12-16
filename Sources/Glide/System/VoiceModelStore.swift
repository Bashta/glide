import CoreML
import FluidAudio
import Foundation
import GlideCore
import os

/// Cohere Transcribe 2.0 Nano (Apache-2.0) on this Mac, through FluidAudio: downloads the model once
/// (from Hugging Face, about 600 MB), loads it on the Neural Engine, warms it up, then rewrites each finished
/// utterance. Audio never leaves the Mac.
///
/// The first load of a Core ML model makes macOS compile it for the Neural Engine, which can take
/// minutes; it happens in the background and listening never waits for it (Apple's text is used
/// until the model is `ready`).
@MainActor
final class VoiceModelStore: ObservableObject {
    static let shared = VoiceModelStore()

    @Published private(set) var state: VoiceModelState

    nonisolated static let model: CohereAsrConfig.Model = .transcribe2Nano
    /// For Settings and the docs.
    nonisolated static let approximateDownloadSize = "about 600 MB"

    private let log = Logger(subsystem: "app.glide", category: "voice-model")
    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private var preparation: Task<Void, Never>?

    init() {
        state = Self.isDownloaded ? .notLoaded : .notDownloaded
    }

    var isReady: Bool { models != nil }

    // MARK: - Files

    /// ~/Library/Application Support/Glide/Models.
    nonisolated static var modelsRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Glide/Models", isDirectory: true)
    }

    /// Where FluidAudio puts the model's files: <root>/cohere-transcribe-2.0-nano/q8.
    nonisolated static var modelDirectory: URL {
        modelsRoot.appendingPathComponent(model.repo.folderName, isDirectory: true)
    }

    /// Written after a complete download (FluidAudio resumes partial ones).
    private nonisolated static var completionMarker: URL {
        modelDirectory.appendingPathComponent(".glide-download-complete")
    }

    /// The files `CoherePipeline.loadModels` uses for the 2.0 models: the v3 encoder and the v5 decoder
    /// with its cross-attention K/V model (the fixed re-exports, FluidAudio #1242 and #1237).
    private nonisolated static let requiredFiles = [
        ModelNames.CohereTranscribe.encoderV3CompiledFile,
        ModelNames.CohereTranscribe.decoderCacheExternalV5CompiledFile,
        ModelNames.CohereTranscribe.crossKVCompiledFile,
        ModelNames.CohereTranscribe.vocab,
    ]

    nonisolated static var isDownloaded: Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: completionMarker.path) else { return false }
        return requiredFiles.allSatisfy { fm.fileExists(atPath: modelDirectory.appendingPathComponent($0).path) }
    }

    /// Downloads the model's files unless they are complete on disk. `progress` gets 0...1 (any thread).
    nonisolated static func downloadIfNeeded(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !isDownloaded else { return }
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        try await ModelHub.download(model.repo, to: modelsRoot) { update in
            if case .downloading = update.phase {
                progress(VoiceModelState.downloadFraction(fromRepoProgress: update.fractionCompleted))
            }
        }
        FileManager.default.createFile(atPath: completionMarker.path, contents: Data())
    }

    /// Loads the downloaded model on the Neural Engine (FluidAudio's default compute units: the
    /// encoder must never run under `.all`, which materialises its weights on the GPU, ~10 GB).
    nonisolated static func loadModels() async throws -> CoherePipeline.LoadedModels {
        let directory = modelDirectory
        return try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory,
            model: model, wordTimestamps: false)
    }

    // MARK: - Preparing

    /// Downloads, loads and warms up the model in the background, unless that is done or under way.
    func prepare() {
        guard models == nil, preparation == nil else { return }
        preparation = Task { [weak self] in
            await self?.runPreparation()
            self?.preparation = nil
        }
    }

    /// Settings' Retry button.
    func retry() {
        if case .failed = state { prepare() }
    }

    private func runPreparation() async {
        do {
            if !Self.isDownloaded {
                state = .downloading(0)
                try await Self.downloadIfNeeded { [weak self] fraction in
                    Task { @MainActor in self?.downloadProgressed(fraction) }
                }
            }
            state = .preparing
            let started = ContinuousClock.now
            let loaded = try await Self.loadModels()
            // The first prediction finishes the Neural Engine setup; do it now rather than on the
            // user's first sentence.
            let silence = [Float](repeating: 0, count: UtteranceRecorder.sampleRate)
            do {
                _ = try await pipeline.transcribe(audio: silence, models: loaded, language: .english,
                                                  transcriptMode: .clean)
            } catch {
                log.error("Voice model warm-up failed: \(error.localizedDescription, privacy: .public)")
            }
            models = loaded
            state = .ready
            log.info("Voice model ready in \(String(describing: ContinuousClock.now - started), privacy: .public)")
        } catch {
            log.error("Voice model unavailable: \(error.localizedDescription, privacy: .public)")
            state = .failed("Couldn't prepare the voice model: \(Self.describe(error))")
        }
    }

    private func downloadProgressed(_ fraction: Double) {
        // Updates can arrive out of order; only ever move forward, in whole percent.
        guard case .downloading(let current) = state else { return }
        let next = max(current, fraction)
        if Int(next * 100) != Int(current * 100) { state = .downloading(next) }
    }

    private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError, urlError.code == .notConnectedToInternet {
            return "you're offline. Connect to the internet and retry."
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Transcribing

    /// The model's text for one utterance (16 kHz mono, at most 35 s) in `language` (ISO 639-1, one of
    /// `VoiceModelLanguages.supported`), in clean mode (fillers and repeats dropped). Gives up after
    /// `FinalTranscriptDecision.deadline`. Runs off the main actor; never blocks it.
    func transcribe(_ samples: [Float], language: String) async -> ModelTranscriptOutcome {
        guard let models else {
            // A failed preparation is retried when listening starts again or from Settings, not on every
            // utterance (offline, each one would start another download and flip Settings back to 0%).
            if case .failed = state { return .notReady }
            prepare()
            return .notReady
        }
        guard let cohereLanguage = CohereAsrConfig.Language(rawValue: language) else {
            return .failed("unsupported language \(language)")
        }
        let pipeline = self.pipeline
        let outcome = await firstResult(within: FinalTranscriptDecision.deadline) { () -> ModelTranscriptOutcome in
            do {
                let result = try await pipeline.transcribe(audio: samples, models: models, language: cohereLanguage,
                                                           transcriptMode: .clean)
                if result.cappedWindows > 0 { return .failed("ran out of decoding steps") }
                return .text(result.text)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        return outcome ?? .timedOut
    }
}
