import Foundation
import os
import Testing
@testable import YawnCore

// MARK: - Fakes. Nothing here touches the real Mac.

private struct Broken: Error {}

@MainActor private final class FakeBlocker: SleepBlocking {
    enum Call: Equatable { case block, release, sleep, wake }
    var calls: [Call] = []
    var failBlock = false, refuses = false, failRelease = false, failSleep = false, otherUser = false
    var state = BlockerStatus.ready
    var ignoresSleep = false    // macOS says yes but stays awake
    var fallsAsleep: () -> Void = {}
    /// Runs in the middle of a call, to test news that arrives at the worst moment.
    var during: [Call: () async -> Void] = [:]

    var looks: [BlockerStatus] = []
    func status() async -> BlockerStatus { looks.append(state); return state }
    func prepare() async throws {}
    /// What the last hold allowed.
    var heatLimit: Heat?
    func hold(until heat: Heat) async throws { heatLimit = heat; try await setBlocked(true) }
    func setBlocked(_ blocked: Bool) async throws { try await run(blocked ? .block : .release, fails: blocked ? failBlock : failRelease) }
    func sleepNow() async throws { try await run(.sleep, fails: failSleep) }
    private func run(_ call: Call, fails: Bool) async throws {
        calls.append(call)
        log.append("\(call)")
        await during.removeValue(forKey: call)?()
        if call == .block, refuses { throw BlockerError.refused }
        if call == .block, otherUser { throw BlockerError.notOnScreen }
        if fails { throw Broken() }
        if call == .sleep, !ignoresSleep { fallsAsleep() }
    }
    /// What the timed wake was set to, one after another.
    var wakes: [Date?] = [], failWake = false
    var wake: Date? { wakes.last ?? nil }
    func setWake(_ date: Date?) async throws {
        wakes.append(date)
        await during.removeValue(forKey: .wake)?()
        if failWake { throw Broken() }
        log.append(date == nil ? "no wake" : "wake")
    }
    /// Everything in order.
    var log: [String] = []
    func count(_ call: Call) -> Int { calls.filter { $0 == call }.count }
}

private final class FakeClock: TimeKeeping, @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private var running = 5000.0, asleep = 0.0
    private var sleepers: [UUID: (until: Double, wake: CheckedContinuation<Void, any Error>)] = [:]

    var now: Date { lock.withLock { time } }
    var steady: Double { lock.withLock { running } }
    var timeAsleep: Double { lock.withLock { asleep } }
    var waiting: Int { lock.withLock { sleepers.count } }

    @MainActor func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wake in
                let cancelled = lock.withLock {
                    if !Task.isCancelled { sleepers[id] = (running + seconds, wake) }
                    return Task.isCancelled
                }
                if cancelled { wake.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    /// The Mac sleeps, then wakes.
    func nap(_ seconds: Double) {
        lock.withLock { asleep += seconds }
        jump(seconds)
    }
    /// Someone sets the clock. No time passes.
    func correct(_ seconds: Double) { lock.withLock { time += seconds; corrected += seconds } }
    private(set) var corrected = 0.0
    /// Moves the time in one go.
    func jump(_ seconds: Double) {
        let due = lock.withLock {
            time += seconds; running += seconds
            let due = sleepers.filter { $0.value.until <= running }
            due.keys.forEach { sleepers.removeValue(forKey: $0) }
            return due
        }
        due.values.forEach { $0.wake.resume() }
    }
}

private struct FakeAgents: AgentMonitoring {
    let input = Feed<[AgentSession]>()
    func sessions() -> AsyncStream<[AgentSession]> { input.stream }
    /// What a look does and finds, if anything.
    let looks = OSAllocatedUnfairLock<(@Sendable () async -> [AgentSession]?)?>(initialState: nil)
    func look() async -> [AgentSession]? { await looks.withLock { $0 }?() }
}
private struct FakeSensors: MacSensing {
    let input = Feed<MacState>()
    func states() -> AsyncStream<MacState> { input.stream }
    /// How the lid really is, even before the news of it arrives.
    let closed = OSAllocatedUnfairLock(initialState: false)
    @MainActor func lidIsClosed() async -> Bool { closed.withLock { $0 } }
    /// What a look finds, before the news of it arrives.
    let fresh = OSAllocatedUnfairLock<MacState?>(initialState: nil)
    func look() async -> MacState? { fresh.withLock { $0 } }
}
@MainActor private final class FakePhone: PhoneLinking {
    let input = Feed<PhoneEvent>()
    var ask: (@Sendable (PhoneEvent) async -> PhoneReply)?
    nonisolated func events() -> AsyncStream<PhoneEvent> { input.stream }
    var starts = 0
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async { starts += 1; ask = answer }
    func stop() async { ask = nil }
    private let count = OSAllocatedUnfairLock(initialState: 0)
    nonisolated var checks: Int { count.withLock { $0 } }
    nonisolated func check() { count.withLock { $0 += 1 } }
}

// MARK: - What people can post when their Mac slept or didn't

@MainActor struct ReportTests {
    @Test func theLogSaysWhyTheMacSleptOrNot() async {
        let w = await World()
        await w.workWithLidClosed()
        w.change { $0.onBattery = true; $0.batteryPercent = 64 }
        await w.wait(120)       // renewing is no news
        await w.agent(.waitingForUser)
        await w.wait(320)
        #expect(w.blocker.calls.last == .sleep)
        w.clock.nap(7000)
        w.change { $0.batteryPercent = 61 }
        await w.settle()
        await w.lid(closed: false)
        await w.yawn.stop()
        #expect(w.log == ["opened", "may sleep (agentsDone), lid open, 100% plugged in",
                          "stays awake (agentsWorking), claude works, lid open, 100% plugged in",
                          "stays awake (agentsWorking), claude works, lid closed, 100% plugged in",
                          "stays awake (waitingForYou), lid closed, 64% on battery",
                          "may sleep (agentsDone), lid closed, 64% on battery", "asks for sleep",
                          "slept 119 of the last 119 minutes", "may sleep (agentsDone), lid open, 61% on battery", "quits"])
    }

    @Test func theLogSaysWhatKeepsAnAgentBusy() async {
        let w = await World()
        func one(_ id: String, _ agent: AgentKind, _ state: AgentSession.State, commands: Int = 0) -> AgentSession {
            AgentSession(id: id, agent: agent, state: state, since: w.clock.now, runningCommands: commands)
        }
        w.agents.input.yield([one("claude-a", .claude, .waitingForUser, commands: 1), one(AgentSession.guess(.codex), .codex, .working)])
        await w.settle()
        #expect(w.log.last == "stays awake (agentsWorking), claude left a command running, codex seems busy, but says nothing, lid open, 100% plugged in")
        w.agents.input.yield([one("claude-a", .claude, .waitingForUser, commands: 3), one(AgentSession.guess(.codex), .codex, .working)])
        await w.settle()
        #expect(w.log.count == 3, "a command more is no news")
        w.agents.input.yield([one("claude-a", .claude, .working), one("opencode-a", .opencode, .working)])
        await w.settle()
        #expect(w.log.last == "stays awake (agentsWorking), claude works, opencode works, lid open, 100% plugged in")
    }

    @Test func theLogSaysWhatWentWrong() async {
        let w = await World()
        await w.lid(closed: true)
        w.blocker.failBlock = true
        await w.agent(.working)
        #expect(w.log.last == "problem: Yawn can't keep your Mac awake, so it sleeps as usual.")
        w.blocker.failBlock = false
        w.blocker.failSleep = true
        await w.wait(2)
        #expect(w.log.last == "problem: none any more")
        await w.agent(nil); await w.wait(5)
        #expect(w.log.last == "asking for sleep failed")
    }

    /// Somebody may put these lines into a public report without reading them.
    @Test func nothingPrivateIsInTheLog() async throws {
        let w = await World(), secret = "/Volumes/anna/secret-project"
        let words = Set(["opened", "quits", "macOS", "wanted", "that", "stays", "may", "sleep", "awake", "claude", "codex", "antigravity", "grok", "opencode", "works", "left", "a",
            "command", "running", "seems", "busy", "but", "says", "nothing", "lid", "open", "closed", "at", "display", "unknown", "hot", "on", "battery", "plugged",
            "in", "slept", "of", "the", "last", "minutes", "problem", "none", "any", "more", "asks", "for", "asking", "failed"])
        let sentences = ["Yawn can't keep your Mac awake, so it sleeps as usual.", "Yawn couldn't let your Mac sleep. It should be able to again in about 15 seconds.",
                         "Your Mac stayed awake with the lid closed. Another app may be keeping it awake.", "Yawn only keeps your Mac awake while your account is the one on screen.",
                         "Yawn stopped keeping your Mac awake because it can't check the battery or heat.", "Yawn stopped keeping your Mac awake because it got too hot.",
                         "Yawn stopped keeping your Mac awake because the battery got too low."]
        var random = SystemRandomNumberGenerator()
        for _ in 0..<400 {
            switch Int.random(in: 0..<8, using: &random) {
            case 0...2:
                w.agents.input.yield(AgentKind.allCases.filter { _ in Bool.random() }.map { agent in
                    AgentSession(id: Bool.random() ? AgentSession.guess(agent) : "\(agent.rawValue)-\(secret)", agent: agent, state: Bool.random() ? .working : .waitingForUser,
                                 since: w.clock.now, runningCommands: Int.random(in: 0...2),
                                 question: Bool.random() ? AgentQuestion(session: secret, agent: agent, asked: w.clock.steady, pid: 4242) : nil)
                })
            case 3:
                let closed = Bool.random(), percent = Int.random(in: 5...100), heat = Heat(rawValue: Int.random(in: 0...3))!
                w.change { $0.lidClosedSince = closed ? w.clock.now : nil; $0.lidIsOpen = !closed && Bool.random(); $0.onBattery = Bool.random(); $0.batteryPercent = percent; $0.heat = heat }
            case 4: w.blocker.failBlock = Bool.random(); w.blocker.refuses = Bool.random(); w.blocker.otherUser = Bool.random()
            case 5: w.blocker.failRelease = Bool.random(); w.blocker.failSleep = Bool.random(); w.blocker.ignoresSleep = Bool.random()
            case 6: w.phone.input.yield(.wake(w.clock.now))
            default: w.clock.nap(300)
            }
            await w.settle(30)
            await w.wait(9)
        }
        #expect(w.log.count > 100)
        for line in w.log {
            if line.hasPrefix("problem: "), sentences.contains(String(line.dropFirst(9))) { continue }
            let unknown = line.split { !$0.isLetter && !$0.isNumber }.map(String.init)
                .filter { Int($0) == nil && !words.contains($0) && HoldReason(rawValue: $0) == nil && SleepReason(rawValue: $0) == nil }
            #expect(unknown.isEmpty, "\(line)")
        }
    }
}

/// A Mac to play with. Starts awake, lid open, plugged in, with nothing running.
@MainActor private final class World {
    let clock: FakeClock, blocker = FakeBlocker(), agents = FakeAgents(), sensors = FakeSensors(), phone = FakePhone()
    let file: URL, yawn: Coordinator
    private let logged = OSAllocatedUnfairLock<[String]>(initialState: [])
    var log: [String] { logged.withLock { $0 } }
    var mac = MacState()

    init(file: URL? = nil, clock: FakeClock = FakeClock(), mac: MacState = MacState()) async {
        self.clock = clock; self.mac = mac
        sensors.closed.withLock { $0 = mac.lidClosedSince != nil }
        self.file = file ?? FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        blocker.fallsAsleep = { [clock] in clock.nap(100) }
        yawn = Coordinator(agents: agents, phone: phone, sensors: sensors, blocker: blocker, clock: clock, file: self.file,
                           log: { [logged] line in logged.withLock { $0.append(line) } })
        await yawn.start()
        sensors.input.yield(mac)
        await settle()
    }
    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// Lets everything that is ready run. News in the middle of a call settles inside another settle, so that one is shorter.
    func settle(_ turns: Int = 300) async {
        await YawnCoreTests.settle(turns) { agents.input.isRead && sensors.input.isRead && phone.input.isRead }
    }
    /// Time passing normally, second by second.
    func wait(_ seconds: Int) async {
        for second in 1...max(1, seconds) {
            clock.jump(1)
            if second.isMultiple(of: 60) { repeatAgents() }
            await settle(12)
        }
        await settle()
    }
    /// Hours awake, in steps of six minutes. Whatever watches the agents repeats its list, unless it is `stuck`.
    func hours(_ count: Double, stuck: Bool = false) async {
        for _ in 0..<Int((count * 10).rounded()) { clock.jump(360); if !stuck { repeatAgents() }; await settle(40) }
    }
    private var sessions: [AgentSession] = [], correctedBefore = 0.0
    /// The dates in it follow a corrected clock, like the real ones.
    private func repeatAgents() {
        agents.input.yield(sessions.map { var same = $0; same.since += clock.corrected - correctedBefore; return same })
    }
    func change(_ edit: (inout MacState) -> Void) {
        edit(&mac)
        lidReally(closed: mac.lidClosedSince != nil)
        sensors.input.yield(mac)
    }
    /// The lid moves, but Yawn hasn't heard yet.
    func lidReally(closed: Bool) { sensors.closed.withLock { $0 = closed } }
    func lid(closed: Bool, turns: Int = 300) async { change { $0.lidClosedSince = closed ? clock.now : nil }; await settle(turns) }
    func agent(_ kind: AgentKind = .claude, _ state: AgentSession.State?, asks: Bool = false, isGone: Bool = false) async {
        let question = asks ? AgentQuestion(session: "a", agent: kind, asked: clock.steady) : nil
        sessions = state.map { [AgentSession(id: "a", agent: kind, state: $0, since: clock.now, question: question, hasEnded: isGone)] } ?? []
        correctedBefore = clock.corrected
        agents.input.yield(sessions)
        await settle()
    }
    /// Claude Code goes on by itself `minutes` from now.
    func loop(_ minutes: Double..., state: AgentSession.State? = .waitingForUser) async {
        sessions = state.map { [AgentSession(id: "loop", agent: .claude, state: $0, since: clock.now, runs: minutes.map { clock.now + $0 * 60 })] } ?? []
        correctedBefore = clock.corrected
        agents.input.yield(sessions)
        await settle()
    }
    /// These chats all go on at the same time.
    func chats(_ ids: String..., goOnAt run: Date) async {
        sessions = ids.map { AgentSession(id: $0, agent: .claude, state: .waitingForUser, since: clock.now, runs: [run]) }
        correctedBefore = clock.corrected
        agents.input.yield(sessions)
        await settle()
    }
    func pressWake(turns: Int = 300) async { phone.input.yield(.wake(clock.now)); await settle(turns) }
    func wakes(byHand: Bool) async { phone.input.yield(.wake(clock.now, byHand: byHand)); await settle() }
    /// An agent works with the lid closed.
    func workWithLidClosed() async { await agent(.working); await lid(closed: true) }
    func agent(_ state: AgentSession.State?, isGone: Bool = false) async { await agent(.claude, state, isGone: isGone) }
}

// MARK: - The normal day

@MainActor struct CoordinatorTests {
    @Test(arguments: AgentKind.allCases) func holdsRenewsAndSleepsOnce(kind: AgentKind) async {
        let w = await World()
        #expect(w.blocker.calls.isEmpty && w.clock.waiting == 0)
        await w.agent(kind, .working)
        await w.lid(closed: true)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.workingAgents == [kind])

        w.blocker.calls = []
        await w.wait(60)
        #expect(w.blocker.count(.block) >= 6 && w.blocker.count(.block) <= 8)

        w.blocker.calls = []
        await w.agent(kind, nil); await w.wait(5)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
        #expect(w.yawn.status.lastSleep == .agentsDone)
        // Nothing ticks once the Mac may sleep, and it is never asked to sleep again.
        #expect(w.clock.waiting == 0)
        await w.wait(300)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.blocker.count(.sleep) == 1)
    }

    @Test func lidOpenOnlyReleases() async {
        let w = await World()
        await w.agent(.working)
        await w.agent(nil)
        #expect(w.blocker.calls.last == .release && w.blocker.count(.sleep) == 0)
    }

    @Test func graceRunsOutByItself() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(.waitingForUser)
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.waitingForYou) && w.blocker.count(.sleep) == 0)
        await w.wait(20)
        #expect(w.blocker.count(.sleep) == 1)
    }

    @Test func closingTheLidWithNothingRunningLeavesItToMacOS() async {
        let w = await World()
        await w.lid(closed: true)
        #expect(w.blocker.calls.isEmpty && w.yawn.status.lastSleep == .agentsDone)
    }

    // MARK: - Waking from the iPhone

    /// An older Wake Mac has a sentence for each of the others. Without one it says nothing, but "none is working" would be wrong.
    @Test func onlyTellsTheIPhoneAboutANewerAgentThatIsAlone() async {
        let w = await World()
        func told() async -> [AgentKind]? { await w.phone.ask?(.wake(w.clock.now)).agents }
        for agent in AgentKind.newer {
            await w.agent(agent, .working)
            #expect(await told() == [agent])
        }
        w.agents.input.yield([AgentKind.opencode, .claude].map { AgentSession(id: "\($0)", agent: $0, state: .working, since: w.clock.now) })
        await w.settle()
        #expect(w.yawn.status.workingAgents == [.claude, .opencode])
        #expect(await told() == [.claude])
        // No Wake Mac has a sentence for Grok Bot.
        for others in [[], [AgentKind.grok, .opencode], [.codex]] {
            w.agents.input.yield((others + [.grokBot]).map { AgentSession(id: "\($0)", agent: $0, state: .working, since: w.clock.now) })
            await w.settle()
            #expect(w.yawn.status.workingAgents == others + [.grokBot])
            #expect(await told() == (others.isEmpty ? [.grokBot] : others))
        }
    }

    /// Wake Mac finds its sentence by the names in exactly this order.
    @Test func everyAnswerAboutAgentsHasASentenceOnTheIPhone() async throws {
        let script = try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../iphone/make-shortcuts.py"), encoding: .utf8)
        let w = await World()
        for some in 1..<(1 << AgentKind.allCases.count) {
            let working = AgentKind.allCases.enumerated().filter { some >> $0.offset & 1 == 1 }.map(\.element)
            w.agents.input.yield(working.map { AgentSession(id: "\($0)", agent: $0, state: .working, since: w.clock.now) })
            await w.settle()
            let told = try #require(await w.phone.ask?(.wake(w.clock.now)).agents)
            #expect(script.contains("'agents=\(told.map { "\"\($0.rawValue)\"" }.joined(separator: ","))': "), "\(told)")
        }
    }

    @Test func wakeHoldsAtOnceEvenAfterANightAsleep() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(nil); await w.wait(5)
        w.blocker.calls = []
        w.clock.nap(9 * 3600)
        await w.pressWake()     // no time passes
        #expect(w.blocker.calls == [.block] && w.yawn.status.decision == .hold(.phoneInUse))
        let reply = await w.phone.ask?(.wake(w.clock.now))
        #expect(reply?.awake == true && reply?.lastSleep == .agentsDone && reply?.charging == true)
        await w.wait(910)
        #expect(w.blocker.count(.sleep) == 1)
    }

    /// Somebody opens Claude on the iPhone, reads for a while and then sends something. How long to wait after an agent has
    /// nothing to do with that, nor do the 5 minutes that older versions saved.
    @Test(arguments: [0.0, 5]) func thereIsTimeToReadOnTheIPhone(grace: Double) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"settings":{"phoneMinutes":5,"graceMinutes":\#(grace),"batteryFloor":35}}"#.utf8).write(to: file)
        let w = await World(file: file)
        #expect(w.yawn.settings.batteryFloor == 35 && w.yawn.settings.graceMinutes == grace, "the rest counts")
        #expect(w.yawn.settings.tapMinutes == 15 && w.yawn.settings.openMinutes == 5)
        w.change { $0.onBattery = true }
        await w.lid(closed: true)
        w.phone.input.yield(.connected(true))
        await w.pressWake()
        await w.wait(14 * 60)
        #expect(w.yawn.status.decision == .hold(.phoneInUse) && w.blocker.count(.release) == 0)
        await w.agent(.working)
        await w.wait(60)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.count(.release) == 0)
        await w.agent(nil)
        await w.wait(30)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep], "15 minutes, not longer")
    }

    /// A Wake Mac that says when it was tapped. Opening Claude or ChatGPT is another thing, with a time of its own.
    @Test func openingAnAppIsNoTap() async {
        let w = await World()
        await w.lid(closed: true)
        await w.wakes(byHand: true)
        #expect(w.yawn.status.phoneWay == .tap)
        await w.wait(14 * 60)
        #expect(w.yawn.status.decision == .hold(.phoneInUse) && w.blocker.count(.release) == 0)
        await w.wait(120)
        #expect(w.blocker.calls.last == .sleep)
        w.clock.nap(3600)
        await w.wakes(byHand: false)
        #expect(w.yawn.status.phoneWay == .open)
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(20)
        #expect(w.blocker.count(.sleep) == 2)
        // The user's choice, each for itself.
        (w.yawn.settings.tapMinutes, w.yawn.settings.openMinutes) = (6, 20)
        w.clock.nap(3600)
        await w.wakes(byHand: false)
        await w.wait(19 * 60)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(70)
        #expect(w.blocker.count(.sleep) == 3)
        w.clock.nap(3600)
        await w.wakes(byHand: true)
        await w.wait(350)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(20)
        #expect(w.blocker.count(.sleep) == 4)
    }

    /// Whichever came last, and whichever of the two is longer.
    @Test(arguments: [(15.0, 5.0), (5, 30)], [true, false]) func theLongerWaitCounts(minutes: (tap: Double, open: Double), tapFirst: Bool) async {
        let w = await World()
        (w.yawn.settings.tapMinutes, w.yawn.settings.openMinutes) = minutes
        await w.lid(closed: true)
        await w.wakes(byHand: true)         // so that it is known to say so
        w.yawn.settings.wakesFromPhone = false
        w.yawn.settings.wakesFromPhone = true
        await w.settle()
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
        let began = w.clock.steady
        await w.wakes(byHand: tapFirst)
        await w.wait(120)
        await w.wakes(byHand: !tapFirst)
        let end = began + max(minutes.tap * 60 + (tapFirst ? 0 : 120), minutes.open * 60 + (tapFirst ? 120 : 0))
        #expect(w.yawn.status.phoneWay == (minutes.tap > minutes.open ? .tap : .open))
        await w.wait(Int(end - w.clock.steady) - 5)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(15)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.yawn.status.phoneWay == nil)
    }

    /// On iOS 18 and 26 nothing says that it was a tap, nor does the Wake Mac that comes with the code.
    @Test func withoutAMarkItIsATap() async {
        let w = await World()
        await w.wakes(byHand: false)
        #expect(w.yawn.status.phoneWay == .tap)
        await w.wakes(byHand: true)
        await w.yawn.stop()
        // Yawn was opened again an hour later, and knows that the iPhone says so.
        w.clock.nap(3600)
        let later = await World(file: w.file, clock: w.clock)
        await later.wakes(byHand: false)
        #expect(later.yawn.status.phoneWay == .open)
        // Then Wake Mac was added once more, perhaps to an older iPhone.
        w.clock.nap(3600)
        later.yawn.addedWakeMac()
        await later.wakes(byHand: false)
        #expect(later.yawn.status.phoneWay == .tap)
        withExtendedLifetime(w) {}
    }

    /// The file of a version that had one time for every use of the iPhone. It says neither how the iPhone was used last nor
    /// whether its Wake Mac tells a tap apart. So every use counts as a tap, until a wake request says that it was one.
    @Test func anUpdateKeepsWhatTheOlderVersionSaved() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json"), clock = FakeClock()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let run = clock.now + 40 * 60
        let old = #"{"settings":{"enabled":true,"wakesFromPhone":true,"phoneMinutes":5,"graceMinutes":10,"batteryFloor":35},"heardFromPhone":true,"setupWasFinished":true,"#
            + #""asleep":0,"pressed":\#((clock.now - 180).timeIntervalSinceReferenceDate),"skipped":[\#(run.timeIntervalSinceReferenceDate)]}"#
        try Data(old.utf8).write(to: file)
        let w = await World(file: file, clock: clock)
        #expect(w.yawn.settings.graceMinutes == 10 && w.yawn.settings.batteryFloor == 35 && w.yawn.heardFromPhone && w.yawn.setupWasFinished)
        #expect(w.yawn.status.decision == .hold(.phoneInUse) && w.yawn.status.phoneWay == .tap)
        await w.wait(11 * 60)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(70)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone), "15 minutes after the tap, not after the update")
        w.agents.input.yield([AgentSession(id: "loop", agent: .claude, state: .waitingForUser, since: clock.now - 3600, runs: [run])])
        await w.settle()
        #expect(w.yawn.status.nextRun == nil && w.blocker.wake == nil, "the user skipped it")
        await w.wakes(byHand: false)
        #expect(w.yawn.status.phoneWay == .tap)
        await w.wakes(byHand: true)
        clock.nap(3600)
        await w.wakes(byHand: false)
        #expect(w.yawn.status.phoneWay == .open)
    }

    /// Before macOS 27 Wake Mac comes without its automation, so nothing but a tap runs it.
    @Test func onAnOlderMacEverythingIsATap() async {
        let w = await World()
        w.yawn.appsWakeIt = false
        await w.wakes(byHand: true)
        w.clock.nap(3600)
        await w.wakes(byHand: false)
        #expect(w.yawn.status.phoneWay == .tap)
    }

    /// Yawn was quit and opened again within the time.
    @Test func bothWaysAreRemembered() async {
        let w = await World()
        await w.wakes(byHand: true)
        w.clock.nap(3600)
        await w.wakes(byHand: false)
        await w.wait(60)
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        #expect(again.yawn.status.decision == .hold(.phoneInUse) && again.yawn.status.phoneWay == .open)
        await again.wait(250)
        #expect(again.yawn.status.decision == .allowSleep(.agentsDone), "5 minutes, not 15")
        withExtendedLifetime(w) {}
    }

    /// Somebody woke the closed Mac, and reads the agent's answer on the iPhone. Nothing arrives here meanwhile.
    @Test(arguments: [true, false], [5.0, 30]) func thereIsTimeToReadTheAnswer(byTap: Bool, grace: Double) async {
        let w = await World()
        w.yawn.settings.graceMinutes = grace
        await w.lid(closed: true)
        await w.wakes(byHand: true)
        if !byTap {
            await w.wait(16 * 60)
            w.clock.nap(3600)
            w.blocker.calls = []
            await w.wakes(byHand: false)
        }
        await w.agent(.working)
        await w.wait(20 * 60)
        await w.agent(.waitingForUser)
        #expect(w.yawn.status.decision == .hold(.waitingForYou))
        let wait = max(grace, byTap ? 15 : 5)
        #expect(w.yawn.status.wait == wait)
        await w.wait(Int(wait) * 60 - 60)
        #expect(w.yawn.status.decision == .hold(.waitingForYou) && w.blocker.count(.release) == 0)
        // The next message, and its answer.
        await w.agent(.working)
        await w.wait(60)
        await w.agent(.waitingForUser)
        await w.wait(Int(wait) * 60 - 10)
        #expect(w.blocker.count(.release) == 0)
        await w.wait(25)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.yawn.status.wait == nil)
        // It was let go, so the next time is as usual.
        await w.agent(.working)
        await w.agent(.waitingForUser)
        #expect(w.yawn.status.wait == grace)
    }

    /// What came first, and what ends it.
    @Test(arguments: ["lid", "app", "slept", "switch", "open lid", "only an app", "Yawn crashed", "Yawn quit"]) func howLongTheIPhoneCounts(what: String) async throws {
        let w = await World()
        var yawn = w.yawn, now = w
        if what != "open lid" { await w.lid(closed: true) }
        await w.wakes(byHand: true)
        if what == "only an app" { w.clock.nap(3600); await w.wakes(byHand: false) }
        await w.agent(.working)
        await w.wait(60)
        switch what {
        case "lid": await w.lid(closed: false); await w.lid(closed: true)
        case "app": await w.wakes(byHand: false)
        case "slept": w.clock.nap(3600); await w.wait(1); await w.lid(closed: false); await w.lid(closed: true)
        case "switch": w.yawn.settings.wakesFromPhone = false; w.yawn.settings.wakesFromPhone = true
        case "open lid": await w.lid(closed: true)
        case "Yawn crashed", "Yawn quit":
            // Quitting it lets a closed Mac go. After a crash it opens again by itself.
            if what == "Yawn quit" { await w.yawn.stop() } else { w.blocker.fallsAsleep = {} }     // it is gone, and does nothing more
            let file = w.file.deletingLastPathComponent().appending(path: "again/state.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: w.file, to: file)
            now = await World(file: file, clock: w.clock, mac: w.mac)
            yawn = now.yawn
            await now.agent(.working)
        default: break
        }
        await now.wait(20 * 60)
        await now.agent(.waitingForUser)
        #expect(yawn.status.wait == (["app", "Yawn crashed"].contains(what) ? 15 : 5), "\(yawn.status.decision)")
        withExtendedLifetime(w) {}
    }

    /// A script that asks an agent every quarter of an hour, or a loop: each answer begins the wait again, and it must not go on for good.
    @Test(arguments: ["script", "loop"], [true, false]) func aTapDoesNotKeepItAwakeForGood(what: String, usedAgain: Bool) async {
        let w = await World()
        await w.lid(closed: true)
        await w.wakes(byHand: true)
        func round() async {
            if what == "script" {
                await w.agent(.working); await w.hours(0.1)
                await w.agent(.waitingForUser, isGone: true); await w.hours(0.2)
            } else {
                await w.loop(24, state: .working); await w.hours(0.1)
                await w.loop(24); await w.hours(0.4)
            }
        }
        var began = w.clock.steady
        while w.clock.steady - began < 2.5 * 3600 { await round() }
        #expect(w.blocker.count(.release) == 0, "somebody may still read on the iPhone")
        if usedAgain {
            await w.wakes(byHand: false)
            began = w.clock.steady
            while w.clock.steady - began < 2.5 * 3600 { await round() }
            #expect(w.blocker.count(.release) == 0, "it was used since")
        }
        while w.clock.steady - began < 4 * 3600, w.blocker.count(.sleep) == 0 { await round() }
        #expect(w.blocker.count(.sleep) == 1)
        await w.agent(.waitingForUser)
        #expect(w.yawn.status.wait ?? 5 == 5)
    }

    /// Any order of taps, opened apps, answers, the lid and sleep, with any choice of minutes. Once nothing happens any more, the
    /// closed Mac sleeps after the longest of the three times.
    @Test func whateverTheIPhoneDidItEnds() async {
        for _ in 0..<60 {
            let w = await World()
            var story: [String] = []
            let grace = [0.0, 5, 10, 15, 30].randomElement()!, tap = [5.0, 10, 15, 30].randomElement()!, open = [5.0, 10, 15, 30].randomElement()!
            (w.yawn.settings.graceMinutes, w.yawn.settings.tapMinutes, w.yawn.settings.openMinutes) = (grace, tap, open)
            for _ in 0..<12 {
                let what = ["tap", "open", "press", "works", "answers", "ended", "closed", "opened", "nap", "minutes"].randomElement()!
                story.append(what)
                switch what {
                case "tap", "open": await w.wakes(byHand: what == "tap")
                case "press": _ = await Press(w).reply
                case "works": await w.agent(.working)
                case "answers", "ended": await w.agent(.waitingForUser, isGone: what == "ended")
                case "closed", "opened": await w.lid(closed: what == "closed")
                case "nap": w.clock.nap(600); await w.settle()
                default: await w.hours(0.1)
                }
            }
            await w.agent(.waitingForUser)
            await w.lid(closed: true)
            await w.hours((max(grace, tap, open) + 12) / 60)
            #expect([.allowSleep(.agentsDone), .allowSleep(.choseSleep)].contains(w.yawn.status.decision) && w.blocker.calls.last != .block,
                    "\(grace) \(tap) \(open) \(story)")
        }
    }

    /// The longer wait gives way like the usual one.
    @Test(arguments: ["heat", "battery", "Sleep", "switch"]) func whatEndsTheWaitEarly(why: String) async {
        let w = await World()
        w.change { $0.onBattery = true }
        await w.lid(closed: true)
        await w.wakes(byHand: true)
        await w.agent(.working)
        await w.wait(20 * 60)
        await w.agent(.waitingForUser)
        await w.wait(8 * 60)
        #expect(w.yawn.status.decision == .hold(.waitingForYou) && w.blocker.count(.release) == 0)
        switch why {
        case "heat": w.change { $0.heat = .critical }
        case "battery": w.change { $0.batteryPercent = 20 }
        case "Sleep": w.clock.nap(60)       // somebody chose it
        default: w.yawn.settings.wakesFromPhone = false
        }
        await w.settle()
        await w.wait(10)
        #expect(w.yawn.status.decision != .hold(.waitingForYou) && w.blocker.count(.release) > 0, "\(w.yawn.status.decision)")
    }

    /// The whole time, not only at the press.
    @Test(arguments: ["heat", "battery", "Sleep", "no internet", "switch"]) func whatEndsAPressEarly(why: String) async {
        let w = await World()
        w.change { $0.onBattery = true }
        await w.lid(closed: true)
        w.phone.input.yield(.connected(true))
        await w.pressWake()
        await w.wait(8 * 60)
        #expect(w.yawn.status.decision == .hold(.phoneInUse) && w.blocker.count(.release) == 0)
        switch why {
        case "heat": w.change { $0.heat = .critical }
        case "battery": w.change { $0.batteryPercent = 20 }
        case "Sleep": w.clock.nap(60)       // somebody chose it
        case "no internet": w.phone.input.yield(.connected(false)); await w.wait(290); #expect(w.blocker.count(.release) == 0); await w.wait(20)
        default: w.yawn.settings.wakesFromPhone = false
        }
        await w.settle()
        await w.wait(10)
        #expect(w.yawn.status.decision != .hold(.phoneInUse) && w.blocker.count(.release) > 0)
    }

    /// Both keep the Mac awake in the same way. Only setup asks which one it was.
    @Test(arguments: [true, false]) func knowsWhetherSomeonePressed(byHand: Bool) async {
        let w = await World()
        await w.lid(closed: true)
        w.phone.input.yield(.wake(w.clock.now, byHand: byHand))
        await w.settle()
        #expect(w.blocker.calls == [.block] && w.yawn.heardFromPhone && w.yawn.lastPress == w.clock.now)
        #expect(w.yawn.lastAutomation == (byHand ? nil : w.clock.now))
    }

    /// The iPhone opens its list of automations after the first press by hand, and only then.
    @Test func onlyTheFirstPressByHandIsCalledTheFirst() async throws {
        let w = await World(), ask = try #require(w.phone.ask)
        func first(byHand: Bool = true) async -> Bool? {
            await w.wait(1)
            return await ask(.wake(w.clock.now, byHand: byHand)).first
        }
        #expect(await first() == nil && !w.yawn.lastWasFirst, "no new Wake Mac was made")
        for _ in 0..<2 {        // setting it up again starts anew
            w.yawn.madeWakeMac()
            #expect(await first(byHand: false) == nil, "the automation or an older iPhone")
            #expect(await first() == true && w.yawn.lastWasFirst)
            #expect(await first(byHand: false) == nil && w.yawn.lastWasFirst)
            #expect(await first() == nil && !w.yawn.lastWasFirst)
        }
    }

    /// Somebody left setup before the first press, closed the Mac and tries it. A list without a word would look like a mistake.
    @Test func withoutSetupEveryPressSaysThatTheMacIsAwake() async throws {
        let w = await World(), ask = try #require(w.phone.ask)
        w.yawn.madeWakeMac()
        await w.lid(closed: true); await w.wait(60)
        for waits in [false, false, true, true] {
            w.yawn.setupWaitsForPress = { waits }
            await w.wait(1)
            let isFirst = waits && !w.yawn.lastWasFirst, reply = await ask(.wake(w.clock.now, byHand: true))
            #expect(reply.awake && reply.first == (isFirst ? true : nil) && w.yawn.lastWasFirst == isFirst)
        }
    }

    /// Wake Mac may be pressed days after it was made.
    @Test func theFirstPressSurvivesARestart() async throws {
        let w = await World()
        w.yawn.madeWakeMac()
        for isFirst in [true, false] {
            let later = await World(file: w.file, clock: w.clock)
            await later.wait(1)
            #expect(await later.phone.ask?(.wake(later.clock.now, byHand: true)).first == (isFirst ? true : nil))
        }
    }

    /// Claude is opened again and again. Its iPhone says it once, until the Mac could stay awake for it in between.
    @Test func saysOnceThatItCannotStayAwake() async throws {
        let w = await World()
        func ask(_ w: World, byHand: Bool = false) async -> PhoneReply? {
            await w.wait(20)
            return await w.phone.ask?(.wake(w.clock.now, byHand: byHand))
        }
        func battery(_ percent: Int) async { w.change { $0.onBattery = true; $0.batteryPercent = percent }; await w.settle() }
        await battery(15)
        await w.lid(closed: true)
        for byHand in [false, true] {       // a press counts as heard too
            var reply = await ask(w, byHand: byHand)
            #expect(reply?.awake == false && reply?.again == nil)
            for _ in 0..<2 { reply = await ask(w); #expect(reply?.awake == false && reply?.again == true) }
            await battery(80)
            reply = await ask(w)
            #expect(reply?.awake == true && reply?.again == nil)
            await battery(15)
        }
        #expect(await ask(w)?.again == nil)
        let later = await World(file: w.file, clock: w.clock, mac: w.mac)      // also after a restart
        #expect(await ask(later)?.again == true)
    }

    /// The Mac was charged or opened, and nobody opened Claude on the iPhone in between. Days later it is news again.
    @Test(arguments: [true, false]) func saysAgainThatItCannotStayAwakeTheNextTime(charged: Bool) async throws {
        let w = await World()
        func ask() async -> PhoneReply? { await w.wait(20); return await w.phone.ask?(.wake(w.clock.now, byHand: false)) }
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.lid(closed: true)
        #expect(await ask()?.again == nil)
        #expect(await ask()?.again == true)
        if charged {
            w.change { $0.onBattery = false; $0.batteryPercent = 90 }; await w.settle()
            w.change { $0.onBattery = true; $0.batteryPercent = 15 }; await w.settle()
        } else { await w.lid(closed: false); await w.wait(600); await w.lid(closed: true) }
        let reply = await ask()
        #expect(reply?.awake == false && reply?.again == nil)
        #expect(await ask()?.again == true)
    }

    /// The news of a press and the question for its answer come separately, in any order. Two quick presses too.
    @Test(arguments: [true, false]) func theFirstPressStaysTheFirst(newsComesFirst: Bool) async throws {
        let w = await World(), ask = try #require(w.phone.ask)
        w.yawn.madeWakeMac()
        let one = PhoneEvent.wake(w.clock.now, byHand: true), two = PhoneEvent.wake(w.clock.now + 0.3, byHand: true)
        if newsComesFirst { w.phone.input.yield(one); w.phone.input.yield(two); await w.settle() }
        #expect(await ask(one).first == true)
        #expect(await ask(two).first == nil)
        if !newsComesFirst { w.phone.input.yield(one); w.phone.input.yield(two); await w.settle() }
        #expect(!w.yawn.lastWasFirst)
    }

    @Test(arguments: [true, false]) func wakesWithoutTheAgentsSwitch(low: Bool) async {
        let w = await World()
        w.yawn.settings.enabled = false
        await w.workWithLidClosed()
        #expect(w.blocker.calls.isEmpty)
        if low { w.change { $0.onBattery = true; $0.batteryPercent = 15 }; await w.settle() }
        w.clock.nap(3600)
        let reply = await w.phone.ask?(.wake(w.clock.now))
        #expect(reply?.awake == !low && w.blocker.calls == (low ? [] : [.block]))
        #expect(w.yawn.status.decision == (low ? .allowSleep(.batteryFloor) : .hold(.phoneInUse)))
        await w.wait(890)
        #expect(low || w.blocker.count(.release) == 0)
        await w.wait(20)
        #expect(w.blocker.count(.sleep) == 1, "the agent still works")
        await w.lid(closed: false)
        #expect(w.yawn.status.decision == .allowSleep(.turnedOff))
        #expect(w.yawn.status.lastSleep == .turnedOff, "so nothing says that the agent was cut off")
    }

    @Test func theAnswerKnowsAboutThePressItAnswers() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(nil)
        // The question comes first, and the press itself a moment later.
        let press = PhoneEvent.wake(w.clock.now)
        let reply = await w.phone.ask?(press)
        #expect(reply?.awake == true && w.blocker.calls.last == .block)
        let releases = w.blocker.count(.release)
        w.phone.input.yield(press)
        await w.settle()
        #expect(w.blocker.count(.release) == releases && w.yawn.status.decision == .hold(.phoneInUse))
    }

    @Test func wakeWhileTheSleepRequestIsStillRunning() async {
        let w = await World()
        await w.workWithLidClosed()
        // The Mac sleeps inside the call, and the iPhone wakes it before the call returns.
        w.blocker.during[.sleep] = {
            w.clock.nap(3600)
            await w.pressWake(turns: 50)
            #expect(w.blocker.calls.last == .block)
        }
        w.blocker.failSleep = true
        await w.agent(nil)
        await w.wait(60)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.problem == nil)
    }

    @Test func agentFinishesInTheSameSecondAsAPress() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.during[.release] = { await w.pressWake(turns: 50) }
        await w.agent(nil); await w.wait(5)
        #expect(w.blocker.count(.sleep) == 0 && w.blocker.calls.last == .block)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
    }

    /// What the iPhone gets to hear, once it does.
    @MainActor private final class Press {
        var reply: PhoneReply?
        init(_ w: World) async {
            let ask = w.phone.ask, press = PhoneEvent.wake(w.clock.now)
            Task { reply = await ask?(press) }
            await w.settle()
        }
    }

    /// macOS has begun to fall asleep, and nobody can say whether the hold still stops that. So the iPhone hears nothing yet.
    @Test func aPressWhileTheMacFallsAsleepIsAnsweredOnceItIsSure() async {
        let w = await World()
        w.blocker.ignoresSleep = true
        await w.workWithLidClosed()
        await w.agent(nil); await w.wait(5)
        await w.wait(3)
        let first = await Press(w)
        #expect(w.blocker.calls.last == .block && first.reply == nil)
        await w.wait(3)
        let second = await Press(w)
        await w.wait(1)
        #expect(first.reply == nil && second.reply == nil)
        await w.wait(1)
        #expect(first.reply?.awake == true && second.reply?.awake == true, "the second one doesn't start the wait again")
        #expect(await Press(w).reply?.awake == true, "and a third one doesn't wait at all")
        #expect(w.blocker.count(.sleep) == 1)
    }

    /// It fell asleep all the same. Back soon enough, it is held awake again before it says so. Much later the press is over.
    @Test(arguments: [10.0, 3600]) func aPressThatCameTooLateToStopTheSleep(asleep: Double) async {
        let w = await World()
        w.blocker.ignoresSleep = true
        await w.workWithLidClosed()
        await w.agent(nil); await w.wait(5)
        await w.wait(3)
        let press = await Press(w)
        await w.wait(1)
        w.blocker.calls = []
        w.clock.nap(asleep)
        await w.settle()
        #expect(w.blocker.calls.contains(.block) == (asleep < 60))
        if asleep > 60 { await w.wait(5) }
        #expect(press.reply?.awake == (asleep < 60))
        if asleep < 60 { #expect(await Press(w).reply?.awake == true, "pressed again after the wake") }
    }

    /// Somebody on the iPhone answers only after the Mac was let go, without a new press. The message arrives while macOS falls
    /// asleep, or when it wakes the Mac for a moment, and the hold may come too late for that. Claude still gets to answer.
    @Test(arguments: [false, true], [0, 1, 3]) func aMessageThatCameTooLateToStopTheSleep(shortWake: Bool, after seconds: Int) async {
        let w = await World()
        w.change { $0.onBattery = true }
        await w.lid(closed: true)
        w.blocker.ignoresSleep = !shortWake
        await w.pressWake()
        await w.wait(890)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        for _ in 0..<30 where w.blocker.count(.sleep) == 0 { await w.wait(1) }
        #expect(w.blocker.count(.sleep) == 1)
        if shortWake { w.clock.nap(600); await w.settle() }
        await w.agent(.working)
        if seconds > 0 { await w.wait(seconds) }
        w.clock.nap(600)
        await w.settle()
        await w.wait(30)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.calls.last == .block)
    }

    /// The lid sends the Mac to sleep too, without Yawn. Somebody closes it and taps Wake Mac or opens Claude right after.
    @Test(arguments: [0, 10, 30], [false, true]) func aPressRightAfterTheLidWasClosed(after seconds: Int, tooLate: Bool) async {
        let w = await World()
        await w.lid(closed: true)
        if seconds > 0 { await w.wait(seconds) }
        let press = await Press(w)
        #expect(w.blocker.calls == [.block] && press.reply == nil, "it holds at once, but nobody can say yet whether that was in time")
        if tooLate {
            await w.wait(2)
            #expect(press.reply == nil)
            w.blocker.calls = []
            w.clock.nap(300); await w.settle()
            #expect(press.reply?.awake == true && w.blocker.calls.last == .block, "awake again, and only now it says so")
        } else {
            await w.wait(5)
            #expect(press.reply?.awake == true && w.blocker.count(.sleep) == 0)
        }
    }

    /// macOS waits for slow apps, so the sleep can begin long after a hold that came too late. macOS refuses a Sleep that is chosen
    /// during a hold, so nobody chose this one, and the hold goes on at the next wake.
    @Test(arguments: [2, 7, 17, 35], ["lid", "asked", "agent"]) func aSleepThatBeginsLongAfterTheHold(after seconds: Int, why: String) async {
        let w = await World()
        if why != "lid" {
            w.blocker.ignoresSleep = true
            await w.workWithLidClosed()
            await w.agent(nil); await w.wait(5)
        } else { await w.lid(closed: true) }
        await w.wait(3)
        if why == "agent" { await w.agent(.working) } else { await w.pressWake() }
        #expect(w.blocker.calls.last == .block)
        await w.wait(seconds)
        w.clock.nap(400)
        w.change { $0.batteryPercent -= 1 }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(why == "agent" ? .agentsWorking : .phoneInUse) && w.blocker.calls.last == .block)
        await w.wait(100)
        #expect(w.blocker.count(.sleep) == (why == "lid" ? 0 : 1))
    }

    /// Only a press right after Yawn or the lid sent the Mac to sleep waits. No time passes in any of these.
    @Test(arguments: ["asleep", "agent works", "agent works, lid open", "lid open", "never asked", "long ago", "lid opened"])
    func everyOtherPressIsAnsweredAtOnce(when: String) async {
        let w = await World()
        switch when {
        case "asleep": await w.workWithLidClosed(); await w.agent(nil); await w.wait(5)
        case "agent works": await w.workWithLidClosed()
        case "agent works, lid open": await w.agent(.working)
        case "never asked": await w.lid(closed: true); await w.wait(60)
        case "long ago", "lid opened":
            w.blocker.ignoresSleep = true
            await w.workWithLidClosed()
            await w.agent(nil); await w.wait(5)
            if when == "lid opened" { await w.wait(3); await w.lid(closed: false) } else { await w.wait(200) }
        default: break
        }
        #expect((w.blocker.count(.sleep) > 0) == ["asleep", "long ago", "lid opened"].contains(when))
        let began = w.clock.steady, press = await Press(w)
        #expect(press.reply?.awake == true && w.clock.steady == began)
    }

    /// The Mac is open but fell asleep by itself, and nothing holds it after the press. It sleeps again within seconds.
    @Test(arguments: ["battery", "another user"], ["nobody", "just opened", "never slept"])
    func anOpenMacThatIsNotHeldIsOnlyAwakeIfItIsInUse(why: String, who: String) async {
        let w = await World()
        if why == "battery" { w.change { $0.onBattery = true; $0.batteryPercent = 15 } } else { w.blocker.otherUser = true }
        await w.settle()
        if who != "never slept" { w.clock.nap(3600) }
        if who == "just opened" { w.change { $0.screenOnSince = w.clock.now }; await w.settle() }
        #expect(await Press(w).reply?.awake == (who != "nobody"))
    }

    /// The battery went under the limit while the Mac slept, or the charger is in now, and Yawn hasn't heard yet.
    @Test(arguments: [false, true]) func thePressLooksAtTheBatteryAgain(charging: Bool) async {
        let w = await World()
        w.change { $0.onBattery = true; $0.batteryPercent = charging ? 15 : 30 }
        await w.lid(closed: true)
        w.clock.nap(3600)
        var new = w.mac
        new.batteryPercent = 16
        new.onBattery = !charging
        w.sensors.fresh.withLock { [new] in $0 = new }
        let press = await Press(w)
        #expect(press.reply?.battery == 16 && press.reply?.charging == charging && press.reply?.awake == charging)
        #expect(w.yawn.status.decision == (charging ? .hold(.phoneInUse) : .allowSleep(.batteryFloor)))
    }

    /// The Mac slept because it was hot, or its battery low. An hour later that is over, but Yawn hasn't heard yet when the press arrives.
    @Test(arguments: ["heat", "battery"], [false, true]) func aPressAfterTheLimitIsOver(limit: String, heardFirst: Bool) async {
        let w = await World()
        w.change { $0.onBattery = true }
        await w.workWithLidClosed()
        w.change { if limit == "heat" { $0.heat = .critical } else { $0.batteryPercent = 19 } }
        await w.settle()
        #expect(w.yawn.status.lastSleep == (limit == "heat" ? .heat : .batteryFloor) && w.blocker.calls.last == .sleep)
        w.clock.nap(3600)
        var new = w.mac
        new.heat = .normal
        new.batteryPercent = 80
        w.sensors.fresh.withLock { [new] in $0 = new }
        // The connection tells about the press first, and asks for the answer right after.
        if heardFirst { w.phone.input.yield(.wake(w.clock.now)) }
        let press = await Press(w)
        #expect(press.reply?.awake == true)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) || w.yawn.status.decision == .hold(.phoneInUse), "\(w.yawn.status.decision)")
        #expect(await Press(w).reply?.awake == true, "the second press")
    }

    /// A refused press has nothing to promise, so it doesn't wait either.
    @Test func aRefusedPressWhileTheMacFallsAsleepIsAnsweredAtOnce() async {
        let w = await World()
        w.blocker.ignoresSleep = true
        await w.workWithLidClosed()
        await w.agent(nil)
        await w.wait(3)
        w.blocker.refuses = true
        #expect(await Press(w).reply?.awake == false)
    }

    @Test func theConnectionIsTestedBeforeSleepButNeverHoldsItUp() async {
        let w = await World()
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        await w.agent(nil)
        #expect(w.phone.checks == 1 && w.blocker.count(.release) == 0)
        await w.wait(4)
        #expect(w.blocker.count(.release) == 0, "a dead connection is only found now")
        await w.wait(1)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.phone.checks == 1)
    }

    @Test func aPressDuringTheConnectionTestKeepsTheMacAwake() async {
        let w = await World()
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        await w.agent(nil)
        await w.pressWake()
        await w.wait(5)
        #expect(w.blocker.count(.release) == 0 && w.yawn.status.decision == .hold(.phoneInUse))
    }

    /// In every second of the test, and it wins: the Mac isn't let go, so "awake" stays true.
    @Test(arguments: 0...4) func aPressDuringTheConnectionTestIsAnsweredAtOnce(after seconds: Int) async {
        let w = await World()
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        await w.agent(nil)
        if seconds > 0 { await w.wait(seconds) }
        let renewals = w.blocker.count(.block)
        #expect(await Press(w).reply?.awake == true)
        #expect(w.blocker.count(.block) == renewals + 1, "the last renewal may be long ago")
        await w.wait(890)
        #expect(w.blocker.count(.release) == 0 && w.blocker.count(.sleep) == 0)
        // The next time it is let go, everything is tested as usual.
        await w.wait(30)
        #expect(w.phone.checks == 2 && w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    /// An agent goes on for a moment only. That must not make the wait shorter: it may go on again right after.
    @Test func newsDuringTheConnectionTestNeverShortensIt() async {
        let w = await World()
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        await w.agent(nil)
        await w.wait(3)
        let session = AgentSession(id: "a", agent: .claude, state: .working, since: w.clock.now)
        w.agents.input.yield([session])
        w.agents.input.yield([])
        let renewals = w.blocker.count(.block)
        await w.settle()
        #expect(w.blocker.count(.release) == 0 && w.blocker.count(.block) == renewals + 1)
        await w.wait(4)
        #expect(w.blocker.count(.release) == 0 && w.phone.checks == 2, "the whole wait again")
        await w.wait(1)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    /// One thing ends and the next only begins a moment later: Claude hears of a subagent's end, or a script starts its next `claude -p`.
    @Test(arguments: [false, true]) func workThatGoesOnAMomentLaterKeepsAClosedMacAwake(hasPhone: Bool) async {
        let w = await World()
        if hasPhone { w.phone.input.yield(.connected(true)) }
        await w.workWithLidClosed()
        for pause in [0, 1, 4] {
            await w.agent(nil)
            if pause > 0 { await w.wait(pause) }
            await w.agent(.working)
            await w.wait(20)
            #expect(w.blocker.count(.release) == 0 && w.blocker.count(.sleep) == 0)
        }
        await w.agent(nil)
        await w.wait(5)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.phone.checks == (hasPhone ? 4 : 0))
    }

    @Test(arguments: [false, true]) func quittingDoesNotWaitForWorkThatMayGoOn(hasPhone: Bool) async {
        let w = await World()
        if hasPhone { w.phone.input.yield(.connected(true)) }
        await w.workWithLidClosed()
        await w.agent(nil)
        #expect(w.blocker.count(.release) == 0)
        Task { await w.yawn.stop() }
        await w.settle()        // no time passes
        #expect(w.blocker.count(.release) == 1)
    }

    /// On a busy Mac the news of the agents can be many seconds late. So only a look that begins after the wait counts.
    @Test(arguments: [false, true]) func aClosedMacIsHeldUntilSomebodyHasLookedAgain(goesOn: Bool) async {
        let w = await World()
        await w.workWithLidClosed()
        let session = AgentSession(id: "a", agent: .claude, state: .working, since: w.clock.now)
        w.agents.looks.withLock { $0 = { [clock = w.clock] in try? await clock.sleep(20); return goesOn ? [session] : [] } }
        await w.agent(nil)
        for _ in 1...24 { await w.wait(1) }
        #expect(w.blocker.count(.release) == 0 && w.blocker.count(.block) >= 20, "and the hold is renewed meanwhile")
        await w.wait(1)
        #expect(w.blocker.count(.release) == (goesOn ? 0 : 1) && w.blocker.count(.sleep) == (goesOn ? 0 : 1))
        #expect((w.yawn.status.decision == .hold(.agentsWorking)) == goesOn)
    }

    /// With 0 minutes, an agent that goes on by itself is only seen after its next step. The menu says at once that nobody works.
    @Test(arguments: ["goes on", "is done", "closed", "battery"]) func zeroMinutesStillLetAnAgentGoOn(what: String) async {
        let w = await World()
        w.yawn.settings.graceMinutes = 0
        await w.workWithLidClosed()
        await w.agent(.waitingForUser, isGone: what == "closed")
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
        await w.wait(28)
        #expect(w.blocker.count(.release) == 0 && w.blocker.count(.block) >= 20, "and the hold is renewed meanwhile")
        switch what {
        case "goes on":
            await w.agent(.working)
            await w.wait(10)
            #expect(w.holds && w.blocker.count(.release) == 0)
        case "battery":
            w.change { $0.onBattery = true; $0.batteryPercent = 5 }
            await w.settle(); await w.wait(1)
            #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
        default:
            await w.wait(4)
            #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.blocker.count(.release) == 1)
        }
    }

    /// The usual minutes don't get longer.
    @Test func fiveMinutesStayFiveMinutes() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(.waitingForUser)
        await w.wait(299)
        #expect(w.blocker.count(.release) == 0)
        await w.wait(15)        // at the next renewal, and the look before it sleeps
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    /// A look that never ends must not keep the Mac awake in a bag. Heat, the battery and quitting don't wait for it at all.
    @Test(arguments: ["hangs", "heat", "battery", "quits"]) func aLookThatHangsDoesNotKeepTheMacAwake(what: String) async {
        let w = await World()
        await w.workWithLidClosed()
        w.agents.looks.withLock { $0 = { [clock = w.clock] in try? await clock.sleep(100_000); return nil } }
        await w.agent(nil)
        for _ in 1...10 { await w.wait(1) }
        #expect(w.blocker.count(.release) == 0)
        switch what {
        case "heat": w.change { $0.heat = .critical }; await w.settle(); await w.wait(1)
        case "battery": w.change { $0.onBattery = true; $0.batteryPercent = 5 }; await w.settle(); await w.wait(1)
        case "quits": Task { await w.yawn.stop() }; await w.settle()
        default:
            for _ in 1...54 { await w.wait(1) }
            #expect(w.blocker.count(.release) == 0)
            for _ in 1...2 { await w.wait(1) }
        }
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep] && w.blocker.count(.release) == 1)
    }

    /// Without an iPhone, a limit and what the user chose let it sleep at once.
    @Test(arguments: ["heat", "battery", "turned off"]) func onlyWorkThatMayGoOnIsWaitedFor(why: String) async {
        let w = await World()
        await w.workWithLidClosed()
        switch why {
        case "heat": w.change { $0.heat = .critical }
        case "battery": w.change { $0.onBattery = true; $0.batteryPercent = 5 }
        default: w.yawn.settings.enabled = false
        }
        await w.settle()
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    @Test func anOldPressDoesNothing() async {
        let w = await World()
        await w.lid(closed: true)
        w.phone.input.yield(.wake(w.clock.now.addingTimeInterval(-3600)))
        await w.settle()
        #expect(w.blocker.calls.isEmpty)
        // Nor does it end what a newer one began.
        await w.pressWake()
        w.phone.input.yield(.wake(w.clock.now.addingTimeInterval(-3600)))
        await w.settle()
        #expect(w.blocker.count(.release) == 0 && w.yawn.status.decision == .hold(.phoneInUse))
    }

    /// The Mac stopped because it was hot. Only somebody who wants it now starts it again.
    @Test func anOldPressDoesNotStartAHotMacAgain() async {
        let w = await World()
        await w.workWithLidClosed()
        w.change { $0.heat = .critical }
        await w.settle()
        w.change { $0.heat = .normal }
        w.phone.input.yield(.wake(w.clock.now.addingTimeInterval(-3600)))
        await w.settle()
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.decision == .allowSleep(.heat))
    }

    @Test func anIPhoneClockThatIsAheadStillWorks() async {
        let w = await World()
        await w.lid(closed: true)
        w.phone.input.yield(.wake(w.clock.now.addingTimeInterval(150)))
        await w.settle()
        #expect(w.blocker.calls == [.block])
        await w.wait(910)
        #expect(w.blocker.count(.sleep) == 1)
    }

    // MARK: - The lid at bad moments

    @Test func lidOpenedDuringTheRelease() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.during[.release] = { await w.lid(closed: false, turns: 50) }
        await w.agent(nil)
        #expect(w.blocker.count(.sleep) == 0)
    }

    /// The lid opens, but the news of it is late.
    @Test func neverSleepsAMacWhoseLidWasJustOpened() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.during[.release] = { w.lidReally(closed: false) }
        await w.agent(nil); await w.wait(5)
        #expect(w.blocker.calls.last == .release)
        await w.lid(closed: false)
        #expect(w.blocker.count(.sleep) == 0 && w.clock.waiting == 0)

        // The lid closes during the connection test, and opening it wakes the Mac before that test ends.
        let v = await World()
        v.phone.input.yield(.connected(true))
        v.change { $0.batteryPercent = 9 }
        v.blocker.refuses = true
        await v.agent(.working)
        await v.wait(61)                // tried again after a minute, and the test runs only with a closed lid
        await v.lid(closed: true)
        v.lidReally(closed: false)
        v.clock.nap(600)
        await v.settle()
        #expect(v.blocker.count(.release) >= 1 && v.blocker.count(.sleep) == 0)
    }

    /// The lid moves and is closed again before Yawn hears anything, so no news comes.
    @Test func aLidThatOnlyLookedOpenIsAskedAgain() async {
        let w = await World()
        await w.workWithLidClosed()
        w.lidReally(closed: false)
        await w.agent(nil)
        #expect(w.blocker.count(.sleep) == 0)
        w.lidReally(closed: true)
        await w.wait(45)
        #expect(w.blocker.count(.sleep) == 1)
    }

    @Test func lidClosedDuringTheRelease() async {
        let w = await World()
        await w.agent(.working)
        w.blocker.during[.release] = { await w.lid(closed: true, turns: 50) }
        await w.agent(nil)
        #expect(w.blocker.count(.sleep) == 1)
    }

    @Test func lidClosedJustAfterTheRelease() async {
        let w = await World()
        await w.agent(.working)
        await w.agent(nil)
        await w.wait(1)
        await w.lid(closed: true)
        #expect(w.blocker.count(.sleep) == 1)
    }

    // MARK: - Safety limits

    @Test func chargerPulledAtFifteenPercent() async {
        let w = await World()
        w.change { $0.batteryPercent = 15 }
        await w.workWithLidClosed()
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        w.blocker.calls = []
        w.change { $0.onBattery = true }
        await w.settle()
        #expect(w.blocker.calls == [.release, .sleep] && w.yawn.status.lastSleep == .batteryFloor)

        // A press can't beat the limit, and the iPhone is told why.
        await w.pressWake()
        #expect(w.blocker.calls == [.release, .sleep])
        let reply = await w.phone.ask?(.wake(w.clock.now))
        #expect(reply?.awake == false && reply?.lastSleep == .batteryFloor && reply?.battery == 15)

        w.change { $0.onBattery = false }
        await w.settle()
        #expect(w.blocker.calls.last == .block)
    }

    /// "Went to sleep early" is only right if a limit stopped an agent, or the wait for an answer to its question.
    @Test(arguments: [true, false], [false, true]) func aLimitOnlyCountsIfItCutOffAnAgent(heat: Bool, lidClosesLast: Bool) async {
        let limit = heat ? SleepReason.heat : .batteryFloor
        for (state, asks, expected) in [(AgentSession.State.working, false, limit), (.waitingForUser, true, limit), (.waitingForUser, false, .agentsDone), (nil, false, .agentsDone)] {
            let w = await World()
            func reachLimit() { w.change { if heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } } }
            await w.agent(.claude, state, asks: asks)
            if lidClosesLast { reachLimit(); await w.settle(); await w.lid(closed: true) } else { await w.lid(closed: true); reachLimit() }
            await w.wait(5)
            #expect(w.yawn.status.lastSleep == expected && w.yawn.status.decision == .allowSleep(limit), "\(String(describing: state)) \(asks)")
        }
    }

    /// The blocker's own limit, on the charger too.
    @Test(arguments: [AgentSession.State.working, .waitingForUser], [false, true]) func anEmptyBatteryOnlyCountsIfItCutSomethingOff(state: AgentSession.State, pressed: Bool) async {
        let w = await World()
        w.change { $0.batteryPercent = 8 }
        w.blocker.refuses = true
        await w.agent(.claude, state)
        if pressed { await w.pressWake() }
        await w.lid(closed: true)
        await w.wait(5)
        #expect(w.blocker.calls.last == .sleep)
        #expect(w.yawn.status.lastSleep == (state == .working || pressed ? .batteryFloor : .agentsDone))
    }

    /// The charger came loose for a moment.
    @Test func aSleepThatNeverCameIsForgotten() async {
        let w = await World()
        w.change { $0.batteryPercent = 15 }
        await w.workWithLidClosed()
        w.blocker.ignoresSleep = true
        w.change { $0.onBattery = true }
        await w.settle()
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.lastSleep == .batteryFloor)
        w.change { $0.onBattery = false }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.lastSleep == nil)
        await w.lid(closed: false)
        await w.agent(nil)
        #expect(w.yawn.status.lastSleep == nil, "the Mac was awake the whole time")
    }

    /// Hours later the Mac wouldn't have stayed awake for the question anyway.
    @Test func anOldQuestionIsNotCutOff() async {
        let w = await World()
        await w.agent(.claude, .waitingForUser, asks: true)
        await w.wait(310)
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.lid(closed: true)
        #expect(w.yawn.status.lastSleep == .agentsDone)
    }

    private func cutOff() async -> World {
        let w = await World()
        await w.workWithLidClosed()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        #expect(w.yawn.status.lastSleep == .batteryFloor)
        return w
    }

    @Test func whyItSleptStaysUntilSomeoneSawIt() async {
        let w = await cutOff()
        w.clock.nap(3600)
        await w.agent(nil)
        await w.pressWake()         // refused, and nothing works any more
        await w.wait(50)
        #expect(w.yawn.status.lastSleep == .batteryFloor)
        await w.lid(closed: false)
        await w.wait(60)
        #expect(w.yawn.status.lastSleep == .batteryFloor, "opening the lid is when it is read")
    }

    @Test func newWorkMakesWhyItSleptOldNews() async {
        let w = await cutOff()
        await w.agent(nil)
        w.change { $0.onBattery = false }
        await w.pressWake()
        #expect(w.yawn.status.decision == .hold(.phoneInUse) && w.yawn.status.lastSleep == .batteryFloor, "the iPhone may still ask")
        let v = await cutOff()
        await v.lid(closed: false)
        v.change { $0.onBattery = false }
        await v.settle()
        #expect(v.yawn.status.decision == .hold(.agentsWorking) && v.yawn.status.lastSleep == nil)
    }

    /// The charger is plugged in while the lid is still closed, and the agent goes on. Somebody opens the Mac, and hours later the work is done.
    @Test func whyItSleptIsOldNewsAlsoIfTheWorkWentOnBeforeTheLidWasOpened() async {
        let w = await cutOff()
        w.clock.nap(3600)
        w.change { $0.onBattery = false }
        await w.wait(60)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.lastSleep == .batteryFloor, "the iPhone may still ask")
        await w.lid(closed: false)
        await w.wait(60)
        #expect(w.yawn.status.cutOff == .batteryFloor, "the pop-up still says it")
        w.yawn.cutOffWasSeen()
        await w.agent(nil)
        await w.wait(400)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.yawn.status.lastSleep == nil)
    }

    // MARK: Told by itself, see `YawnNeed.cutOff`

    /// The Mac cooled down or is on the charger, and the agent simply goes on. The menu then only says that.
    @Test(arguments: [SleepReason.heat, .batteryFloor], [true, false]) func aCutOffAgentIsNewsEvenIfItGoesOn(limit: SleepReason, goesOn: Bool) async {
        let w = await World()
        await w.workWithLidClosed()
        w.change { if limit == .heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } }
        await w.settle()
        #expect(w.blocker.calls.last == .sleep)
        w.clock.nap(3600)
        w.change { $0.heat = .normal }
        await w.settle()
        #expect(w.yawn.status.cutOff == nil, "nobody is there yet")
        if !goesOn { await w.agent(nil) }
        await w.lid(closed: false)
        w.change { $0.onBattery = false }
        await w.settle()
        #expect(w.yawn.status.decision == (goesOn ? .hold(.agentsWorking) : .allowSleep(.agentsDone)))
        #expect(w.yawn.status.cutOff == limit && w.yawn.status.lastSleep == (goesOn ? nil : limit))
        w.yawn.cutOffWasSeen()
        #expect(w.yawn.status.cutOff == nil)
        await w.agent(nil)
        await w.lid(closed: true); w.clock.nap(60); await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == nil)
    }

    /// The agent waits for an answer, has ended, or nobody uses one.
    @Test(arguments: [true, false]) func nobodyIsToldIfNoAgentWorked(asks: Bool) async {
        let w = await World()
        await w.agent(.claude, asks ? .waitingForUser : nil, asks: asks)
        await w.lid(closed: true)
        w.change { $0.heat = .critical }
        await w.settle()
        w.clock.nap(3600)
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == nil && w.yawn.status.lastSleep == (asks ? .heat : .agentsDone))
    }

    /// The charger came loose for a moment.
    @Test func nobodyIsToldOfASleepThatNeverCame() async {
        let w = await World()
        w.change { $0.batteryPercent = 15 }
        await w.workWithLidClosed()
        w.blocker.ignoresSleep = true
        w.change { $0.onBattery = true }
        await w.settle()
        #expect(w.blocker.calls.last == .sleep)
        w.change { $0.onBattery = false }
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == nil)
        w.clock.nap(3600)
        await w.settle()
        #expect(w.yawn.status.cutOff == nil)
    }

    /// The iPhone woke it and the agent finished. Then it slept as always.
    @Test func aNormalSleepLaterMakesACutOffOldNews() async {
        let w = await cutOff()
        w.clock.nap(3600)
        w.change { $0.onBattery = false }
        await w.pressWake()
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        await w.agent(nil)
        await w.wait(1000)
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.lastSleep == .agentsDone)
        w.clock.nap(3600)
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == nil)
    }

    /// Nobody touched the open Mac, and at the limit macOS put it to sleep by itself.
    @Test func anOpenMacTellsItToo() async {
        let w = await World()
        await w.agent(.working)
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        #expect(w.yawn.status.cutOff == nil, "it is still awake")
        w.clock.nap(3600)
        w.change { $0.onBattery = false }
        await w.settle()
        #expect(w.yawn.status.cutOff == .batteryFloor)
    }

    /// The open Mac was already too hot when its lid was closed for a second.
    @Test func nobodyIsToldIfTheLidWasOnlyClosedForAMoment() async {
        let w = await World()
        await w.agent(.working)
        w.change { $0.heat = .critical }
        await w.settle()
        w.blocker.ignoresSleep = true
        await w.lid(closed: true, turns: 1)
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == nil)
    }

    /// The second time the Mac slept without Yawn.
    @Test func aSleepWithoutYawnMakesACutOffOldNews() async {
        let w = await cutOff()
        w.clock.nap(3600)
        await w.settle()
        await w.yawn.stop()
        w.clock.nap(3600)
        let again = await World(file: w.file, clock: w.clock)
        await again.lid(closed: false)
        #expect(again.yawn.status.cutOff == nil)
    }

    @Test(arguments: [true, false]) func aCutOffOutlivesYawnButNotARestart(restarts: Bool) async {
        let w = await cutOff()
        w.clock.nap(3600)
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == .batteryFloor)
        await w.yawn.stop()
        let again = await World(file: w.file, clock: restarts ? FakeClock() : w.clock)
        await again.lid(closed: false)
        #expect(again.yawn.status.cutOff == (restarts ? nil : .batteryFloor))
        again.yawn.cutOffWasSeen()
        await again.yawn.stop()
        let third = await World(file: w.file, clock: w.clock)
        await third.lid(closed: false)
        #expect(third.yawn.status.cutOff == nil)
    }

    /// The Mac is opened several times without a charger, and the agent never gets to finish.
    @Test(arguments: [SleepReason.heat, .batteryFloor], [true, false]) func oneLimitIsOnlyToldOnce(limit: SleepReason, reopens: Bool) async {
        func reach(_ w: World) { w.change { if limit == .heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } } }
        func sleepAndOpen(_ w: World) async {
            await w.lid(closed: true)
            w.clock.nap(3600)
            await w.lid(closed: false)
        }
        var w = await World()
        await w.agent(.working)
        reach(w)
        await w.settle()
        await sleepAndOpen(w)
        #expect(w.yawn.status.cutOff == limit)
        await sleepAndOpen(w)
        #expect(w.yawn.status.cutOff == limit, "nobody has read it yet")
        w.yawn.cutOffWasSeen()
        if reopens {
            await w.yawn.stop()
            w = await World(file: w.file, clock: w.clock, mac: w.mac)
            await w.agent(.working)
        }
        for _ in 0..<3 {
            await sleepAndOpen(w)
            #expect(w.yawn.status.cutOff == nil && w.yawn.status.lastSleep == limit, "only the menu still says it")
        }
        w.change { $0.heat = .normal; $0.onBattery = false }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        reach(w)
        await w.settle()
        await sleepAndOpen(w)
        #expect(w.yawn.status.cutOff == limit, "it went on and had to stop again")
    }

    /// Somebody read about the battery, and later the Mac slept because of the heat.
    @Test func anotherLimitIsNews() async {
        let w = await cutOff()
        w.clock.nap(3600)
        await w.lid(closed: false)
        w.yawn.cutOffWasSeen()
        w.change { $0.heat = .critical }
        await w.lid(closed: true)
        w.clock.nap(3600)
        await w.lid(closed: false)
        #expect(w.yawn.status.cutOff == .heat)
    }

    @Test(arguments: [true, false]) func aNormalSleepMakesItOldNews(lidOpen: Bool) async {
        let w = await cutOff()
        await w.agent(nil)
        await w.lid(closed: false)
        #expect(w.yawn.status.lastSleep == .batteryFloor)
        if !lidOpen { await w.lid(closed: true) }
        w.clock.nap(3600)           // chosen in the menu, or because nobody used it
        w.change { $0.lidClosedSince = nil; $0.batteryPercent = 14 }
        await w.settle()
        #expect(w.yawn.status.lastSleep == .agentsDone)
    }

    @Test func aRefusedPressPutsTheMacBackToSleepIfItStaysAwake() async {
        let w = await World()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.lid(closed: true)
        await w.pressWake()
        #expect(w.blocker.calls.isEmpty)    // time for the answer to go out
        await w.wait(45)
        #expect(w.blocker.calls == [.sleep])
    }

    /// The blocker refuses from the same moment on.
    @Test(arguments: [Heat.serious, .critical], [Heat.serious, .critical]) func heatActsAtOnce(limit: Heat, heat: Heat) async {
        let w = await World()
        w.yawn.settings.heatLimit = limit
        await w.workWithLidClosed()
        w.change { $0.heat = .warm }
        await w.wait(600)
        #expect(w.blocker.count(.sleep) == 0 && w.blocker.heatLimit == limit, "warm is normal for a busy Mac")
        w.change { $0.heat = heat }
        await w.settle()
        guard heat >= limit else { return #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.count(.sleep) == 0) }
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.lastSleep == .heat)
        #expect(w.yawn.status.decision == .allowSleep(.heat) && w.yawn.status.problem == nil)
    }

    @Test func anOldHelperStopsAtHotAndYawnSaysSo() async {
        let w = await World()
        w.yawn.helperStopsAtHot = true
        await w.workWithLidClosed()
        #expect(w.blocker.heatLimit == .serious)
        w.change { $0.heat = .serious }
        await w.settle()
        #expect(w.yawn.status.decision == .allowSleep(.heat) && w.yawn.status.lastSleep == .heat && w.yawn.status.problem == nil)
        await w.lid(closed: false)
        w.yawn.helperStopsAtHot = false
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.heatLimit == .critical)
        #expect(w.yawn.settings.heatLimit == .critical, "what the user chose stays")
    }

    /// With the lid open nothing sleeps, so the work is held again as soon as the heat is over, or more of it is fine.
    @Test(arguments: [true, false]) func anOpenMacIsHeldAgain(coolsDown: Bool) async {
        let w = await World()
        w.yawn.settings.heatLimit = .serious
        await w.agent(.working)
        w.change { $0.heat = .serious }
        await w.settle()
        #expect(w.blocker.calls.last == .release && w.yawn.status.decision == .allowSleep(.heat))
        if coolsDown { w.change { $0.heat = .warm } } else { w.yawn.settings.heatLimit = .critical }
        await w.settle()
        #expect(w.blocker.calls.last == .block && w.yawn.status.decision == .hold(.agentsWorking))
    }

    /// An agent that really works is never cut off.
    @Test func workWithTheLidClosedGoesOnForDays() async {
        let w = await World()
        await w.workWithLidClosed()
        for (onBattery, seconds) in [(true, 86400.0), (false, -86400), (true, 0)] {     // with a clock that is set in between
            w.change { $0.onBattery = onBattery }
            w.clock.correct(seconds)
            await w.hours(24)
        }
        #expect(w.blocker.calls.allSatisfy { $0 == .block } && w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.problem == nil)
    }

    /// "Working" is only true as long as someone looks.
    @Test func oldNewsAboutTheAgentsRunsOut() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.hours(5)
        w.clock.nap(3600)               // nobody looks while the Mac sleeps, and that's fine
        await w.settle()                // the sleep is noticed before the news of the lid comes
        await w.lid(closed: false); await w.lid(closed: true)
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        w.blocker.calls = []
        await w.hours(0.3, stuck: true)
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.problem?.contains("can't see your agents") == true)
        await w.agent(.working)
        #expect(w.blocker.calls.last == .block && w.yawn.status.problem == nil)
    }

    // MARK: - The iPhone switch

    @Test func turningTheIPhoneOffClosesTheConnection() async {
        let w = await World()
        #expect(w.phone.ask != nil && w.phone.starts == 1)
        w.phone.input.yield(.connected(true))
        w.change { $0.onBattery = true }
        await w.lid(closed: true)
        await w.pressWake()
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        w.yawn.settings.wakesFromPhone = false
        w.phone.input.yield(.connected(false))
        await w.settle(); await w.wait(5)
        #expect(w.phone.ask == nil && w.blocker.calls.last == .sleep)
        // What was still on its way doesn't count.
        await w.pressWake()
        #expect(w.blocker.calls.last == .sleep && w.phone.checks == 0)
        // Agents keep the full wait, as if there had never been an iPhone.
        await w.agent(.working); await w.agent(.waitingForUser)
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.waitingForYou))

        w.yawn.settings.graceMinutes = 3    // another setting doesn't connect again
        await w.settle()
        #expect(w.phone.starts == 1)
        for on in [true, false, true] { w.yawn.settings.wakesFromPhone = on }
        await w.settle()
        #expect(w.phone.ask != nil)
        await w.pressWake()
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
    }

    @Test func theIPhoneStaysOffAfterARestart() async {
        let w = await World()
        w.yawn.settings.wakesFromPhone = false
        await w.settle()
        let again = await World(file: w.file)
        #expect(again.phone.starts == 0 && again.phone.ask == nil)
        withExtendedLifetime(w) {}
    }

    @Test func aPressCountsAfterReopening() async {
        let w = await World()
        await w.pressWake()
        await w.wait(60)
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        #expect(again.yawn.status.decision == .hold(.phoneInUse) && again.blocker.calls == [.block])
        await again.wait(830)
        #expect(again.blocker.count(.release) == 0)
        await again.wait(20)
        #expect(again.yawn.status.decision == .allowSleep(.agentsDone) && again.blocker.calls.last == .release)
        await again.yawn.stop()
        let later = await World(file: w.file, clock: w.clock)
        #expect(later.blocker.calls.isEmpty)
        withExtendedLifetime((w, again)) {}
    }

    @Test(arguments: [true, false]) func aPressIsForgotten(clockTurnedBack: Bool) async {
        let w = await World()
        await w.pressWake()
        if clockTurnedBack { w.clock.correct(-3600) } else {
            w.yawn.settings.wakesFromPhone = false
            w.yawn.settings.wakesFromPhone = true
        }
        await w.settle()
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        // Not even when the clock gets there.
        await again.hours(1)
        await again.lid(closed: true)
        #expect(again.blocker.calls.isEmpty)
        withExtendedLifetime(w) {}
    }

    @Test func offlineOnBatteryStopsWaitingForTheIPhone() async {
        let w = await World()
        w.yawn.settings.graceMinutes = 30
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        w.phone.input.yield(.connected(false))
        await w.wait(400)
        #expect(w.blocker.count(.sleep) == 0)   // a local build doesn't need internet
        w.phone.input.yield(.connected(true))
        await w.agent(.waitingForUser)
        w.phone.input.yield(.connected(false))
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.waitingForYou))
        await w.wait(25)
        #expect(w.blocker.count(.sleep) == 1)
    }

    /// A background command ends while the server has been out of reach for a while, and Claude is about to go on by itself.
    @Test func anAgentKeepsItsTimeWhileOnlyTheServerIsAway() async {
        let w = await World()
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        w.phone.input.yield(.connected(false))
        await w.wait(400)
        await w.agent(.waitingForUser)
        await w.wait(290)
        #expect(w.blocker.count(.sleep) == 0 && w.yawn.status.decision == .hold(.waitingForYou))
        await w.wait(25)
        #expect(w.blocker.count(.sleep) == 1)
    }

    /// The setting may be longer, but without internet 5 minutes are enough.
    @Test(arguments: [false, true]) func aLongWaitEndsEarlyWithoutInternet(isGone: Bool) async {
        let w = await World()
        w.yawn.settings.graceMinutes = 30
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        w.phone.input.yield(.connected(false))
        await w.wait(400)
        await w.agent(.waitingForUser, isGone: isGone)
        await w.settle()
        #expect(w.yawn.status.decision == .hold(isGone ? .agentEnded : .waitingForYou))
        await w.wait(320)
        #expect(w.blocker.count(.sleep) == 1)
    }

    /// After a tap the Mac waits 15 minutes, but only 5 without internet. The run comes 30 s later, too late to set a wake for it.
    @Test func aNearRunIsNotMissedWithoutInternet() async {
        let w = await World()
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.lid(closed: true)
        await w.pressWake()
        await w.loop(5.5)
        w.phone.input.yield(.connected(false))
        await w.wait(325)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.count(.sleep) == 0)
        await w.wait(400)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.count(.sleep) == 0, "it may start 7 minutes late")
        await w.wait(60)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.blocker.count(.sleep) == 1, "it never started")
    }

    @Test func aPhoneThatWasNeverSetUpKeepsTheFullGrace() async {
        let w = await World()
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(false))
        await w.workWithLidClosed()
        await w.agent(.waitingForUser)
        await w.wait(290)
        #expect(w.blocker.count(.sleep) == 0)
    }

    /// Someone looked at the iPhone's page in setup, which connects Yawn to its server, and left it without adding Wake Mac.
    @Test(arguments: [true, false]) func withoutAnIPhoneAnymoreTheFullWaitCounts(closesLater: Bool) async {
        let w = await World()
        w.yawn.settings.graceMinutes = 10
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.settle()
        // The news that the connection is closed may come before the keys count as deleted, or after.
        if closesLater { w.yawn.deletedPhoneKeys() }
        w.phone.input.yield(.connected(false))
        await w.settle()
        if !closesLater { w.yawn.deletedPhoneKeys() }
        await w.workWithLidClosed()
        await w.wait(400)
        await w.agent(.waitingForUser)
        await w.wait(590)
        #expect(w.blocker.count(.sleep) == 0 && w.yawn.status.decision == .hold(.waitingForYou))
        await w.wait(25)
        #expect(w.blocker.count(.sleep) == 1 && w.phone.checks == 0)
    }

    @Test func aMacThatCooledDownDoesNotStartAgainByItself() async {
        let w = await World()
        await w.workWithLidClosed()
        for heat in [Heat.critical, .normal, .critical, .normal] {
            w.change { $0.heat = heat }
            await w.settle()
        }
        #expect(w.blocker.count(.sleep) == 1 && w.blocker.calls.last == .sleep)
        #expect(w.yawn.status.decision == .allowSleep(.heat))
        await w.pressWake()
        #expect(w.blocker.calls.last == .block)
    }

    @Test func aBatteryThatGainsOnePercentDoesNotStartAgainByItself() async {
        let w = await World()
        await w.workWithLidClosed()
        for percent in [20, 21, 20, 21] {
            w.change { $0.onBattery = true; $0.batteryPercent = percent }
            await w.settle()
        }
        #expect(w.blocker.count(.sleep) == 1 && w.blocker.calls.last == .sleep)
        await w.lid(closed: false)
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        await w.lid(closed: true)
        #expect(w.yawn.status.decision == .hold(.agentsWorking), "somebody was there in between")
    }

    @Test func clockJumpsAreHandled() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(.waitingForUser)
        w.blocker.calls = []
        w.clock.nap(3600)       // the Mac slept anyway, and woke long after the grace period
        await w.settle(); await w.wait(5)
        #expect(w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    @Test func aPressStillWorksAfterTheClockWasSetBack() async {
        let w = await World()
        await w.lid(closed: true)
        await w.pressWake()
        await w.wait(310)
        w.clock.correct(-86400)
        await w.pressWake()
        #expect(w.blocker.calls.last == .block && w.yawn.status.decision == .hold(.phoneInUse))
    }

    /// The agents' new dates only come up to 15 seconds later.
    @Test(arguments: [true, false], [-86_400.0, -200, 300, 86_400]) func settingTheClockKeepsShortHolds(phone: Bool, by change: Double) async {
        let w = await World()
        await w.workWithLidClosed()
        if phone { await w.agent(nil); await w.pressWake() } else { await w.agent(.waitingForUser) }
        await w.wait(100)
        w.clock.correct(change)
        w.change { $0.batteryPercent = 99 }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(phone ? .phoneInUse : .waitingForYou) && w.blocker.calls.last == .block)
        // It ends as usual.
        await w.wait(phone ? 790 : 190)
        #expect(w.blocker.calls.last == .block)
        await w.wait(30)
        #expect(w.blocker.calls.last == .sleep)
    }

    /// The Mac was put to sleep while an agent worked. The clock is set before someone comes back to it.
    @Test(arguments: [-7200.0, 0, 7200], [true, false]) func settingTheClockDoesNotEndAChosenSleep(change: Double, agentsFirst: Bool) async {
        let w = await World()
        w.change { $0.screenOnSince = w.clock.now }
        await w.agent(.working); await w.wait(10)
        w.clock.nap(900); await w.settle()
        #expect(w.yawn.status.decision == .allowSleep(.choseSleep))
        w.clock.correct(change)
        if agentsFirst { await w.agent(.working) }
        w.change { $0.batteryPercent = 98 }; await w.wait(60)
        #expect(w.yawn.status.decision == .allowSleep(.choseSleep), "nobody came back yet")
        w.change { $0.screenOnSince = w.clock.now }; await w.wait(60)
        await w.lid(closed: true); await w.wait(20)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.calls.last == .block)
    }

    @Test(arguments: [9.0, 14]) func onePressIsEnoughIfTheMacSleptDuringAHold(hours: Double) async {
        let w = await World()
        await w.workWithLidClosed()
        w.clock.nap(hours * 3600)   // slept anyway
        await w.pressWake()
        #expect(w.blocker.calls.last == .block)
        await w.wait(60)
        #expect(w.blocker.calls.last == .block)
    }

    // MARK: - The user chose Sleep while an agent works

    @Test(arguments: [true, false]) func aSleepTheUserChoseEndsTheHold(lidClosed: Bool) async {
        let w = await World()
        w.change { $0.screenOnSince = w.clock.now }
        await w.agent(.working)
        if lidClosed { await w.lid(closed: true) }
        await w.wait(10)
        w.blocker.calls = []
        // macOS wakes by itself for a moment, with the screen off.
        w.clock.nap(900)
        await w.settle()
        #expect(w.blocker.calls == (lidClosed ? [.release, .sleep] : [.release]))
        #expect(w.yawn.status.decision == .allowSleep(.choseSleep))
        await w.agent(.working)
        w.clock.nap(900)
        w.change { $0.batteryPercent = 90 }
        await w.settle()
        #expect(w.blocker.count(.block) == 0)

        // Someone is back at the Mac.
        w.change { $0.lidClosedSince = nil; $0.screenOnSince = w.clock.now }
        await w.settle()
        #expect(w.blocker.calls.last == .block)
    }

    @Test func wakingAnOpenMacYourselfCarriesOn() async {
        let w = await World()
        await w.agent(.working)
        w.clock.nap(1800)
        w.change { $0.screenOnSince = w.clock.now }
        await w.settle()
        #expect(w.blocker.calls.last == .block)
    }

    // MARK: - Things that fail

    @Test func oneFailedRenewalIsRetriedQuickly() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failBlock = true
        w.blocker.state = .unavailable("no answer")
        await w.wait(8)
        #expect(w.yawn.status.problem != nil)
        w.blocker.failBlock = false
        await w.wait(1)
        #expect(w.yawn.status.problem == nil && w.blocker.count(.sleep) == 0)
    }

    @Test func aBrokenBlockerLetsTheMacSleepOnce() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failBlock = true
        w.blocker.state = .unavailable("no answer")
        w.blocker.calls = []
        await w.wait(1800)
        // It tries for 30 seconds. The Mac slept after that, so it isn't started again without the user.
        #expect(w.blocker.count(.block) >= 25 && w.blocker.count(.block) <= 32)
        #expect(w.blocker.calls.suffix(3) == [.block, .release, .sleep] && w.clock.waiting == 0)
        #expect(w.yawn.status.problem?.contains("can't keep your Mac awake") == true)
        #expect(w.yawn.status.lastSleep == .yawnFailed)
        #expect(await w.phone.ask?(.wake(w.clock.now)).awake == false)
        // Later it works again, and a press is what tries it.
        await w.wait(400)
        w.blocker.failBlock = false
        await w.wait(60)
        #expect(w.blocker.calls.last == .sleep)
        #expect(await w.phone.ask?(.wake(w.clock.now)).awake == true)
    }

    @Test(arguments: [true, false]) func holdsAgainAfterTheBlockerWasGone(lidClosed: Bool) async {
        let w = await World()
        await w.agent(.working)
        if lidClosed { await w.lid(closed: true) }
        w.blocker.failBlock = true; w.blocker.failSleep = true
        w.blocker.state = .unavailable("no answer")
        await w.wait(45)
        #expect(w.yawn.status.decision == .allowSleep(.yawnFailed))
        await w.wait(300)
        #expect(w.blocker.count(.block) < 45, "once a minute is enough")
        w.blocker.failBlock = false; w.blocker.failSleep = false
        await w.wait(60)
        #expect(w.blocker.calls.last == .block && w.blocker.count(.sleep) <= 7)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.problem == nil)
    }

    /// An old helper works too.
    @Test(arguments: [BlockerStatus.ready, .outdated]) func forgetsTheProblemOnceTheBlockerAnswersAgain(status: BlockerStatus) async {
        let w = await World()
        await w.agent(.working)
        w.blocker.failBlock = true
        w.blocker.state = .unavailable("no answer")
        await w.wait(45)
        w.yawn.settings.enabled = false
        await w.wait(120)
        #expect(w.yawn.status.problem?.contains("can't keep your Mac awake") == true)
        w.blocker.state = status
        await w.wait(120)
        #expect(w.yawn.status.problem == nil)
    }

    @Test func aBlockerThatComesBackDuringTheReleaseIsUsed() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failBlock = true; w.blocker.failRelease = true
        w.blocker.state = .unavailable("no answer")
        await w.wait(45)
        #expect(w.blocker.count(.release) > 0)
        w.blocker.failBlock = false; w.blocker.failRelease = false
        await w.wait(10)
        #expect(w.blocker.count(.sleep) == 0 && w.yawn.status.decision == .hold(.agentsWorking))
    }

    @Test func aShortOutageDoesNotEndTheWork() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failBlock = true; w.blocker.failRelease = true; w.blocker.failSleep = true
        w.blocker.state = .unavailable("no answer")
        await w.wait(20)
        w.blocker.failBlock = false; w.blocker.failRelease = false; w.blocker.failSleep = false
        await w.wait(10)
        #expect(w.blocker.count(.sleep) == 0 && w.blocker.count(.release) == 0 && w.blocker.calls.last == .block)
    }

    @Test func aFailedReleaseIsRetriedBeforeSleeping() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failRelease = true
        await w.agent(nil); await w.wait(5)
        #expect(w.blocker.count(.sleep) == 0 && w.yawn.status.problem?.contains("15 seconds") == true)
        w.blocker.failRelease = false
        await w.wait(8)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.problem == nil)
    }

    @Test func aReleaseThatNeverWorksStillEndsInSleep() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.failRelease = true
        await w.agent(nil)
        await w.wait(60)
        #expect(w.blocker.count(.release) == 5 && w.blocker.count(.sleep) == 1)
        #expect(w.clock.waiting == 0)
    }

    @Test(arguments: [true, false]) func aMacThatStaysAwakeIsNoticedAndAskedAgain(fails: Bool) async {
        let w = await World()
        await w.workWithLidClosed()
        if fails { w.blocker.failSleep = true } else { w.blocker.ignoresSleep = true }
        await w.agent(nil); await w.wait(5)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.problem == nil)
        await w.wait(45)
        #expect(w.blocker.count(.sleep) == 2 && w.yawn.status.problem?.contains("stayed awake") == true)
        await w.wait(500)
        #expect(w.blocker.count(.sleep) == 3)   // slower after three tries
        w.blocker.failSleep = false; w.blocker.ignoresSleep = false
        await w.wait(200)
        #expect(w.blocker.count(.sleep) == 4 && w.yawn.status.problem == nil && w.clock.waiting == 0)
    }

    @Test func openingTheLidStopsAskingForSleep() async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.ignoresSleep = true
        await w.agent(nil); await w.wait(5)
        await w.lid(closed: false)
        await w.wait(100)
        #expect(w.blocker.count(.sleep) == 1 && w.clock.waiting == 0)
    }

    @Test func aRefusalWithTheLidClosedSleepsAndIsNotRetried() async {
        let w = await World()
        w.yawn.settings.batteryFloor = 5
        w.change { $0.onBattery = true; $0.batteryPercent = 10 }
        await w.workWithLidClosed()
        w.blocker.calls = []
        w.blocker.refuses = true
        await w.wait(600)
        #expect(w.blocker.calls == [.block, .release, .sleep] && w.clock.waiting == 0)
        #expect(w.yawn.status.lastSleep == .batteryFloor && w.yawn.status.problem?.contains("the battery got too low") == true)
        // Readings that change nothing don't start it again. The charger does.
        w.change { $0.batteryPercent = 9 }
        await w.settle()
        #expect(w.blocker.calls.count == 3)
        w.blocker.refuses = false
        w.change { $0.onBattery = false }
        await w.settle()
        #expect(w.blocker.calls.last == .block && w.yawn.status.problem == nil)
    }

    @Test func aRefusalOnTheChargerWithAnEmptyBatterySaysSo() async {
        let w = await World()
        w.change { $0.batteryPercent = 8 }
        w.blocker.refuses = true
        await w.workWithLidClosed()
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.lastSleep == .batteryFloor)
    }

    /// The blocker reads the Mac itself, so it may say no a moment before the news of the same change arrives here.
    @Test(arguments: [true, false]) func theBlockerMaySeeALimitFirst(battery: Bool) async {
        let w = await World()
        w.yawn.settings.batteryFloor = 10; w.yawn.settings.heatLimit = .critical
        w.change { $0.onBattery = true; $0.batteryPercent = battery ? 11 : 60; $0.heat = battery ? .normal : .serious }
        await w.workWithLidClosed()
        w.blocker.refuses = true
        await w.wait(10)
        #expect(w.yawn.status.problem?.contains(battery ? "the battery got too low" : "it got too hot") == true)
        #expect(w.yawn.status.lastSleep == (battery ? .batteryFloor : .heat))
        w.change { if battery { $0.batteryPercent = 10 } else { $0.heat = .critical } }
        await w.lid(closed: false)
        #expect(w.yawn.status.problem?.contains(battery ? "the battery got too low" : "it got too hot") == true)
    }

    @Test func aRefusalForNoKnownReasonSaysSo() async {
        let w = await World()
        w.change { $0.batteryPercent = 12 }
        w.blocker.refuses = true
        await w.workWithLidClosed()
        #expect(w.yawn.status.problem?.contains("can't check") == true && w.yawn.status.lastSleep == .yawnFailed)
    }

    /// The blocker would have told soon why it says no, so later it must be something else.
    @Test func nothingIsBlamedForLong() async {
        let w = await World()
        w.yawn.settings.heatLimit = .critical
        w.change { $0.heat = .serious }
        w.blocker.refuses = true
        await w.agent(.working)
        await w.wait(70)
        #expect(w.yawn.status.problem?.contains("it got too hot") == true)
        await w.wait(120)
        #expect(w.yawn.status.problem?.contains("can't check") == true)
        // The news may be late again after a sleep.
        w.clock.nap(3600)
        w.change { $0.onBattery.toggle() }
        await w.settle()
        #expect(w.yawn.status.problem?.contains("it got too hot") == true)
    }

    /// It charged while the Mac slept. A wake in between may last only seconds.
    @Test(arguments: [true, false]) func aChargedBatteryIsTriedAtOnce(lidClosed: Bool) async {
        let w = await World()
        w.change { $0.batteryPercent = 8 }
        w.blocker.refuses = true
        await w.agent(.working)
        if lidClosed { await w.lid(closed: true) }
        w.clock.nap(3600)
        w.blocker.calls = []
        w.change { $0.batteryPercent = 10 }
        await w.settle()
        #expect(w.blocker.calls.isEmpty)
        w.blocker.refuses = false
        w.change { $0.batteryPercent = 11 }
        await w.settle()
        #expect(w.blocker.calls == [.block] && w.yawn.status.problem == nil)
    }

    /// The blocker lets go by itself at its own limit, and puts a closed Mac to sleep 10 s later. Yawn may still be testing the
    /// connection then, or not even have heard. Nobody chose that sleep, so the work goes on once the battery has charged.
    @Test(arguments: [true, false]) func aSleepAtTheBlockersLimitIsNotAChosenOne(heard: Bool) async {
        let w = await World()
        w.phone.input.yield(.connected(true))
        w.change { $0.batteryPercent = 11 }
        await w.workWithLidClosed()
        #expect(w.yawn.status.decision == .hold(.agentsWorking))
        w.blocker.refuses = true
        w.change { $0.batteryPercent = 10 }
        await w.settle()
        if heard { while w.phone.checks == 0 { await w.wait(1) } }
        w.clock.nap(1800)
        await w.settle()
        #expect(w.yawn.status.decision == .allowSleep(.yawnFailed) && w.yawn.status.lastSleep != .choseSleep, "\(w.yawn.status.decision)")
        w.clock.nap(1800)
        w.blocker.refuses = false
        w.change { $0.batteryPercent = 40 }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.calls.last == .block, "\(w.yawn.status.decision)")
    }

    /// Nothing works any more, so nothing is tried. The menu must not blame the battery all the same.
    @Test func aChargedBatteryIsNoLongerTooLow() async {
        let w = await World()
        w.change { $0.batteryPercent = 8 }
        w.blocker.refuses = true
        await w.agent(.working)
        await w.agent(nil)
        #expect(w.yawn.status.problem?.contains("battery") == true)
        w.change { $0.batteryPercent = 50 }
        await w.settle()
        #expect(w.yawn.status.problem == nil)
    }

    @Test func aRefusalWithTheLidOpenIsTriedOnceAMinute() async {
        let w = await World()
        w.blocker.refuses = true
        await w.agent(.working)
        await w.wait(310)
        #expect(w.blocker.count(.block) == 6 && w.blocker.count(.release) == 6)
        #expect(w.yawn.status.decision == .allowSleep(.yawnFailed))
        // News in between must not put the next try off.
        w.blocker.refuses = false
        for _ in 0..<12 { w.change { $0.batteryPercent -= 1 }; await w.wait(5) }
        #expect(w.blocker.calls.last == .block && w.yawn.status.problem == nil)
        await w.agent(nil)
        #expect(w.clock.waiting == 0)
    }

    @Test func anotherUserOnScreenIsExplained() async {
        let w = await World()
        await w.agent(.working)
        w.blocker.otherUser = true
        await w.wait(10)
        #expect(w.yawn.status.problem?.contains("account") == true && w.blocker.calls.last == .release)
        w.blocker.otherUser = false     // switched back
        await w.wait(61)
        #expect(w.yawn.status.problem == nil && w.blocker.calls.last == .block)
    }

    // MARK: - Problems that are over

    /// The agent finished while someone else used the Mac, or before the blocker worked again.
    @Test(arguments: [true, false]) func aProblemEndsWhenTheBlockerAnswersTwice(otherUser: Bool) async {
        let w = await World()
        w.blocker.otherUser = otherUser; w.blocker.failBlock = !otherUser
        if !otherUser { w.blocker.state = .notInstalled }
        await w.agent(.working)
        await w.wait(40)
        await w.agent(nil)
        w.blocker.state = .notInstalled
        await w.wait(300)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.yawn.status.problem != nil, "nothing says that it is over")
        // One good answer, then none again.
        w.blocker.state = .ready
        while w.blocker.looks.last != .ready { await w.wait(1) }
        w.blocker.state = .unavailable("no answer")
        await w.wait(130)
        #expect(w.yawn.status.problem != nil)
        w.blocker.state = .ready
        await w.wait(75)
        #expect(w.yawn.status.problem == nil && w.clock.waiting == 0, "nothing ticks any more")
        #expect(w.blocker.calls.last == .release)
    }

    /// It answers all the time and still wouldn't hold.
    @Test func aRefusalForNoKnownReasonIsNotOverUntilItHolds() async {
        let w = await World()
        w.blocker.refuses = true
        await w.agent(.working)
        await w.agent(nil)
        await w.wait(600)
        #expect(w.yawn.status.problem?.contains("can't check") == true && w.clock.waiting == 0, "nor is there anything to ask")
        w.blocker.refuses = false
        await w.agent(.working)
        #expect(w.yawn.status.problem == nil)
    }

    /// The menu asked for the password because of this, and the new helper may not mind what the old one did.
    @Test func whatTheOldBlockerRefusedIsOverWithANewOne() async {
        let w = await World()
        w.blocker.state = .outdated; w.blocker.refuses = true
        await w.agent(.working)
        await w.agent(nil)
        await w.wait(600)
        #expect(w.yawn.status.problem?.contains("can't check") == true)
        w.yawn.recheck()
        await w.wait(600)
        #expect(w.yawn.status.problem?.contains("can't check") == true, "nothing is new")
        w.blocker.state = .ready
        w.yawn.recheck(blockerWorks: true)
        #expect(w.yawn.status.problem == nil)
        // If the new one says no too, it is back.
        await w.agent(.working)
        #expect(w.yawn.status.problem?.contains("can't check") == true)
    }

    /// No answer about it makes the problem go away and come back while an agent works.
    @Test func aProblemDoesNotFlickerWhileTheBlockerIsNeeded() async {
        let w = await World()
        w.blocker.failBlock = true
        await w.agent(.working)
        for _ in 0..<200 {
            await w.wait(1)
            w.yawn.recheck(blockerWorks: true)
            #expect(w.yawn.status.problem != nil)
        }
    }

    @Test func theProblemIsGoneRightAfterThePassword() async {
        let w = await World()
        w.blocker.failBlock = true; w.blocker.state = .notInstalled
        await w.agent(.working)
        await w.wait(40)
        await w.agent(nil)
        w.blocker.failBlock = false; w.blocker.state = .ready
        w.yawn.recheck(blockerWorks: true)
        #expect(w.yawn.status.problem == nil)
    }

    /// The next try by itself would be a minute later, and somebody who just set it up closes the lid before.
    @Test func aNewHelperIsUsedAtOnce() async {
        let w = await World()
        w.blocker.failBlock = true; w.blocker.state = .notInstalled
        await w.agent(.working)
        await w.wait(40)
        #expect(w.yawn.status.decision == .allowSleep(.yawnFailed))
        w.blocker.failBlock = false; w.blocker.state = .ready
        w.yawn.recheck(blockerWorks: true)
        await w.settle()
        #expect(w.blocker.calls.last == .block && w.yawn.status.decision == .hold(.agentsWorking) && w.yawn.status.problem == nil)
    }

    /// The menu says "in about 15 seconds".
    @Test func aReleaseThatWorksLaterEndsItsProblem() async {
        let w = await World()
        await w.agent(.working)
        w.blocker.failRelease = true
        await w.agent(nil)
        await w.wait(200)
        #expect(w.yawn.status.problem?.contains("15 seconds") == true, "nobody confirmed it")
        w.blocker.failRelease = false
        await w.wait(61)
        #expect(w.yawn.status.problem == nil && w.clock.waiting == 0 && w.blocker.count(.sleep) == 0)
    }

    @Test(arguments: [true, false]) func aMacThatStayedAwakeIsOldNewsOnceItSlept(lidClosed: Bool) async {
        let w = await World()
        await w.workWithLidClosed()
        w.blocker.ignoresSleep = true
        await w.agent(nil)
        await w.wait(45)
        await w.lid(closed: false)
        await w.wait(600)
        #expect(w.yawn.status.problem?.contains("stayed awake") == true, "it is still the last thing that happened")
        if lidClosed { await w.lid(closed: true) }
        w.clock.nap(8 * 3600)
        if lidClosed { await w.lid(closed: false) } else { w.change { $0.screenOnSince = w.clock.now }; await w.settle() }
        #expect(w.yawn.status.problem == nil)
    }

    /// Someone opens the lid after the problem was over, and after a try to hold and to release both failed.
    @Test func nothingIsAskedWithTheLidClosed() async {
        let w = await World()
        w.blocker.failBlock = true; w.blocker.failRelease = true
        await w.workWithLidClosed()
        await w.wait(60)
        await w.agent(nil)
        await w.wait(120)
        w.blocker.failBlock = false; w.blocker.failRelease = false
        let looks = w.blocker.looks.count
        await w.wait(600)
        #expect(w.blocker.looks.count == looks)
        await w.lid(closed: false)
        await w.wait(12)
        #expect(w.yawn.status.problem == nil)
    }

    @Test func aBrokenBlockerIsNotAskedTooOften() async {
        let w = await World()
        w.blocker.failBlock = true; w.blocker.failRelease = true
        await w.agent(.working)
        await w.wait(600)
        #expect(w.blocker.count(.block) < 75 && w.blocker.count(.release) < 75, "\(w.blocker.calls.count)")
        await w.agent(nil)
        w.blocker.calls = []; w.blocker.state = .unavailable("no answer")
        await w.wait(600)
        #expect(w.blocker.count(.block) == 0 && w.blocker.count(.release) < 20)
    }

    @Test func closingTheLidTriesAgainAtOnce() async {
        let w = await World()
        w.blocker.refuses = true
        await w.agent(.working)
        w.blocker.refuses = false
        await w.lid(closed: true)
        #expect(w.blocker.calls.last == .block)
    }

    @Test func losingTheSensorsLetsGo() async {
        let w = await World()
        await w.agent(.working)
        w.sensors.input.finish()
        await w.settle()
        #expect(w.blocker.calls.last == .release && w.yawn.status.problem?.contains("battery") == true)
    }

    @Test func losingTheAgentsLetsGo() async {
        let w = await World()
        await w.workWithLidClosed()
        w.agents.input.finish()
        await w.settle(); await w.wait(5)
        #expect(w.blocker.calls.last == .sleep && w.yawn.status.problem?.contains("agents") == true)
    }

    // MARK: - Quitting and remembering

    @Test func quitWhileHolding() async {
        let w = await World()
        await w.agent(.working)
        #expect(await w.yawn.stop())
        #expect(w.blocker.calls.last == .release && w.clock.waiting == 0)

        let closed = await World()
        await closed.workWithLidClosed()
        await closed.yawn.stop()
        #expect(closed.blocker.calls.suffix(2) == [.release, .sleep] && closed.clock.waiting == 0)
        await closed.pressWake()
        #expect(closed.blocker.calls.last == .sleep)
    }

    @Test func quitSaysIfSleepIsNotConfirmed() async {
        let w = await World()
        await w.agent(.working)
        w.blocker.failRelease = true
        let quit = Task { await w.yawn.stop() }
        await w.wait(5)
        #expect(await quit.value == false)
        #expect(w.blocker.count(.release) == 3)
    }

    @Test func quitDuringARenewal() async {
        let w = await World()
        await w.agent(.working)
        var quit: Task<Void, Never>?
        w.blocker.during[.block] = { quit = Task { await w.yawn.stop() }; await w.settle(50) }
        await w.wait(8)
        await quit?.value
        #expect(w.blocker.calls.suffix(2) == [.block, .release])
    }

    @Test func turningYawnOffLetsGo() async {
        let w = await World()
        await w.agent(.working)
        w.yawn.settings.enabled = false
        await w.settle()
        #expect(w.blocker.calls.last == .release && w.yawn.status.decision == .allowSleep(.turnedOff))
    }

    @Test func withoutTheAgentsSwitchNothingTalksAboutThem() async {
        let w = await World()
        w.yawn.settings.enabled = false
        w.yawn.settings.tapMinutes = 20
        w.change { $0.onBattery = true }
        w.phone.input.yield(.connected(true))
        await w.workWithLidClosed()
        await w.pressWake()
        w.phone.input.yield(.connected(false))
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.phoneInUse))
        await w.wait(20)
        #expect(w.yawn.status.decision == .allowSleep(.turnedOff) && w.blocker.count(.sleep) == 1)
    }

    @Test func quitWhileTheMacShutsDownDoesNotAskForSleep() async {
        let w = await World()
        await w.workWithLidClosed()
        #expect(await w.yawn.stop(macIsShuttingDown: true))
        #expect(w.blocker.calls.last == .release)
    }

    @Test(arguments: [
        #"{"settings":{"enabled":false,"batteryFloor":35}}"#,                                          // an older version
        #"{"settings":{"enabled":false,"batteryFloor":35,"heatLimit":"?","graceMinutes":-5},"lastSleep":"timeLimit"}"#,      // a reason that is gone
        #"{"settings":{"batteryFloor":35,"enabled":false,"maxLidClo"#,                                 // cut off
        #"{"settings":{"batteryFloor":35,"enabled":fa"#,
    ]) func aDamagedFileKeepsWhatItCan(text: String) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        let w = await World(file: file)
        var expected = YawnSettings()
        expected.enabled = false; expected.batteryFloor = 35
        if !text.hasSuffix("}") {   // they may have been off, and the heat may have been "Hot"
            (expected.countsThisMac, expected.wakesFromPhone, expected.popsUp, expected.stopsAtHot) = (false, false, false, true)
        }
        #expect(YawnSettings().popsUp && YawnSettings().wakesFromPhone && YawnSettings().countsThisMac, "on unless turned off")
        #expect(w.yawn.settings == expected)
    }

    /// The disk was full, and then somebody made space. Nobody changes a setting just to see whether that helped.
    @Test func whatCouldNotBeSavedIsSavedLater() async throws {
        let w = await World(), folder = w.file.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)        // so no file can be made in it
        w.yawn.settings.batteryFloor = 35
        await w.agent(.working)
        await w.wait(60)
        #expect(w.yawn.status.problem == "Yawn couldn't save your settings.", "it lasts")
        try FileManager.default.removeItem(at: folder)
        await w.wait(60)
        #expect(w.yawn.status.problem == nil)
        #expect(await World(file: w.file).yawn.settings.batteryFloor == 35)
        // And with nothing to do.
        await w.agent(nil)
        try? FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        w.yawn.settings.batteryFloor = 20
        #expect(w.yawn.status.problem != nil)
        try FileManager.default.removeItem(at: folder)
        await w.hours(0.2)
        #expect(w.yawn.status.problem == nil)
        #expect(await World(file: w.file).yawn.settings.batteryFloor == 20)
    }

    /// Wherever the file is cut off, or one of its bytes got lost, nothing is on that was off, and "Hot" stays "Hot".
    @Test(arguments: [nil, 0, 0xFF] as [UInt8?]) func aDamagedFileTurnsNothingOn(byte: UInt8?) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())"), file = folder.appending(path: "state.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        func open() -> Coordinator { Coordinator(agents: FakeAgents(), phone: FakePhone(), sensors: FakeSensors(), blocker: FakeBlocker(), clock: FakeClock(), file: file) }
        let first = open()
        first.settings.enabled = false; first.settings.wakesFromPhone = false; first.settings.popsUp = false; first.settings.countsThisMac = false
        first.settings.heatLimit = .serious
        first.stepsThatWorked = ["claude"]; first.setupWasFinished = true
        let whole = try Data(contentsOf: file)
        #expect(open().settings == first.settings && whole.count > 200)
        for i in whole.indices {
            var data = whole
            if let byte { data[i] = byte } else { data = data.prefix(i) }
            try data.write(to: file)
            let settings = open().settings
            #expect(!settings.enabled && !settings.wakesFromPhone && !settings.popsUp && !settings.countsThisMac && settings.heatLimit == .serious, "\(String(decoding: data, as: UTF8.self))")
        }
    }

    /// The switch had another name before.
    @Test func whatWasTurnedOffUnderItsOldNameStaysOff() async throws {
        func counts(_ settings: String) throws -> Bool { try JSONDecoder().decode(YawnSettings.self, from: Data("{\(settings)}".utf8)).countsThisMac }
        #expect(try !counts(#""sharesModel":false"#) && !counts(#""sharesModel":"?""#) && counts(#""sharesModel":true"#))
        #expect(try counts(#""sharesModel":false,"countsThisMac":true"#), "turned on again since")
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"settings":{"sharesModel":false}}"#.utf8).write(to: file)
        await World(file: file).yawn.settings.popsUp = false
        #expect(try String(contentsOf: file, encoding: .utf8).contains(#""countsThisMac":false"#))
        #expect(await !World(file: file).yawn.settings.countsThisMac, "also after it was saved again")
    }

    /// Also after an update from a version without the setting, or if a later version offers more.
    @Test func theThemeIsKeptAndFollowsMacOSUntilSomebodyChooses() async throws {
        for saved in ["", #""theme":"sepia""#, #""theme":1"#] {
            #expect(try JSONDecoder().decode(YawnSettings.self, from: Data("{\(saved)}".utf8)).theme == .system, "\(saved)")
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        for theme in [Theme.dark, .light, .system] {
            await World(file: file).yawn.settings.theme = theme
            #expect(await World(file: file).yawn.settings.theme == theme)
        }
    }

    /// Never sends anything against someone's wish.
    @Test func aBrokenSwitchCountsAsOff() throws {
        for value in ["null", "1", #""on""#] {
            let settings = try JSONDecoder().decode(YawnSettings.self, from: Data(#"{"countsThisMac":\#(value),"wakesFromPhone":\#(value),"popsUp":\#(value)}"#.utf8))
            #expect(!settings.countsThisMac && !settings.wakesFromPhone && !settings.popsUp)
        }
    }

    @Test(arguments: [true, false]) func aSleepWithoutYawnMakesTheReasonOldNews(restarts: Bool) async {
        let w = await World()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.workWithLidClosed()
        w.clock.nap(3600)
        await w.lid(closed: false)
        await w.agent(nil)
        #expect(w.yawn.status.lastSleep == .batteryFloor)
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        #expect(again.yawn.status.lastSleep == .batteryFloor, "only Yawn was opened again")
        await again.yawn.stop()
        if !restarts { w.clock.nap(3600) }
        let later = await World(file: w.file, clock: restarts ? FakeClock() : w.clock)
        #expect(later.yawn.status.lastSleep == nil)
        withExtendedLifetime((w, again)) {}
    }

    @Test func settingsAndLastSleepSurviveARestart() async {
        let w = await World()
        w.yawn.settings.batteryFloor = 35
        await w.lid(closed: true)
        let again = await World(file: w.file)
        #expect(again.yawn.settings.batteryFloor == 35 && again.yawn.status.lastSleep == .agentsDone)
        withExtendedLifetime(w) {}
    }
}

// MARK: - Claude Code goes on later by itself

private extension World {
    var holds: Bool { if case .hold = yawn.status.decision { true } else { false } }
}

@MainActor struct PlannedRunCoordinatorTests {
    /// Asleep between two runs, with the lid closed.
    private func asleep(_ minutes: Double = 40) async -> World {
        let w = await World()
        await w.workWithLidClosed()
        await w.loop(minutes)
        w.blocker.fallsAsleep = { [clock = w.clock] in clock.nap(60) }
        await w.wait(310)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.decision == .allowSleep(.agentsDone))
        return w
    }
    /// Until macOS wakes the Mac, which takes a moment.
    private func timedWake(_ w: World) async throws {
        w.clock.nap(try #require(w.blocker.wake).timeIntervalSince(w.clock.now) + 1)
        await w.settle()
    }

    @Test func itSleepsAndWakesForEachRun() async throws {
        let w = await asleep()
        let order = w.blocker.log.filter { ["wake", "release", "sleep"].contains($0) }
        #expect(order.suffix(2) == ["release", "sleep"] && order.contains("wake"), "the wake is set before the Mac may sleep")
        for minutes: Double in [60, 10_000, 45] {
            w.blocker.calls = []
            try await timedWake(w)
            #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.calls.first == .block)
            await w.wait(61)
            #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.count(.sleep) == 0)
            await w.loop(state: .working)
            #expect(w.yawn.status.decision == .hold(.agentsWorking))
            await w.wait(60)
            let run = w.clock.now + minutes * 60
            await w.loop(minutes)
            await w.wait(310)
            #expect(w.blocker.count(.sleep) == 1 && w.blocker.wake == run - 60)
        }
    }

    /// On the charger a planned wake turns the screen on for half a minute, also under the closed lid. Nobody is at the Mac then.
    @Test func theScreenUnderTheClosedLidIsNobodyAtTheMac() async throws {
        let w = await asleep()
        w.blocker.calls = []
        w.clock.nap(try #require(w.blocker.wake).timeIntervalSince(w.clock.now) + 1)
        w.change { $0.screenOnSince = w.clock.now }
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.calls.first == .block)
        await w.wait(61)
        await w.loop(state: .working)
        await w.wait(60)
        await w.loop()
        await w.wait(310)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.blocker.count(.sleep) == 1)
    }

    /// macOS wakes a sleeping Mac by itself now and then, for less than a minute. Nothing else tells Yawn of it.
    @Test func aShortWakeOfMacOSJustBeforeARunDoesNotLoseIt() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.loop(40)
        w.blocker.fallsAsleep = {}      // it takes a moment
        await w.wait(310)
        #expect(w.blocker.count(.sleep) == 1 && !w.holds)
        w.clock.nap(1800)
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.plannedRun))
        #expect(w.blocker.calls.last == .block, "not only the menu says so")
        w.blocker.calls = []
        await w.wait(300)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.count(.sleep) == 0)
    }

    /// The user sends a prompt and closes the lid at once. macOS is already falling asleep when the hold begins. At its next short
    /// wake the agent goes on, and Yawn must not take that sleep for one that the user chose.
    @Test(arguments: [true, false]) func aLidClosedRightAfterThePromptIsNoChosenSleep(newsComesBeforeTheSleep: Bool) async {
        let w = await World()
        w.lidReally(closed: true)
        await w.agent(.working)
        if newsComesBeforeTheSleep { await w.lid(closed: true) }
        w.clock.nap(900)
        await w.settle()
        if !newsComesBeforeTheSleep { await w.lid(closed: true) }
        await w.wait(60)
        #expect(w.yawn.status.decision == .hold(.agentsWorking) && w.blocker.calls.last == .block && w.blocker.count(.sleep) == 0)
    }

    /// Later the hold is sure to work, so a sleep in the middle of it still counts as chosen.
    @Test func aLidClosedLaterDoesNotUndoAChosenSleep() async {
        let w = await World()
        await w.agent(.working)
        await w.wait(6)
        await w.lid(closed: true)
        w.clock.nap(900)
        await w.settle()
        #expect(w.yawn.status.decision == .allowSleep(.choseSleep))
    }

    /// Such a short wake may be over right when Yawn begins to hold the Mac. Nobody chose that sleep, so the run still counts.
    @Test(arguments: [true, false]) func aHoldThatCameTooLateDoesNotLoseTheRun(wakesAgainBefore: Bool) async throws {
        let w = await asleep()
        let date = try #require(w.blocker.wake)
        w.clock.nap(date.timeIntervalSince(w.clock.now) - 400)      // 460 s before the run
        w.blocker.during[.block] = { [clock = w.clock] in clock.nap(100) }
        w.agents.input.yield([AgentSession(id: "loop", agent: .claude, state: .waitingForUser, since: w.clock.now - 1700, runs: [date + 60])])
        await w.settle()
        #expect(w.blocker.count(.block) > 0)
        if wakesAgainBefore { w.clock.nap(100); w.change { $0.batteryPercent -= 1 }; await w.settle() }
        w.clock.nap(date.timeIntervalSince(w.clock.now) + 1)
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.plannedRun))
        let sleeps = w.blocker.count(.sleep)
        await w.wait(61)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.count(.sleep) == sleeps)
    }

    /// A Mac left open falls asleep by itself, and macOS wakes it for a moment with the screen off.
    @Test func aHoldThatCameTooLateForAnOpenMacDoesNotLoseTheRunEither() async {
        let w = await World()
        w.change { $0.screenOnSince = w.clock.now }
        await w.loop(40)
        await w.wait(310)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
        w.clock.nap(1600)       // 490 s before the run
        w.blocker.during[.block] = { [clock = w.clock] in clock.nap(100) }
        w.change { $0.batteryPercent -= 1 }
        await w.settle()
        #expect(w.blocker.wake != nil && w.yawn.status.decision == .hold(.plannedRun))
        await w.wait(300)
        #expect(w.yawn.status.decision == .hold(.plannedRun))
    }

    /// The planned wake failed or was over too soon, and macOS only woke the Mac by itself much later. Claude Code goes on then.
    @Test func aRunThatTheMacSleptThroughStillCounts() async throws {
        let w = await asleep()
        let wake = try #require(w.blocker.wake)
        w.blocker.calls = []
        w.clock.nap(wake.timeIntervalSince(w.clock.now) + 900)      // 14 minutes after the run
        await w.settle()
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.blocker.calls.last == .block && w.blocker.count(.sleep) == 0)
        await w.wait(400)
        #expect(w.yawn.status.decision == .hold(.plannedRun))
        await w.wait(60)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.blocker.count(.sleep) == 1)
        w.clock.nap(900)
        w.change { $0.batteryPercent -= 1 }
        await w.settle()
        #expect(!w.holds, "it waits only once for a run that never comes")
    }

    @Test func itStaysAwakeIfTheNextRunIsNear() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.loop(14)
        await w.wait(14 * 60)
        #expect(w.blocker.count(.sleep) == 0 && w.yawn.status.decision == .hold(.plannedRun))
    }

    /// Claude Code continues by itself, so the user doesn't have to reply, and the menu must not ask for it.
    @Test(arguments: [5.0, 9]) func aLoopThatContinuesSoonWaitsForNobody(minutes: Double) async {
        let w = await World()
        await w.agent(.working)
        let run = w.clock.now + minutes * 60
        await w.loop(minutes)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.yawn.status.nextRun == run && w.yawn.status.wait == 5)
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.yawn.status.nextRun == run)
        await w.wait(20)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.yawn.status.nextRun == run && w.yawn.status.wait == nil)
    }

    /// The Mac may sleep before a run that is further away, so until then the usual wait goes on.
    @Test func aLoopThatContinuesMuchLaterStillWaitsForTheUser() async {
        let w = await World()
        await w.loop(40)
        #expect(w.yawn.status.decision == .hold(.waitingForYou) && w.yawn.status.wait == 5)
    }

    @Test func anotherAgentThatWaitsForTheUserComesBeforeTheLoop() async {
        let w = await World()
        let now = w.clock.now
        let loop = AgentSession(id: "loop", agent: .claude, state: .waitingForUser, since: now, runs: [now + 300])
        func shown(_ sessions: AgentSession...) async -> Decision {
            w.agents.input.yield(sessions)
            await w.settle()
            return w.yawn.status.decision
        }
        #expect(await shown(loop, .init(id: "b", agent: .codex, state: .waitingForUser, since: now)) == .hold(.waitingForYou))
        #expect(await shown(loop, .init(id: "b", agent: .codex, state: .waitingForUser, since: now - 400)) == .hold(.plannedRun))
        #expect(await shown(loop, .init(id: "b", agent: .codex, state: .waitingForUser, since: now, hasEnded: true)) == .hold(.plannedRun))
        var asks = loop
        asks.question = AgentQuestion(session: "loop", agent: .claude, asked: w.clock.steady)
        #expect(await shown(asks) == .hold(.waitingForYou), "it can't continue before the user has answered")
    }

    @Test func aRunThatNeverComesWakesTheMacOnce() async throws {
        let w = await asleep()
        try await timedWake(w)
        w.blocker.calls = []
        await w.wait(470)
        #expect(w.yawn.status.decision == .hold(.plannedRun), "the Claude app may continue almost 6 minutes after the wake")
        await w.wait(120)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.decision == .allowSleep(.agentsDone))
        #expect(w.blocker.wake.map { $0 < w.clock.now } ?? true, "and no wake is left")
        await w.hours(5)
        #expect(w.blocker.count(.sleep) == 1 && w.blocker.count(.block) > 0 && w.yawn.status.decision == .allowSleep(.agentsDone))
    }

    /// The loop was cancelled, the chat closed, or Claude Code quit.
    @Test func withoutTheRunThereIsNoWake() async {
        for gone in [true, false] {
            let w = await asleep()
            #expect(w.blocker.wake != nil)
            if gone { await w.agent(nil) } else { await w.agent(.waitingForUser) }
            await w.wait(301)
            #expect(w.blocker.wakes.last == .some(nil))
        }
    }

    /// Claude Code plans no more than days ahead. A file with nonsense must not end Yawn, which would open and end again.
    @Test(arguments: [1e300, 12_960.0]) func aTimeFarAwayIsNoPlan(minutes: Double) async {
        let w = await asleep(minutes)
        #expect(w.blocker.wakes.allSatisfy { $0 == nil } && w.yawn.status.nextRun == nil)
    }

    @Test func turnedOffMeansNoWake() async {
        let w = await asleep()
        w.yawn.settings.enabled = false
        await w.settle()
        #expect(w.blocker.wakes.last == .some(nil))
        w.yawn.settings.enabled = true
        await w.settle()
        #expect(w.blocker.wake != nil)
    }

    @Test func aWakeThatCouldNotBeClearedIsClearedLater() async {
        let w = await asleep()
        w.blocker.failWake = true
        await w.agent(nil)
        w.blocker.failWake = false
        let tries = w.blocker.wakes.count
        await w.wait(61)
        w.change { $0.batteryPercent -= 1 }
        await w.settle()
        #expect(w.blocker.wakes.count == tries + 1 && w.blocker.wakes.last == .some(nil))
    }

    @Test func quittingClearsTheWake() async {
        let w = await asleep()
        _ = await w.yawn.stop()
        #expect(w.blocker.wakes.last == .some(nil))
    }

    @Test(arguments: [false, true]) func lowBatteryAndHeatMeanNoWake(heat: Bool) async {
        let w = await asleep()
        w.change { if heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } }
        await w.settle()
        #expect(w.blocker.wakes.last == .some(nil))
    }

    /// They changed while the Mac slept.
    @Test(arguments: [false, true]) func atTheWakeTheySendItBackToSleep(heat: Bool) async throws {
        let w = await asleep()
        w.blocker.calls = []
        let date = try #require(w.blocker.wake)
        w.change { if heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } }
        w.clock.nap(date.timeIntervalSince(w.clock.now))
        await w.settle()
        await w.wait(5)
        #expect(!w.holds && w.blocker.count(.sleep) == 1)
        await w.wait(60)
        #expect(w.blocker.wakes.last == .some(nil) || w.blocker.wake == date)
    }

    @Test func withTheLidOpenNothingIsPutToSleep() async throws {
        let w = await World()
        await w.loop(40)
        await w.wait(310)
        #expect(w.blocker.wake != nil && w.blocker.count(.sleep) == 0)
        try await timedWake(w)
        #expect(w.yawn.status.decision == .hold(.plannedRun))
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.wait(60)
        #expect(!w.holds && w.blocker.count(.sleep) == 0)
    }

    /// A closed Mac that stopped at a limit doesn't go on by itself, so waking it for each run would be for nothing.
    @Test(arguments: [true, false]) func afterALimitAClosedMacIsNotWokenUntilItMayStayAwake(heat: Bool) async {
        let w = await asleep()
        #expect(w.blocker.wake != nil)
        w.change { if heat { $0.heat = .critical } else { $0.onBattery = true; $0.batteryPercent = 15 } }
        await w.settle()
        w.change { if heat { $0.heat = .normal } else { $0.batteryPercent = 25 } }
        await w.wait(61)
        #expect(w.blocker.wakes.last == .some(nil) && w.yawn.status.nextRun == nil)
        if heat { await w.lid(closed: false) } else { w.change { $0.onBattery = false } }
        await w.wait(61)
        #expect(w.blocker.wake != nil && w.yawn.status.nextRun != nil)
    }

    /// An old helper, or macOS said no.
    @Test func ifNoWakeCanBeSetTheMacSleepsAsUsual() async {
        let w = await World()
        w.blocker.failWake = true
        await w.workWithLidClosed()
        await w.loop(40)
        await w.wait(310)
        #expect(w.blocker.count(.sleep) == 1 && w.yawn.status.problem == nil)
        var tries = w.blocker.wakes.count
        for _ in 0..<20 { w.change { $0.batteryPercent -= 1 }; await w.settle(40) }
        #expect(w.blocker.wakes.count - tries <= 1)
        tries = w.blocker.wakes.count
        await w.wait(300)
        #expect((1...6).contains(w.blocker.wakes.count - tries), "about once a minute, not in circles")
    }

    @Test func theEarliestCountsAndTheOthersStay() async throws {
        let w = await World()
        await w.workWithLidClosed()
        let start = w.clock.now
        await w.loop(90, 40, 40, 200)       // two at the same moment
        w.blocker.fallsAsleep = { [clock = w.clock] in clock.nap(60) }
        await w.wait(310)
        for minutes in [40.0, 90, 200] {
            #expect(w.blocker.wake == start + minutes * 60 - 60)
            try await timedWake(w)
            #expect(w.yawn.status.decision == .hold(.plannedRun))
            await w.wait(540)       // it never comes
            #expect(!w.holds)
        }
    }

    @Test func aPressWhileTheWakeIsClearedKeepsTheHold() async {
        let w = await World()
        await w.lid(closed: true)
        await w.loop(40, state: .working)
        w.blocker.calls = []
        w.blocker.during[.wake] = { await w.pressWake(turns: 100) }
        w.yawn.settings.enabled = false
        await w.settle()
        #expect(w.blocker.wakes.last == .some(nil) && w.holds && w.blocker.count(.release) == 0)
    }

    /// Claude Code compares its times with the clock too.
    @Test func aCorrectedClockBringsItCloser() async {
        let w = await asleep()
        let before = w.blocker.wake
        w.clock.correct(600)
        await w.wait(61)
        #expect(!w.holds && w.blocker.wake == before)
        w.clock.correct(1200)
        await w.wait(61)
        #expect(w.yawn.status.decision == .hold(.plannedRun))
    }

    @Test func theMenuKnowsWhenOnlyIfTheMacWillBeAwake() async throws {
        let w = await asleep()
        #expect(w.yawn.status.nextRun == w.blocker.wake.map { $0 + 60 })
        try await timedWake(w)
        #expect(w.yawn.status.decision == .hold(.plannedRun) && w.yawn.status.nextRun == w.clock.now + 59)
        await w.loop(40, state: .working)
        #expect(w.yawn.status.nextRun == nil)
        w.blocker.failWake = true
        await w.loop(60)
        await w.wait(310)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.yawn.status.nextRun == nil)
    }

    @Test func theUserCanLetItSleepUntilSomethingElseIsPlanned() async throws {
        let w = await asleep()
        w.yawn.skipPlannedRuns()
        await w.settle()
        #expect(w.blocker.wakes.last == .some(nil) && w.yawn.status.nextRun == nil)
        w.clock.correct(500)
        await w.wait(120)
        #expect(w.blocker.wakes.last == .some(nil))
        // Another turn, for example because the user wrote something.
        await w.loop(40)
        await w.wait(310)
        #expect(w.blocker.wake != nil && w.yawn.status.nextRun != nil)
        try await timedWake(w)
        #expect(w.holds)
        w.blocker.calls = []
        w.yawn.skipPlannedRuns()
        await w.settle(); await w.wait(5)
        #expect(!w.holds && w.blocker.calls.suffix(2) == [.release, .sleep])
    }

    /// An update may open Yawn again a minute after the click, and Claude Code still has the same plan.
    @Test func whatTheUserSkippedStaysSkippedAfterAnUpdate() async {
        let w = await World()
        await w.loop(40)
        w.yawn.skipPlannedRuns()
        await w.settle()
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        await again.loop(40)
        await again.wait(310)
        #expect(again.yawn.status.nextRun == nil && again.blocker.wake == nil)
        await again.loop(50)
        await again.wait(310)
        #expect(again.yawn.status.nextRun != nil && again.blocker.wake != nil, "something new was planned")
    }

    /// Two chats wait for the same usage limit, and the second one begins to wait after the click.
    @Test func skippingOneChatsRunKeepsAnotherChatsRunAtTheSameTime() async {
        let w = await World(), run = w.clock.now + 2400
        await w.chats("one", goOnAt: run)
        await w.wait(310)
        #expect(w.yawn.status.nextRun != nil)
        w.yawn.skipPlannedRuns()
        await w.settle()
        #expect(w.yawn.status.nextRun == nil && w.blocker.wake == nil)
        await w.chats("one", "two", goOnAt: run)
        await w.wait(310)
        #expect(w.yawn.status.nextRun != nil && w.blocker.wake != nil)
        w.yawn.skipPlannedRuns()
        await w.settle()
        #expect(w.yawn.status.nextRun == nil && w.blocker.wake == nil, "now both")
        await w.yawn.stop()
        let again = await World(file: w.file, clock: w.clock)
        await again.chats("one", "two", goOnAt: run)
        await again.wait(310)
        #expect(again.yawn.status.nextRun == nil && again.blocker.wake == nil, "saved")
    }

    /// Yawn 0.2.0 saved only the time.
    @Test func whatTheUserSkippedInAnOlderVersionStaysSkipped() async throws {
        let first = await World(), run = first.clock.now + 2400
        await first.yawn.stop()
        try FileManager.default.createDirectory(at: first.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"settings":{"enabled":true},"heardFromPhone":true,"skipped":[\#(run.timeIntervalSinceReferenceDate)]}"#.utf8).write(to: first.file)
        let w = await World(file: first.file, clock: first.clock)
        #expect(w.yawn.heardFromPhone)
        for (date, isSkipped) in [(run, true), (run + 60, false)] {
            await w.chats("one", goOnAt: date)
            await w.wait(310)
            #expect((w.yawn.status.nextRun == nil) == isSkipped && (w.blocker.wake == nil) == isSkipped)
        }
    }

    /// With a display connected people work with the lid closed.
    @Test func aMacThatWasAwakeAnywayIsNotPutToSleep() async throws {
        let w = await World()
        await w.loop(40)
        await w.wait(310)
        await w.lid(closed: true)
        await w.wait(60)
        #expect(!w.holds && w.blocker.count(.sleep) == 0)
        let date = try #require(w.blocker.wake)
        w.change { $0.heat = .critical }
        w.clock.jump(date.timeIntervalSince(w.clock.now))
        await w.settle()
        await w.wait(5)
        #expect(!w.holds && w.blocker.count(.sleep) == 0)
    }

    @Test func nothingPlannedNeverAsksForAWake() async {
        let w = await World()
        await w.workWithLidClosed()
        await w.agent(nil)
        _ = await w.yawn.stop()
        #expect(w.blocker.wakes.isEmpty)
    }
}

// MARK: - Agents in the cloud

/// They may wake the Mac and nothing else.
@MainActor struct AgentWakeTests {
    private func agent(_ id: String = "one", _ platform: WakePlatform = .claude, wakes: [Date] = []) -> WakeAgent {
        WakeAgent(id: id, platform: platform, added: .distantPast, wakes: wakes)
    }
    private func world(phone: Bool = true, closed: Bool = true) async -> World {
        let w = await World()
        w.yawn.settings.wakesFromPhone = phone
        w.yawn.hasWakeAgents = true
        if closed { await w.lid(closed: true); await w.wait(60) }
        return w
    }
    private func wake(_ w: World, _ agent: WakeAgent, at date: Date? = nil) async -> Bool? {
        let event = PhoneEvent.agentWake(date ?? w.clock.now, agent)
        w.phone.input.yield(event)
        let reply = await w.phone.ask?(event)
        await w.settle()
        return reply?.awake
    }

    @Test(arguments: [true, false]) func keepsTheMacAwakeForFifteenMinutes(phone: Bool) async {
        let w = await world(phone: phone)
        #expect(await wake(w, agent()) == true)
        #expect(w.yawn.status.decision == .hold(.agentWoke) && w.yawn.status.agentWake == AgentWake(platform: .claude, at: w.clock.now))
        await w.wait(14 * 60)
        #expect(w.yawn.status.decision == .hold(.agentWoke) && w.blocker.count(.sleep) == 0)
        await w.wait(90)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.yawn.status.agentWake == nil && w.blocker.count(.sleep) == 1)
    }

    /// The same call once more isn't a new wake, but another one starts the time again.
    @Test func onlyANewWakeStartsTheTimeAgain() async {
        let w = await world(), first = w.clock.now
        _ = await wake(w, agent())
        await w.wait(50)
        #expect(await wake(w, agent(), at: first) == true && w.yawn.status.agentWake?.at == first)
        await w.wait(600)
        #expect(await wake(w, agent("two", .chatgpt)) == true)
        #expect(w.yawn.status.agentWake?.platform == .chatgpt)
        await w.wait(600)
        #expect(w.yawn.status.decision == .hold(.agentWoke))
        await w.wait(330)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
    }

    /// Yawn's link asks with the old date whether the Mac is still held awake. If the user has put it to sleep since, only a new wake counts.
    @Test func anOldWakeDoesNotHoldAMacThatWasPutToSleep() async {
        let w = await world(), first = w.clock.now
        #expect(await wake(w, agent()) == true)
        await w.wait(120)
        #expect(await wake(w, agent(), at: first) == true)
        w.clock.nap(60)
        await w.settle()
        #expect(await wake(w, agent(), at: first) == false)
        #expect(await wake(w, agent()) == true && w.yawn.status.decision == .hold(.agentWoke))
        await w.wait(14 * 60)
        #expect(w.yawn.status.decision == .hold(.agentWoke))
    }

    /// A wake that counts during a hold adds its 15 minutes at the end, and never more than that.
    @Test(arguments: [0.0, 86_400]) func aWakeDuringAHoldAddsItsMinutesAtTheEnd(tooMuch: Double) async {
        let w = await world(), first = w.clock.now
        for i in 0..<4 {
            if i > 0 { await w.wait(300) }
            #expect(await wake(w, WakeAgent(id: "one", platform: .claude, added: .distantPast, wakes: [w.clock.now], until: first + Double(i + 1) * 900 + (i > 0 ? tooMuch : 0))) == true)
        }
        await w.wait(3600 - 900 - 60)
        #expect(w.yawn.status.decision == .hold(.agentWoke) && w.blocker.count(.sleep) == 0)
        await w.wait(150)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.blocker.count(.sleep) == 1)
    }

    /// The user put the Mac to sleep while more than 15 minutes were left. The next wake begins anew.
    @Test func whatWasLeftIsGoneAfterSleep() async {
        let w = await world(), first = w.clock.now
        func one(until end: Date) -> WakeAgent { WakeAgent(id: "one", platform: .claude, added: .distantPast, wakes: [w.clock.now], until: end) }
        _ = await wake(w, one(until: first + 900))
        await w.wait(300)
        _ = await wake(w, one(until: first + 1800))
        w.clock.nap(60)
        await w.settle()
        #expect(await wake(w, one(until: w.clock.now + 900)) == true)
        await w.wait(14 * 60)
        #expect(w.yawn.status.decision == .hold(.agentWoke))
        await w.wait(90)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
    }

    @Test func batteryAndHeatComeFirst() async {
        let w = await world()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        #expect(await wake(w, agent()) == false && w.blocker.count(.block) == 0)
        w.change { $0.onBattery = false; $0.heat = .critical }
        await w.settle()
        w.clock.jump(100)
        #expect(await wake(w, agent()) == false && w.blocker.count(.block) == 0)
    }

    /// Such a wake doesn't count, so it must not hold the Mac later either.
    @Test func aWakeThatTheBatteryRefusedNeverHoldsTheMac() async {
        let w = await world(), event = PhoneEvent.agentWake(w.clock.now, agent())
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        w.phone.input.yield(event)
        let reply = await w.phone.ask?(event)
        #expect(reply?.awake == false && reply?.refused == true)
        await w.wait(60)
        w.change { $0.onBattery = false }
        w.phone.input.yield(event)      // late news of it
        await w.settle()
        #expect(w.yawn.status.decision != .hold(.agentWoke))
        let again = await w.phone.ask?(event)
        #expect(again?.awake == false && again?.refused == nil)
        #expect(await wake(w, agent()) == true && w.yawn.status.decision == .hold(.agentWoke))
        // This one was held, so it counts, also if the heat ends it.
        w.change { $0.heat = .critical }
        await w.settle()
        let hot = await w.phone.ask?(.agentWake(w.clock.now, agent()))
        #expect(hot?.awake == false && hot?.refused == nil)
    }

    /// While the Mac slept, it cooled down or was charged. The news of that may come after the wake.
    @Test(arguments: [true, false]) func aLimitThatEndedInSleepDoesNotRefuseTheWake(hot: Bool) async {
        let w = await world()
        await w.agent(.working)
        w.change { $0.onBattery = true; if hot { $0.heat = .critical } else { $0.batteryPercent = 5 } }
        await w.wait(60)
        #expect(w.yawn.status.decision == .allowSleep(hot ? .heat : .batteryFloor) && w.blocker.count(.sleep) == 1)
        await w.agent(nil)
        w.clock.nap(3600)
        let now = MacState(lidClosedSince: w.mac.lidClosedSince, onBattery: true, batteryPercent: 80, heat: .normal)
        w.sensors.fresh.withLock { $0 = now }
        #expect(await wake(w, agent()) == true)
        #expect(w.yawn.status.decision == .hold(.agentWoke))
    }

    /// Setup must not take an agent for the iPhone, and the iPhone must not miss a notice because of one.
    @Test func changesNothingAboutTheIPhone() async throws {
        let w = await world()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        w.yawn.madeWakeMac()
        func saved() throws -> [String: String] {
            let all = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: w.file)) as? [String: Any])
            return all.filter { ["heardFromPhone", "pressed", "opened", "wokenBy", "saysTaps", "awaitsFirstPress", "saidNoStay"].contains($0.key) }.mapValues { "\($0)" }
        }
        let before = try saved()
        #expect(await wake(w, agent()) == false)
        #expect(!w.yawn.heardFromPhone && w.yawn.lastPress == nil && w.yawn.lastAutomation == nil && !w.yawn.lastWasFirst)
        w.change { $0.batteryPercent = 90 }
        await w.settle()
        w.clock.jump(100)
        await w.settle()        // The Mac is asked to sleep after a refused wake. That comes first.
        #expect(await wake(w, agent()) == true)
        #expect(try saved() == before && before["awaitsFirstPress"] == "1" && before["saidNoStay"] == "0")
        // The next tap is still the first one.
        let press = PhoneEvent.wake(w.clock.now, byHand: true)
        let reply = await w.phone.ask?(press)
        #expect(reply?.first == true && reply?.again != true)
    }

    /// And the other way round: a refused agent isn't a notice that the iPhone has had.
    @Test func aRefusedAgentIsNoNoticeForTheIPhone() async {
        let w = await world()
        w.change { $0.onBattery = true; $0.batteryPercent = 15 }
        await w.settle()
        _ = await wake(w, agent())
        let first = await w.phone.ask?(.wake(w.clock.now, byHand: true)), second = await w.phone.ask?(.wake(w.clock.now + 1, byHand: true))
        #expect(first?.awake == false && first?.again != true && second?.again == true)
    }

    @Test func aRemovedAgentLetsTheMacSleep() async {
        let w = await world()
        _ = await wake(w, agent())
        w.yawn.forgetAgentWake("one")
        await w.wait(60)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone) && w.blocker.count(.sleep) == 1)
        // News from before that comes too late.
        #expect(await wake(w, agent()) == false)
    }

    /// The connection is only there for the agents, so the iPhone's requests don't count.
    @Test func theConnectionStaysWithoutTheIPhone() async {
        let w = await World()
        #expect(w.phone.ask != nil && w.phone.starts == 1)
        w.yawn.hasWakeAgents = true
        w.yawn.settings.wakesFromPhone = false
        await w.settle()
        #expect(w.phone.ask != nil && w.phone.starts == 1)
        await w.pressWake()
        #expect(!w.yawn.heardFromPhone && w.yawn.status.decision == .allowSleep(.agentsDone))
        w.yawn.hasWakeAgents = false
        await w.settle()
        #expect(w.phone.ask == nil)
        #expect(w.yawn.settings.wakesFromPhone == false)
        w.yawn.hasWakeAgents = true
        await w.settle()
        #expect(w.phone.ask != nil && w.phone.starts == 2)
    }

    /// As after the iPhone: nobody can reach the Mac, so it doesn't stay awake for long on battery.
    @Test func endsEarlyWithoutAConnection() async {
        let w = await world()
        w.change { $0.onBattery = true; $0.batteryPercent = 90 }
        w.phone.input.yield(.connected(true))
        await w.settle()
        _ = await wake(w, agent())
        w.phone.input.yield(.connected(false))
        await w.wait(290)
        #expect(w.yawn.status.decision == .hold(.agentWoke))
        await w.wait(30)
        #expect(w.yawn.status.decision == .allowSleep(.agentsDone))
    }

    @Test func aWakeFromJustBeforeYawnWasOpenedStillCounts() async {
        for (ago, holds) in [(300.0, true), (1000, false), (-300, false)] {
            let w = await World()
            w.yawn.remember([agent(wakes: [w.clock.now - 5000, w.clock.now - ago])])
            w.yawn.hasWakeAgents = true
            await w.lid(closed: true)
            #expect((w.yawn.status.decision == .hold(.agentWoke)) == holds, "\(ago)")
        }
    }

    /// Without agents, state.json is what it was.
    @Test func nothingIsSavedForPeopleWithoutAgents() async throws {
        let w = await World()
        await w.pressWake()
        #expect(try !String(contentsOf: w.file, encoding: .utf8).lowercased().contains("agents\""))
        w.yawn.keysAreForAgents = true
        #expect(try String(contentsOf: w.file, encoding: .utf8).contains("keysAreForAgents"))
        let again = await World(file: w.file)
        #expect(again.yawn.keysAreForAgents)
        #expect(again.yawn.opens(.claude) && !again.yawn.opens(.claude) && again.yawn.opens(.chatgpt))
        let third = await World(file: w.file)
        #expect(!third.yawn.opens(.claude) && !third.yawn.opens(.chatgpt) && third.yawn.opens(.grok))
        again.yawn.deletedPhoneKeys()
        #expect(!again.yawn.keysAreForAgents)
    }

    /// Whoever doesn't connect an agent again within a week doesn't want it back.
    @Test func remembersForAWeekWhoLostTheKey() async throws {
        let w = await World()
        #expect(w.yawn.lostAgents.isEmpty)
        w.yawn.newKeysEnded([.grok, .claude])
        #expect(w.yawn.lostAgents == [.claude, .grok], "always in the same order")
        w.clock.jump(3 * 86_400)
        w.yawn.newKeysEnded([.chatgpt, .claude])
        w.yawn.areConnected([.claude])
        #expect(w.yawn.lostAgents == [.chatgpt, .grok])
        w.clock.jump(4 * 86_400 - 60)
        let again = await World(file: w.file, clock: w.clock)
        #expect(again.yawn.lostAgents == [.chatgpt, .grok])
        w.clock.jump(60)
        #expect(again.yawn.lostAgents == [.chatgpt])
        again.yawn.areConnected([.chatgpt])
        again.yawn.areConnected([.grok])
        #expect(try again.yawn.lostAgents.isEmpty && !String(contentsOf: w.file, encoding: .utf8).contains("lostAgents"))
    }

    /// The file of an earlier Yawn, and one with something that this Yawn can't read.
    @Test(arguments: ["", #","lostAgents":["somebody",1]"#, #","lostAgents":7"#]) func otherFilesAboutLostAgentsStillCount(more: String) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())/state.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let first = await World()
        first.yawn.settings.batteryFloor = 30
        first.yawn.setupWasFinished = true
        let saved = try String(contentsOf: first.file, encoding: .utf8)
        try Data((saved.dropLast() + more + "}").utf8).write(to: file)
        let w = await World(file: file)
        #expect(w.yawn.lostAgents.isEmpty && w.yawn.settings.batteryFloor == 30 && w.yawn.setupWasFinished)
    }
}
