import Foundation
import IOKit.pwr_mgt
import os
import Testing
import YawnCore
@testable import YawnLink

/// Everything the app would be told, with a way to wait for the next thing.
private actor Events {
    private(set) var all: [PhoneEvent] = []
    init(_ stream: AsyncStream<PhoneEvent>) { Task { for await event in stream { await add(event) } } }
    private func add(_ event: PhoneEvent) { all.append(event) }

    var wakes: Int { all.filter { if case .wake = $0 { true } else { false } }.count }

    /// Whether it was connected, each time that changed.
    var states: [Bool] { all.compactMap { if case .connected(let up) = $0 { up } else { nil } } }

    /// What happened arrives here a moment later, so these two wait for it before they compare.
    func expect(states expected: [Bool], at location: SourceLocation = #_sourceLocation) async throws {
        try await until("\(all)", at: location) { states.count >= expected.count }
        #expect(states == expected, sourceLocation: location)
    }
    func expect(wakes expected: Int, at location: SourceLocation = #_sourceLocation) async throws {
        try await until("\(all)", at: location) { wakes >= expected }
        #expect(wakes == expected, sourceLocation: location)
    }

    /// Waits until `.connected(true)` has been seen `count` times. The tests' clock stands still meanwhile, so this never ends
    /// if the connection first wants to wait for something.
    func connected(_ count: Int, at location: SourceLocation = #_sourceLocation) async throws {
        try await until("not connected: \(all)", at: location) { states.count { $0 } >= count }
    }
}

private final class Setup {
    let relay: LocalRelay, folder: URL, store = MemoryStore(), next = MemoryStore(), link: PhoneLink, events: Events
    let time = TestClock()
    let lines = OSAllocatedUnfairLock<[String]>(initialState: [])

    /// `name` is what the certificate has to be for.
    init(secure: Bool = false, trusted: Bool = true, name: String = "127.0.0.1") throws {
        relay = try LocalRelay()
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let secureOne = URL(string: "https://\(name):\(relay.secure.port!)")!
        link = try PhoneLink(relay: secure ? secureOne : relay.plain, pairingFolder: folder, supportFolder: folder, store: store, next: next,
                             clock: time.clock, anchors: trusted ? [relay.certificate] : nil, readAgain: 0.1, log: { [lines] line in lines.withLock { $0.append(line) } })
        events = Events(link.events())
    }
    deinit {
        thinking?.open()
        try? FileManager.default.removeItem(at: folder)
    }

    var secrets: Secrets { get throws { try #require(try store.load()) } }

    /// What each message brought along when the app was asked for an answer.
    let asked = OSAllocatedUnfairLock<[PhoneEvent]>(initialState: [])

    /// Holds up the app's answers.
    var thinking: Gate?

    private var answer: @Sendable (PhoneEvent) async -> PhoneReply {
        { [asked, thinking] event in
            asked.withLock { $0.append(event) }
            await thinking?.wait()
            return PhoneReply(battery: 81, charging: true, agents: [.claude], lastSleep: .agentsDone)
        }
    }

    func start() async { await link.start(answer: answer) }

    /// Starts, and asks for something else while that is still reading the secrets.
    func startsSlowly<Result: Sendable>(during other: @escaping @Sendable (PhoneLink) async throws -> Result) async throws {
        let gate = Gate(), link = link, answer = answer
        store.slowLoad.withLock { $0 = gate }
        async let started: Void = link.start(answer: answer)
        defer { gate.open() }
        try await until("reading") { gate.isReached }
        async let done = other(link)
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await started
        _ = try await done
    }

    func connect() async throws {
        try await link.pair()
        await start()
        try await events.connected(1)
    }

    /// As if the lid had been closed, for ten minutes unless told otherwise.
    func pretendSleep(_ seconds: Double = 600) async throws { try await time.sleep(seconds, link.poke) }

    /// As if the Mac had been awake for this much longer.
    func pretendAwake(_ seconds: Double) async throws { try await time.pass(seconds, link.poke) }

    /// A few bytes from the relay, half a minute after the last ones. Returns once they were read.
    func push(raw bytes: [UInt8], after seconds: Double = 30) async throws {
        try await time.sleep(seconds, looks: 3, grace: false, link.poke)
        relay.push(raw: bytes)
        try await time.settle(looks: 3, link.poke)
    }

    /// How often this was logged.
    func count(_ line: String) -> Int { lines.withLock { $0.count { $0 == line } } }
    func logged(_ line: String, _ times: Int = 1) async throws {
        try await until("\(line): \(count(line)) times") { count(line) >= times }
    }
}

@Suite(.serialized, .timeLimit(.minutes(5))) struct LinkTests {
    @Test(arguments: [false, true]) func roundTrip(secure: Bool) async throws {
        let s = try Setup(secure: secure)
        await s.start()  // not paired yet, so it only waits
        try await s.link.pair()
        try await s.events.connected(1)
        #expect(s.relay.lastRequest.hasPrefix("GET /mac?lane=main HTTP/1.1\r\n"))
        #expect(s.relay.lastRequest.contains("\r\nUser-Agent: yawn-mac/1\r\n"))
        let secrets = try s.secrets
        for _ in 0..<3 {
            let nonce = newNonce(), (status, reply) = try await s.relay.send("wake", secrets, nonce: nonce)
            let body = #"{"agents":["claude"],"awake":true,"battery":81,"charging":true,"lastSleep":"agentsDone"}"#
            #expect(status == 200)
            #expect(reply == ["nonce": nonce, "body": body, "proof": Proof.make(secrets.key, "yawn1-reply\n\(nonce)\n\(body)")])
        }
        try await s.events.expect(wakes: 3)
        let told = await s.events.all.filter { $0 != .connected(true) && $0 != .connected(false) }
        #expect(s.asked.withLock { $0 } == told)  // the very same events
    }

    @Test func tellsWhoRanIt() async throws {
        let s = try Setup()
        try await s.connect()
        let secrets = try s.secrets, half = String(newNonce().prefix(16))
        let marked = half + Proof.make(secrets.key, "yawn1-by-hand\n\(half)").prefix(16)
        for nonce in [marked, newNonce()] { #expect(try await s.relay.send("wake", secrets, nonce: nonce).status == 200) }
        let byHand = s.asked.withLock { $0.compactMap { if case .wake(_, let byHand) = $0 { byHand } else { nil } } }
        #expect(byHand == [true, false])
    }

    /// tests/phone/why.mjs needs these lines. They stay readable in the Mac's log for days, so nothing private may be in them.
    @Test func theLogSaysWhatHappenedAndNothingPrivate() async throws {
        let s = try Setup()
        try await s.connect()
        var live = s.link.liveConnections().makeAsyncIterator()
        let port = try #require(await live.next()??.mac.port), secrets = try s.secrets
        _ = try await s.relay.send("wake", secrets)
        try await s.logged("answered")
        s.relay.push(#"{"t":"msg","type":"wake"}"#)
        try await s.logged("ignored something")
        s.relay.cut()
        try await s.events.connected(2)
        await s.link.stop()
        try await s.logged("not connected: stopped")
        let all = s.lines.withLock { $0 }
        #expect(all.first == "connected: \(port)")
        #expect(all.map { $0.replacing(/[0-9]+/, with: "N") } == ["connected: N", "press", "answered", "ignored something", "not connected: closed", "connected: N", "not connected: stopped"], "\(all)")
    }

    /// The connection dies with the answer in it, or before the app has answered. The relay asks again on the next one.
    @Test(arguments: [false, true]) func lostAnswerIsSentAgain(stillThinking: Bool) async throws {
        let s = try Setup(), gate = Gate()
        s.thinking = gate
        if !stillThinking { gate.open() }
        try await s.connect()
        s.relay.mute()
        let relay = s.relay, secrets = try s.secrets
        async let press = relay.send("wake", secrets)
        try await until("the press") { stillThinking ? s.asked.withLock { $0.count } == 1 : s.relay.answers == 1 }
        #expect(s.relay.answers == (stillThinking ? 0 : 1))
        s.relay.cut()
        try await s.events.connected(2)
        try await s.logged("the same press again")
        gate.open()
        let (status, reply) = try await press
        #expect(status == 200 && reply?["body"]?.contains(#""battery":81"#) == true)
        try await s.events.expect(wakes: 1)
        #expect(s.asked.withLock { $0.count } == 1)
    }

    /// The Mac has just lost its connection when the iPhone asks. The relay keeps the press until the Mac is back.
    @Test func aPressWhileTheMacReconnectsArrivesOnce() async throws {
        let s = try Setup()
        try await s.connect()
        let relay = s.relay, secrets = try s.secrets
        await s.link.stop()
        try await until("gone") { relay.macs == 0 }
        async let press = relay.send("wake", secrets)
        try await Task.sleep(for: .milliseconds(900))
        #expect(s.asked.withLock { $0.isEmpty })
        await s.start()
        let (status, reply) = try await press
        #expect(status == 200 && reply?["body"]?.contains(#""battery":81"#) == true)
        try await s.events.expect(wakes: 1)
        #expect(try await relay.send("wake", secrets).status == 200)
        #expect(s.asked.withLock { $0.count } == 2)
    }

    @Test func onlyAnExactAndRecentRepeatIsAnswered() async throws {
        let s = try Setup()
        try await s.connect()
        let now = Int(Date().timeIntervalSince1970), wake = message("wake", key: try s.secrets.key, ts: now), text = relayed(wake, forwarded: now)
        for count in 1...2 {
            s.relay.push(text)
            try await until("an answer") { s.relay.answers == count }
        }
        let changed = [("type", "sleep"), ("ts", now + 1), ("nonce", newNonce()), ("lane", "other"), ("proof", newNonce() + newNonce())] as [(String, Any)]
        for (count, other) in (changed.map { relayed(wake.merging([$0]) { $1 }, forwarded: now) } + [relayed(wake, forwarded: now + 1), text + " "]).enumerated() {
            s.relay.push(other)
            try await s.logged("ignored something", count + 1)
        }
        try await s.pretendSleep(61)
        s.relay.push(text)
        try await s.logged("ignored something", 8)
        #expect(s.relay.answers == 2)
        try await s.events.expect(wakes: 1)
    }

    /// All eleven arrive before the app has answered one, and still each gets its answer.
    @Test func onlyTheLastTenAnswersAreKept() async throws {
        let s = try Setup(), gate = Gate()
        s.thinking = gate
        try await s.connect()
        let now = Int(Date().timeIntervalSince1970), key = try s.secrets.key
        let texts = (0..<11).map { _ in relayed(message("wake", key: key, ts: now)) }
        for text in texts { s.relay.push(text) }
        try await until("all eleven") { s.asked.withLock { $0.count } == 11 }
        #expect(s.relay.answers == 0)
        gate.open()
        try await until("eleven answers") { s.relay.answers == 11 }
        s.relay.push(texts[0])
        try await s.logged("ignored something")
        s.relay.push(texts[1])
        try await until("one more answer") { s.relay.answers > 11 }
        #expect(s.relay.answers == 12)
    }

    /// Nobody trusts it, or it is a good one, but for another server.
    @Test(arguments: [(false, "127.0.0.1"), (true, "localhost")]) func untrustedCertificateIsRefused(trusted: Bool, name: String) async throws {
        let s = try Setup(secure: true, trusted: trusted, name: name)
        try await s.link.pair()
        await s.start()
        try await s.logged("not connected: untrusted", 2)
        #expect(await s.events.all == [.connected(false)])
        #expect(s.relay.lastRequest == "")  // so the relay pass was never sent either
    }

    @Test func badMessagesAreIgnored() async throws {
        let s = try Setup()
        try await s.connect()
        let secrets = try s.secrets, now = Int(Date().timeIntervalSince1970)
        let good = message("wake", key: secrets.key, ts: now)
        s.relay.push(relayed(message("wake", key: secrets.pass, ts: now)))       // forged
        s.relay.push(relayed(message("wake", key: secrets.key, ts: now - 100)))  // old
        s.relay.push(relayed(message("unlock", key: secrets.key, ts: now)))      // unknown
        s.relay.push(#"{"t":"poke","id":"x","forwarded":1}"#)
        s.relay.push("junk")
        for _ in 0..<3 { s.relay.push(relayed(good)) }                           // repeated
        #expect(try await s.relay.send("wake", secrets).status == 200)          // still connected, and all of it was read
        try await s.events.expect(wakes: 2)

        // The app restarts, and a lying relay sends the same message once more.
        await s.link.stop()
        let link = try PhoneLink(relay: s.relay.plain, pairingFolder: s.folder, supportFolder: s.folder, store: s.store, next: s.next)
        let events = Events(link.events())
        await link.start { _ in PhoneReply(battery: 1, charging: false, agents: [], lastSleep: nil) }
        try await events.connected(1)
        s.relay.push(relayed(good, forwarded: now))
        #expect(try await s.relay.send("wake", secrets).status == 200)
        try await events.expect(wakes: 1)
    }

    @Test(arguments: [false, true]) func deadAfterSleep(secure: Bool) async throws {
        let s = try Setup(secure: secure)
        try await s.connect()
        s.relay.freeze()
        try await s.pretendSleep()
        try await until("a ping") { s.relay.pings == 1 }
        try await s.pretendAwake(Connection.pingLimit - 0.1)
        try await s.events.expect(states: [false, true])  // the answer may still come
        try await s.pretendAwake(0.2)
        try await s.events.connected(2)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
    }

    @Test func aliveAfterSleepIsKept() async throws {
        let s = try Setup()
        try await s.connect()
        try await s.pretendSleep()
        try await until("an answered ping") { s.relay.pongsSent == 1 }
        try await s.pretendAwake(Connection.pingLimit + 0.5)
        try await s.events.expect(states: [false, true])
    }

    /// Far more checks than the relay allows messages: the rest must wait, with room left for answers.
    @Test func neverFloodsTheRelay() async throws {
        let s = try Setup()
        try await s.connect()
        for count in 1...40 {
            s.link.check()
            try await s.time.settle(s.link.poke)
            try await until("an answered ping") { s.relay.pongsSent >= min(count, 14) }
        }
        #expect(s.relay.pings == 14)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
        #expect(await s.events.all.filter { $0 == .connected(true) }.count == 1)
    }

    @Test func closedConnectionComesBackAtOnce() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.cut()
        try await s.events.connected(2)
    }

    @Test func errorPagesMeanTryLater() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.refuse()
        for (count, wait) in [1.0, 2, 4, 8].enumerated() {
            try await s.logged("not connected: refused", count + 1)
            try await s.pretendAwake(0.79 * wait)  // each wait is up to a fifth shorter or longer
            #expect(s.relay.refusals == count + 1)
            try await s.pretendAwake(0.42 * wait)
        }
        try await s.logged("not connected: refused", 5)
        #expect(s.relay.refusals == 5)
        try await s.events.expect(states: [false, true, false])
        // Before the Mac sleeps it tries once more, but doesn't begin to hurry again: the next wait is 32 s.
        s.link.check()
        try await s.logged("not connected: refused", 6)
        try await s.pretendAwake(20)
        #expect(s.relay.refusals == 6)
    }

    @Test func newPairCutsOffTheOldOne() async throws {
        let s = try Setup()
        try await s.link.pair()
        let old = try s.secrets
        try await s.connect()
        #expect(try s.store.load() == old)  // pairing again keeps the pair
        try await s.link.pair(replacing: true)
        try await s.events.connected(2)
        let new = try s.secrets
        #expect(new.key != old.key && new.pass != old.pass)
        try await until("the old connection is gone") { s.relay.macs == 1 }
        #expect(try await s.relay.send("wake", old).status == 503)
        #expect(try await s.relay.send("wake", new).status == 200)
        try await s.events.expect(wakes: 1)

        let file = try Data(contentsOf: s.folder.appending(path: "yawn-pairing.json"))
        let saved = try JSONDecoder().decode(PairingFile.self, from: file)
        #expect(saved == PairingFile(url: s.relay.plain.absoluteString, key: new.key, pass: new.pass, region: "", lane: "main"))
        #expect(new.key.wholeMatch(of: /[0-9a-f]{64}/) != nil && new.pass.wholeMatch(of: /[0-9a-f]{64}/) != nil)
    }

    @Test func unpairLeavesNothing() async throws {
        let s = try Setup()
        try await s.connect()
        let old = try s.secrets
        #expect(try await s.relay.send("wake", old).status == 200)
        #expect(try await s.link.unpair() == true)
        #expect(try await s.link.unpair() == nil, "without a file there is no telling")
        #expect(!s.link.isPaired)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.folder.path) == [])
        try await until("the connection is gone") { let down = await s.events.states.last == false; return down && s.relay.macs == 0 }
        #expect(try await s.relay.send("wake", old).status == 503)
    }

    /// macOS may ask before Yawn sees iCloud Drive, so nobody who never used an iPhone should notice it.
    @Test func unpairWithoutAPairNeverLooksForTheFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-locked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: PhoneLinkError.folderNotAllowed) { try PairingFile.key(in: folder) }
        let elsewhere = folder.deletingLastPathComponent()
        let link = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: elsewhere.appending(path: "none"),
                                 store: MemoryStore(), next: MemoryStore())
        #expect(try await link.unpair() == nil)
    }

    @Test func failedFileKeepsTheOldPair() async throws {
        let store = MemoryStore(), old = try Secrets.random(), nowhere = URL(filePath: "/nonexistent/yawn")
        store.save(old)
        let link = try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: nowhere, supportFolder: nowhere, store: store, next: MemoryStore())
        await #expect(throws: (any Error).self) { try await link.pair(replacing: true) }
        #expect(try store.load() == old)
    }

    @Test func aFailedChangeGoesBackToTheOldPair() async throws {
        let s = try Setup()
        try await s.connect()
        let old = try s.secrets, files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: s.folder.path)
        await #expect(throws: PhoneLinkError.folderNotAllowed) { try await s.link.pair(replacing: true) }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.folder.path)
        #expect(try s.link.isPaired && s.secrets == old && s.next.load() == nil && PairingFile.key(in: s.folder) == old.key)
        try await s.events.connected(2)
        #expect(try await s.relay.send("wake", old).status == 200)
    }

    enum Moment: CaseIterable { case newOneSaved, fileWritten, newOneCounts }
    /// Yawn is stopped in the middle of making a new key. Whatever the iPhone's file has then is what works, and nothing else.
    @Test(arguments: Moment.allCases, [false, true]) func aStopInBetweenLeavesOneWorkingKey(moment: Moment, pairsFirst: Bool) async throws {
        let s = try Setup()
        try await s.link.pair()
        let old = try s.secrets, new = try Secrets.random()
        s.next.save(new)
        if moment != .newOneSaved {
            try PairingFile(url: s.relay.plain.absoluteString, key: new.key, pass: new.pass, region: "", lane: "main").write(to: s.folder)
        }
        if moment == .newOneCounts { s.store.save(new) }
        let unfinished = s.folder.appending(path: PrivateFile.unfinished(PairingFile.name))
        if moment == .newOneSaved { try Data("half".utf8).write(to: unfinished) }
        let (works, refused) = moment == .newOneSaved ? (old, new) : (new, old)

        let link = try PhoneLink(relay: s.relay.plain, pairingFolder: s.folder, supportFolder: s.folder, store: s.store, next: s.next)
        let events = Events(link.events())
        if pairsFirst { try await link.pair() }
        await link.start { _ in PhoneReply(battery: 1, charging: false, agents: [], lastSleep: nil) }
        try await events.connected(1)
        #expect(try s.secrets == works && s.next.load() == nil && PairingFile.key(in: s.folder) == works.key)
        #expect(!FileManager.default.fileExists(atPath: unfinished.path))
        #expect(try await s.relay.send("wake", refused).status == 503)
        #expect(try await s.relay.send("wake", works).status == 200)
        try await events.expect(wakes: 1)
        await link.stop()
    }

    @Test func aStopInTheVeryFirstPairingLeavesNothing() async throws {
        let s = try Setup()
        s.next.save(try .random())
        await s.start()
        #expect(try !s.link.isPaired && s.store.load() == nil)
        try await s.link.pair()
        try await s.events.connected(1)
        #expect(try s.next.load() == nil && PairingFile.key(in: s.folder) == s.secrets.key)
        // Removing Yawn takes a leftover with it.
        try FileManager.default.removeItem(at: s.folder.appending(path: PairingFile.name))
        s.next.save(try .random())
        try await s.link.unpair()
        #expect(try s.store.load() == nil && s.next.load() == nil)
    }

    /// The new key was written, then Yawn stopped, and at the next start iCloud Drive is off. The iPhone has the new key.
    @Test(arguments: [false, true]) func aMissingFileDecidesNothing(opensSetup: Bool) async throws {
        let s = try Setup(), file = s.folder.appending(path: PairingFile.name), new = try Secrets.random()
        try await s.link.pair()
        let old = try s.secrets
        s.next.save(new)
        try FileManager.default.removeItem(at: file)
        await s.start()
        try await s.events.connected(1)
        #expect(try s.secrets == old && s.next.load() == new)

        // iCloud Drive is back. Yawn finds out by itself, or when the iPhone step is opened.
        let link = try PhoneLink(relay: s.relay.plain, pairingFolder: s.folder, supportFolder: s.folder, store: s.store, next: s.next,
                                 readAgain: opensSetup ? 3600 : 0.1)
        await s.link.stop()
        let events = Events(link.events())
        await link.start { _ in PhoneReply(battery: 1, charging: false, agents: [], lastSleep: nil) }
        try await events.connected(1)
        try PairingFile(url: s.relay.plain.absoluteString, key: new.key, pass: new.pass, region: "", lane: "main").write(to: s.folder)
        if opensSetup { try await link.pair() }
        try await until("connected with the new key") { let up = await events.states.last == true; return up && s.relay.lastRequest.contains(new.pass) }
        #expect(try s.secrets == new && s.next.load() == nil)
        #expect(try await s.relay.send("wake", new).status == 200)
        await link.stop()
    }

    /// Guessing could leave the Mac with a key the iPhone doesn't have.
    @Test func waitsForTheFileThatDecides() async throws {
        let s = try Setup(), file = s.folder.appending(path: PairingFile.name), new = try Secrets.random()
        try await s.link.pair()
        s.next.save(new)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)     // can't be read
        await s.start()
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await !s.events.all.contains(.connected(true)) && s.next.load() == new)
        try FileManager.default.removeItem(at: file)
        try PairingFile(url: s.relay.plain.absoluteString, key: new.key, pass: new.pass, region: "", lane: "main").write(to: s.folder)
        try await s.events.connected(1)
        #expect(try s.secrets == new && s.next.load() == nil)
    }

    /// Writing to iCloud Drive can be slow. The old key is refused from the start.
    @Test func theOldKeyStopsWorkingAtOnce() async throws {
        let s = try Setup()
        try await s.connect()
        let old = try s.secrets, now = Int(Date().timeIntervalSince1970)
        let link = s.link, gate = Gate()
        s.next.slowSave.withLock { $0 = gate }
        defer { gate.open() }
        async let change: Void = link.pair(replacing: true)
        try await until("saving") { gate.isReached }
        try await until("the old connection is gone") { let down = await s.events.states.last == false; return down && s.relay.macs == 0 }
        #expect(try s.secrets == old, "still in the middle of it")
        #expect(try await s.relay.send("wake", old).status == 503)
        gate.open()
        try await change
        try await s.events.connected(2)
        // Not even over the new connection.
        s.relay.push(relayed(message("wake", key: old.key, ts: now)))
        #expect(try await s.relay.send("wake", old).status == 503)
        #expect(await s.events.wakes == 0)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
        try await s.events.expect(wakes: 1)
    }

    /// Whoever pressed with the old key hears nothing more once there is a new one.
    @Test func aWakeOnItsWayGetsNoAnswerAfterwards() async throws {
        let s = try Setup(), gate = Gate()
        s.thinking = gate
        try await s.connect()
        s.relay.push(relayed(message("wake", key: try s.secrets.key, ts: Int(Date().timeIntervalSince1970))))
        try await until("the press") { s.asked.withLock { $0.count } == 1 }
        try await s.link.pair(replacing: true)
        try await s.events.connected(2)
        gate.open()
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
        try await Task.sleep(for: .milliseconds(50))
        #expect(s.relay.answers == 1)
    }

    @Test func pairingAgainWorksOnceTheFolderIsThere() async throws {
        let s = try Setup()
        try FileManager.default.removeItem(at: s.folder)
        await s.start()
        await #expect(throws: PhoneLinkError.noShortcutsFolder) { try await s.link.pair() }
        #expect(try !s.link.isPaired && s.store.load() == nil)
        try FileManager.default.createDirectory(at: s.folder, withIntermediateDirectories: true)
        try await s.link.pair()
        #expect(s.link.isPaired)
        try await s.events.connected(1)
    }

    @Test func startOverlappingUnpairEndsDisconnected() async throws {
        let s = try Setup()
        try await s.link.pair()
        let old = try s.secrets
        try await s.startsSlowly(during: { try await $0.unpair() })
        try await Task.sleep(for: .milliseconds(100))
        try await until("the connection is gone") { let down = await s.events.states.last == false; return down && s.relay.macs == 0 }
        #expect(try await s.relay.send("wake", old).status == 503)
    }

    @Test func startOverlappingPairEndsConnected() async throws {
        let s = try Setup()
        try await s.startsSlowly(during: { try await $0.pair() })
        try await until("connected") { await s.events.states.last == true }
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
    }

    /// Two Macs with the same iCloud account see the same folder.
    @Test func anotherMacsFileIsLeftAlone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-pair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func mac(_ name: String) throws -> (link: PhoneLink, store: MemoryStore) {
            let store = MemoryStore()
            return (try PhoneLink(relay: URL(string: "https://relay.invalid")!, pairingFolder: folder, supportFolder: folder.appending(path: name), store: store, next: MemoryStore()), store)
        }
        let first = try mac("first"), second = try mac("second")
        try await first.link.pair()
        await #expect(throws: PhoneLinkError.pairedWithAnotherMac) { try await second.link.pair() }
        #expect(!second.link.isPaired)
        #expect(try await second.link.unpair() == nil)
        #expect(try PairingFile.key(in: folder) == first.store.load()?.key)

        try await second.link.pair(takingOver: true)
        #expect(try PairingFile.key(in: folder) == second.store.load()?.key)
        await #expect(throws: PhoneLinkError.pairedWithAnotherMac) { try await first.link.pair(replacing: true) }
        #expect(try await first.link.unpair() == false)
        #expect(try PairingFile.key(in: folder) == second.store.load()?.key)
        #expect(try await second.link.unpair() == true)
        #expect(try PairingFile.key(in: folder) == nil)

        try Data("damaged".utf8).write(to: folder.appending(path: PairingFile.name))
        try await first.link.pair()
        #expect(try PairingFile.key(in: folder) == first.store.load()?.key)
    }

    @Test(arguments: [(1, "junk"), (9, "ping")]) func noisyRelayIsLeftForAWhile(opcode: Int, text: String) async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.push(opcode: opcode, Array(text.utf8), count: Connection.junkPerHour)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)  // still connected, and all of it was read
        #expect(s.relay.pongs == (opcode == 9 ? 14 : 0))  // 6 of our 20 messages a minute are kept for answers
        s.relay.push(opcode: opcode, Array(text.utf8))
        try await s.logged("not connected: noisy")
        try await s.pretendSleep(Connection.restTime - 1)  // not even a wake cuts the wait short
        try await s.events.expect(states: [false, true, false])
        try await s.pretendSleep(Connection.restTime * 0.2 + 2)
        try await s.events.connected(2)
    }

    @Test func aRelayThatHadTooMuchIsLeftForAWhile() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.push(opcode: 8, [0x0f, 0xa8])  // 4008, "too many messages"
        try await s.logged("not connected: noisy")
        try await s.pretendSleep(20)
        try await s.events.expect(states: [false, true, false])
    }

    /// Rare enough to stay under any limit per minute, but each would wake a closed Mac.
    @Test(arguments: ["junk", "unasked pong", "unfinished message", "unfinished frame", "control frame"]) func rareJunkIsNotEndless(kind: String) async throws {
        let s = try Setup()
        try await s.connect()
        let bytes: [UInt8] = switch kind {
        case "junk": [0x81, 1, 65]
        case "unasked pong": [0x81, 9] + Array("yawn-pong".utf8) + [0x81, 9] + Array("yawn-pong".utf8)    // the first is welcome
        case "unfinished message": [0x01, 1, 65]
        case "control frame": [0x8a, 0]
        default: [65]
        }
        s.relay.mute()  // so nothing but these bytes arrives
        if kind == "unfinished frame" { try await s.push(raw: [0x81, 126, 0x20, 0]) }
        let harmless = kind == "unfinished frame" ? -1 : 0
        for _ in 0..<(Connection.junkPerHour + harmless) { try await s.push(raw: bytes) }
        try await s.events.expect(states: [false, true])
        // One more is enough, unless the connection was so slow that it read two together. They count as one then.
        for _ in 1...15 where s.count("not connected: noisy") == 0 { try await s.push(raw: bytes) }
        try await s.logged("not connected: noisy")
        try await s.events.expect(states: [false, true, false])
    }

    /// Even all day long, and a real press still gets through.
    @Test func aLittleJunkIsHarmless() async throws {
        let s = try Setup()
        try await s.connect()
        for _ in 0..<200 { try await s.push(raw: [0x81, 1, 65], after: 40) }
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
        #expect(await s.events.all.filter { $0 == .connected(false) }.count == 1)
    }

    @Test func genuineMessagesDoNotCount() async throws {
        let s = try Setup()
        try await s.connect()
        let now = Int(Date().timeIntervalSince1970), key = try s.secrets.key
        for _ in 0..<130 {
            s.relay.push(relayed(message("wake", key: key, ts: now)))
        }
        try await s.events.expect(wakes: 130)
        try await s.events.expect(states: [false, true])
    }

    /// The relay hangs up again and again. Each time wakes the Mac, which then reconnects at once.
    @Test func hangingUpIsNotEndless() async throws {
        let s = try Setup()
        try await s.connect()
        for round in 1...Connection.junkPerHour {
            s.relay.cut()
            try await s.logged("not connected: closed", round)
            try await s.time.sleep(20, grace: false, s.link.poke)
            try await s.events.connected(round + 1)
        }
        s.relay.cut()
        try await s.logged("not connected: noisy")
        try await s.pretendSleep(20)
        #expect(await s.events.states.count { $0 } == 101)
    }

    /// A read that fails says nothing about being paired.
    @Test func failedReadIsTriedAgain() async throws {
        let s = try Setup()
        try s.store.save(.random())
        s.store.failures.withLock { $0 = 3 }
        #expect(!s.link.isPaired)
        let began = ContinuousClock.now
        await s.start()  // fails, then again after 0.1 s, and connects 0.2 s after that
        try await s.events.connected(1)
        #expect(ContinuousClock.now - began > .milliseconds(250))
        #expect(s.link.isPaired)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
    }

    @Test func stoppingEndsTheTries() async throws {
        let s = try Setup()
        try s.store.save(.random())
        s.store.failures.withLock { $0 = 9 }
        await s.start()
        await s.link.stop()
        try await Task.sleep(for: .milliseconds(250))
        #expect(s.store.failures.withLock { $0 } == 7)
        #expect(await s.events.all == [.connected(false)])
    }

    @Test func floodIsCutOff() async throws {
        let relay = try LocalRelay()
        let port = UInt16(try #require(relay.flooding.port))
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(status == 0)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let channel: any Channel = TLSChannel(fd: fd, host: "127.0.0.1", anchors: [relay.certificate])
        while try !channel.handshake() { usleep(1000) }
        try await until("more than is read at once") {
            var waiting: Int32 = 0
            return ioctl(fd, 0x4004667f, &waiting) == 0 && waiting > TLSChannel.mostAtOnce + 20_000  // FIONREAD
        }
        #expect(throws: LinkFailure.noisy) { try channel.read() }
    }

    @Test func oneLateGoodbyeIsForgiven() async throws {
        let s = try Setup(), goodbye: [UInt8] = [0x0f, 0xa0]  // 4000, "replaced"
        try await s.connect()
        s.relay.push(opcode: 8, goodbye)
        try await s.events.connected(2)
        s.relay.push(opcode: 8, goodbye)  // again: another Mac really has this pairing
        try await s.logged("not connected: replaced", 2)
        try await s.pretendAwake(Connection.restTime - 1)
        try await s.events.expect(states: [false, true, false, true, false])

        s.link.check()  // the Mac is about to sleep, so it takes the connection back once
        try await s.events.connected(3)
        s.relay.push(opcode: 8, goodbye)
        try await s.logged("not connected: replaced", 3)
        try await s.pretendAwake(Connection.restTime - 1)
        #expect(await s.events.states.count { $0 } == 3)
    }

    /// The network is gone in the middle of connecting, so the attempt is given up and the next one works. macOS still tries to
    /// deliver what the first one said, and after a short sleep it gets there. The relay must not take it for a new connection.
    @Test func anAttemptThatWasGivenUpNeverArrives() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.holdUp()
        let visits = s.relay.visits
        s.relay.cut()
        try await s.logged("not connected: closed")
        try await Task.sleep(for: .milliseconds(100))
        try await s.pretendAwake(Connection.connectLimit + 0.1)
        try await s.logged("not connected: timeout")
        s.relay.hurryUp()
        try await s.pretendAwake(2)
        try await s.pretendAwake(Connection.connectLimit)
        try await s.events.connected(2)
        #expect(s.relay.visits == visits + 1, "only the one that works")
        try await s.pretendSleep(60)
        s.relay.arrive()
        try await Task.sleep(for: .milliseconds(200))
        try await s.pretendSleep(60)
        #expect(try await s.relay.send("wake", s.secrets).status == 200)
        #expect(s.count("not connected: replaced") == 0)
    }

    /// Long after connecting, being replaced can only mean another Mac or another copy of Yawn, and the newest wins.
    @Test func anotherMacMayTakeOver() async throws {
        let s = try Setup()
        try await s.connect()
        try await s.pretendAwake(20)
        s.relay.push(opcode: 8, [0x0f, 0xa0])
        try await s.logged("not connected: replaced")
        try await s.pretendSleep(20)
        try await s.events.expect(states: [false, true, false])
        s.link.check()
        try await s.events.connected(2)
    }

    /// Nothing asks for a check here: after two quiet minutes the connection tests itself.
    @Test func deadWhileAwake() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.freeze()
        try await s.pretendAwake(Connection.quietLimit - 1)
        #expect(s.relay.pings == 0)
        try await s.pretendAwake(1.1)
        try await until("a ping") { s.relay.pings == 1 }
        try await s.pretendAwake(Connection.pingLimit - 0.1)
        try await s.events.expect(states: [false, true])
        try await s.pretendAwake(0.2)
        try await s.events.connected(2)
    }

    /// A press got stuck, and the Mac sleeps on for ten minutes. Waking pings first, which frees it, and nothing may hang up before it is through.
    @Test func wakingFreesAStuckPress() async throws {
        let s = try Setup()
        try await s.connect()
        s.relay.stall()
        let pressed = Int(Date().timeIntervalSince1970)
        s.relay.push(relayed(message("wake", key: try s.secrets.key, ts: pressed), forwarded: pressed))
        try await s.pretendSleep()
        try await until("a ping") { s.relay.pings == 1 }
        #expect(await s.events.wakes == 0)
        try await s.pretendAwake(Connection.pingLimit - 0.1)
        s.relay.unstall()
        try await s.events.expect(wakes: 1)
        try await s.pretendAwake(Connection.pingLimit)
        #expect(s.relay.pings == 1)
        try await s.events.expect(states: [false, true])
    }

    @Test func quietConnectionStaysUp() async throws {
        let s = try Setup()
        try await s.connect()
        for count in 1...3 {
            try await s.pretendAwake(Connection.quietLimit - 1)
            #expect(s.relay.pings == count - 1)
            try await s.pretendAwake(1.1)
            try await until("an answered ping") { s.relay.pongsSent == count }
        }
        try await s.pretendAwake(Connection.pingLimit + 0.5)
        #expect(s.relay.pings == 3)
        try await s.events.expect(states: [false, true])
    }

    @Test func tellsWhichConnectionIsLive() async throws {
        let s = try Setup()
        var changes = s.link.liveConnections().makeAsyncIterator()
        let atFirst = await changes.next()
        try await s.connect()
        let first = await changes.next()
        s.relay.cut()
        let gone = await changes.next(), second = await changes.next()
        await s.link.stop()
        let atLast = await changes.next()
        #expect(atFirst == .some(nil) && gone == .some(nil) && atLast == .some(nil))
        let one = try #require(first ?? nil), two = try #require(second ?? nil)
        #expect(one.server.address == "127.0.0.1" && Int(one.server.port) == s.relay.plain.port)
        #expect(one.mac.address == "127.0.0.1" && one.mac.port != 0)
        #expect(two.server == one.server && two.mac != one.mac)
    }

    @Test func everyErrorSaysWhatToDo() {
        for error in [.badRelay, .cannotSave(-1), .pairedWithAnotherMac, .noShortcutsFolder, .folderNotAllowed] as [PhoneLinkError] {
            let text = (error as any Error as? any LocalizedError)?.errorDescription ?? ""
            #expect(!text.isEmpty && text.count < 100)
            #expect(text.firstMatch(of: /relay|hook|token|\bkey/.ignoresCase()) == nil, "\(text)")
        }
    }

    @Test func closedFolderIsExplained() async throws {
        let s = try Setup()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: s.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.folder.path) }
        await #expect(throws: PhoneLinkError.folderNotAllowed) { try await s.link.pair() }
        #expect(!s.link.isPaired)
    }

    /// The first lookup hangs, as it can when the Mac wakes before its network does.
    @Test func hungLookupDoesNotDelayTheNextTry() async throws {
        let relay = try LocalRelay(), time = TestClock(), hung = Gate(), calls = OSAllocatedUnfairLock(initialState: 0), ups = OSAllocatedUnfairLock(initialState: 0)
        defer { hung.open() }
        let resolver = Resolver { host, port in
            if calls.withLock({ $0 += 1; return $0 }) == 1 { hung.block() }
            return Resolver.ask(host, port)
        }
        let connection = Connection(.init(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64)), clock: time.clock, resolver: resolver) { event in
            if case .up = event { ups.withLock { $0 += 1 } }
            return true
        }
        connection.start()
        defer { connection.stop() }
        try await until("a lookup") { hung.isReached }
        try await time.settle(connection.poke)
        #expect(ups.withLock { $0 } == 0)
        connection.check()  // the same as a new network or a wake
        try await until("connected") { ups.withLock { $0 } == 1 }
    }

    /// The relay's address was found before, so a lookup that hangs later costs one second.
    @Test func hungLookupFallsBackToTheLastAddress() async throws {
        let relay = try LocalRelay(), time = TestClock(), hung = Gate(), hangs = OSAllocatedUnfairLock(initialState: false), ups = OSAllocatedUnfairLock(initialState: 0)
        defer { hung.open() }
        let resolver = Resolver { host, port in
            if hangs.withLock({ $0 }) { hung.block() }
            return Resolver.ask(host, port)
        }
        let connection = Connection(.init(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64)), clock: time.clock, resolver: resolver) { event in
            if case .up = event { ups.withLock { $0 += 1 } }
            return true
        }
        connection.start()
        defer { connection.stop() }
        try await until("connected") { ups.withLock { $0 } == 1 }
        hangs.withLock { $0 = true }
        relay.cut()
        try await until("a lookup") { hung.isReached }
        try await time.pass(Connection.lookUpLimit - 0.1, connection.poke)
        #expect(ups.withLock { $0 } == 1)
        try await time.pass(0.2, connection.poke)
        try await until("connected again") { ups.withLock { $0 } == 2 }
    }

    /// Connects once, and tells which of the relay's addresses was used. No time passes, except in `meanwhile`.
    private func used(_ relay: LocalRelay, _ addresses: [Data], meanwhile: (_ time: TestClock, _ poke: () -> Void, _ isUp: () -> Bool) async throws -> Void = { _, _, _ in }) async throws -> String? {
        let used = OSAllocatedUnfairLock(initialState: String?.none), time = TestClock()
        let connection = Connection(.init(url: relay.plain, lane: "main", region: nil, pass: String(repeating: "a", count: 64)), clock: time.clock, resolver: Resolver { _, _ in addresses }) { event in
            if case .up(let live) = event { used.withLock { $0 = live.server.address } }
            return true
        }
        connection.start()
        defer { connection.stop() }
        try await meanwhile(time, connection.poke) { used.withLock { $0 } != nil }
        try await until("connected") { used.withLock { $0 } != nil }
        return used.withLock { $0 }
    }

    @Test func prefersIPv4() async throws {
        let relay = try LocalRelay(), port = try #require(relay.plain.port)
        for _ in 1...8 {
            #expect(try await used(relay, Resolver.ask("::1", port) + Resolver.ask("127.0.0.1", port)) == "127.0.0.1")
        }
    }

    /// IPv4 is missing, refused at once, or never answers.
    @Test(arguments: ["missing", "refused", "silent"]) func fallsBackToIPv6(ipv4: String) async throws {
        let relay = try LocalRelay(), port = try #require(relay.plain.port)
        // macOS gives no answer on a port that is taken but not listened on, and refuses one that is free.
        let door = socket(AF_INET, SOCK_STREAM, 0)
        var name = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        name.sin_family = sa_family_t(AF_INET)
        name.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(door, $0, size) == 0 && getsockname(door, $0, &size) == 0 }
        }
        #expect(bound)
        if ipv4 == "refused" { close(door) }
        defer { if ipv4 != "refused" { close(door) } }
        let broken = ipv4 == "missing" ? [] : Resolver.ask("127.0.0.1", Int(UInt16(bigEndian: name.sin_port)))
        let address = try await used(relay, broken + Resolver.ask("::1", port)) { time, poke, isUp in
            guard ipv4 == "silent" else { return }
            try await until("IPv6 works") { relay.visits == 1 }
            try await time.pass(Connection.ipv4HeadStart - 0.1, poke)
            #expect(!isUp())
            try await time.pass(0.2, poke)
        }
        #expect(address == "::1")
    }

    /// Connecting there would make macOS ask the user about their network.
    @Test func neverConnectsToTheLocalNetwork() async throws {
        for local in ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1", "169.254.1.1", "100.64.0.1", "100.127.0.1", "fc00::1", "fd12::1", "fe80::1", "febf::1"] {
            #expect(Resolver.ask(local, 443).allSatisfy(Resolver.isLocal) && Resolver.ask(local, 443).count == 1, "\(local)")
        }
        for far in ["9.255.255.255", "11.0.0.1", "172.15.0.1", "172.32.0.1", "192.167.0.1", "192.169.0.1", "169.253.0.1", "100.63.0.1", "100.128.0.1",
                    "104.18.0.1", "127.0.0.1", "::1", "2606:4700::1", "64:ff9b::1", "fec0::1"] {
            #expect(Resolver.ask(far, 443).allSatisfy { !Resolver.isLocal($0) } && Resolver.ask(far, 443).count == 1, "\(far)")
        }
        let resolver = Resolver { _, port in Resolver.ask("192.168.1.1", port) + Resolver.ask("127.0.0.1", port) }
        let (answered, done) = AsyncStream<Void>.makeStream()
        let answer = resolver.look(up: "relay.invalid", port: 443) { done.finish() }
        for await _ in answered {}
        #expect(answer.withLock { $0 } == Resolver.ask("127.0.0.1", 443) && resolver.known == Resolver.ask("127.0.0.1", 443))
    }

    @Test func relayMustBeSecure() {
        let folder = URL(filePath: "/nonexistent")
        for url in ["http://example.com", "ftp://127.0.0.1", "relay"] {
            #expect(throws: PhoneLinkError.badRelay) {
                try PhoneLink(relay: URL(string: url)!, pairingFolder: folder, supportFolder: folder, store: MemoryStore(), next: MemoryStore())
            }
        }
    }

    @Test func neverHoldsTheMacAwake() async throws {
        let s = try Setup()
        try await s.connect()
        var all: Unmanaged<CFDictionary>?
        #expect(IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess)
        let mine = (all?.takeRetainedValue() as? [Int: Any])?[Int(getpid())]
        #expect(mine == nil, "\(String(describing: mine))")
    }
}
