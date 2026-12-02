import Foundation
import NeolessCore
import Testing
@testable import NeolessCloud

private let token = "dGVzdC10b2tlbi0xMjM0NTY3ODkwYWJjZGVmZ2hpams"
private let ok = StubProtocol.Reply.respond(status: 200, body: Data(#"{"ok":true}"#.utf8))
/// Long enough that a busy test machine (the Neo swapping, tests at background priority) does not turn "sooner
/// than giving up" into a coin toss: no sign after 1 s (`stall`), given up after 4 s.
private let timeouts = HubTimeouts(connect: 4, quick: 10, ping: 4, hubPolishFloor: 1)

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    /// How many came before this one.
    func next() -> Int {
        lock.withLock {
            defer { count += 1 }
            return count
        }
    }
    var value: Int { lock.withLock { count } }
}

/// A client whose session can be left for a new one (`HubSessions`), talking to a stubbed hub at its own host.
private final class Setup: @unchecked Sendable {
    let host = stubHost()
    let old = StubProtocol.session()
    let made = Counter()
    let client: HubClient

    init(_ handler: @escaping StubProtocol.Handler) {
        let made = self.made
        let sessions = HubSessions(old, make: {
            _ = made.next()
            return StubProtocol.session()
        })
        client = HubClient(server: URL(string: "https://\(host)")!, token: token, sessions: sessions, timeouts: timeouts)
        StubProtocol.register(host: host, handler)
    }

    private var all: [StubProtocol.Seen] { StubProtocol.requests(host: host) }
    var pings: [StubProtocol.Seen] { all.filter { $0.request.url?.path.hasSuffix(HubPath.ping) == true } }
    var others: [StubProtocol.Seen] { all.filter { $0.request.url?.path.hasSuffix(HubPath.ping) == false } }

    func done() { StubProtocol.remove(host: host) }
}

private func elapsed(_ work: () async throws -> Void) async -> (TimeInterval, Error?) {
    let started = Date()
    do {
        try await work()
        return (Date().timeIntervalSince(started), nil)
    } catch {
        return (Date().timeIntervalSince(started), error)
    }
}

/// A connection the network dropped while it sat idle takes the next request and never answers
/// (`HubClient`, "A dead connection"). The stub's first request plays it; a new session's are answered.
@Suite struct HubDeadConnectionTests {
    @Test func aPingOnADeadConnectionGoesOutAgainOnANewOne() async {
        let hub = Setup { _, _, index in index == 0 ? .hang : ok }
        defer { hub.done() }
        let (took, error) = await elapsed { _ = try await hub.client.ping() }
        #expect(error == nil)
        // Found out after `stall`, not given up after `connect`.
        #expect(took >= timeouts.stall && took < timeouts.connect)
        #expect(hub.client.session !== hub.old)
        // The ping, the look over a new session, the ping again.
        #expect(hub.pings.count == 3)
        #expect(hub.made.value == 1)
    }

    @Test func theNextRequestsUseTheNewSession() async throws {
        let hub = Setup { _, _, index in index == 0 ? .hang : ok }
        defer { hub.done() }
        _ = try await hub.client.ping()
        let moved = hub.client.session
        let (took, error) = await elapsed { _ = try await hub.client.ping() }
        #expect(error == nil)
        // Answered at once: no second look, no other session.
        #expect(took < timeouts.stall)
        #expect(hub.client.session === moved)
        #expect(hub.made.value == 1)
        #expect(hub.pings.count == 4)
    }

    @Test func aHubOutOfReachIsGivenUpNoLater() async {
        let hub = Setup { _, _, _ in .hang }
        defer { hub.done() }
        let (took, error) = await elapsed { _ = try await hub.client.ping() }
        #expect(error as? HubError == .unreachable)
        #expect(took >= timeouts.connect && took < timeouts.connect + 1)
        // Nothing came back over the new session either: the old one stays.
        #expect(hub.client.session === hub.old)
        #expect(hub.pings.count == 2)
    }

    @Test func aHubThatAnswersInTimeIsNotLookedForAgain() async {
        let hub = Setup { _, _, _ in ok }
        defer { hub.done() }
        let (took, error) = await elapsed { _ = try await hub.client.ping() }
        #expect(error == nil)
        // Whatever the look found, an answer on the request's own connection keeps it.
        #expect(hub.client.session === hub.old)
        // (A test machine too busy to answer within `stall` does look; that is the rule, not a failure.)
        if took < timeouts.stall {
            #expect(hub.pings.count == 1)
            #expect(hub.made.value == 0)
        }
    }

    @Test func aSlowAnswerOnTheOwnConnectionKeepsIt() async throws {
        // The hub's answer is on its way when the look goes out, and the look itself is never answered.
        let hub = Setup { _, _, index in index == 0 ? .respond(status: 200, body: Data(#"{"ok":true}"#.utf8),
                                                                delay: timeouts.stall * 1.5) : .hang }
        defer { hub.done() }
        _ = try await hub.client.ping()
        #expect(hub.client.session === hub.old)
    }

    @Test func aSmallRequestGoesOutAgain() async throws {
        let health = HubHealth(version: "1.5.0", asr: .init(ready: true, model: "m"), chatgpt: .init(ready: true), device: "Mac")
        let hub = Setup { request, _, index in
            if request.url?.path.hasSuffix(HubPath.ping) == true { return ok }
            return index == 0 ? .hang : .respond(status: 200, body: json(health))
        }
        defer { hub.done() }
        let got = try await hub.client.health()
        #expect(got.version == "1.5.0")
        #expect(hub.client.session !== hub.old)
        #expect(hub.others.count == 2)
        #expect(hub.pings.count == 1)
    }

    @Test func aDictationGoesOutAgainWithItsRecording() async throws {
        let request = DictationRequest(mode: .natural, autoStructured: true, appName: "备忘录", localTranscript: nil,
                                       durationSeconds: 2, client: .mac, clientVersion: "1.0.0")
        let answer = DictationResult(clientRecordingID: request.clientRecordingID, raw: "嗯明天开会", text: "明天开会。",
                                     mode: .natural, polished: true, recognizer: .qwen3ASR,
                                     timings: HubTimings(decodeMs: 5, asrMs: 300, polishMs: 900, totalMs: 1210))
        // On the dead connection neither the recording nor the ping alongside is answered.
        let pings = Counter(), uploads = Counter()
        let hub = Setup { request, _, _ in
            if request.url?.path.hasSuffix(HubPath.ping) == true { return pings.next() == 0 ? .hang : ok }
            return uploads.next() == 0 ? .hang : .respond(status: 200, body: json(answer))
        }
        defer { hub.done() }
        let audio = Data((0..<4_000).map { UInt8($0 % 251) })
        let (took, error) = await elapsed {
            let got = try await hub.client.dictate(audio: audio, type: .m4a, request: request)
            #expect(got == answer)
        }
        #expect(error == nil)
        #expect(took < timeouts.connect)
        #expect(hub.client.session !== hub.old)
        #expect(hub.others.count == 2)
        #expect(hub.others.last?.body == audio)
        // The ping alongside, the look, the ping alongside the second try.
        #expect(hub.pings.count == 3)
    }

    @Test func whatTheHubMustNotGetTwiceIsNotSentAgain() async {
        let hub = Setup { request, _, _ in request.url?.path.hasSuffix(HubPath.ping) == true ? ok : .hang }
        defer { hub.done() }
        let (_, error) = await elapsed { _ = try await hub.client.observe([CorrectionPair(wrong: "a", right: "b")]) }
        #expect(error as? HubError == .unreachable)
        #expect(hub.others.count == 1)
        // What sends it again later finds the new session.
        #expect(hub.client.session !== hub.old)
    }

    @Test func aWarmUpGoesOutAgain() async throws {
        let hub = Setup { _, _, index in index == 0 ? .hang : ok }
        defer { hub.done() }
        let supported = try await hub.client.warm(model: .large)
        #expect(supported)
        #expect(hub.others.count == 2)
    }

    @Test func onlyOneNewSessionWhenTwoRequestsFindOut() {
        let old = StubProtocol.session()
        let sessions = HubSessions(old, make: { StubProtocol.session() })
        let first = StubProtocol.session(), second = StubProtocol.session()
        sessions.adopt(first, inPlaceOf: old)
        #expect(sessions.current === first)
        // The second finder's session is let go: the first one's is already in place.
        sessions.adopt(second, inPlaceOf: old)
        #expect(sessions.current === first)
    }

    @Test func aSessionHandedInIsNeverReplaced() async {
        let host = stubHost()
        let session = StubProtocol.session()
        let client = HubClient(server: URL(string: "https://\(host)")!, token: token, session: session, timeouts: timeouts)
        StubProtocol.register(host: host) { _, _, index in index == 0 ? .hang : ok }
        defer { StubProtocol.remove(host: host) }
        await #expect(throws: HubError.unreachable) { _ = try await client.ping() }
        #expect(client.session === session)
        #expect(StubProtocol.requests(host: host).count == 1)
    }

    @Test func theAppsClientsShareTheSessionThatCanBeReplaced() {
        let client = HubClient(server: URL(string: "https://example.test")!, token: token)
        #expect(client.session === HubSessions.shared.current)
        #expect(HubSessions.shared.make != nil)
    }

    @Test func aPingThatLostItsConnectionIsSentOnceMore() async throws {
        let host = stubHost()
        let client = HubClient(server: URL(string: "https://\(host)")!, token: token, session: StubProtocol.session(),
                               timeouts: timeouts)
        StubProtocol.register(host: host) { _, _, index in index == 0 ? .fail(.networkConnectionLost) : ok }
        defer { StubProtocol.remove(host: host) }
        _ = try await client.ping()
        #expect(StubProtocol.requests(host: host).count == 2)
    }

    @Test func aPingThatLosesItsConnectionTwiceFails() async {
        let host = stubHost()
        let client = HubClient(server: URL(string: "https://\(host)")!, token: token, session: StubProtocol.session(),
                               timeouts: timeouts)
        StubProtocol.register(host: host) { _, _, _ in .fail(.networkConnectionLost) }
        defer { StubProtocol.remove(host: host) }
        await #expect(throws: HubError.connectionLost) { _ = try await client.ping() }
        #expect(StubProtocol.requests(host: host).count == 2)
    }

    @Test func stallIsAThirdOfConnectAndASecondAtMost() {
        #expect(HubTimeouts.standard.stall == 1)
        #expect(abs(HubTimeouts(connect: 0.3).stall - 0.1) < 1e-9)
        #expect(HubTimeouts(connect: 30).stall == 1)
    }
}
