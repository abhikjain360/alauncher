import Core
import FluidAudio
import Foundation

public enum TranscriberStatus: Equatable, Sendable {
    /// First run: fetching the model (fraction when known).
    case downloading(Double?)
    case loading
    case ready
    case unloaded
    case failed(String)
}

/// The Cohere Transcribe checkpoint `dictation.model` can name.
enum CohereModel: Equatable, Sendable {
    case transcribe2Nano

    /// `"cohere-transcribe-2.0-nano"` (with optional `-coreml` / `-q8` suffix) → `.transcribe2Nano`.
    init?(name: String) {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "cohere-transcribe-2.0-nano",
             "cohere-transcribe-2.0-nano-coreml",
             "cohere-transcribe-2.0-nano-q8",
             "cohere-2.0-nano",
             "2.0-nano":
            self = .transcribe2Nano
        default:
            return nil
        }
    }

    var configModel: CohereAsrConfig.Model {
        switch self {
        case .transcribe2Nano: return .transcribe2Nano
        }
    }

    var repo: Repo { configModel.repo }

    /// `"base"` skips the unused 51 MB FP32 word-timestamp alignment head while keeping the
    /// v3 INT8 encoder, INT8 v5 decoder, cross-KV projection, and vocabulary.
    var downloadVariant: String { "base" }

    var cacheDirectory: URL {
        MLModelConfigurationUtils.defaultModelsDirectory(for: repo)
    }

    var requiredFiles: Set<String> {
        switch self {
        case .transcribe2Nano:
            return ModelNames.CohereTranscribe.requiredModelsNanoWithWordTimestamps.subtracting([
                ModelNames.CohereTranscribe.alignmentHeadCompiledFile,
                ModelNames.CohereTranscribe.alignmentTokenizer,
            ])
        }
    }
}

/// Cohere Transcribe 2.0 Nano through FluidAudio (`CoherePipeline`).
///
/// `prepare()` starts a load (downloading first if the files are missing) and returns at once;
/// `transcribe` waits for a load in progress. The model unloads `unloadAfter` after its last use.
public actor Transcriber {
    public struct Output: Sendable {
        public var text: String
        /// Time spent waiting for the model to load (0 when it was loaded).
        public var loadWait: TimeInterval
        public var transcription: TimeInterval
    }

    /// Pad very short clips with trailing silence up to 1 s before computing mel frames.
    static let minimumSamples = 16_000
    static let sampleRate = 16_000.0

    private let log = Log.main
    private let onStatus: @Sendable (TranscriberStatus) -> Void
    private let pipeline = CoherePipeline()
    private var model: CohereModel
    private var unloadAfter: TimeInterval?
    private var models: CoherePipeline.LoadedModels?
    private var loadTask: Task<CoherePipeline.LoadedModels, Error>?
    private var unloadTask: Task<Void, Never>?
    private var activeUses = 0

    public init(model: String, unloadAfter: DurationSetting, onStatus: @escaping @Sendable (TranscriberStatus) -> Void = { _ in }) {
        self.model = CohereModel(name: model) ?? .transcribe2Nano
        self.unloadAfter = unloadAfter.timeInterval
        self.onStatus = onStatus
        if CohereModel(name: model) == nil {
            Log.main("transcriber: unknown dictation.model \(model), using cohere-transcribe-2.0-nano")
        }
    }

    public static func modelFilesPresent(model: String) -> Bool {
        let resolved = CohereModel(name: model) ?? .transcribe2Nano
        return filesPresent(for: resolved)
    }

    private static func filesPresent(for model: CohereModel) -> Bool {
        let fm = FileManager.default
        let dir = model.cacheDirectory
        return model.requiredFiles.allSatisfy { file in
            fm.fileExists(atPath: dir.appendingPathComponent(file).path)
        }
    }

    /// A WAV (or any AVAudioFile format) as 16 kHz mono Float32.
    public static func samples(fromFile url: URL) throws -> [Float] {
        try AudioConverter().resampleAudioFile(url)
    }

    public var isLoaded: Bool { models != nil }

    /// Starts loading if unloaded and returns at once. Resets the idle timer.
    public nonisolated func prepare() {
        Task { await self.beginPrepare() }
    }

    private func beginPrepare() {
        if models == nil { startLoad() }
        scheduleUnload()
    }

    /// Follows config changes. A different model drops the loaded one.
    public func update(model name: String, unloadAfter: DurationSetting) async {
        self.unloadAfter = unloadAfter.timeInterval
        if let newModel = CohereModel(name: name), newModel != model {
            model = newModel
            loadTask = nil
            // A transcription still using the old models keeps them alive until it finishes.
            models = nil
        }
        scheduleUnload()
    }

    /// Transcribes 16 kHz mono Float32 samples, waiting for any load in progress.
    public func transcribe(_ samples: [Float]) async throws -> Output {
        activeUses += 1
        defer {
            activeUses -= 1
            scheduleUnload()
        }
        let waitStart = Date()
        let loaded = try await loadedModels()
        let loadWait = Date().timeIntervalSince(waitStart)

        var audio = samples
        if audio.count < Self.minimumSamples {
            audio += [Float](repeating: 0, count: Self.minimumSamples - audio.count)
        }
        let start = Date()
        let result = try await pipeline.transcribeLong(
            audio: audio,
            models: loaded,
            language: .english,
            transcriptMode: .clean,
            skipSilentWindows: true
        )
        return Output(
            text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
            loadWait: loadWait,
            transcription: Date().timeIntervalSince(start)
        )
    }

    /// Unloads now, unless a transcription is running.
    public func unload() async {
        guard activeUses == 0, models != nil else { return }
        models = nil
        onStatus(.unloaded)
        log("transcriber: unloaded")
    }

    private func loadedModels() async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        let task = startLoad()
        return try await task.value
    }

    @discardableResult
    private func startLoad() -> Task<CoherePipeline.LoadedModels, Error> {
        if let loadTask { return loadTask }
        let target = model
        let onStatus = self.onStatus
        let log = self.log
        let task = Task<CoherePipeline.LoadedModels, Error>.detached(priority: .userInitiated) {
            let started = Date()
            let directory = target.cacheDirectory
            if !Self.filesPresent(for: target) {
                log("transcriber: model files missing; downloading to \(directory.path)")
                onStatus(.downloading(nil))
                let modelsRoot = MLModelConfigurationUtils.defaultModelsDirectory()
                try await ModelHub.download(
                    target.repo,
                    to: modelsRoot,
                    variant: target.downloadVariant,
                    progressHandler: { progress in
                        // ModelHub reserves [0, 0.5] for download; rescale to [0, 1] for the pill.
                        onStatus(.downloading(min(1.0, progress.fractionCompleted * 2.0)))
                    }
                )
                log(String(format: "transcriber: downloaded in %.1f s", Date().timeIntervalSince(started)))
            }
            onStatus(.loading)
            let loadStart = Date()
            let loaded = try await CoherePipeline.loadModels(
                encoderDir: directory,
                decoderDir: directory,
                vocabDir: directory,
                model: target.configModel,
                wordTimestamps: false
            )
            log(String(format: "transcriber: loaded Cohere \(target.configModel.rawValue) (\(loaded.decoderVariant)) in %.2f s", Date().timeIntervalSince(loadStart)))
            return loaded
        }
        loadTask = task
        Task { await self.finishLoad(task) }
        return task
    }

    private func finishLoad(_ task: Task<CoherePipeline.LoadedModels, Error>) async {
        do {
            let loaded = try await task.value
            // Superseded by a model change. A transcription that awaited this load may still be
            // using it; dropping the reference frees it once that finishes.
            guard loadTask == task else { return }
            loadTask = nil
            models = loaded
            onStatus(.ready)
            scheduleUnload()
        } catch {
            guard loadTask == task else { return }
            loadTask = nil
            log("transcriber: load failed: \(error.localizedDescription)")
            onStatus(.failed(error.localizedDescription))
        }
    }

    private func scheduleUnload() {
        unloadTask?.cancel()
        unloadTask = nil
        guard let delay = unloadAfter else { return }
        unloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, delay) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.unload()
        }
    }
}
