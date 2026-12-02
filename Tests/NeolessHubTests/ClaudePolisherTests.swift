import Foundation
import NeolessCloud
import NeolessCore
import Testing
@testable import NeolessHubKit

/// Answers every request with one canned reply (the Anthropic host is fixed, so this suite runs serialized).
final class ClaudeStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = Data()
    nonisolated(unsafe) static var seen: [URLRequest] = []
    nonisolated(unsafe) static var seenBodies: [Data] = []
    nonisolated(unsafe) static var delay: TimeInterval = 0

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ClaudeStub.self]
        return URLSession(configuration: c)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request)
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            Self.seenBodies.append(data)
        } else {
            Self.seenBodies.append(request.httpBody ?? Data())
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
        let body = Self.body
        let answer = { [weak self] in
            guard let self else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if Self.delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay, execute: answer) } else { answer() }
    }
    override func stopLoading() {}
}

@MainActor
@Suite(.serialized) struct ClaudePolisherTests {
    func folder() throws -> DataFileStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-polisher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return DataFileStore(directory: dir)
    }

    func run(_ polisher: ClaudeFirstPolisher, _ text: String = "嗯测试一下") async throws -> String {
        try await polisher.polish(text, mode: .natural, appName: "Claude", vocabulary: Vocabulary.PromptWords(own: ["neoless"]),
                                  corrections: [], extras: .none, options: PolishOptions())
    }

    func answer(_ text: String, stop: String = "end_turn") -> Data {
        try! JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": text]], "stop_reason": stop])
    }

    @Test func withoutAKeyChatGPTPolishes() async throws {
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: try folder(), session: ClaudeStub.session())
        ClaudeStub.seen = []
        #expect(try await run(polisher) == "测试一下。")
        #expect(gpt.calls.count == 1)
        #expect(ClaudeStub.seen.isEmpty)
    }

    @Test func withAKeyClaudePolishesWithTheSameInstructions() async throws {
        let store = try folder()
        try "sk-ant-test\n".write(to: store.url(ClaudeFirstPolisher.keyFileName), atomically: true, encoding: .utf8)
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
        ClaudeStub.status = 200
        ClaudeStub.body = answer("测试一下。")
        ClaudeStub.seen = []; ClaudeStub.seenBodies = []
        #expect(try await run(polisher) == "测试一下。")
        #expect(gpt.calls.isEmpty)
        let request = try #require(ClaudeStub.seen.first)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
        let body = try #require(JSONSerialization.jsonObject(with: ClaudeStub.seenBodies[0]) as? [String: Any])
        #expect(body["model"] as? String == ClaudeFirstPolisher.defaultModel)
        #expect((body["output_config"] as? [String: Any])?["effort"] as? String == "low")
        let blocks = try #require(body["system"] as? [[String: Any]])
        #expect(blocks.count == 2)
        #expect(blocks[1]["text"] as? String == ClaudeFirstPolisher.polishReminder)
        #expect(blocks[1]["cache_control"] == nil)
        let system = try #require(blocks.first?["text"] as? String)
        let expected = Polisher.instructions(vocabulary: Vocabulary.PromptWords(own: ["neoless"]), mode: .natural,
                                             compact: PolishPrompt.usesCompact("嗯测试一下"))
        #expect(system == expected)
    }

    @Test func aFailedOrCutOffAnswerFallsBackToChatGPT() async throws {
        let store = try folder()
        try "sk-ant-test".write(to: store.url(ClaudeFirstPolisher.keyFileName), atomically: true, encoding: .utf8)
        for (status, body) in [(529, Data("overloaded".utf8)), (200, answer("测试", stop: "max_tokens")), (200, answer(""))] {
            let gpt = StubPolisher()
            let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
            ClaudeStub.status = status
            ClaudeStub.body = body
            #expect(try await run(polisher) == "测试一下。")
            #expect(gpt.calls.count == 1)
        }
    }

    @Test func anAnswerInsteadOfAPolishFallsBackToChatGPT() async throws {
        let store = try folder()
        try "sk-ant-test".write(to: store.url(ClaudeFirstPolisher.keyFileName), atomically: true, encoding: .utf8)
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
        ClaudeStub.status = 200
        ClaudeStub.body = answer("读完了，理解了。你说的我同意。现在的结构是六个部分，每部分都用标题、编号和大量符号分开，读起来碎。改成这样更清楚：第一章整体说明，第二章……")
        #expect(try await run(polisher, "嗯你读完了吗") == "你读完了吗。")
        #expect(gpt.calls.count == 1)
        #expect(ClaudeFirstPolisher.looksPolished("1. 一\n2. 二\n3. 三", from: "一二三"))
    }

    @Test func aSlowClaudeIsOvertakenByChatGPT() async throws {
        let store = try folder()
        try "sk-ant-test".write(to: store.url(ClaudeFirstPolisher.keyFileName), atomically: true, encoding: .utf8)
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
        ClaudeStub.status = 200
        ClaudeStub.body = answer("Claude 的版本")
        ClaudeStub.delay = 4.5
        defer { ClaudeStub.delay = 0 }
        let started = Date()
        #expect(try await run(polisher) == "测试一下。")
        let took = Date().timeIntervalSince(started)
        #expect(took >= ClaudeFirstPolisher.hedgeDelay(characters: 5) - 0.1)
        #expect(took < 4)
        #expect(gpt.calls.count == 1)
    }

    @Test func aFastClaudeFailureStartsChatGPTAtOnce() async throws {
        let store = try folder()
        try "sk-ant-test".write(to: store.url(ClaudeFirstPolisher.keyFileName), atomically: true, encoding: .utf8)
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
        ClaudeStub.status = 529
        ClaudeStub.body = Data("overloaded".utf8)
        let started = Date()
        #expect(try await run(polisher) == "测试一下。")
        #expect(Date().timeIntervalSince(started) < 1)
    }

    @Test func aRefusedKeyIsNotTriedAgainUntilItChanges() async throws {
        let store = try folder()
        let url = store.url(ClaudeFirstPolisher.keyFileName)
        try "sk-ant-old".write(to: url, atomically: true, encoding: .utf8)
        let gpt = StubPolisher()
        let polisher = ClaudeFirstPolisher(fallback: gpt, store: store, session: ClaudeStub.session())
        ClaudeStub.status = 401
        ClaudeStub.body = Data("{}".utf8)
        ClaudeStub.seen = []
        _ = try await run(polisher)
        _ = try await run(polisher)
        #expect(ClaudeStub.seen.count == 1)
        #expect(gpt.calls.count == 2)
        try "sk-ant-new-key".write(to: url, atomically: true, encoding: .utf8)
        ClaudeStub.status = 200
        ClaudeStub.body = answer("好")
        #expect(try await run(polisher) == "好")
        #expect(ClaudeStub.seen.count == 2)
    }
}
