import Core
import Darwin
import FluidAudio
import Foundation

/// CLI subcommands for testing dictation with files. Results go to stdout, timings and errors to
/// stderr. Nothing is ever inserted.
///
/// Await `run` from top-level code or a Task; don't block the main thread on it, because Ask
/// streaming delivers text on the main queue.
public enum DictationCLI {
    public static let usage = """
        usage:
          transcribe <wav>         transcribe a file with the speech model
          cleanup <text>           run the cleanup model over text (alias: postprocess)
          ask <text>               ask the Ask backend, streaming the answer
          dictate-file <wav>       transcribe, then ask or clean up, then print
          listen-file <wav>        replay hands-free listening and print events
          teach <text>             teach a word, heard -> intended confusion, or rule: ...
          fix [--id <uuid>]        edit a dictation in nvim and learn from your fix
          history-choices [--limit n]  print recent dictations as launcher choices JSON
          distill [--force]        fold logged corrections into memory.md
          memory-path              ensure memory.md exists and print its path
        """

    /// Runs a dictation CLI subcommand. Prints results and timings; returns an exit code.
    public static func run(_ arguments: [String], config: Config) async -> Int32 {
        guard let command = arguments.first else {
            printError(usage)
            return 2
        }
        let rest = Array(arguments.dropFirst())
        let argument = rest.joined(separator: " ")
        do {
            switch command {
            case "transcribe":
                guard !argument.isEmpty else { throw CLIError.usage }
                let output = try await transcribe(path: argument, config: config)
                print(output.text)
            case "cleanup", "postprocess":
                guard !argument.isEmpty else { throw CLIError.usage }
                print(try await cleanUp(argument, config: config))
            case "ask":
                guard !argument.isEmpty else { throw CLIError.usage }
                try await ask(argument, config: config)
            case "dictate-file":
                guard !argument.isEmpty else { throw CLIError.usage }
                try await dictateFile(path: argument, config: config)
            case "listen-file":
                guard !argument.isEmpty else { throw CLIError.usage }
                try await listenFile(path: argument, config: config)
            case "teach":
                try await teach(args: rest, config: config)
            case "fix":
                try await fix(args: rest, config: config)
            case "history-choices":
                try historyChoices(args: rest, config: config)
            case "distill":
                try await distill(args: rest, config: config)
            case "memory-path":
                print(DictationMemoryStore.shared.ensureMemoryFileExists().path)
            case "-h", "--help", "help":
                print(usage)
            default:
                throw CLIError.usage
            }
            return 0
        } catch CLIError.usage {
            printError(usage)
            return 2
        } catch {
            printError("error: \(error)")
            return 1
        }
    }

    private enum CLIError: Error, CustomStringConvertible {
        case usage
        case noSuchFile(String)
        case message(String)

        var description: String {
            switch self {
            case .usage: return "usage"
            case .noSuchFile(let path): return "no such file: \(path)"
            case .message(let text): return text
            }
        }
    }

    private static func transcribe(path: String, config: Config) async throws -> Transcriber.Output {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw CLIError.noSuchFile(url.path) }
        let readStart = Date()
        let samples = try AudioConverter().resampleAudioFile(url)
        let readTime = Date().timeIntervalSince(readStart)
        let transcriber = Transcriber(model: config.dictation.model, unloadAfter: .never) { status in
            if case .downloading = status { printError("downloading speech model…") }
        }
        let output = try await transcriber.transcribe(samples)
        printError(String(
            format: "audio %.2f s (read %.3f s) · model load %.3f s · transcribe %.3f s · %d chars",
            Double(samples.count) / Transcriber.sampleRate, readTime, output.loadWait, output.transcription, output.text.count
        ))
        await transcriber.unload()
        return output
    }

    private static func cleanUp(_ text: String, config: Config) async throws -> String {
        let start = Date()
        let memoryBlock = config.dictation.memory.enabled
            ? DictationMemoryStore.shared.promptMemoryBlock(maxChars: config.dictation.memory.maxChars)
            : nil
        let cleaned = try await CleanupClient.shared.cleanUp(text, settings: config.cleanup, memory: memoryBlock)
        printError(String(format: "cleanup %.3f s (%@, reasoning %@, memory %d chars)", Date().timeIntervalSince(start), config.cleanup.model,
                          config.cleanup.reasoning.isEmpty ? "unset" : config.cleanup.reasoning, memoryBlock?.count ?? 0))
        return cleaned
    }

    private static func ask(_ question: String, config: Config) async throws {
        let start = Date()
        let runner = await AskRunner(ask: config.ask, apiKey: config.cleanup.apiKey)
        let firstText = FirstTextClock()
        let answer = try await runner.run(question) { delta in
            firstText.mark()
            FileHandle.standardOutput.write(Data(delta.utf8))
        }
        print("")
        let first = firstText.elapsed(since: start).map { String(format: "%.3f s", $0) } ?? "-"
        printError(String(format: "ask %.3f s (first text %@, %@, tools: %@)", Date().timeIntervalSince(start), first,
                          config.ask.model, answer.toolsUsed.isEmpty ? "none" : answer.toolsUsed.joined(separator: ", ")))
    }

    private static func dictateFile(path: String, config: Config) async throws {
        let output = try await transcribe(path: path, config: config)
        let settings = config.dictation
        let filtered = settings.removeFillers ? TextProcessing.removeFillers(output.text, fillers: settings.fillerWords) : output.text
        guard !TextProcessing.isBlank(filtered) else {
            printError("no speech")
            return
        }
        if config.ask.enabled, let question = TextProcessing.askQuestion(in: filtered, prefixes: config.ask.prefixes) {
            printError("ask: \(question.count) chars")
            try await ask(question, config: config)
            return
        }
        guard config.cleanup.enabled else {
            print(filtered)
            return
        }
        do {
            print(try await cleanUp(filtered, config: config))
        } catch {
            printError("cleanup failed (\(error)); raw text follows")
            print(filtered)
        }
    }

    private static func listenFile(path: String, config: Config) async throws {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw CLIError.noSuchFile(url.path) }
        let samples = try Transcriber.samples(fromFile: url)
        let transcriber = Transcriber(model: config.dictation.model, unloadAfter: .never)
        let events = HandsFreeEventCollector()
        let listener = try await HandsFreeListener.load(
            settings: config.dictation, transcriber: transcriber, onEvent: { _, event in events.append(event) }
        )
        var seen = 0
        var heardListening = false
        var heardDictation = false
        var heardNothing = false
        func report() async throws {
            for event in events.drain() {
                switch event {
                case .segmentStart(let position):
                    print(String(format: "%.3f segment start", Double(position) / Transcriber.sampleRate))
                case .segmentEnd(let position):
                    print(String(format: "%.3f segment end", Double(position) / Transcriber.sampleRate))
                case .headCheck(let position, let duration, let kind, let transcript, _):
                    print(String(format: "%.3f head %@ %.3f s: %@", Double(position) / Transcriber.sampleRate, kind.rawValue, duration, transcript))
                case .listeningStart(let position):
                    heardListening = true
                    print(String(format: "%.3f listening start", Double(position) / Transcriber.sampleRate))
                case .level:
                    break
                case .dictationEnd(let audio, let position):
                    heardDictation = true
                    let output = try await transcriber.transcribe(audio)
                    let wakeText = HandsFreePhrases.afterWakePhrase(in: output.text, wakePhrases: config.dictation.handsFree.wakePhrases) ?? output.text
                    let stripped = HandsFreePhrases.strippingSendPhrase(from: wakeText, sendPhrases: config.dictation.handsFree.sendPhrases)
                    print(String(format: "%.3f dictation end send=%@: %@", Double(position) / Transcriber.sampleRate, stripped.sendIt ? "true" : "false", output.text))
                    await listener.openFollowUp()
                case .nothingHeard(let position):
                    heardNothing = true
                    print(String(format: "%.3f nothing heard", Double(position) / Transcriber.sampleRate))
                case .dropped:
                    print("dropped")
                case .failed:
                    print("voice detector failed")
                case .sendPhrase(let position):
                    print(String(format: "%.3f send phrase", Double(position) / Transcriber.sampleRate))
                case .offPhrase(let position):
                    print(String(format: "%.3f off phrase", Double(position) / Transcriber.sampleRate))
                }
            }
        }
        while seen < samples.count {
            let end = min(samples.count, seen + VadManager.chunkSize)
            await listener.feed(Array(samples[seen..<end]))
            seen = end
            try await report()
        }
        await listener.finish()
        try await report()
        if heardListening, !heardDictation, !heardNothing {
            print(String(format: "%.3f nothing heard", Double(samples.count) / Transcriber.sampleRate))
        }
        await transcriber.unload()
    }

    // MARK: - Dictation learning (teach / fix / history-choices / distill)

    private static func teach(args: [String], config: Config) async throws {
        var background = false
        var noDistill = false
        var words: [String] = []
        for arg in args {
            switch arg {
            case "--bg": background = true
            case "--no-distill": noDistill = true
            default: words.append(arg)
            }
        }
        let raw = words.joined(separator: " ")
        guard let entry = DictationMemory.parseTeachInput(raw) else {
            throw CLIError.message("use: teach <word>, teach <heard> -> <intended>, or teach rule: <rule>")
        }
        try DictationMemoryStore.shared.record(entry.correction, limit: config.dictation.memory.correctionsLimit)
        if !noDistill, config.dictation.memory.enabled, config.dictation.memory.autoDistill, config.cleanup.enabled {
            if background {
                spawnBackgroundDistill()
            } else {
                do {
                    _ = try await MemoryDistiller.shared.distill(
                        store: .shared, cleanup: config.cleanup, memory: config.dictation.memory, force: false
                    )
                } catch {
                    printError("saved locally; distill deferred (\(error))")
                }
            }
        }
        print(entry.confirmation)
    }

    private static func fix(args: [String], config: Config) async throws {
        var targetID: UUID?
        var indexFromNewest = 1
        var copyToClipboard = true
        var noDistill = false
        var backgroundDistill = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--id":
                i += 1
                guard i < args.count, let parsed = UUID(uuidString: args[i]) else {
                    throw CLIError.message("invalid --id UUID")
                }
                targetID = parsed
            case "--index":
                i += 1
                guard i < args.count, let parsed = Int(args[i]), parsed >= 1 else {
                    throw CLIError.message("invalid --index (must be >= 1)")
                }
                indexFromNewest = parsed
            case "--no-copy":
                copyToClipboard = false
            case "--no-distill":
                noDistill = true
            case "--bg-distill":
                backgroundDistill = true
            default:
                if targetID == nil, let parsed = UUID(uuidString: args[i]) {
                    targetID = parsed
                } else {
                    throw CLIError.usage
                }
            }
            i += 1
        }

        let history = DictationHistory(limit: max(config.dictation.historyLimit, 1))
        let candidates = history.records.filter { !TextProcessing.isBlank(DictationMemory.editableText(for: $0)) }
        let record: DictationRecord
        if let targetID {
            guard let match = candidates.last(where: { $0.id == targetID }) else {
                throw CLIError.message("dictation not found in history")
            }
            record = match
        } else {
            guard candidates.count >= indexFromNewest else {
                throw CLIError.message("no dictation in history to fix")
            }
            record = candidates[candidates.count - indexFromNewest]
        }

        let original = DictationMemory.editableText(for: record)
        let buffer = DictationMemory.renderFixBuffer(for: record)
        Paths.ensure(Paths.cacheDirectory)
        let tempFile = Paths.cacheDirectory.appendingPathComponent("fix-\(UUID().uuidString).txt")
        try Data(buffer.utf8).write(to: tempFile, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempFile.path)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let exitStatus = try launchEditor(for: tempFile, extraPath: config.launcher.extraPath)
        guard exitStatus == 0 else {
            printError("editor exited with status \(exitStatus); cancelled")
            return
        }

        let editedContents = (try? String(contentsOf: tempFile, encoding: .utf8)) ?? ""
        switch DictationMemory.parseFixBuffer(editedContents, originalText: original) {
        case .cancelled:
            printError("no changes; cancelled")
        case .edited(let correctedText, let note):
            let correction = DictationCorrection(
                kind: .fix,
                dictationID: record.id,
                rawText: record.rawText,
                cleanedText: record.cleanedText,
                correctedText: correctedText,
                targetBundleID: record.targetBundleID,
                note: note
            )
            try DictationMemoryStore.shared.record(correction, limit: config.dictation.memory.correctionsLimit)
            if copyToClipboard, !correctedText.isEmpty {
                copyTextToClipboard(correctedText)
            }
            if !noDistill, config.dictation.memory.enabled, config.dictation.memory.autoDistill, config.cleanup.enabled {
                if backgroundDistill {
                    spawnBackgroundDistill()
                } else {
                    do {
                        _ = try await MemoryDistiller.shared.distill(
                            store: .shared, cleanup: config.cleanup, memory: config.dictation.memory, force: false
                        )
                    } catch {
                        printError("correction saved; distill deferred (\(error))")
                    }
                }
            }
            print("Saved correction")
        }
    }

    private static func historyChoices(args: [String], config: Config) throws {
        var limit = 20
        var i = 0
        while i < args.count {
            if args[i] == "--limit", i + 1 < args.count, let parsed = Int(args[i + 1]), parsed > 0 {
                limit = parsed
                i += 2
            } else {
                throw CLIError.usage
            }
        }
        let history = DictationHistory(limit: max(config.dictation.historyLimit, limit))
        let recent = Array(
            history.records
                .filter { !TextProcessing.isBlank(DictationMemory.editableText(for: $0)) }
                .suffix(limit)
                .reversed()
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"

        let items: [[String: String]] = recent.map { record in
            let text = DictationCorrection.singleLine(DictationMemory.editableText(for: record))
            let title = text.count > 90 ? String(text.prefix(89)) + "…" : text
            var subParts = [formatter.string(from: record.date)]
            if let app = DictationMemory.friendlyAppContext(bundleID: record.targetBundleID) {
                subParts.append(app)
            }
            let rawLine = DictationCorrection.singleLine(record.rawText)
            if !rawLine.isEmpty, rawLine != text {
                let preview = rawLine.count > 60 ? String(rawLine.prefix(59)) + "…" : rawLine
                subParts.append("ASR: \(preview)")
            }
            return [
                "title": title,
                "subtitle": subParts.joined(separator: " · "),
                "value": record.id.uuidString,
            ]
        }

        let payload: [String: Any] = [
            "id": "dictation",
            "placeholder": items.isEmpty ? "No dictations in history yet" : "Pick a dictation to fix in nvim",
            "items": items,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    private static func distill(args: [String], config: Config) async throws {
        signal(SIGHUP, SIG_IGN)
        let force = args.contains("--force")
        guard config.cleanup.enabled else {
            throw CLIError.message("cleanup is disabled in config.toml")
        }
        let outcome = try await MemoryDistiller.shared.distill(
            store: .shared, cleanup: config.cleanup, memory: config.dictation.memory, force: force
        )
        if outcome.skipped {
            print("Memory already up to date (\(outcome.memoryChars) chars)")
        } else {
            print(String(format: "Distilled %d corrections (%d chars in %.1f s)", outcome.distilledCount, outcome.memoryChars, outcome.duration))
        }
    }

    private static func launchEditor(for file: URL, extraPath: [String]) throws -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let editorSpec = [env["ALAUNCHER_EDITOR"], env["VISUAL"], env["EDITOR"], "nvim"]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "nvim"
        let parts = editorSpec.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let program = parts.first else {
            throw CLIError.message("no editor configured")
        }
        let resolved = resolveExecutable(program, extraPath: extraPath) ?? program
        let baseName = URL(fileURLWithPath: resolved).lastPathComponent.lowercased()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved)
        var arguments = Array(parts.dropFirst())
        if baseName == "nvim" || baseName == "vim" {
            arguments += ["+1", "-c", "setlocal wrap linebreak"]
        }
        arguments.append(file.path)
        process.arguments = arguments

        var childEnv = env
        let mergedPath = buildSearchPath(extraPath: extraPath, existing: env["PATH"])
        childEnv["PATH"] = mergedPath
        if childEnv["LANG"] == nil { childEnv["LANG"] = "en_US.UTF-8" }
        process.environment = childEnv

        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private static func resolveExecutable(_ name: String, extraPath: [String]) -> String? {
        if name.contains("/") {
            let expanded = (name as NSString).expandingTildeInPath
            return FileManager.default.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        let search = buildSearchPath(extraPath: extraPath, existing: ProcessInfo.processInfo.environment["PATH"])
        for dir in search.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func buildSearchPath(extraPath: [String], existing: String?) -> String {
        let user = NSUserName()
        var dirs: [String] = []
        let candidates = extraPath + (existing?.split(separator: ":").map(String.init) ?? []) + ["/usr/bin", "/bin"]
        for raw in candidates {
            let expanded = (raw.replacingOccurrences(of: "$USER", with: user) as NSString).expandingTildeInPath
            if !expanded.isEmpty, !dirs.contains(expanded) { dirs.append(expanded) }
        }
        return dirs.joined(separator: ":")
    }

    private static func copyTextToClipboard(_ text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        var env = ProcessInfo.processInfo.environment
        env["LANG"] = "en_US.UTF-8"
        process.environment = env
        let pipe = Pipe()
        process.standardInput = pipe
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        do {
            try process.run()
            pipe.fileHandleForWriting.write(Data(text.utf8))
            try? pipe.fileHandleForWriting.close()
            process.waitUntilExit()
        } catch {
            // Non-fatal: correction is already saved.
        }
    }

    private static func spawnBackgroundDistill() {
        let executable = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = [executable, "distill"]
        process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        try? process.run()
    }

    static func printError(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

/// Records when the first streamed text arrived.
private final class FirstTextClock: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Date?

    func mark() {
        lock.lock()
        if first == nil { first = Date() }
        lock.unlock()
    }

    func elapsed(since start: Date) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return first.map { $0.timeIntervalSince(start) }
    }
}

private final class HandsFreeEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [HandsFreeListenerEvent] = []

    func append(_ event: HandsFreeListenerEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func drain() -> [HandsFreeListenerEvent] {
        lock.lock()
        defer { lock.unlock() }
        let result = events
        events.removeAll(keepingCapacity: true)
        return result
    }
}
