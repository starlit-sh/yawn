import CryptoKit
import Foundation
import os
import Testing
import YawnCore
@testable import YawnLink

/// The server's part comes with patches of its own.
private let serverTakesAgents = FileManager.default.fileExists(atPath: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../relay/src/agents.js").path)

/// Both halves together: Yawn's side of the connection and the server's own code, on this Mac only. The test is the agent's
/// platform and the browser between them.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: serverTakesAgents)) final class AgentServerTests {
    private let relay: LocalRelay, folder: URL, store = MemoryStore(), link: PhoneLink
    private let isAwake = OSAllocatedUnfairLock(initialState: true), later = OSAllocatedUnfairLock(initialState: 0.0)
    /// Holds up Yawn's answers.
    private let gate = Gate()
    private let wakes = OSAllocatedUnfairLock<[WakePlatform]>(initialState: []), isUp = OSAllocatedUnfairLock(initialState: false), holds = OSAllocatedUnfairLock(initialState: false)
    private var hearing: Task<Void, Never>?
    private let verifier = String(repeating: "yawn-test", count: 6)

    init() throws {
        relay = try LocalRelay()
        relay.answerAgents()
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-both-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var clock = Clock()
        clock.hearsNetwork = false
        clock.now = { [later, real = clock.now] in real() + later.withLock { $0 } }
        link = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: MemoryStore(), clock: clock,
                             waits: AgentWaits(saved: 5, added: 5, connected: 5), log: { _ in })
        hearing = Task { [wakes, isUp, stream = link.events()] in
            for await event in stream {
                if case .agentWake(_, let agent) = event { wakes.withLock { $0.append(agent.platform) } }
                if case .connected(let up) = event { isUp.withLock { $0 = up } }
            }
        }
    }
    deinit {
        hearing?.cancel()
        try? FileManager.default.removeItem(at: folder)
    }

    private func start() async throws {
        await link.start { [isAwake, gate, holds] _ in
            if holds.withLock({ $0 }) { await gate.wait() }
            var reply = PhoneReply(battery: 50, charging: false, agents: [], lastSleep: nil)
            reply.awake = isAwake.withLock { $0 }
            return reply
        }
        if link.isPaired { try await until("connected") { isUp.withLock { $0 } } }
    }

    // MARK: The agent's platform

    private struct Answer { var status: Int, text: String, headers: [AnyHashable: Any]
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:] } }

    private static func fetch(_ url: URL, _ body: String? = nil, _ headers: [String: String] = [:]) async throws -> Answer {
        var request = URLRequest(url: url)
        request.timeoutInterval = 40
        if let body { (request.httpMethod, request.httpBody) = ("POST", Data(body.utf8)) }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as! HTTPURLResponse
        return Answer(status: http.statusCode, text: String(decoding: data, as: UTF8.self), headers: http.allHeaderFields)
    }
    private static func form(_ fields: [(String, String)]) -> String { fields.map { "\($0)=\(AgentRequest.encoded($1))" }.joined(separator: "&") }

    /// Up to the click on "Open Yawn".
    private func request(_ platform: WakePlatform, back: String? = nil, connector: String? = nil) async throws -> AgentRequest {
        let back = back ?? platform.returnAddresses[0]
        let registered = try await Self.fetch(relay.plain.appending(path: "register"), #"{"redirect_uris":["\#(back)"]}"#, ["Content-Type": "application/json"])
        #expect(registered.status == 201)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        let query = Self.form([("response_type", "code"), ("client_id", try #require(registered.json["client_id"] as? String)), ("redirect_uri", back), ("state", "a b&c"),
                               ("code_challenge", challenge), ("code_challenge_method", "S256"), ("resource", connector ?? relay.plain.absoluteString + "/mcp")])
        let page = try await Self.fetch(URL(string: relay.plain.absoluteString + "/authorize?" + query)!)
        let found = try #require(page.text.firstMatch(of: /href="([^"]+)"/)).1.replacing("&#38;", with: "&")
        return try AgentRequest.read(#require(URL(string: String(found))), server: relay.plain, picked: platform).get()
    }

    private static func swap(_ code: String, _ request: AgentRequest, _ server: URL, verifier: String) async throws -> Answer {
        try await fetch(server.appending(path: "token"), form([("grant_type", "authorization_code"), ("code", code), ("client_id", request.client), ("redirect_uri", request.returnAddress), ("code_verifier", verifier)]),
                        ["Content-Type": "application/x-www-form-urlencoded"])
    }

    /// What the platform gets when the browser opens its return address.
    private func signIn(_ platform: WakePlatform, on mac: PhoneLink? = nil, back: String? = nil, connector: String? = nil) async throws -> (key: String, refresh: String, code: String, request: AgentRequest) {
        let request = try await request(platform, back: back, connector: connector), opened = OSAllocatedUnfairLock<URL?>(initialState: nil), link = mac ?? link
        let adding = Task { try await link.add(request) { url in opened.withLock { $0 = url }; return true } }
        try await until("the browser") { opened.withLock { $0 } != nil }
        let back = try #require(opened.withLock { $0 }), items = try #require(URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(back.absoluteString.hasPrefix(request.returnAddress + "?code="))
        #expect(items.first { $0.name == "state" }?.value == "a b&c" && items.first { $0.name == "iss" }?.value == relay.plain.absoluteString)
        let code = try #require(items.first { $0.name == "code" }?.value)
        // A code that Yawn never gave out does no harm.
        let wrong = String(code.dropLast(4)) + (code.hasSuffix("0000") ? "1111" : "0000")
        #expect(try await Self.swap(wrong, request, relay.plain, verifier: verifier).json["error"] as? String == "invalid_grant")
        let answer = try await Self.swap(code, request, relay.plain, verifier: verifier)
        #expect(answer.status == 200, "\(answer.text)")
        try await adding.value
        return (try #require(answer.json["access_token"] as? String), try #require(answer.json["refresh_token"] as? String), code, request)
    }

    /// Calls the tool. Returns what the agent reads, or nil if its key doesn't count any more.
    private static func call(_ key: String, _ server: URL) async throws -> String? {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"wake_mac","arguments":{"command":"sleep","minutes":900}}}"#
        let answer = try await fetch(server.appending(path: "mcp"), body, ["Authorization": "Bearer \(key)", "Content-Type": "application/json", "Accept": "application/json"])
        if answer.status == 401 { return nil }
        #expect(answer.status == 200, "\(answer.text)")
        return ((answer.json["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String
    }
    private var lists: Int { relay.aboutAgents.count { $0.contains(#""t":"agents""#) } }
    private func call(_ key: String) async throws -> String? { try await Self.call(key, relay.plain) }
    private func renew(_ refresh: String) async throws -> Answer {
        try await Self.fetch(relay.plain.appending(path: "token"), Self.form([("grant_type", "refresh_token"), ("refresh_token", refresh)]), ["Content-Type": "application/x-www-form-urlencoded"])
    }
    private static let awake = "The Mac is awake.", no = "The Mac couldn't be woken.", limit = "Too many wakes. Try again later."

    // MARK: The cases

    @Test func connectsWakesAndDisconnects() async throws {
        try await start()
        let address = try await link.prepareForAgents()
        #expect(address.dropLast(32) == relay.plain.absoluteString + "/mcp/", "the real answer to whether agents can sign in, and whether the server knows tickets")
        let agent = try await signIn(.claude)
        #expect(try await call(agent.key) == Self.awake)
        try await until("told") { wakes.withLock { $0 } == [.claude] }
        isAwake.withLock { $0 = false }
        #expect(try await call(agent.key) == Self.no)
        isAwake.withLock { $0 = true }
        // The platform renews its key now and then.
        let renewed = try await renew(agent.refresh)
        #expect(renewed.status == 200 && renewed.json["access_token"] as? String == agent.key)
        // The iPhone goes on as before.
        #expect(try await relay.send("wake", #require(store.saved)).reply != nil)

        try await link.remove(agentHash("yawn-agent", agent.key))
        try await until("the server knows") { try await call(agent.key) == nil }
        #expect(try await renew(agent.refresh).json["error"] as? String == "invalid_grant")
        #expect(wakes.withLock { $0.count } == 2)
        #expect(try await relay.send("wake", #require(store.saved)).status == 200)
    }

    /// ChatGPT has two return addresses.
    @Test(arguments: ["https://chatgpt.com/connector_platform_oauth_redirect", "https://chatgpt.com/connector/oauth/KN_DKHFAYhYX"]) func chatGPTConnectsWakesAndRenews(back: String) async throws {
        try await start()
        let address = try await link.prepareForAgents(), agent = try await signIn(.chatgpt, back: back, connector: address)
        #expect(agent.request.returnAddress == back)
        #expect(try await call(agent.key) == Self.awake)
        let renewed = try await renew(agent.refresh)
        #expect(renewed.status == 200)
        #expect(try await call(#require(renewed.json["access_token"] as? String)) == Self.awake)
        try await until("told") { wakes.withLock { $0 } == [.chatgpt, .chatgpt] }
    }

    @Test func aUsedOrWrongCodeGivesNoKey() async throws {
        try await link.makeKeys()
        try await start()
        let agent = try await signIn(.chatgpt)      // tries a wrong one on the way
        #expect(try await Self.swap(agent.code, agent.request, relay.plain, verifier: verifier).json["error"] as? String == "invalid_grant", "used")
        #expect(try await call(agent.key) == Self.awake, "that doesn't harm the real one")
        #expect(try await call(String(agent.key.dropLast(4)) + "0000") == nil)
        // Whoever only stole the code gets nothing. It is over then, for the platform too, and Yawn adds nobody.
        let stolen = try await self.request(.grok), thief = link, taken = OSAllocatedUnfairLock<String?>(initialState: nil)
        let adding = Task { try await thief.add(stolen) { url in taken.withLock { $0 = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }; return true } }
        try await until("the browser") { taken.withLock { $0 } != nil }
        for proof in [String(repeating: "wrong-one", count: 6), verifier] {
            #expect(try await Self.swap(#require(taken.withLock { $0 }), stolen, relay.plain, verifier: proof).json["error"] as? String == "invalid_grant")
        }
        await #expect(throws: AgentProblem.notFinished) { try await adding.value }
        // The browser didn't open.
        let request = try await request(.claude), link = link, code = OSAllocatedUnfairLock<String?>(initialState: nil)
        await #expect(throws: AgentProblem.notFinished) {
            try await link.add(request) { url in code.withLock { $0 = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value }; return false }
        }
        let given = try #require(code.withLock { $0 })
        try await until("useless") { try await Self.swap(given, request, relay.plain, verifier: verifier).json["error"] as? String == "invalid_grant" }
    }

    @Test func theMacGoesAwayAndComesBack() async throws {
        try await link.makeKeys()
        try await start()
        let agent = try await signIn(.claude)
        await link.stop()
        #expect(try await call(agent.key) == Self.no)
        try await start()
        try await until("back") { try await call(agent.key) == Self.awake }
        // The connection breaks after the Mac got the wake and before it could answer. The server asks again on the next one.
        holds.withLock { $0 = true }
        let server = relay.plain, waiting = Task { try await Self.call(agent.key, server) }
        try await until("asked") { gate.isReached }
        let lists = lists
        relay.cut()
        try await until("a new list") { self.lists > lists }
        holds.withLock { $0 = false }
        gate.open()
        #expect(try await waiting.value == Self.awake)
        relay.cut()
        try await until("back") { try await call(agent.key) == Self.awake }
        #expect(try await renew(agent.refresh).status == 200)
        await link.stop()
        #expect(try await renew(agent.refresh).status == 200, "the platform keeps its key while the Mac is away")
        #expect(try await call(agent.key) == Self.no)
    }

    /// "Let my iPhone wake this Mac" is off. The agent has its own permission.
    @Test func theIPhoneIsOffAndTheAgentStays() async throws {
        try await link.makeKeys()
        try await start()
        let agent = try await signIn(.claude)
        link.setPhoneMayWake(false)
        #expect(try await call(agent.key) == Self.awake)
        #expect(try await relay.send("wake", #require(store.saved)).reply == nil)
        link.setPhoneMayWake(true)
        #expect(try await relay.send("wake", #require(store.saved)).reply != nil)
    }

    @Test func twoAgentsAtOnce() async throws {
        try await link.makeKeys()
        try await start()
        let one = try await signIn(.claude), two = try await signIn(.grok), server = relay.plain
        #expect(one.key != two.key)
        async let first = Self.call(one.key, server)
        async let second = Self.call(two.key, server)
        #expect(try await [first, second] == [Self.awake, Self.awake])
        try await until("both told") { Set(wakes.withLock { $0 }) == [.claude, .grok] }
        // One uses up its wakes. The other one and the iPhone have their own.
        for _ in 0..<3 {
            later.withLock { $0 += 310 }
            #expect(try await call(one.key) == Self.awake)
        }
        later.withLock { $0 += 310 }
        #expect(try await call(one.key) == Self.limit)
        #expect(try await call(two.key) == Self.awake)
        try await link.remove(agentHash("yawn-agent", one.key))
        try await until("gone") { try await call(one.key) == nil }
        #expect(try await call(two.key) == Self.awake)
    }

    /// More than the 20 messages a minute that the server takes from a Mac otherwise.
    @Test func anImpatientAgentDoesNotCutOffTheMac() async throws {
        try await link.makeKeys()
        try await start()
        let agent = try await signIn(.claude)
        for i in 0..<25 { #expect(try await call(agent.key) == Self.awake, "\(i)") }
        #expect(isUp.withLock { $0 })
        #expect(try await relay.send("wake", #require(store.saved)).reply != nil)
    }

    @Test func newKeysEndWhatAnAgentHad() async throws {
        try await link.makeKeys()
        try await start()
        let agent = try await signIn(.claude)
        try await link.makeKeys(replacing: true)
        try await until("connected again") { isUp.withLock { $0 } }
        #expect(try await call(agent.key) == Self.no)
        #expect(wakes.withLock { $0.isEmpty })
    }

    /// Claude keeps one key for each address, so with the same address for both Macs, the first one would lose its agent without a word.
    @Test func aSecondMacDoesNotTakeTheAgentFromTheFirst() async throws {
        let other = folder.appending(path: "other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let second = try PhoneLink(relay: relay.plain, pairingFolder: other, supportFolder: other, store: MemoryStore(), next: MemoryStore(), waits: AgentWaits(saved: 5, added: 5, connected: 5), log: { _ in })
        try await start()
        await second.start { _ in
            var reply = PhoneReply(battery: 50, charging: false, agents: [], lastSleep: nil)
            reply.awake = true
            return reply
        }
        var claude: [String: String] = [:]
        for mac in [link, second] {
            let address = try await mac.prepareForAgents()
            claude[address] = try await signIn(.claude, on: mac).key
        }
        #expect(claude.count == 2)
        for key in claude.values { #expect(try await call(key) == Self.awake) }
        await second.stop()
    }

    /// The link on the sign-in page for a connector with this address. Nil: a stranger's own page left it out.
    private func link(for connector: String?) async throws -> URL {
        let page = try await Self.fetch(URL(string: relay.plain.absoluteString + "/authorize?" + Self.form([("response_type", "code"), ("client_id", "x"), ("redirect_uri", WakePlatform.claude.returnAddresses[0]), ("state", "s"),
            ("code_challenge", String(repeating: "a", count: 43)), ("code_challenge_method", "S256")] + (connector.map { [("resource", $0)] } ?? [])))!)
        let found = try #require(page.text.firstMatch(of: /href="([^"]+)"/)).1.replacing("&#38;", with: "&")
        return try #require(URL(string: String(found)))
    }

    /// Somebody else's connector could pass the sign-in on to this server, and then the platform would give it the code and the proof.
    @Test func onlyTheConnectorFromYawnBringsUpTheQuestion() async throws {
        try await start()
        let own = try await link.prepareForAgents(), before = try await link.prepareForAgents(), old = relay.plain.absoluteString + "/mcp"
        #expect(own != before)
        var adding = AgentAdding()
        adding.open(.claude, at: 0)
        adding.isReady(address: own)
        for other in [nil, old, before] {
            let link = try await link(for: other), asks = adding.opened(link, server: relay.plain, at: 1)
            #expect(!asks && adding.page == .steps(.claude, address: own), "\(other ?? "none")")
        }
        let mine = try await link(for: own), asks = adding.opened(mine, server: relay.plain, at: 2)
        #expect(asks, "the own one still gets in")
        // A server from before the tickets.
        adding.open(.claude, at: 3)
        adding.isReady(address: old)
        let without = try await link(for: old), asksAsBefore = adding.opened(without, server: relay.plain, at: 4)
        #expect(asksAsBefore)
    }
}
