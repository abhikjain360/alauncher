import Core
import Foundation
import Testing
@testable import Dictation

private func makeTempMemoryStore(limit: Int = 500) throws -> (DictationMemoryStore, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("alauncher-memory-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = DictationMemoryStore(
        memoryFile: dir.appendingPathComponent("memory.md"),
        correctionsFile: dir.appendingPathComponent("corrections.jsonl"),
        stateFile: dir.appendingPathComponent("memory-state.json"),
        correctionsLimit: limit
    )
    return (store, dir)
}

// MARK: - Teach parsing

@Test func parseTeachInputHandlesTermsConfusionsAndRules() {
    #expect(DictationMemory.parseTeachInput("zmx") == .term("zmx"))
    #expect(DictationMemory.parseTeachInput("  nix-darwin  ") == .term("nix-darwin"))
    #expect(DictationMemory.parseTeachInput("cowhere -> Cohere") == .confusion(heard: "cowhere", intended: "Cohere"))
    #expect(DictationMemory.parseTeachInput("zeelij → zellij") == .confusion(heard: "zeelij", intended: "zellij"))
    #expect(DictationMemory.parseTeachInput("cube ctl => kubectl") == .confusion(heard: "cube ctl", intended: "kubectl"))
    #expect(DictationMemory.parseTeachInput("rule: keep zmx lowercase") == .rule("keep zmx lowercase"))
    #expect(DictationMemory.parseTeachInput("NOTE: use digits for versions") == .rule("use digits for versions"))
    #expect(DictationMemory.parseTeachInput("!don't expand CLI flags") == .rule("don't expand CLI flags"))
    #expect(DictationMemory.parseTeachInput("   ") == nil)
    #expect(DictationMemory.parseTeachInput("-> Cohere") == nil)
    #expect(DictationMemory.parseTeachInput("cowhere ->   ") == nil)
    #expect(DictationMemory.parseTeachInput("rule:  ") == nil)
    #expect(DictationMemory.parseTeachInput("!") == nil)
}

// MARK: - Fix buffer rendering & parsing

@Test func fixBufferRendersMetadataAndParsesEditsAndNotes() {
    let record = DictationRecord(
        mode: .cleanup,
        rawText: "run cowhere\non net cup",
        filteredText: "run cowhere\non net cup",
        cleanedText: "Run cowhere on net cup.",
        targetBundleID: "dev.zellij.Zellij",
        handsFree: true,
        outcome: .inserted
    )
    let buffer = DictationMemory.renderFixBuffer(for: record)
    #expect(buffer.hasPrefix("Run cowhere on net cup.\n\n# Fix the dictation above"))
    #expect(buffer.contains("# Raw ASR: run cowhere ↵ on net cup"))
    #expect(buffer.contains("# App:     terminal (Zellij)"))
    #expect(buffer.contains("# Mode:    hands-free (cleanup)"))

    // Unchanged buffer cancels cleanly.
    #expect(DictationMemory.parseFixBuffer(buffer, originalText: "Run cowhere on net cup.") == .cancelled)

    // Edited text + note parses cleanly and ignores comments.
    let editedBuffer = """
        Run Cohere on netcup.
        !note: always write netcup as one lowercase word
        # comment line
        """
    #expect(
        DictationMemory.parseFixBuffer(editedBuffer, originalText: "Run cowhere on net cup.")
            == .edited(correctedText: "Run Cohere on netcup.", note: "always write netcup as one lowercase word")
    )

    // Only a !note without changing text still records the rule.
    let noteOnlyBuffer = """
        Run cowhere on net cup.
        !note: prefer lowercase commands
        """
    #expect(
        DictationMemory.parseFixBuffer(noteOnlyBuffer, originalText: "Run cowhere on net cup.")
            == .edited(correctedText: "Run cowhere on net cup.", note: "prefer lowercase commands")
    )

    // Deleting everything cancels cleanly.
    #expect(DictationMemory.parseFixBuffer("# only comments\n\n", originalText: "Run cowhere on net cup.") == .cancelled)
}

@Test func editableTextSkipsAskAnswers() {
    let record = DictationRecord(
        mode: .ask,
        rawText: "my lord what is zmx",
        filteredText: "my lord what is zmx",
        cleanedText: nil,
        answer: "zmx is a session tool.",
        outcome: .shownInPanel
    )
    #expect(DictationMemory.editableText(for: record) == "my lord what is zmx")
}

@Test func friendlyAppContextMapsKnownAndUnknownBundleIDs() {
    #expect(DictationMemory.friendlyAppContext(bundleID: "dev.zellij.Zellij") == "terminal (Zellij)")
    #expect(DictationMemory.friendlyAppContext(bundleID: "net.imput.helium") == "browser (Helium)")
    #expect(DictationMemory.friendlyAppContext(bundleID: "com.tinyspeck.slackmacgap") == "chat (Slack)")
    #expect(DictationMemory.friendlyAppContext(bundleID: "com.example.Linear") == "Linear")
    #expect(DictationMemory.friendlyAppContext(bundleID: nil) == nil)
    #expect(DictationMemory.friendlyAppContext(bundleID: "  ") == nil)
}

// MARK: - Store & pending tail

@Test func storeExposesPendingCorrectionsImmediatelyAndClearsAfterDistill() throws {
    let (store, dir) = try makeTempMemoryStore(limit: 3)
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(store.promptMemoryBlock() == nil)

    let first = DictationCorrection(kind: .term, correctedText: "zmx")
    let second = DictationCorrection(kind: .confusion, rawText: "cowhere", correctedText: "Cohere")
    try store.record(first)
    try store.record(second)

    #expect(store.undistilledCorrections().count == 2)
    let immediateBlock = try #require(store.promptMemoryBlock())
    #expect(immediateBlock.contains("Vocabulary: zmx"))
    #expect(immediateBlock.contains("\"cowhere\" -> Cohere"))

    try store.saveDistilledMemory(
        "## Vocabulary\n- zmx, Cohere\n\n## ASR Confusions\n- \"cowhere\" -> Cohere",
        lastCorrectionID: second.id,
        distilledCount: 2
    )
    #expect(store.undistilledCorrections().isEmpty)
    let afterDistill = try #require(store.promptMemoryBlock())
    #expect(afterDistill.contains("## Vocabulary"))
    #expect(!afterDistill.contains("## Recent Corrections"))

    // Recording past limit trims oldest entries cleanly.
    let third = DictationCorrection(kind: .term, correctedText: "netcup")
    let fourth = DictationCorrection(kind: .term, correctedText: "Sofle")
    try store.record(third)
    try store.record(fourth)
    #expect(store.readCorrections().map(\.correctedText) == ["Cohere", "netcup", "Sofle"])
    #expect(store.undistilledCorrections().map(\.correctedText) == ["netcup", "Sofle"])
}

// MARK: - Distiller with stub HTTP client

private final class DistillerStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responses: [String: (Int, Data)] = [:]
    nonisolated(unsafe) private static var capturedBodies: [String: String] = [:]

    static func register(content: String) -> String {
        let host = "distill-\(UUID().uuidString.lowercased()).test"
        let json = try! JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["role": "assistant", "content": content]]],
        ])
        lock.lock()
        responses[host] = (200, json)
        lock.unlock()
        return "https://\(host)"
    }

    static func capturedBody(forBaseURL baseURL: String) -> String? {
        guard let host = URL(string: baseURL)?.host else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return capturedBodies[host]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { bodyData.append(buffer, count: read) } else { break }
            }
            stream.close()
        }
        let host = request.url?.host ?? ""
        Self.lock.lock()
        Self.capturedBodies[host] = String(decoding: bodyData, as: UTF8.self)
        let canned = Self.responses[host]
        Self.lock.unlock()
        let (status, data) = canned ?? (404, Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func distillerMergesPendingCorrectionsAndUpgradesReasoningNoneToLow() async throws {
    let (store, dir) = try makeTempMemoryStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    try store.record(DictationCorrection(kind: .confusion, rawText: "cowhere", correctedText: "Cohere"))
    try store.record(DictationCorrection(kind: .term, correctedText: "zmx"))

    let baseURL = DistillerStubURLProtocol.register(content: "## Vocabulary\n- zmx, Cohere\n\n## ASR Confusions\n- \"cowhere\" -> Cohere")
    let sessionConfig = URLSessionConfiguration.ephemeral
    sessionConfig.protocolClasses = [DistillerStubURLProtocol.self]
    let client = CleanupClient(configuration: sessionConfig)

    var cleanup = CleanupSettings()
    cleanup.baseURL = baseURL
    cleanup.apiKey = "sk-test-key"
    cleanup.reasoning = "none"
    cleanup.timeout = .seconds(12)

    let distiller = MemoryDistiller()
    let outcome = try await distiller.distill(store: store, cleanup: cleanup, memory: MemorySettings(), client: client)

    #expect(!outcome.skipped)
    #expect(outcome.distilledCount == 2)
    #expect(store.undistilledCorrections().isEmpty)
    #expect(store.readMemory().contains("\"cowhere\" -> Cohere"))

    let sent = try #require(DistillerStubURLProtocol.capturedBody(forBaseURL: baseURL))
    #expect(sent.contains("\"reasoning_effort\":\"low\""))
    #expect(sent.contains("cowhere"))

    // Second run with nothing pending skips cleanly.
    let second = try await distiller.distill(store: store, cleanup: cleanup, memory: MemorySettings(), client: client)
    #expect(second.skipped)
}
