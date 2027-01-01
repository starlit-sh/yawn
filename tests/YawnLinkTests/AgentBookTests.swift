import Foundation
import Testing
import YawnCore
@testable import YawnLink

/// agent-vectors.json, which the server's tests have too.
struct AgentVectors {
    nonisolated(unsafe) static let all = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "agent-vectors.json"))) as! [String: Any]
    nonisolated(unsafe) static let signIn = all["signIn"] as! [String: Any], wake = all["wake"] as! [String: Any]
    static func text(_ name: String) -> String { signIn[name] as! String }
    static let secrets = Secrets(key: String(repeating: "0", count: 64), pass: all["pass"] as! String), id = all["id"] as! String
    static let otherKey = (all["wrong"] as! [String: Any])["otherKey"] as! String
    static let request = try! AgentRequest.read(URL(string: text("link"))!, server: URL(string: all["server"] as! String)!, picked: .claude).get()
}
private typealias V = AgentVectors

func json(_ text: String) -> NSDictionary? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? NSDictionary }
private let now = Date(timeIntervalSince1970: 100_000)

/// `#expect` can't change a value.
private final class Book {
    var book: AgentBook
    init(_ book: AgentBook) { self.book = book }
    func check(_ key: String, now: Date) -> AgentBook.Answer { book.check(key, now: now) }
    func list(now: Date) -> String { book.settle(now: now); return book.list(now: now) }
    var agents: [WakeAgent] { book.agents }
}

struct AgentBookTests {
    private let new = NewAgentKey(id: V.id, codeRandom: V.text("codeRandom"), salt: V.text("salt"))
    private func book(_ agents: Int = 1) throws -> AgentBook {
        var book = AgentBook(id: V.id, saved: nil)
        for i in 0..<agents { try book.add(i == 0 ? new.keyHash : agentHash("yawn-agent", "\(i)"), .claude, now: now) }
        book.keep(book.agents.last!.id)
        return book
    }

    @Test func makesTheNumbersOfTheVectors() throws {
        #expect(AgentBook.id(of: V.secrets) == V.id)
        #expect(new.code == V.text("code") && new.codeHash == V.text("codeHash") && new.keyHash == V.text("keyHash"))
        let code = WaitingCode(V.request, hash: new.codeHash, salt: V.text("salt"), until: 120)
        #expect(code.client == V.text("clientHash") && code.returnAddress == V.text("returnHash"))
        #expect(try json(book().list(now: now, code: code, uptime: 0)) == V.signIn["list"] as? NSDictionary)
        #expect(json(AgentMessage.reply(to: "00112233445566778899aabbccddeeff", .awake)) == V.wake["fromMac"] as? NSDictionary)
    }

    @Test func theCodeOnTheListRunsOut() throws {
        let code = WaitingCode(V.request, hash: "a", salt: "b", until: 120)
        func left(_ uptime: Double) throws -> Int? { (try json(book().list(now: now, code: code, uptime: uptime))?["code"] as? NSDictionary)?["left"] as? Int }
        // With "code":null the server would ignore the whole list.
        #expect(try !book().list(now: now).contains("code") && !book().list(now: now, code: code, uptime: 120).contains("code"))
        #expect(try left(0) == 120 && left(0.5) == 120 && left(60.2) == 60 && left(119.5) == 1 && left(120) == nil && left(500) == nil)
    }

    @Test func onlyARealKeyGetsIn() throws {
        let book = Book(try book(3)), key = V.text("key")
        for bad in [V.otherKey, "", key.uppercased(), key + "0", String(key.dropLast()), key + "\n", V.text("refresh"), V.text("code"), " " + key, key.replacingOccurrences(of: V.id, with: String(repeating: "a", count: 64)),
                    key.replacingOccurrences(of: ".", with: "-")] {
            #expect(book.check(bad, now: now) == .unknown, "\(bad)")
        }
        #expect(book.agents.allSatisfy { $0.wakes.isEmpty })
        guard case .wake(let agent, now, true) = book.check(key, now: now) else { Issue.record("no wake"); return }
        #expect(agent.id == new.keyHash && agent.wakes == [now])
        // Right for another Mac: its number is part of the key.
        let other = Book(AgentBook(id: String(repeating: "b", count: 64), saved: nil))
        try other.book.add(new.keyHash, .claude, now: now)
        #expect(other.check(key, now: now) == .unknown)
        book.book.remove(new.keyHash)
        #expect(book.check(key, now: now) == .unknown && book.agents.count == 2)
    }

    @Test func countsEachWakeOnce() throws {
        let book = Book(try book(2)), key = V.text("key")
        for i in 0..<4 {
            let at = now + Double(i) * 100
            guard case .wake(_, at, true) = book.check(key, now: at) else { Issue.record("\(i)"); return }
            // An impatient agent, or the server sends it again.
            for later in [0, 30, 59.9] { guard case .wake(_, at, false) = book.check(key, now: at + later) else { Issue.record("\(i) again"); return } }
        }
        #expect(book.check(key, now: now + 400) == .limit && book.check(key, now: now + 3599) == .limit)
        let keys = try #require(json(book.list(now: now + 400.5))?["keys"] as? [[String: Any]])
        #expect(keys.map { $0["rest"] as? Int } == [3200, 0], "rounded up, and only for this one")
        guard case .wake(_, _, true) = book.check(key, now: now + 3600) else { Issue.record("an hour later"); return }
    }

    @Test func twelveADay() throws {
        var book = try book(), count = 0
        for minute in 0..<(24 * 60) { if case .wake(_, _, true) = book.check(V.text("key"), now: now + Double(minute) * 60) { count += 1 } }
        #expect(count == 12)
        #expect(book.agents[0].wakes.count == 12)
    }

    /// However the calls come and whenever the Mac is put to sleep in between: one key never keeps the Mac awake for more than
    /// 4 times 15 minutes in any hour, and 12 times in any 24 hours. That is the same as if each wake waited for the end of the last one.
    @Test func noPatternOfCallsGetsMoreTimeOutOfTheLimits() throws {
        struct Random: RandomNumberGenerator { var x: UInt64; mutating func next() -> UInt64 { x = x &* 6364136223846793005 &+ 1442695040888963407; return x ^ (x >> 29) } }
        let day = now
        var highest = (hour: 0.0, day: 0.0)
        for round in 0..<48 {
            var random = Random(x: UInt64(round) &* 7919 &+ 1), book = try book(), time = 0.0, end = 0.0, held: [(from: Double, to: Double)] = []
            let gaps = [[20.0...90], [60...60], [290...310], [600...600], [840...900], [1...1800], [1...60, 3000...4000], [880...890, 1...7200]][round % 8], sleeps = round % 3 == 0
            func cut(at time: Double) { if let last = held.last { held[held.count - 1].to = min(last.to, time) } }
            while time < 3 * 86_400 {
                let now = now + time
                // The same steps as in `PhoneLink.heard`.
                let last = book.lastWake(V.text("key"), now: now), isHeld = last != nil && time < end
                if !(isHeld && last!.isEnough), case .wake(let agent, _, true) = book.check(V.text("key"), now: now, isHeld: isHeld) {
                    cut(at: time)
                    end = try #require(agent.end).timeIntervalSince(day)
                    #expect(end - time <= 1800)
                    held.append((time, end))
                }
                time += Double.random(in: gaps.randomElement(using: &random)!, using: &random).rounded()
                if sleeps, time < end, Int.random(in: 0..<6, using: &random) == 0 { end = time - 0.5; cut(at: end) }
            }
            func most(in length: Double) -> Double {
                held.flatMap { [$0.from, $0.to - length] }.map { start in held.reduce(0) { $0 + max(0, min($1.to, start + length) - max($1.from, start)) } }.max() ?? 0
            }
            highest.hour = max(highest.hour, most(in: 3600)); highest.day = max(highest.day, most(in: 86_400))
            #expect(most(in: 3600) <= 3600.001 && most(in: 86_400) <= 12 * 900.001, "\(round)")
        }
        #expect(abs(highest.hour - 3600) < 1 && abs(highest.day - 12 * 900) < 1, "both are reached: \(highest)")
    }

    /// Stricter, but never for ever.
    @Test func aClockThatWasWrongKeepsNobodyOutForLong() throws {
        let book = Book(try book()), key = V.text("key"), year = 365 * 86_400.0
        for i in 0..<4 { _ = book.check(key, now: now + year + Double(i) * 100) }
        #expect(AgentLimits.rest(after: book.agents[0].wakes, now: now) == 3600)
        guard case .wake(_, now, false) = book.check(key, now: now) else { Issue.record("looks like a repeat"); return }
        #expect(book.check(key, now: now + 100) == .limit)
        guard case .wake(_, _, true) = book.check(key, now: now + 3601) else { Issue.record("an hour later"); return }
    }

    @Test func holdsEight() throws {
        var book = try book(8)
        #expect(throws: AgentProblem.tooMany) { try book.add("x", .grok, now: now) }
        let list = book.list(now: now, code: WaitingCode(V.request, hash: new.codeHash, salt: V.text("salt"), until: 120))
        #expect(list.utf8.count < 2048 && (json(list)?["keys"] as? [Any])?.count == 8)
    }

    @Test func theFileOnlyCountsForItsOwnKeys() throws {
        var full = try book(3)
        _ = full.check(V.text("key"), now: now)
        let data = try full.data(), text = String(decoding: data, as: UTF8.self)
        #expect(AgentBook(id: V.id, saved: data) == full)
        #expect(!text.contains(V.text("key")) && !text.contains(V.text("code")) && !text.contains(V.text("salt")))
        #expect(AgentBook(id: agentHash("yawn-id", "other"), saved: data).agents.isEmpty)
        for bad in ["", "{", "[]", text.replacingOccurrences(of: #""v":1"#, with: #""v":2"#), text.replacingOccurrences(of: "claude", with: "nobody")] {
            #expect(AgentBook(id: V.id, saved: Data(bad.utf8)).agents.isEmpty, "\(bad)")
        }
        // Who isn't sure yet isn't in the file.
        try full.add("new", .grok, now: now)
        #expect(try full.agents.count == 4 && full.kept.count == 3 && AgentBook(id: V.id, saved: full.data()).agents.count == 3)
    }
}

/// Only a wake can come of what the server says.
struct AgentMessageTests {
    private let nonce = "00112233445566778899aabbccddeeff"

    @Test func readsTheThreeMessages() throws {
        func text(_ value: Any?) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: #require(value)), as: UTF8.self) }
        #expect(try AgentMessage(text(V.wake["toMac"])) == .wake(key: V.text("key"), nonce: nonce))
        #expect(try AgentMessage(text(V.signIn["saved"])) == .codeSaved(V.text("codeHash")))
        #expect(try AgentMessage(text(V.signIn["added"])) == .added(V.text("codeHash")))
    }

    @Test func nothingElseCountsAndNothingMoreIsRead() {
        let wake = #""key":"k","nonce":"\#(nonce)""#
        let bad = ["", "null", "[]", "1", "yawn-pong", #"{"t":"agent-run",\#(wake)}"#, #"{"t":"agent-sleep",\#(wake)}"#, #"{"t":"AGENT-WAKE",\#(wake)}"#, #"{\#(wake)}"#, #"{"t":["agent-wake"],\#(wake)}"#,
                   #"[{"t":"agent-wake",\#(wake)}]"#, #"{"t":"agent-wake","key":["k"],"nonce":"\#(nonce)"}"#, #"{"t":"agent-wake","key":"k"}"#, #"{"t":"agent-wake","key":"k","nonce":"\#(nonce)0"}"#,
                   #"{"t":"agent-wake","key":"k","nonce":"\#(nonce.uppercased())"}"#, #"{"t":"agent-added"}"#, #"{"t":"agents","v":1,"keys":[]}"#, #"{"t":"msg",\#(wake)}"#,
                   #"{"t":"agent-wake",\#(wake),"more":"\#(String(repeating: "a", count: 1000))"}"#]
        for text in bad { #expect(AgentMessage(text) == nil, "\(text)") }
        // What somebody adds changes nothing.
        for more in [#""type":"sleep""#, #""command":"rm -rf /""#, #""minutes":900"#, #""url":"https://example.com""#, #""text":"hello""#, #""agent":{"t":"agent-run"}"#] {
            #expect(AgentMessage(#"{"t":"agent-wake",\#(wake),\#(more)}"#) == .wake(key: "k", nonce: nonce), "\(more)")
        }
        // Two of a kind: nothing, or a normal wake.
        for text in [#"{"t":"agent-wake","t":"agent-run",\#(wake)}"#, #"{"t":"agent-run","t":"agent-wake",\#(wake)}"#, #"{"t":"agent-wake","key":"other",\#(wake)}"#] {
            switch AgentMessage(text) {
            case nil, .wake("k", nonce), .wake("other", nonce): break
            default: Issue.record("\(text)")
            }
        }
    }
}
