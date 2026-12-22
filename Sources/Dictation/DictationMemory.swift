import Core
import Foundation

/// One user-taught correction, vocabulary term, ASR confusion, or style rule.
public struct DictationCorrection: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Edited an actual dictation (`rawText` / `cleanedText` → `correctedText`).
        case fix
        /// Taught a vocabulary word or proper noun (`correctedText`).
        case term
        /// Taught an explicit mishearing (`rawText` → `correctedText`).
        case confusion
        /// Taught a formatting or style rule (`note`).
        case rule
    }

    public var id: UUID
    public var date: Date
    public var kind: Kind
    public var dictationID: UUID?
    public var rawText: String?
    public var cleanedText: String?
    public var correctedText: String?
    public var targetBundleID: String?
    public var note: String?

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        kind: Kind,
        dictationID: UUID? = nil,
        rawText: String? = nil,
        cleanedText: String? = nil,
        correctedText: String? = nil,
        targetBundleID: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.date = date
        self.kind = kind
        self.dictationID = dictationID
        self.rawText = rawText
        self.cleanedText = cleanedText
        self.correctedText = correctedText
        self.targetBundleID = targetBundleID
        self.note = note
    }

    /// Compact one-line summary for prompt tails and distillation input.
    public var promptLine: String {
        switch kind {
        case .term:
            let term = (correctedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "- Vocabulary: \(term)"
        case .confusion:
            let heard = Self.singleLine(rawText ?? "")
            let intended = Self.singleLine(correctedText ?? "")
            return "- ASR confusion: \"\(heard)\" -> \(intended)"
        case .rule:
            let rule = Self.singleLine(note ?? correctedText ?? "")
            return "- Style rule: \(rule)"
        case .fix:
            var parts: [String] = []
            if let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                parts.append("ASR \"\(Self.singleLine(raw))\"")
            }
            if let cleaned = cleanedText?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty, cleaned != rawText {
                parts.append("cleaned \"\(Self.singleLine(cleaned))\"")
            }
            let corrected = Self.singleLine(correctedText ?? "")
            var line = "- Fix: " + (parts.isEmpty ? "" : parts.joined(separator: ", ") + " -> ") + "\"\(corrected)\""
            if let app = DictationMemory.friendlyAppContext(bundleID: targetBundleID) {
                line += " [app: \(app)]"
            }
            if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                line += " (note: \(Self.singleLine(note)))"
            }
            return line
        }
    }

    static func singleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Tracks which corrections have already been folded into `memory.md`.
public struct DictationMemoryState: Codable, Equatable, Sendable {
    public var lastDistilledCorrectionID: UUID?
    public var lastDistilledAt: Date?
    public var distilledCount: Int

    public init(lastDistilledCorrectionID: UUID? = nil, lastDistilledAt: Date? = nil, distilledCount: Int = 0) {
        self.lastDistilledCorrectionID = lastDistilledCorrectionID
        self.lastDistilledAt = lastDistilledAt
        self.distilledCount = distilledCount
    }
}

/// Parsed input from `alauncher teach <text>`.
public enum TeachEntry: Equatable, Sendable {
    case term(String)
    case confusion(heard: String, intended: String)
    case rule(String)

    public var correction: DictationCorrection {
        switch self {
        case .term(let term):
            return DictationCorrection(kind: .term, correctedText: term)
        case .confusion(let heard, let intended):
            return DictationCorrection(kind: .confusion, rawText: heard, correctedText: intended)
        case .rule(let note):
            return DictationCorrection(kind: .rule, note: note)
        }
    }

    public var confirmation: String {
        switch self {
        case .term(let term):
            return "Learned word: \(term)"
        case .confusion(let heard, let intended):
            return "Learned: \(heard) -> \(intended)"
        case .rule(let note):
            return "Learned rule: \(note)"
        }
    }
}

/// Result of editing a dictation in `$EDITOR` (`nvim`).
public enum FixBufferResult: Equatable, Sendable {
    case cancelled
    case edited(correctedText: String, note: String?)
}

/// Pure helpers for parsing `teach`, formatting/parsing `fix` editor buffers, and app context labels.
public enum DictationMemory {
    /// Parses `teach` input:
    /// - `"cowhere -> Cohere"`, `"cowhere → Cohere"`, `"cowhere => Cohere"` → `.confusion`
    /// - `"rule: ..."`, `"note: ..."`, `"!..."` → `.rule`
    /// - `"zmx"` → `.term`
    public static func parseTeachInput(_ raw: String) -> TeachEntry? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("rule:") {
            let body = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            return body.isEmpty ? nil : .rule(body)
        }
        if lower.hasPrefix("note:") {
            let body = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
            return body.isEmpty ? nil : .rule(body)
        }
        if trimmed.hasPrefix("!") {
            let body = trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            return body.isEmpty ? nil : .rule(body)
        }

        for separator in ["->", "→", "=>"] {
            if let range = trimmed.range(of: separator) {
                let heard = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                let intended = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !heard.isEmpty, !intended.isEmpty else { return nil }
                return .confusion(heard: heard, intended: intended)
            }
        }

        return .term(trimmed)
    }

    /// The dictated text to pre-fill in the `fix` editor (never an Ask answer).
    public static func editableText(for record: DictationRecord) -> String {
        if let cleaned = record.cleanedText, !cleaned.isEmpty { return cleaned }
        return record.filteredText.isEmpty ? record.rawText : record.filteredText
    }

    /// Builds a git-commit-style text buffer for editing a dictation in `nvim`.
    public static func renderFixBuffer(for record: DictationRecord) -> String {
        let editable = editableText(for: record)
        var lines = [
            editable,
            "",
            "# Fix the dictation above, then save and quit (:wq) to teach alauncher.",
            "# Quit without changes (:q!) or delete all text to cancel.",
            "# Lines starting with '#' are ignored.",
            "# Optional: add a '!note: ...' line to teach a general rule (e.g. !note: keep zmx lowercase).",
            "#",
            "# Raw ASR: \(DictationCorrection.singleLine(record.rawText))",
        ]
        if let cleaned = record.cleanedText, !cleaned.isEmpty, cleaned != record.rawText {
            lines.append("# Cleaned: \(DictationCorrection.singleLine(cleaned))")
        }
        if let app = friendlyAppContext(bundleID: record.targetBundleID) {
            lines.append("# App:     \(app)")
        } else if let bundle = record.targetBundleID, !bundle.isEmpty {
            lines.append("# App:     \(bundle)")
        }
        let trigger = record.handsFree == true ? "hands-free" : "push-to-talk"
        lines.append("# Mode:    \(trigger) (\(record.mode.rawValue))")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Parses the saved `fix` buffer back into a correction, or `.cancelled` when unchanged/empty.
    public static func parseFixBuffer(_ contents: String, originalText: String) -> FixBufferResult {
        var textLines: [String] = []
        var notes: [String] = []

        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") { continue }
            if trimmed.lowercased().hasPrefix("!note:") {
                let body = trimmed.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { notes.append(body) }
                continue
            }
            textLines.append(String(line))
        }

        let edited = textLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let original = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = notes.isEmpty ? nil : notes.joined(separator: "; ")

        if edited.isEmpty && note == nil { return .cancelled }
        if edited == original && note == nil { return .cancelled }
        return .edited(correctedText: edited.isEmpty ? original : edited, note: note)
    }

    /// Maps a macOS bundle ID to a concise, privacy-safe app context label for `[cleanup]`.
    public static func friendlyAppContext(bundleID: String?) -> String? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let known: [String: String] = [
            "dev.zellij.Zellij": "terminal (Zellij)",
            "org.zellij-org.zellij": "terminal (Zellij)",
            "com.mitchellh.ghostty": "terminal (Ghostty)",
            "com.apple.Terminal": "terminal (Terminal)",
            "com.googlecode.iterm2": "terminal (iTerm2)",
            "net.kovidgoyal.kitty": "terminal (Kitty)",
            "org.alacritty": "terminal (Alacritty)",
            "com.github.wez.wezterm": "terminal (WezTerm)",
            "com.microsoft.VSCode": "code editor (VS Code)",
            "com.todesktop.230313mzl4w4u92": "code editor (Cursor)",
            "dev.zed.Zed": "code editor (Zed)",
            "com.apple.dt.Xcode": "code editor (Xcode)",
            "net.imput.helium": "browser (Helium)",
            "com.google.Chrome": "browser (Chrome)",
            "com.apple.Safari": "browser (Safari)",
            "org.mozilla.firefox": "browser (Firefox)",
            "company.thebrowser.Browser": "browser (Arc)",
            "com.tinyspeck.slackmacgap": "chat (Slack)",
            "com.hnc.Discord": "chat (Discord)",
            "com.apple.MobileSMS": "chat (Messages)",
            "ru.keepcoder.Telegram": "chat (Telegram)",
            "net.whatsapp.WhatsApp": "chat (WhatsApp)",
            "com.apple.mail": "email (Mail)",
            "com.apple.Notes": "notes (Notes)",
            "md.obsidian": "notes (Obsidian)",
            "notion.id": "notes (Notion)",
        ]
        if let label = known[raw] { return label }
        let tail = raw.split(separator: ".").last.map(String.init) ?? raw
        return tail.isEmpty ? nil : tail
    }
}

/// Manages `memory.md`, `corrections.jsonl`, and `memory-state.json` under Application Support.
///
/// Uses lightweight file mtime checks so live dictation picks up edits from `teach`, `fix`, `nvim`,
/// or `distill` immediately without restarting the app.
public final class DictationMemoryStore: @unchecked Sendable {
    public static let shared = DictationMemoryStore()

    public static let starterTemplate = """
        ## Vocabulary
        - (Add names, tools, projects, or jargon via `teach <word>` or edit here.)

        ## ASR Confusions
        - (Add recurring mishearings via `teach heard -> intended`, or fix a dictation with `fix`.)

        ## Style & Habits
        - (Formatting and phrasing habits learned from your edits appear here.)
        """

    public let memoryFile: URL
    public let correctionsFile: URL
    public let stateFile: URL

    private let lock = NSLock()
    private var correctionsLimit: Int
    private var cachedStamp: FileStamp?
    private var cachedPromptBlock: String?

    private struct FileStamp: Equatable {
        var memory: Date?
        var corrections: Date?
        var state: Date?
        var maxChars: Int
        var maxPendingTail: Int
    }

    public init(
        memoryFile: URL = Paths.memoryFile,
        correctionsFile: URL = Paths.correctionsFile,
        stateFile: URL = Paths.memoryStateFile,
        correctionsLimit: Int = MemorySettings().correctionsLimit
    ) {
        self.memoryFile = memoryFile
        self.correctionsFile = correctionsFile
        self.stateFile = stateFile
        self.correctionsLimit = max(0, correctionsLimit)
    }

    public func update(correctionsLimit: Int) {
        lock.lock()
        self.correctionsLimit = max(0, correctionsLimit)
        lock.unlock()
    }

    @discardableResult
    public func ensureMemoryFileExists(seed: String = DictationMemoryStore.starterTemplate) -> URL {
        lock.lock()
        defer { lock.unlock() }
        if !FileManager.default.fileExists(atPath: memoryFile.path) {
            try? writePrivate(Data((seed.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").utf8), to: memoryFile)
            cachedStamp = nil
        }
        return memoryFile
    }

    public func readMemory() -> String {
        lock.lock()
        defer { lock.unlock() }
        return readMemoryLocked()
    }

    public func readCorrections() -> [DictationCorrection] {
        lock.lock()
        defer { lock.unlock() }
        return readCorrectionsLocked()
    }

    public func readState() -> DictationMemoryState {
        lock.lock()
        defer { lock.unlock() }
        return readStateLocked()
    }

    public func undistilledCorrections() -> [DictationCorrection] {
        lock.lock()
        defer { lock.unlock() }
        return undistilledCorrectionsLocked(corrections: readCorrectionsLocked(), state: readStateLocked())
    }

    /// Appends one correction to `corrections.jsonl`, trimming oldest entries beyond `correctionsLimit`.
    public func record(_ correction: DictationCorrection, limit: Int? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        let cap = max(0, limit ?? correctionsLimit)
        guard cap > 0 else { return }
        var all = readCorrectionsLocked()
        all.append(correction)
        if all.count > cap {
            all.removeFirst(all.count - cap)
        }
        var data = Data()
        for entry in all {
            if let line = Self.encodeLine(entry) { data.append(line) }
        }
        try writePrivate(data, to: correctionsFile)
        cachedStamp = nil
    }

    /// Saves a newly distilled `memory.md` and advances `memory-state.json`.
    public func saveDistilledMemory(_ markdown: String, lastCorrectionID: UUID?, distilledCount: Int, at date: Date = Date()) throws {
        lock.lock()
        defer { lock.unlock() }
        let cleaned = markdown.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        try writePrivate(Data(cleaned.utf8), to: memoryFile)
        var state = readStateLocked()
        if let lastCorrectionID { state.lastDistilledCorrectionID = lastCorrectionID }
        state.lastDistilledAt = date
        state.distilledCount += max(0, distilledCount)
        let stateData = try Self.encoder().encode(state)
        try writePrivate(stateData, to: stateFile)
        cachedStamp = nil
    }

    /// Returns the combined personal memory block (`memory.md` + up to `maxPendingTail` recent
    /// undistilled corrections so new corrections take effect immediately even before distillation).
    public func promptMemoryBlock(maxChars: Int = MemorySettings().maxChars, maxPendingTail: Int = 10) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let stamp = FileStamp(
            memory: modificationDate(memoryFile),
            corrections: modificationDate(correctionsFile),
            state: modificationDate(stateFile),
            maxChars: maxChars,
            maxPendingTail: maxPendingTail
        )
        if stamp == cachedStamp { return cachedPromptBlock }

        let base = readMemoryLocked().trimmingCharacters(in: .whitespacesAndNewlines)
        let pending = Array(undistilledCorrectionsLocked(corrections: readCorrectionsLocked(), state: readStateLocked()).suffix(max(0, maxPendingTail)))

        var sections: [String] = []
        if !base.isEmpty {
            sections.append(Self.truncate(base, to: maxChars))
        }
        if !pending.isEmpty {
            let tail = pending.map(\.promptLine).joined(separator: "\n")
            sections.append("## Recent Corrections\n" + Self.truncate(tail, to: 1200))
        }

        let combined = sections.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let result = combined.isEmpty ? nil : combined
        cachedStamp = stamp
        cachedPromptBlock = result
        return result
    }

    // MARK: - Locked helpers

    private func readMemoryLocked() -> String {
        (try? String(contentsOf: memoryFile, encoding: .utf8)) ?? ""
    }

    private func readCorrectionsLocked() -> [DictationCorrection] {
        guard let data = try? Data(contentsOf: correctionsFile) else { return [] }
        let decoder = Self.decoder()
        var entries: [DictationCorrection] = []
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            if let entry = try? decoder.decode(DictationCorrection.self, from: Data(line)) {
                entries.append(entry)
            }
        }
        return entries
    }

    private func readStateLocked() -> DictationMemoryState {
        guard let data = try? Data(contentsOf: stateFile),
              let state = try? Self.decoder().decode(DictationMemoryState.self, from: data) else {
            return DictationMemoryState()
        }
        return state
    }

    private func undistilledCorrectionsLocked(corrections: [DictationCorrection], state: DictationMemoryState) -> [DictationCorrection] {
        guard !corrections.isEmpty else { return [] }
        guard let lastID = state.lastDistilledCorrectionID else {
            if let lastAt = state.lastDistilledAt {
                return corrections.filter { $0.date > lastAt }
            }
            return corrections
        }
        if let index = corrections.lastIndex(where: { $0.id == lastID }) {
            let next = corrections.index(after: index)
            return next < corrections.endIndex ? Array(corrections[next...]) : []
        }
        // The last distilled ID rolled off after correctionsLimit trimming: fall back to timestamp.
        if let lastAt = state.lastDistilledAt {
            return corrections.filter { $0.date > lastAt }
        }
        return corrections
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
        Paths.ensure(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func truncate(_ text: String, to limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        let prefix = text.prefix(limit)
        if let newline = prefix.lastIndex(of: "\n"), newline > prefix.startIndex {
            return String(prefix[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(prefix).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func encodeLine(_ correction: DictationCorrection) -> Data? {
        guard var line = try? encoder().encode(correction) else { return nil }
        line.append(UInt8(ascii: "\n"))
        return line
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
