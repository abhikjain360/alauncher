import Core
import Foundation

public enum AskError: Error, Equatable, CustomStringConvertible {
    case invalidBaseURL
    case backend(String)
    case emptyAnswer
    case cancelled
    case timedOut

    public var description: String {
        switch self {
        case .invalidBaseURL: return "ask.base_url is not a valid http(s) URL"
        case .backend(let message): return message
        case .emptyAnswer: return "no answer"
        case .cancelled: return "cancelled"
        case .timedOut: return "timed out"
        }
    }
}

enum AskRequest {
    static let maxTokens = 16_384

    static func endpoint(baseURL: String) throws -> URL {
        var base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/v1/messages"),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { throw AskError.invalidBaseURL }
        return url
    }

    static func make(settings: AskSettings, apiKey: String?, thread: [ChatMessage], question: String) throws -> URLRequest {
        guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
            throw CleanupError.missingAPIKey
        }
        var request = URLRequest(url: try endpoint(baseURL: settings.baseURL))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var body: [String: Any] = [
            "model": settings.model,
            "max_tokens": maxTokens,
            "stream": true,
            "system": settings.prompt,
            "messages": (thread + [ChatMessage(role: "user", content: question)]).map { ["role": $0.role, "content": $0.content] },
        ]
        let effort = settings.reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
        if !effort.isEmpty { body["output_config"] = ["effort": effort] }
        if settings.webSearch { body["tools"] = [["type": "web_search_20250305", "name": "web_search"]] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }
}

struct AskStreamParser {
    private(set) var answer = ""
    private(set) var toolsUsed: [String] = []
    private(set) var errorMessage: String?
    private var searchedSinceText = false

    mutating func consume(line: String) -> String? {
        guard line.hasPrefix("data:"),
              let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { return nil }
        switch event["type"] as? String {
        case "content_block_start":
            let block = event["content_block"] as? [String: Any]
            switch block?["type"] as? String {
            case "server_tool_use":
                toolsUsed.append(block?["name"] as? String ?? "server tool")
                searchedSinceText = true
            case "text":
                return append(block?["text"] as? String ?? "")
            default:
                break
            }
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            guard delta?["type"] as? String == "text_delta" else { return nil }
            return append(delta?["text"] as? String ?? "")
        case "error":
            errorMessage = (event["error"] as? [String: Any])?["message"] as? String ?? "the model API reported an error"
        default:
            break
        }
        return nil
    }

    private mutating func append(_ text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let delta = searchedSinceText && !answer.isEmpty ? "\n\n" + text : text
        searchedSinceText = false
        answer += delta
        return delta
    }
}

/// One Ask conversation, the thread shown in the TextPanel. The first question starts it;
/// follow-ups resend the thread.
@MainActor
public final class AskRunner {
    public struct Answer: Sendable {
        public var text: String
        public var toolsUsed: [String]
    }

    private let ask: AskSettings
    private let apiKey: String?
    private var thread: [ChatMessage] = []
    private var task: Task<Answer, Error>?

    public init(ask: AskSettings, apiKey: String?) {
        self.ask = ask
        self.apiKey = apiKey
    }

    /// Asks `question`, streaming answer text to `onText` on the main actor.
    public func run(_ question: String, onText: @escaping @MainActor @Sendable (String) -> Void) async throws -> Answer {
        let request = try AskRequest.make(settings: ask, apiKey: apiKey, thread: thread, question: question)
        let session = CleanupClient.shared.session
        let task = Task.detached { () async throws -> Answer in
            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                var body = Data()
                for try await byte in bytes {
                    body.append(byte)
                    if body.count > 4096 { break }
                }
                throw CleanupError.http(status: status, message: ChatCompletions.errorMessage(from: body))
            }
            var parser = AskStreamParser()
            for try await line in bytes.lines {
                if let delta = parser.consume(line: line) { await onText(delta) }
                if let message = parser.errorMessage { throw AskError.backend(ChatCompletions.redactingKeys(message)) }
            }
            return Answer(text: parser.answer, toolsUsed: parser.toolsUsed)
        }
        self.task = task
        defer { self.task = nil }
        let answer: Answer
        do {
            answer = try await task.value
        } catch is CancellationError {
            throw AskError.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AskError.cancelled
        } catch let error as URLError where error.code == .timedOut {
            throw AskError.timedOut
        }
        guard !answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AskError.emptyAnswer }
        thread += [ChatMessage(role: "user", content: question), ChatMessage(role: "assistant", content: answer.text)]
        return answer
    }

    /// Stops the running question, if any.
    public func cancel() {
        task?.cancel()
    }
}
