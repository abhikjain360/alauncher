import Core
import Foundation

/// Folds logged dictation corrections into a compact, bounded `memory.md` using the `[cleanup]` LLM.
public actor MemoryDistiller {
    public static let shared = MemoryDistiller()

    public struct Outcome: Equatable, Sendable {
        public var distilledCount: Int
        public var memoryChars: Int
        public var duration: TimeInterval
        public var skipped: Bool
    }

    private let log = Log.main
    private var lastAttemptAt: Date?
    private var lastErrorAt: Date?
    private let errorCooldown: TimeInterval = 300

    public init() {}

    /// Pure prompt builder for merging `corrections` into `currentMemory` within `maxChars`.
    public static func buildPrompt(currentMemory: String, corrections: [DictationCorrection], maxChars: Int) -> String {
        let existing = currentMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = corrections.map(\.promptLine).joined(separator: "\n")
        return """
            Maintain a compact personal speech-to-text memory profile for one speaker.
            Merge the new corrections below into the existing profile so a fast cleanup LLM can fix this speaker's vocabulary, accent/ASR mishearings, and formatting habits.

            Rules:
            - Keep the entire output under \(maxChars) characters.
            - Organize into exactly these Markdown sections (omit a section only if empty):
              ## Vocabulary
              ## ASR Confusions
              ## Style & Habits
            - If the existing profile contains a `## Pinned` section, keep `## Pinned` and all of its items verbatim at the end.
            - In `## Vocabulary`: group proper nouns, tools, projects, commands, and jargon compactly (comma-separated bullets).
            - In `## ASR Confusions`: record `"misheard" -> intended` pairs for recurring accent or speech-recognition slips. When given a full-sentence Fix, extract ONLY the specific misheard word(s), phrase(s), or proper nouns—never store whole one-off sentences.
            - In `## Style & Habits`: capture brief, actionable formatting, capitalization, punctuation, or app-specific rules inferred from edits or explicit notes.
            - Deduplicate, merge overlapping rules, and replace starter placeholder text once real entries exist.
            - If over the character budget, keep the most useful, general, and recent entries.
            - Reply with the updated Markdown profile only: no preamble, no explanations, no surrounding code fences.

            <existing_memory>
            \(existing.isEmpty ? "(empty)" : existing)
            </existing_memory>

            <new_corrections>
            \(items.isEmpty ? "(none)" : items)
            </new_corrections>
            """
    }

    /// Distills undistilled corrections (or, with `force`, recent corrections) into `memory.md`.
    public func distill(
        store: DictationMemoryStore = .shared,
        cleanup: CleanupSettings,
        memory: MemorySettings,
        client: CleanupClient = .shared,
        force: Bool = false
    ) async throws -> Outcome {
        let start = Date()
        let pending = store.undistilledCorrections()
        let batch: [DictationCorrection]
        if !pending.isEmpty {
            batch = Array(pending.suffix(60))
        } else if force {
            batch = Array(store.readCorrections().suffix(40))
        } else {
            return Outcome(distilledCount: 0, memoryChars: store.readMemory().count, duration: 0, skipped: true)
        }

        let currentMemory = store.readMemory()
        if batch.isEmpty && currentMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Outcome(distilledCount: 0, memoryChars: 0, duration: 0, skipped: true)
        }

        let prompt = Self.buildPrompt(currentMemory: currentMemory, corrections: batch, maxChars: memory.maxChars)
        var distillSettings = cleanup
        // Distillation runs in the background: give it enough timeout and light reasoning even when
        // live cleanup runs with reasoning = "none" for sub-second typing.
        if let timeout = distillSettings.timeout.timeInterval, timeout < 30 {
            distillSettings.timeout = .seconds(30)
        }
        if distillSettings.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" {
            distillSettings.reasoning = "low"
        }

        lastAttemptAt = start
        do {
            let distilled = try await client.complete(prompt: prompt, settings: distillSettings)
            let lastID = pending.last?.id ?? batch.last?.id
            try store.saveDistilledMemory(distilled, lastCorrectionID: lastID, distilledCount: pending.count)
            lastErrorAt = nil
            let elapsed = Date().timeIntervalSince(start)
            log(String(format: "memory: distilled %d corrections -> %d chars in %.2f s", pending.count, distilled.count, elapsed))
            return Outcome(distilledCount: pending.count, memoryChars: distilled.count, duration: elapsed, skipped: false)
        } catch {
            lastErrorAt = Date()
            throw error
        }
    }

    /// Best-effort background catch-up: skips if nothing is pending or a recent error is cooling down.
    public func distillIfNeeded(
        store: DictationMemoryStore = .shared,
        cleanup: CleanupSettings,
        memory: MemorySettings,
        client: CleanupClient = .shared
    ) async {
        guard memory.enabled, memory.autoDistill, cleanup.enabled else { return }
        guard !store.undistilledCorrections().isEmpty else { return }
        if let lastErrorAt, Date().timeIntervalSince(lastErrorAt) < errorCooldown { return }
        do {
            _ = try await distill(store: store, cleanup: cleanup, memory: memory, client: client, force: false)
        } catch {
            log("memory: background distill deferred (\(Self.logSafeError(error)))")
        }
    }

    private static func logSafeError(_ error: Error) -> String {
        if let cleanupError = error as? CleanupError {
            if case .http(let status, _) = cleanupError { return "HTTP \(status)" }
            return cleanupError.description
        }
        if let urlError = error as? URLError { return "network error \(urlError.code.rawValue)" }
        return error.localizedDescription
    }
}
