import Foundation
import os
import Testing
import YawnCore
@testable import YawnLink

/// Adding, waking and removing over a real connection. The test itself plays the server's new part.
@Suite(.serialized, .timeLimit(.minutes(5))) final class AgentLinkTests {
    private let relay: LocalRelay, folder: URL, store = MemoryStore(), next = MemoryStore(), link: PhoneLink
    private let events = OSAllocatedUnfairLock<[PhoneEvent]>(initialState: []), lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let lists = OSAllocatedUnfairLock<[[WakeAgent]]>(initialState: []), isAwake = OSAllocatedUnfairLock(initialState: true), isLow = OSAllocatedUnfairLock(initialState: false)
    private let later = OSAllocatedUnfairLock(initialState: 0.0)
    private var hearing: [Task<Void, Never>] = []
    private var file: URL { folder.appending(path: "agents.json") }
    private var hasFile: Bool { FileManager.default.fileExists(atPath: file.path) }
    private var agents: [WakeAgent] { lists.withLock { $0.last ?? [] } }
    private var wakes: [Date] { events.withLock { $0.compactMap { if case .agentWake(let date, _) = $0 { date } else { nil } } } }

    init() throws {
        relay = try LocalRelay()
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var clock = Clock()
        clock.hearsNetwork = false
        clock.now = { [later, real = clock.now] in real() + later.withLock { $0 } }
        link = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: next, clock: clock,
                             waits: AgentWaits(saved: 2, added: 2, connected: 3), log: { [lines] line in lines.withLock { $0.append(line) } })
        hearing = [Task { [events, stream = link.events()] in for await event in stream { events.withLock { $0.append(event) } } },
                   Task { [lists, stream = link.agents()] in for await list in stream { lists.withLock { $0.append(list) } } }]
    }
    deinit {
        hearing.forEach { $0.cancel() }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private func start() async {
        await link.start { [isAwake, isLow] _ in
            var reply = PhoneReply(battery: 50, charging: false, agents: [], lastSleep: nil)
            reply.awake = isAwake.withLock { $0 }
            if isLow.withLock({ $0 }) { reply.awake = false; reply.refused = true }
            return reply
        }
    }
    private func connected() async throws { try await until("connected") { events.withLock { $0.last { if case .connected = $0 { true } else { false } } } == .connected(true) } }
    private func pair() async throws {
        try await link.makeKeys()
        await start()
        try await connected()
    }

    private func request(_ platform: WakePlatform = .claude) throws -> AgentRequest {
        let back = AgentRequest.encoded(platform.returnAddresses[0]), server = AgentRequest.encoded(relay.plain.absoluteString)
        let text = "sh.starlit.yawn://agent?v=1&server=\(server)&return=\(back)&client=c&challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM&state=s"
        return try AgentRequest.read(#require(URL(string: text)), server: relay.plain, picked: platform).get()
    }

    private func list(_ index: Int) throws -> (keys: [[String: Any]], code: [String: Any]?) {
        let all = try #require(json(relay.aboutAgents[index]) as? [String: Any])
        #expect(all["t"] as? String == "agents" && all["v"] as? Int == 1)
        return (try #require(all["keys"] as? [[String: Any]]), all["code"] as? [String: Any])
    }
    private func said(_ count: Int) async throws { try await until("\(relay.aboutAgents)") { relay.aboutAgents.count >= count } }

    /// The key, as the server works it out from what it gets.
    private func key(_ code: String, _ list: [String: Any]) throws -> String {
        let parts = code.split(separator: "."), salt = try #require(list["salt"] as? String)
        #expect(parts.count == 3 && parts[0] == "yawn1c" && list["h"] as? String == agentHash("yawn-agent-code", code))
        return "yawn1.\(parts[1]).\(agentHash("yawn-agent-key", "\(code)\n\(salt)"))"
    }

    /// One whole sign-in. Returns the agent's key.
    private func add(_ platform: WakePlatform = .claude, swaps: Bool = true) async throws -> String {
        let before = relay.aboutAgents.count, opened = OSAllocatedUnfairLock<URL?>(initialState: nil), link = link, request = try request(platform)
        let adding = Task { try await link.add(request) { url in opened.withLock { $0 = url }; return true } }
        try await said(before + 1)
        let waiting = try #require(try list(before).code)
        #expect(opened.withLock { $0 } == nil, "only once the server has the code")
        relay.push(#"{"t":"agents-ok","code":"\#(waiting["h"]!)"}"#)
        try await until("the browser") { opened.withLock { $0 } != nil }
        let back = try #require(opened.withLock { $0 }), items = try #require(URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(back.absoluteString.hasPrefix(platform.returnAddresses[0] + "?code=yawn1c.") && items.map(\.name) == ["code", "state", "iss"])
        #expect(items[1].value == "s" && items[2].value == relay.plain.absoluteString)
        #expect(!agents.contains { $0.platform == platform }, "not before the platform has its key")
        let key = try key(#require(items[0].value), waiting)
        if swaps { relay.push(#"{"t":"agent-added","code":"\#(waiting["h"]!)"}"#) } else { wake(key) }
        try await adding.value
        return key
    }

    @discardableResult private func wake(_ key: String, more: String = "") -> String {
        let nonce = newNonce()
        relay.push(#"{"t":"agent-wake","key":"\#(key)","nonce":"\#(nonce)"\#(more)}"#)
        return nonce
    }
    private func answer(_ nonce: String) async throws -> String? {
        try await until("an answer") { relay.aboutAgents.contains { $0.contains(nonce) } }
        return json(try #require(relay.aboutAgents.first { $0.contains(nonce) }))?["result"] as? String
    }

    // MARK: Without agents

    /// Nothing is sent, saved or answered, whatever the server says.
    @Test func withoutAgentsNothingIsDifferent() async throws {
        try await pair()
        wake("yawn1.\(String(repeating: "a", count: 64)).\(String(repeating: "b", count: 64))")
        relay.push(#"{"t":"agent-added","code":"x"}"#)
        relay.push(#"{"t":"agents-ok","code":"x"}"#)
        try await until("ignored") { lines.withLock { $0.count { $0 == "ignored something" } } == 3 }
        #expect(try await relay.send("wake", #require(store.saved)).status == 200)
        relay.cut()
        try await until("again") { events.withLock { $0.count { $0 == .connected(true) } } == 2 }
        #expect(try await relay.send("wake", #require(store.saved)).status == 200)
        #expect(relay.aboutAgents.isEmpty && relay.answers == 2 && !hasFile && wakes.isEmpty && agents.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["messages.json"])
    }

    @Test func aServerThatCannotDoItLeavesNothingBehind() async throws {
        await start()
        relay.takeAgents(#"{"error":"not_found"}"#, status: "404 Not Found")
        await #expect(throws: AgentProblem.serverTooOld) { try await link.prepareForAgents() }
        relay.takeAgents("{}")
        await #expect(throws: AgentProblem.serverTooOld) { try await link.prepareForAgents() }
        relay.takeAgents("busy", status: "502 Bad Gateway")
        await #expect(throws: AgentProblem.noServer) { try await link.prepareForAgents() }
        #expect(!link.isPaired && store.saved == nil)
        relay.takeAgents()
        #expect(try await link.prepareForAgents() == relay.plain.absoluteString + "/mcp")
        #expect(link.isPaired && !hasFile && relay.aboutAgents.isEmpty)
        // Nobody was added after all.
        let gone = try await link.forgetKeysWithoutAgents()
        #expect(gone && !link.isPaired)
    }

    // MARK: Adding

    @Test func addsWakesAndRemoves() async throws {
        try await pair()
        let key = try await add()
        try await until("on the list") { agents.map(\.platform) == [.claude] }
        try await said(2)
        #expect(try list(1).code == nil && list(1).keys.map { $0["h"] as? String } == [agentHash("yawn-agent", key)])
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(!saved.contains(key.suffix(64)) && saved.contains(agentHash("yawn-agent", key)))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        #expect(try await answer(wake(key)) == "awake")
        isAwake.withLock { $0 = false }
        #expect(try await answer(wake(key, more: #","type":"sleep","command":"ls","minutes":900"#)) == "no")
        try await until("told twice") { wakes.count == 2 }
        #expect(wakes[0] == wakes[1], "the same wake")
        #expect(try await answer(wake(AgentVectors.otherKey)) == "unknown")

        try await link.remove(agentHash("yawn-agent", key))
        try await until("gone") { agents.isEmpty }
        #expect(try await answer(wake(key)) == "unknown")
        #expect(wakes.count == 2 && link.isPaired && hasFile)
        try await until("the server knows") { relay.aboutAgents.last { $0.contains(#""t":"agents""#) }.map { !$0.contains(agentHash("yawn-agent", key)) } == true }
        #expect(lines.withLock { lines in lines.allSatisfy { !$0.contains(key) && !$0.contains(agentHash("yawn-agent", key)) } })
    }

    /// The server's news got lost, but whoever has the key has it.
    @Test func aWakeWithTheNewKeyCountsAsAdded() async throws {
        try await pair()
        _ = try await add(swaps: false)
        try await until("on the list") { agents.count == 1 }
        try await until("told") { wakes.count == 1 }
        #expect(hasFile)
    }

    @Test func anUnfinishedSignInLeavesNothing() async throws {
        try await pair()
        let link = link, request = try request()
        // The server never says that it has the code.
        await #expect(throws: AgentProblem.noServer) { try await link.add(request) { _ in Issue.record("no browser"); return true } }
        try await said(2)
        #expect(try list(0).keys.count == 1 && list(0).code != nil && list(1).keys.isEmpty && list(1).code == nil)
        // No browser, and then a platform that doesn't come.
        for opens in [false, true] {
            let before = relay.aboutAgents.count
            let code = OSAllocatedUnfairLock<String?>(initialState: nil)
            let adding = Task { try await link.add(request) { url in code.withLock { $0 = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?[0].value }; return opens } }
            try await said(before + 1)
            let waiting = try #require(try list(before).code)
            relay.push(#"{"t":"agents-ok","code":"\#(waiting["h"]!)"}"#)
            await #expect(throws: AgentProblem.notFinished) { try await adding.value }
            let late = try key(#require(code.withLock { $0 }), waiting)
            wake(late)
        }
        try await until("both ignored") { lines.withLock { $0.count { $0 == "ignored something" } } == 2 }
        #expect(!hasFile && agents.isEmpty && wakes.isEmpty)
    }

    @Test func closingThePageStopsTheSignIn() async throws {
        try await pair()
        let link = link, request = try request(), adding = Task { try await link.add(request) { _ in true } }
        try await said(1)
        adding.cancel()
        await #expect(throws: CancellationError.self) { try await adding.value }
        try await said(2)
        #expect(try list(1).keys.isEmpty && !hasFile)
        _ = try await add()
        try await until("the next one works") { agents.count == 1 }
    }

    /// The question was still open when the Mac slept. Whoever opens it and clicks Allow is faster than the connection.
    @Test func allowWaitsForTheConnection() async throws {
        try await pair()
        await link.stop()
        let request = try request(), link = link, adding = Task { try await link.add(request) { _ in true } }
        try await Task.sleep(for: .milliseconds(300))
        await start()
        try await said(1)
        let code = try #require(try list(0).code?["h"] as? String)
        relay.push(#"{"t":"agent-added","code":"\#(code)"}"#)
        try await adding.value
        try await until("added") { agents.count == 1 }
    }

    @Test func aFullListTakesNobody() async throws {
        try await pair()
        let id = AgentBook.id(of: try #require(store.saved))
        var book = AgentBook(id: id, saved: nil)
        for i in 0..<8 { try book.add(agentHash("yawn-agent", "\(i)"), .claude, now: Date()); book.keep(agentHash("yawn-agent", "\(i)")) }
        try book.data().write(to: file)
        let again = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: next, log: { _ in })
        for await agents in again.agents() { #expect(agents.count == 8); break }
        await #expect(throws: AgentProblem.tooMany) { try await again.prepareForAgents() }
    }

    // MARK: Limits and restarts

    /// Each message wakes a closed Mac for a moment, also if Yawn says no. An honest server stops after the first one.
    @Test func leavesAServerThatRepeatsRefusedWakes() async throws {
        try await pair()
        let key = try await add()
        for i in 0..<4 {
            if i > 0 { later.withLock { $0 += 880 } }
            #expect(try await answer(wake(key)) == "awake", "\(i)")
        }
        later.withLock { $0 += 880 }
        for _ in 0...Connection.junkPerHour { wake(key) }
        try await until("left") { lines.withLock { $0.contains("not connected: noisy") } }
        #expect(wakes.count == 4)
    }

    /// An agent that asks once a minute until its own connection is back keeps its other wakes for later.
    @Test func askingAgainWhileTheMacIsAwakeIsTheSameWake() async throws {
        try await pair()
        let key = try await add()
        for minute in 0..<5 {
            if minute > 0 { later.withLock { $0 += 60 } }
            #expect(try await answer(wake(key)) == "awake", "\(minute)")
        }
        try await until("one wake") { agents.first?.wakes.count == 1 }
        #expect(wakes.count == 1)
        // The 15 minutes don't get longer, so after a while a call has to count.
        later.withLock { $0 += 61 }
        #expect(try await answer(wake(key)) == "awake")
        try await until("a second one") { agents.first?.wakes.count == 2 }
        // The Mac isn't held any more.
        isAwake.withLock { $0 = false }
        later.withLock { $0 += 100 }
        #expect(try await answer(wake(key)) == "no")
        try await until("a third one") { agents.first?.wakes.count == 3 }
        try await link.remove(agentHash("yawn-agent", key))
        later.withLock { $0 += 100 }
        #expect(try await answer(wake(key)) == "unknown")
    }

    /// As the tool's description says: again after 10 minutes, if the work needs longer.
    @Test func askingEveryTenMinutesKeepsTheMacAwakeForAnHour() async throws {
        try await pair()
        let key = try await add(), began = Date()
        for minute in [0, 10, 20, 30, 40] {
            if minute > 0 { later.withLock { $0 += 600 } }
            #expect(try await answer(wake(key)) == "awake", "\(minute)")
        }
        try await until("four wakes") { agents.first?.wakes.count == 4 }
        #expect(wakes.count == 4)
        let end = try #require(agents.first?.end).timeIntervalSince(began)
        #expect((3600...3605).contains(end), "\(end)")
        later.withLock { $0 += 600 }
        #expect(try await answer(wake(key)) == "limit")
        later.withLock { $0 += 601 }
        #expect(try await answer(wake(key)) == "awake")
        // The Mac was put to sleep. What was left is gone, so the next time begins now.
        isAwake.withLock { $0 = false }
        later.withLock { $0 += 601 }
        wake(key)
        try await until("one more") { agents.first?.wakes.count == 6 }
        let left = try #require(agents.first?.end).timeIntervalSince(Date() + later.withLock { $0 })
        #expect((895...900).contains(left), "\(left)")
    }

    /// The Mac wasn't held awake for these. But each woke it for a moment, so they have limits too.
    @Test func aLowBatteryUsesUpNoWakes() async throws {
        try await pair()
        let key = try await add()
        func low(_ isSo: Bool) { isLow.withLock { $0 = isSo } }
        low(true)
        for count in 1...3 {
            #expect(try await answer(wake(key)) == "no", "\(count)")
            try await until("refused") { agents.first?.refused.count == count }
            later.withLock { $0 += 61 }
        }
        #expect(agents.first?.wakes == [])
        low(false)
        for i in 0..<4 {
            if i > 0 { later.withLock { $0 += 880 } }
            #expect(try await answer(wake(key)) == "awake", "\(i)")
        }
        later.withLock { $0 += 880 }
        #expect(try await answer(wake(key)) == "limit")
        // Four refused ones in an hour are the most.
        later.withLock { $0 += 3600 }
        low(true)
        for count in 4...7 {
            #expect(try await answer(wake(key)) == "no", "\(count)")
            try await until("refused") { agents.first?.refused.count == count }
            later.withLock { $0 += 61 }
        }
        #expect(try await answer(wake(key)) == "limit")
        try await until("the rest") { relay.aboutAgents.contains { $0.contains(#""rest":3"#) } }
        #expect(agents.first?.wakes.count == 4)
        let id = AgentBook.id(of: try #require(store.saved))
        #expect(AgentBook(id: id, saved: try Data(contentsOf: file)).agents.first?.refused.count == 7)
    }

    /// An agent that hears no often tries again at once. That must not keep it out once the charger is in.
    @Test func tryingAgainAtOnceWithALowBatteryCountsOnce() async throws {
        try await pair()
        let key = try await add()
        isLow.withLock { $0 = true }
        for i in 0..<6 {
            #expect(try await answer(wake(key)) == "no", "\(i)")
            later.withLock { $0 += 5 }
        }
        #expect(agents.first?.refused.count == 1)
        isLow.withLock { $0 = false }
        #expect(try await answer(wake(key)) == "awake")
    }

    @Test func theServerHearsWhenAnAgentHasToRest() async throws {
        try await pair()
        let key = try await add()
        for i in 0..<4 {
            if i > 0 { later.withLock { $0 += 880 } }
            #expect(try await answer(wake(key)) == "awake", "\(i)")
        }
        try await until("the rest") { relay.aboutAgents.last?.contains(#""rest":9"#) == true }
        let rest = try #require(try list(relay.aboutAgents.count - 1).keys[0]["rest"] as? Int)
        #expect((955...960).contains(rest))
        later.withLock { $0 += 880 }
        // The server should have known, so it hears it again. But not each time, because Yawn may only send so much.
        let before = relay.aboutAgents.count
        for _ in 0..<2 { #expect(try await answer(wake(key)) == "limit") }
        try await said(before + 3)
        #expect(relay.aboutAgents[before...].count { $0.contains(#""rest":"#) && !$0.contains(#""rest":0"#) } == 1)
        #expect(wakes.count == 4)
        // The iPhone has its own limits.
        #expect(try await relay.send("wake", #require(store.saved)).status == 200)
        #expect(lines.withLock { $0.contains("press") })
    }

    @Test func theListComesFirstOnEachConnection() async throws {
        try await pair()
        _ = try await add()
        try await said(2)
        relay.cut()
        try await said(3)
        #expect(try list(2).keys.count == 1 && list(2).code == nil)
        await link.stop()
        // Yawn is opened again.
        let again = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: next, log: { _ in })
        for await agents in again.agents() { #expect(agents.map(\.platform) == [.claude]); break }
        await again.start { _ in PhoneReply(battery: 1, charging: false, agents: [], lastSleep: nil) }
        try await said(4)
        #expect(try list(3).keys.count == 1)
        await again.stop()
    }

    // MARK: Keys

    /// With other keys the old agents can't get in any more, so they are gone, and so is the file.
    @Test func newKeysEndTheAgents() async throws {
        for way in 0..<3 {
            try await pair()
            let key = try await add()
            try await until("added") { agents.count == 1 }
            switch way {
            case 0: try await link.makeKeys(replacing: true)
            case 1: try await link.unpair()
            default: try await link.use(URL(string: "https://mine.example.com")!)
            }
            try await until("gone, \(way)") { agents.isEmpty }
            #expect(!hasFile, "\(way)")
            if way == 0 {
                try await connected()
                wake(key)
                try await until("ignored") { lines.withLock { $0.contains("ignored something") } }
                #expect(wakes.isEmpty)
                try await link.unpair()
            }
        }
    }

    /// Yawn was stopped between the new keys and the file, or the file came from another Mac.
    @Test func aFileForOtherKeysIsDeleted() async throws {
        var other = AgentBook(id: String(repeating: "a", count: 64), saved: nil)
        try other.add(agentHash("yawn-agent", "x"), .claude, now: Date())
        other.keep(agentHash("yawn-agent", "x"))
        try other.data().write(to: file)
        try await pair()
        #expect(!hasFile && relay.aboutAgents.isEmpty && agents.isEmpty)
    }

    /// Leaving the iPhone's page takes the keys away, but not from an agent.
    @Test func keysThatAnAgentNeedsStay() async throws {
        try await pair()
        let key = try await add()
        let gone = try await link.unpairIfUnused(), forgotten = try await link.forgetKeysWithoutAgents()
        #expect(!gone && !forgotten && link.isPaired)
        #expect(try await answer(wake(key)) == "awake")
        try await link.remove(agentHash("yawn-agent", key))
        // So that the server can say no to it, rather than nothing.
        let stillNot = try await link.forgetKeysWithoutAgents()
        #expect(!stillNot && link.isPaired)
        let now = try await link.unpairIfUnused()
        #expect(now && !link.isPaired && !hasFile)
    }

    /// The same if Yawn was only just opened and hasn't read its list of agents yet.
    @Test func keysThatAnAgentNeedsStayAfterARestart() async throws {
        try await pair()
        _ = try await add()
        await link.stop()
        let new = try PhoneLink(relay: relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: next)
        let gone = try await new.unpairIfUnused()
        #expect(!gone && new.isPaired && store.saved != nil && hasFile)
    }

    @Test func theIPhoneIsIgnoredWhileItMayNotWake() async throws {
        try await pair()
        let key = try await add(), secrets = try #require(store.saved)
        func press() { relay.push(relayed(message("wake", key: secrets.key, ts: Int(Date().timeIntervalSince1970)))) }
        link.setPhoneMayWake(false)
        press()
        try await until("ignored") { lines.withLock { $0.contains("ignored a press") } }
        #expect(try await answer(wake(key)) == "awake")
        #expect(events.withLock { !$0.contains { if case .wake = $0 { true } else { false } } })
        link.setPhoneMayWake(true)
        press()
        try await until("a press") { lines.withLock { $0.contains("press") } }
    }

    /// Settings has to say so, but the agent is out all the same.
    @Test func removingWorksEvenIfItCannotBeSaved() async throws {
        try await pair()
        let key = try await add()
        try await until("added") { agents.count == 1 }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await #expect(throws: AgentProblem.notSaved) { try await link.remove(agentHash("yawn-agent", key)) }
        #expect(try await answer(wake(key)) == "unknown")
        try await until("gone") { agents.isEmpty }
    }

    /// Nobody may believe that an agent was added which is gone after a restart.
    @Test func anAgentThatCannotBeSavedIsNotAdded() async throws {
        try await pair()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await #expect(throws: AgentProblem.notSaved) { try await add() }
        #expect(agents.isEmpty && !hasFile)
    }
}

/// Quitting while something arrives. Each round has a new chance that both happen at the same moment.
@Test(.timeLimit(.minutes(1))) func whoeverStopsListeningNeverWaitsForNews() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-listen-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let link = try PhoneLink(relay: URL(string: "http://127.0.0.1:9")!, pairingFolder: folder, supportFolder: folder, store: MemoryStore(), next: MemoryStore(), log: { _ in })
    for _ in 0..<3000 {
        let listeners = [Task { for await _ in link.events() {} }, Task { for await _ in link.agents() {} }]
        await Task.yield()
        async let news: Void = link.tellForTest()
        listeners.forEach { $0.cancel() }
        await news
        for listener in listeners { await listener.value }
    }
}

private extension PhoneLink {
    func tellForTest() async { state.withLock { state in for _ in 0..<5 { state.tell(.connected(false)); state.agents.tell() } } }
}
