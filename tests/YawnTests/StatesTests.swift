import Foundation
import os
import Testing
import YawnCore
import YawnPower
@testable import Yawn
@testable import YawnUI

// Goes through what can be true on a pretend Mac, in a mixed order, and compares what Yawn says with it.

private struct NoAnswer: Error {}

/// Time only passes when the test says so.
private final class Time: TimeKeeping, @unchecked Sendable {
    private let lock = NSLock()
    private var running = 5000.0, asleep = 0.0
    private var waits: [UUID: (until: Double, go: CheckedContinuation<Void, any Error>)] = [:]
    var now: Date { Date(timeIntervalSince1970: 1_800_000_000 + steady) }
    var steady: Double { lock.withLock { running } }
    var timeAsleep: Double { lock.withLock { asleep } }

    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { go in
                let isOver = lock.withLock {
                    let isCancelled = Task.isCancelled
                    if !isCancelled { waits[id] = (running + seconds, go) }
                    return isCancelled
                }
                if isOver { go.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { waits.removeValue(forKey: id) }?.go.resume(throwing: CancellationError())
        }
    }

    /// Goes on until the next wait is over, but at most until `end`. True once it's there.
    func pass(until end: Double, asleep sleeps: Bool = false) -> Bool {
        let (due, isThere) = lock.withLock {
            let next = sleeps ? end : max(running, min(end, waits.values.map(\.until).min() ?? end))
            if sleeps { asleep += next - running }
            running = next
            let due = waits.filter { $0.value.until <= running }
            due.keys.forEach { waits[$0] = nil }
            return (due.values.map(\.go), running >= end)
        }
        due.forEach { $0.resume() }
        return isThere
    }
}

private final class Senses: AgentMonitoring, MacSensing, @unchecked Sendable {
    let agents = AsyncStream<[AgentSession]>.makeStream(), mac = AsyncStream<MacState>.makeStream()
    var lidIsClosed = false
    func sessions() -> AsyncStream<[AgentSession]> { agents.stream }
    func states() -> AsyncStream<MacState> { mac.stream }
    func lidIsClosed() async -> Bool { lidIsClosed }
}

private actor Helper: RemovableBlocking {
    enum State { case missing, works, old, silent }
    private(set) var state = State.missing, isHeld = false
    private var isOtherUser = false, isUnsafe = false, isCancelled = false
    var answers: Bool { state == .works || state == .old }
    /// Whether it would keep the Mac awake if it was asked now.
    var mayHold: Bool { answers && !isOtherUser && !isUnsafe }

    func set(_ new: State) { state = new; isHeld = isHeld && mayHold }
    func set(isOtherUser: Bool, isUnsafe: Bool) { self.isOtherUser = isOtherUser; self.isUnsafe = isUnsafe; isHeld = isHeld && mayHold }
    func set(isCancelled: Bool) { self.isCancelled = isCancelled }

    func status() -> BlockerStatus {
        switch state {
        case .missing: .notInstalled
        case .works: .ready
        case .old: .outdated
        case .silent: .unavailable("Pretend silence.")
        }
    }
    func prepare() throws {
        if isCancelled { throw BlockerError.cancelled }
        set(.works)
    }
    func setBlocked(_ blocked: Bool) throws {
        guard answers else { if blocked || state == .silent { throw NoAnswer() } else { return } }
        if blocked, isOtherUser { throw BlockerError.notOnScreen }
        if blocked, isUnsafe { throw BlockerError.refused }
        isHeld = blocked
    }
    func sleepNow() {}
    func uninstall() { set(.missing) }
    nonisolated var asksBeforeUninstall: Bool { true }
}

private final class Hooks: HookInstalling, @unchecked Sendable {
    private let states = OSAllocatedUnfairLock<[AgentKind: HookStatus]>(initialState: [.claude: .installed, .codex: .installed])
    func set(_ agent: AgentKind, _ status: HookStatus) { states.withLock { $0[agent] = status } }
    func status(of agent: AgentKind) -> HookStatus { states.withLock { $0[agent] ?? .agentMissing } }
    func install(for agent: AgentKind) { set(agent, .installed) }
    func uninstall(for agent: AgentKind) { set(agent, .notInstalled) }
    func refresh() {}
}

private final class Phone: PhonePairing, @unchecked Sendable {
    let feed = AsyncStream<PhoneEvent>.makeStream()
    var isPaired = false
    func pairIfNeeded(replacing: Bool, newKey: Bool) { isPaired = true }
    func makeKeys(new: Bool) -> Bool { false }
    func unpair() -> Bool? { defer { isPaired = false }; return isPaired }
    func unpairIfUnused() -> Bool { !isPaired }     // only a press pairs it here, and then the keys stay
    func owner() -> ButtonOwner { .unknown }
    func events() -> AsyncStream<PhoneEvent> { feed.stream }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}

private struct Desk: Surroundings {
    func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(77) } }
    func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    @MainActor func app(of question: AgentQuestion) -> HostApp? { nil }
    @MainActor func open(_ app: HostApp) {}
}

@MainActor private final class Mac {
    private let time = Time(), senses = Senses(), phone = Phone(), phoneNews = AsyncStream<PhoneTrouble?>.makeStream()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-states-\(UUID())")
    private let helper = Helper(), hooks = Hooks()
    private var state = MacState(onBattery: true), isOtherUser = false, sessions: [AgentKind: AgentSession] = [:]
    private var pressed = -Double.infinity, isOffline = false
    private let app: Controller

    init() {
        app = Controller(Pieces(
            agents: senses, hooks: hooks, installedAgents: { [.claude: .app, .codex: .app] }, sensors: senses, blocker: helper,
            phone: (phone, URL(filePath: "/")), login: PretendLogin(), clock: time, folder: folder, sleepIsOff: { false }, open: { _ in },
            forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: Desk(),
            keepPhoneReachable: { [phoneNews] tell in for await news in phoneNews.stream { await tell(news) } }))
    }

    func start() async { await app.start(); tellMac(); tellAgents(); await settle() }
    func end() async { await finish { await self.app.stop() }; try? FileManager.default.removeItem(at: folder) }

    // MARK: What happens

    enum Event: CaseIterable {
        case password, cancel, helperGone, helperSilent, helperOld, helperBack, otherUser, veryHot, cool, almostEmpty, low, charged, charger
        case claudeWorks, claudeStops, claudeEnds, codexWorks, codexAsks, codexEnds, awakeSwitch, press, server, claudeUnhooked, codexUntrusted
        case lid, desk
    }

    func happens(_ event: Event) async {
        switch event {
        case .password, .cancel:
            await helper.set(isCancelled: event == .cancel)
            await finish { await self.app.run(.keepAwake) }
        case .helperGone: await helper.set(.missing)
        case .helperSilent: await helper.set(.silent)
        case .helperOld: await helper.set(.old)
        case .helperBack: await helper.set(.works)
        case .otherUser: isOtherUser.toggle()
        case .veryHot: state.heat = .critical
        case .cool: state.heat = .normal
        case .almostEmpty: state.batteryPercent = 8
        case .low: state.batteryPercent = 18
        case .charged: state.batteryPercent = 60
        case .charger: state.onBattery.toggle()
        case .claudeWorks: agent(.claude, .working)
        case .claudeStops: agent(.claude, .waitingForUser)
        case .claudeEnds: sessions[.claude] = nil
        case .codexWorks: agent(.codex, .working)
        case .codexAsks: agent(.codex, .waitingForUser, asks: true)
        case .codexEnds: sessions[.codex] = nil
        case .awakeSwitch: app.settings.enabled.toggle()
        case .press where isOffline: break
        case .press:
            (phone.isPaired, pressed) = (true, time.steady)
            phone.feed.continuation.yield(.wake(time.now))
        case .server:
            isOffline.toggle()
            phoneNews.continuation.yield(isOffline ? .noServer : nil)
        case .claudeUnhooked: hooks.set(.claude, hooks.status(of: .claude) == .installed ? .notInstalled : .installed)
        case .codexUntrusted: hooks.set(.codex, hooks.status(of: .codex) == .installed ? .needsTrust : .installed)
        case .lid:
            (state.lidClosedSince, state.lidIsOpen) = (time.now, false)
            await tell()
            await pass(400)
            if await !helper.isHeld { _ = time.pass(until: time.steady + 900, asleep: true) }
            (state.lidClosedSince, state.lidIsOpen, state.screenOnSince) = (nil, true, time.now)
        case .desk: state.lidIsOpen.toggle()        // closed, with an external display
        }
        await tell()
        app.cameToFront()       // as when the menu opens
        await pass(80)          // Yawn may take a while to be sure
        app.cameToFront()
        await settle()
    }

    private func agent(_ kind: AgentKind, _ now: AgentSession.State, asks: Bool = false) {
        let question = asks ? AgentQuestion(session: "\(kind)", agent: kind, asked: time.steady - time.timeAsleep) : nil
        sessions[kind] = AgentSession(id: "\(kind)", agent: kind, state: now, since: time.now, question: question)
    }

    private func tell() async {
        await helper.set(isOtherUser: isOtherUser, isUnsafe: state.heat >= app.settings.heatLimit || state.batteryPercent <= 10)
        tellMac(); tellAgents()
        await settle()
    }
    private func tellMac() { senses.lidIsClosed = state.lidClosedSince != nil; senses.mac.continuation.yield(state) }
    private func tellAgents() { senses.agents.continuation.yield(AgentKind.main.compactMap { sessions[$0] }) }

    /// Lets everything that is ready run, here and on other threads.
    private func settle(_ turns: Int = 60) async {
        for _ in 0..<turns { await Task.detached(priority: .high) {}.value; await Task.yield() }
    }
    private func pass(_ seconds: Double) async {
        let end = time.steady + seconds
        while !time.pass(until: end) { await settle(12) }
        await settle()
    }
    private func finish(_ work: @escaping @MainActor () async -> Void) async {
        var isDone = false
        Task { await work(); isDone = true }
        while !isDone { await pass(1) }
    }

    // MARK: What Yawn says about it

    /// Everything that isn't true. A busy Mac gets a little longer.
    func untrue() async -> [String] {
        for _ in 0..<100 {
            if await lies().isEmpty { return [] }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await lies()
    }

    private func lies() async -> [String] {
        let (title, text) = (app.menuLook.words.title, app.menuLook.words.text), isWorking = sessions.values.contains { $0.state == .working }
        let isHeld = await helper.isHeld, mayHold = await helper.mayHold, helperIs = await helper.state, answers = await helper.answers
        // If it was silent and the battery is empty now, nobody knows whether it's the helper.
        let maybeHelper = !answers || (!mayHold && app.status.problem?.contains("so it sleeps as usual") == true)
        var lies: [String] = []
        func menu(_ says: Bool, _ isTrue: Bool, _ why: String) { if says, !isTrue { lies.append("“\(title)”, “\(text)”: \(why)") } }
        menu(title == "Someone else is using this Mac", isOtherUser, "nobody else is")
        menu(title == "Yawn can’t keep your Mac awake", !mayHold, "it can")
        menu(title == "Your Mac can’t sleep yet", isHeld, "it can")
        menu(title == "Your Mac is staying awake", isHeld, "it isn't")
        menu(title == "No agents are working", !isWorking, "one is")
        menu(title.contains("waiting for"), sessions.values.contains { $0.state == .waitingForUser }, "nobody is")
        menu(title == "Your Mac is too hot", state.heat >= app.settings.heatLimit, "it isn't")
        menu(title == "The battery is low", state.onBattery && state.batteryPercent <= app.settings.batteryFloor, "it isn't")
        menu(text.contains("password first"), maybeHelper, "the helper works")
        menu(text.contains("needs an update"), helperIs == .old, "it doesn't")
        menu(text.contains("when you close the lid"), state.lidIsOpen, "it's closed")
        menu(text.hasPrefix("Your Mac stays awake for up to"), isHeld, "it isn't held")
        menu(text.contains("minutes after you tap Wake Mac on your iPhone."), time.steady - pressed < 900, "it isn't")
        menu(text.contains("while agents work is off"), !app.settings.enabled, "it's on")
        menu("\(title) \(text)".contains("Your iPhone can’t wake this Mac"), isOffline, "it can")
        if case .yawn(.password)? = app.popUps?.popUp, answers { lies.append("the pop-up asks for the password, but the helper works") }

        let page = SetupFlow(controller: app, page: .finish), phone = page.ending == .ready ? page.phone : nil
        func last(_ says: Bool, _ isTrue: Bool, _ what: String) { if says, !isTrue { lies.append("the last page says that \(what)") } }
        last(page.ending == .notAllowed && !page.isUpdate, maybeHelper, "Yawn can't keep the Mac awake")
        last(page.ending == .ready, helperIs == .works, "Yawn is ready")
        last(page.ending == .notConnected, !AgentKind.main.contains { hooks.status(of: $0) == .installed }, "no agent is connected")
        last(phone == .works, !isOffline, "the iPhone can wake the Mac")
        last(phone == .later, isOffline, "the iPhone can't wake the Mac now")
        return lies
    }
}

private struct Mixed: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {        // SplitMix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The same Macs every time. For more of them, set YAWN_STATES to a number.
@MainActor @Test func whateverHappensYawnSaysWhatIsTrue() async {
    let count = ProcessInfo.processInfo.environment["YAWN_STATES"].flatMap(Int.init) ?? 24
    for seed in 0..<count {
        var random = Mixed(state: UInt64(seed)), way: [Mac.Event] = []
        let mac = Mac()
        await mac.start()
        for _ in 0..<14 {
            way.append(Mac.Event.allCases.randomElement(using: &random)!)
            await mac.happens(way.last!)
            let untrue = await mac.untrue()
            #expect(untrue.isEmpty, "Mac \(seed), after \(way.map { "\($0)" }.joined(separator: ", "))")
            if !untrue.isEmpty { break }
        }
        await mac.end()
    }
}
