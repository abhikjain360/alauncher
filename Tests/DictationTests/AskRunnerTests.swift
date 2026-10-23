import Core
import Foundation
import Testing
@testable import Dictation

private let searchStream = #"""
event: message_start
data: {"type":"message_start","message":{"id":"m1","type":"message","role":"assistant","model":"deepseek-flash","content":[]}}
data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Need current facts."}}
data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Let me check."}}
data: {"type":"content_block_start","index":2,"content_block":{"type":"server_tool_use","id":"call_00","name":"web_search","input":{},"caller":{"type":"direct"}}}
data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"query\": \"latest Swift release\"}"}}
data: {"type":"content_block_start","index":3,"content_block":{"type":"web_search_tool_result","tool_use_id":"call_00","content":[{"type":"web_search_result","title":"Swift 6.4 Released","url":"https://www.swift.org/blog/swift-6.4-released/","encrypted_content":"x","page_age":null}]}}
data: {"type":"content_block_start","index":4,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":4,"delta":{"type":"text_delta","text":"Swift 6.4,"}}
data: {"type":"content_block_start","index":5,"content_block":{"type":"text","text":""}}
data: {"type":"content_block_delta","index":5,"delta":{"type":"text_delta","text":" released September 15, 2026."}}
data: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":318,"server_tool_use":{"web_search_requests":1}}}
data: {"type":"message_stop"}
"""#

@Test func streamedAnswerKeepsTextAroundASearchApart() {
    var parser = AskStreamParser()
    let deltas = searchStream.split(separator: "\n").compactMap { parser.consume(line: String($0)) }
    #expect(deltas == ["Let me check.", "\n\nSwift 6.4,", " released September 15, 2026."])
    #expect(parser.answer == "Let me check.\n\nSwift 6.4, released September 15, 2026.")
    #expect(parser.toolsUsed == ["web_search"])
    #expect(parser.errorMessage == nil)
}

@Test func streamedErrorCarriesTheMessage() {
    var parser = AskStreamParser()
    _ = parser.consume(line: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
    #expect(parser.errorMessage == "Overloaded")
}

private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
    let data = try #require(request.httpBody)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test func requestResendsTheThreadWithThePromptEffortAndWebSearch() throws {
    var settings = AskSettings()
    settings.reasoning = "max"
    let thread = [ChatMessage(role: "user", content: "first?"), ChatMessage(role: "assistant", content: "first answer")]
    let request = try AskRequest.make(settings: settings, apiKey: "key", thread: thread, question: "and then?")
    #expect(request.url?.absoluteString == "https://api.deepseek.com/anthropic/v1/messages")
    #expect(request.value(forHTTPHeaderField: "x-api-key") == "key")
    let body = try jsonBody(request)
    #expect(body["model"] as? String == "deepseek-flash")
    #expect(body["system"] as? String == settings.prompt)
    #expect(body["stream"] as? Bool == true)
    #expect(body["messages"] as? [[String: String]] == [
        ["role": "user", "content": "first?"],
        ["role": "assistant", "content": "first answer"],
        ["role": "user", "content": "and then?"],
    ])
    #expect(body["output_config"] as? [String: String] == ["effort": "max"])
    #expect(body["tools"] as? [[String: String]] == [["type": "web_search_20250305", "name": "web_search"]])

    settings.reasoning = ""
    settings.webSearch = false
    let plain = try AskRequest.make(settings: settings, apiKey: "key", thread: [], question: "q")
    let plainBody = try jsonBody(plain)
    #expect(plainBody["output_config"] == nil)
    #expect(plainBody["tools"] == nil)
}

@Test func requestNeedsAnAPIKey() {
    #expect(throws: CleanupError.missingAPIKey) {
        try AskRequest.make(settings: AskSettings(), apiKey: " ", thread: [], question: "q")
    }
}
