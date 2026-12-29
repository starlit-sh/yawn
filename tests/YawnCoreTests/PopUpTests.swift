import Foundation
import Testing
@testable import YawnCore

private let terminal = HostApp(pid: 10, name: "Terminal", url: URL(fileURLWithPath: "/T.app"))
private let chat = HostApp(pid: 20, name: "ChatGPT", url: URL(fileURLWithPath: "/C.app"))
private let yawn: pid_t = 99

/// Pop-ups in words, so the tests are easy to read. The app has its own.
private extension PopUp {
    var title: String {
        switch self {
        case .agents(let askers):
            let names = AgentKind.main.filter { kind in askers.contains { $0.agent == kind } }.map(\.name)
            if names.count > 1 { return "\(names.joined(separator: " and ")) need answers" }
            return "\(names.first ?? "An agent") needs \(askers.count > 1 ? "\(askers.count) answers" : "an answer")"
        case .yawn(.password): return "Yawn needs your password again"
        case .yawn(.setup): return "Yawn isn't fully set up"
        case .yawn(.sleep): return "Sleep is turned off"
        case .yawn(.cutOff): return "Your Mac went to sleep early"
        case .yawn(.connection(let agents)): return "Yawn lost \(agents.map(\.name).joined(separator: " and "))"
        }
    }

    /// Nil if there is nothing Yawn could open.
    var button: String? {
        switch self {
        case .agents(let askers): askers.first?.app.map { "Open \($0.name)" }
        case .yawn(.password): "Continue"
        case .yawn(.setup): "Finish Setup"
        case .yawn(.sleep): "Turn it on"
        case .yawn(.cutOff): nil
        case .yawn(.connection): "Connect Again"
        }
    }
}

private extension AgentKind {
    var name: String { self == .claude ? "Claude Code" : "Codex" }
}

/// Someone at an open, unlocked Mac with another app in front. Time moves only when told to.
private struct Desk {
    var rules = PopUpRules(opened: 1000, yawn: yawn)
    var now = 1000.0
    var questions: [AgentQuestion] = [], apps = ["a": terminal, "b": terminal, "c": chat]
    /// Whether nothing was on screen at any moment of the last `wait`. A pop-up is gone again after 8 seconds, so a look at the end
    /// of a longer one finds nothing either way.
    var wasQuiet = true

    init(visible: Bool = true) {
        tell(.front(50))
        if visible { tell(.screen(visible: true)); wait(5) }
    }
    mutating func tell(_ event: PopUpRules.Event) { rules.handle(event, now: now) }
    /// Checks exactly when the rules asked for it, as the app does.
    mutating func wait(_ seconds: Double) {
        let end = now + seconds
        var checks = 0
        wasQuiet = rules.popUp == nil
        while let next = rules.nextCheck, next <= end, checks < 100 { now = next; checks += 1; tell(.timePassed); wasQuiet = wasQuiet && rules.popUp == nil }
        #expect(checks < 100, "it keeps asking without getting anywhere")
        now = end
    }
    mutating func send() { tell(.questions(questions, apps: apps)) }
    mutating func ask(_ session: String, _ agent: AgentKind = .claude) {
        questions.removeAll { $0.session == session }
        questions.append(AgentQuestion(session: session, agent: agent, asked: now))
        send()
    }
    mutating func lid(_ closed: Bool) { tell(.lid(closed: closed)) }
    mutating func answer(_ session: String) { questions.removeAll { $0.session == session }; send() }
    var title: String? { rules.popUp?.title }
    var sessions: [String] { if case .agents(let askers) = rules.popUp { askers.map(\.session) } else { [] } }
}

/// The person is back once the Mac is open and unlocked. Yawn's own window may be in front, but doesn't say it.
@Test(arguments: [pid_t(50), yawn]) func whyTheMacSleptWaitsForThePerson(front: pid_t) {
    var desk = Desk()
    desk.tell(.front(front)); desk.lid(true); desk.tell(.screen(visible: false))
    desk.tell(.need(.cutOff(.heat))); desk.lid(false); desk.wait(600)
    #expect(desk.wasQuiet, "macOS's login screen")
    desk.tell(.screen(visible: true)); desk.wait(1.9); #expect(desk.title == nil)
    desk.wait(0.2); #expect(desk.title == "Your Mac went to sleep early" && desk.rules.popUp?.button == nil)
    desk.lid(true); #expect(desk.title == nil && !desk.rules.needIsHandled, "nobody had the time to read it")
    desk.lid(false); desk.wait(2.1); #expect(desk.title != nil)
    desk.wait(8); #expect(desk.title == nil && desk.rules.needIsHandled)
    desk.lid(true); desk.lid(false); desk.wait(60); #expect(desk.wasQuiet)
}

@Test func showsOncePerQuestion() {
    var desk = Desk()
    desk.ask("a")
    desk.wait(1.1)
    #expect(desk.title == "Claude Code needs an answer")
    #expect(desk.rules.popUp?.button == "Open Terminal")
    desk.wait(7.5); #expect(desk.title != nil)
    desk.wait(0.5); #expect(desk.title == nil)
    desk.send(); desk.wait(3600)
    #expect(desk.wasQuiet, "the same question again")
    desk.answer("a"); desk.send(); desk.questions = []; desk.send()
    desk.ask("a"); desk.wait(1.1)
    #expect(desk.title != nil, "a new question")
}

@Test func aSessionThatComesBackWithTheSameQuestionStaysQuiet() {
    var desk = Desk()
    desk.ask("a"); desk.wait(20)
    let old = desk.questions
    desk.answer("a"); desk.wait(20)
    desk.questions = old; desk.send(); desk.wait(20)
    #expect(desk.wasQuiet && desk.rules.nextCheck == nil)
}

@Test func aRestartRepeatsNothing() {
    var desk = Desk()
    desk.questions = [AgentQuestion(session: "a", agent: .claude, asked: 990)]
    desk.send(); desk.wait(60)
    #expect(desk.wasQuiet)
    desk.ask("a"); desk.wait(1.1)
    #expect(desk.title != nil, "its next question is news")
}

@Test func quietWhenItsAppIsInFront() {
    var desk = Desk()
    desk.tell(.front(10)); desk.ask("a"); desk.wait(2)
    #expect(desk.title == nil)
    desk.tell(.front(50)); desk.wait(60)
    #expect(desk.wasQuiet, "they saw it")
    desk.ask("c", .codex); desk.wait(1.1)
    #expect(desk.title == "Codex needs an answer")
    desk.tell(.front(20))
    #expect(desk.title == nil, "they went there by themselves")
}

@Test func withoutAnAppThereIsNoButton() {
    var desk = Desk()
    desk.apps = [:]
    desk.tell(.front(nil)); desk.ask("a"); desk.wait(1.1)
    #expect(desk.title != nil && desk.rules.popUp?.button == nil)
}

@Test(arguments: [true, false]) func waitsUntilThePersonIsBack(lid: Bool) {
    func away(_ yes: Bool) -> PopUpRules.Event { lid ? .lid(closed: yes) : .screen(visible: !yes) }
    var desk = Desk()
    desk.tell(away(true))
    desk.ask("a"); desk.wait(600); desk.ask("b"); desk.ask("c", .codex); desk.wait(600); desk.answer("b")
    #expect(desk.title == nil && desk.rules.nextCheck == nil, "nothing ticks meanwhile")
    desk.tell(away(false)); desk.wait(1.5)
    #expect(desk.title == nil, "time to look up")
    desk.wait(1)
    #expect(desk.title == "Claude Code and Codex need answers")
    desk.wait(8); #expect(desk.title == nil)
    desk.tell(away(true)); desk.wait(60); desk.tell(away(false)); desk.wait(60)
    #expect(desk.wasQuiet, "once is enough")
}

@Test func comingBackToTheAgentItselfIsQuiet() {
    var desk = Desk()
    desk.tell(.screen(visible: false)); desk.ask("a"); desk.wait(60)
    desk.tell(.screen(visible: true)); desk.wait(1); desk.tell(.front(10)); desk.wait(1.5)
    #expect(desk.title == nil)
}

@Test func lockingCutsItShort() {
    var desk = Desk()
    desk.ask("a"); desk.wait(3); desk.tell(.screen(visible: false))
    #expect(desk.title == nil)
    desk.wait(600); desk.tell(.screen(visible: true)); desk.wait(2.5)
    #expect(desk.title != nil)
}

@Test func showsNothingUntilItKnowsTheScreen() {
    var desk = Desk(visible: false)
    desk.wait(5); desk.ask("a"); desk.wait(60)      // asked after Yawn was opened, or it would be quiet anyway
    #expect(desk.wasQuiet)
    desk.tell(.screen(visible: true)); desk.wait(2.5)
    #expect(desk.title != nil)
}

@Test func theSettingTurnsItOff() {
    var desk = Desk()
    desk.ask("a"); desk.wait(2); desk.tell(.setting(on: false))
    #expect(desk.title == nil)
    desk.ask("b"); desk.tell(.need(.password)); desk.wait(60)
    #expect(desk.wasQuiet, "nor does Yawn say anything about itself")
    desk.tell(.setting(on: true)); desk.wait(60)
    #expect(desk.wasQuiet, "old questions stay quiet")
    desk.ask("a"); desk.wait(2)
    #expect(desk.title != nil)
}

@Test func staysUnderThePointer() {
    var desk = Desk()
    desk.ask("a"); desk.wait(3)
    desk.tell(.pointer(inside: true)); desk.wait(300)
    #expect(desk.title != nil)
    desk.tell(.pointer(inside: false)); desk.wait(1.5); #expect(desk.title != nil)
    desk.wait(1); #expect(desk.title == nil)
    // It vanished under the pointer, so nobody said that the pointer left. The next one must still go away.
    desk.ask("a"); desk.wait(3); desk.tell(.pointer(inside: true)); desk.answer("a"); #expect(desk.title == nil)
    desk.ask("b"); desk.wait(20); #expect(desk.title == nil)
}

@Test func staysForPeopleWhoNeedLonger() {
    var desk = Desk()
    desk.tell(.staysOpen(true)); desk.ask("a"); desk.wait(600); desk.send()
    #expect(desk.title != nil && desk.rules.nextCheck == nil)
    desk.answer("a"); #expect(desk.title == nil)
    desk.ask("a"); desk.wait(20); desk.tell(.closed); #expect(desk.title == nil)
    desk.ask("a"); desk.wait(20); desk.tell(.staysOpen(false))
    #expect(desk.title != nil, "not in the middle of a word")
    desk.wait(2.5); #expect(desk.title == nil)
    desk.ask("b"); desk.wait(3); desk.tell(.staysOpen(true)); desk.wait(60)
    #expect(desk.title != nil, "it is on the screen already")
}

@Test func hidesAtOnce() {
    var desk = Desk()
    desk.ask("a"); desk.wait(2); desk.answer("a")
    #expect(desk.title == nil)
    desk.ask("a"); desk.wait(2); desk.tell(.closed)
    #expect(desk.title == nil)
    desk.wait(60); #expect(desk.wasQuiet)
}

@Test func oneForEveryone() {
    var desk = Desk()
    desk.ask("a"); desk.wait(5); desk.ask("b"); desk.wait(1.1)
    #expect(desk.title == "Claude Code needs 2 answers")
    #expect(desk.sessions == ["a", "b"])
    desk.wait(5); #expect(desk.title != nil, "the newcomer gets its full time")
    desk.ask("c", .codex); desk.wait(1.1)
    #expect(desk.title == "Claude Code and Codex need answers" && desk.rules.popUp?.button == "Open Terminal")
    desk.answer("a"); desk.answer("b")
    #expect(desk.title == "Codex needs an answer" && desk.rules.popUp?.button == "Open ChatGPT")
    desk.wait(8); #expect(desk.title == nil)
    desk.ask("c", .codex); desk.wait(1.1)
    #expect(desk.sessions == ["c"])
}

@Test func burstsDoNotFlicker() {
    var desk = Desk(), seen: [PopUp] = []
    func note(_ desk: Desk) { if let popUp = desk.rules.popUp, popUp != seen.last { seen.append(popUp) } }
    for _ in 0..<50 { desk.ask("a"); note(desk); desk.wait(0.05); desk.answer("a"); note(desk); desk.wait(0.05) }
    desk.wait(30)
    #expect(seen.isEmpty, "answered right away, for example by a rule")
    // Several requests at once from one session, then all sessions together.
    for _ in 0..<5 { desk.ask("a"); desk.ask("b"); desk.ask("c", .codex); note(desk); desk.wait(0.1); note(desk) }
    desk.wait(1); note(desk)
    #expect(seen.count == 1 && desk.sessions.count == 3)
    desk.wait(60)
    #expect(desk.title == nil && desk.rules.nextCheck == nil)
}

@Test func agentsGoBeforeYawn() {
    var desk = Desk()
    desk.tell(.need(.password)); #expect(desk.title == "Yawn needs your password again")
    desk.wait(3); desk.ask("a"); desk.wait(1.1)
    #expect(desk.title == "Claude Code needs an answer")
    desk.wait(20); #expect(desk.title == nil, "not right after each other")
    desk.wait(20); #expect(desk.title == "Yawn needs your password again")
    desk.tell(.pointer(inside: true)); desk.ask("b"); desk.wait(5)
    #expect(desk.title == "Yawn needs your password again", "nothing changes under the pointer")
    desk.tell(.closed); #expect(desk.title == nil)
    desk.wait(1); #expect(desk.title == "Claude Code needs an answer")
    desk.wait(300); #expect(desk.title == nil)
    desk.tell(.need(nil)); desk.tell(.need(.setup)); #expect(desk.title == "Yawn isn't fully set up")
    desk.tell(.need(nil)); #expect(desk.title == nil)
}

/// The menu or macOS's password window was in the way.
@Test func whatNobodySawComesBack() {
    var desk = Desk()
    desk.tell(.need(.connection([.claude])))
    for _ in 0..<3 {
        #expect(desk.title == "Yawn lost Claude Code")
        desk.tell(.putOff); #expect(desk.title == nil && !desk.rules.needIsHandled)
        desk.wait(20); #expect(desk.title == nil)
        desk.wait(11)
    }
    desk.wait(60); #expect(desk.title == nil && desk.rules.needIsHandled, "it was there for its full time")
    desk.ask("a"); desk.wait(1.1)
    desk.tell(.putOff); #expect(desk.title == "Claude Code needs an answer", "only for Yawn's own")
}

@Test func twoThingsAboutYawnDoNotFollowEachOther() {
    var desk = Desk()
    desk.tell(.need(.connection([.claude]))); desk.tell(.closed); desk.tell(.need(.password))
    desk.wait(29); #expect(desk.title == nil)
    desk.wait(2); #expect(desk.title == "Yawn needs your password again")
}

/// The new text would otherwise be gone after a moment, and count as seen.
@Test func whatReplacesTheTextStaysAsLong() {
    var desk = Desk()
    desk.tell(.need(.password)); desk.wait(7); desk.tell(.need(.connection([.claude])))
    desk.wait(7); #expect(desk.title == "Yawn lost Claude Code")
    desk.wait(2); #expect(desk.title == nil)
}

@Test func yawnIsQuietWhileItsOwnWindowIsInFront() {
    var desk = Desk()
    desk.tell(.front(yawn)); desk.tell(.need(.password)); desk.tell(.front(50)); desk.wait(60)
    #expect(desk.wasQuiet)
}

// MARK: - With a timer

/// A clock that also counts time asleep, like the real one, and can be set to another time.
private final class NapClock: TimeKeeping, @unchecked Sendable {
    private let lock = NSLock()
    private var total = 5000.0, asleep = 0.0, changed = 0.0
    private var sleepers: [UUID: (until: Double, wake: CheckedContinuation<Void, any Error>)] = [:]

    var now: Date { lock.withLock { Date(timeIntervalSince1970: 1_800_000_000 + total + changed) } }
    var timeAsleep: Double { lock.withLock { asleep } }
    var steady: Double { lock.withLock { total } }
    var awake: Double { lock.withLock { total - asleep } }
    var waiting: Int { lock.withLock { sleepers.count } }
    func set(by seconds: Double) { lock.withLock { changed += seconds } }

    @MainActor func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wake in
                let cancelled = lock.withLock {
                    if !Task.isCancelled { sleepers[id] = (total + seconds, wake) }
                    return Task.isCancelled
                }
                if cancelled { wake.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    func pass(_ seconds: Double, asleep nap: Bool = false) {
        let due = lock.withLock {
            total += seconds
            if nap { asleep += seconds }
            let due = sleepers.filter { $0.value.until <= total }
            due.keys.forEach { sleepers.removeValue(forKey: $0) }
            return due
        }
        due.values.forEach { $0.wake.resume() }
    }
}

@MainActor private final class FakeSurroundings: Surroundings {
    let fronts = Feed<pid_t?>(), screens = Feed<Bool>()
    var opened: [HostApp] = [], lookups = 0
    nonisolated func frontApps() -> AsyncStream<pid_t?> { fronts.stream }
    nonisolated func screenVisible() -> AsyncStream<Bool> { screens.stream }
    func app(of question: AgentQuestion) -> HostApp? { lookups += 1; return question.pid == 1 ? terminal : nil }
    func open(_ app: HostApp) { opened.append(app) }
}

@MainActor private final class Room {
    let clock = NapClock(), mac = FakeSurroundings()
    let keeper: PopUpKeeper
    var questions: [AgentQuestion] = [], need: YawnNeed?, lidClosed = false

    init() async {
        keeper = PopUpKeeper(mac: mac, clock: clock, yawn: yawn)
        keeper.start()
        mac.fronts.yield(50)
        mac.screens.yield(true)
        await wait(5)
    }
    func settle() async { await YawnCoreTests.settle(100) { mac.fronts.isRead && mac.screens.isRead } }
    func wait(_ seconds: Double) async {
        await settle()
        for _ in 0..<Int(seconds * 10) { clock.pass(0.1); await settle() }
    }
    func update() { keeper.update(questions: questions, need: need, lidClosed: lidClosed, turnedOn: true) }
    func ask(_ session: String) {
        questions.append(AgentQuestion(session: session, agent: .claude, asked: clock.awake, pid: 1, started: 1))
        update()
    }
}

@MainActor @Test func theTimerShowsAndHides() async {
    let room = await Room()
    room.ask("a"); await room.wait(1.5)
    #expect(room.keeper.popUp?.title == "Claude Code needs an answer")
    room.update(); room.update()
    #expect(room.mac.lookups == 1)
    await room.wait(8)
    #expect(room.keeper.popUp == nil)
    #expect(room.clock.waiting == 0, "nothing ticks")
}

@MainActor @Test func sleepAndClockChangesDoNotCount() async {
    let room = await Room()
    room.ask("a"); await room.wait(3)
    room.clock.pass(4 * 3600, asleep: true); await room.settle()
    #expect(room.keeper.popUp != nil, "nobody could have read it")
    room.clock.set(by: -7200); await room.wait(3)
    #expect(room.keeper.popUp != nil)
    await room.wait(4); #expect(room.keeper.popUp == nil)
    room.clock.set(by: 9000); room.update(); await room.wait(20)
    #expect(room.keeper.popUp == nil, "still the same question")
}

@MainActor @Test func aNightWithTheLidClosed() async {
    let room = await Room()
    room.lidClosed = true; room.ask("a"); await room.wait(5)
    room.mac.screens.yield(false)
    room.clock.pass(8 * 3600, asleep: true); await room.settle()
    #expect(room.keeper.popUp == nil && room.clock.waiting == 0)
    room.lidClosed = false; room.update(); await room.wait(5)
    #expect(room.keeper.popUp == nil, "still locked")
    room.mac.screens.yield(true); await room.wait(2.5)
    #expect(room.keeper.popUp != nil)
}

@MainActor @Test func theButtonOpensTheRightThing() async {
    let room = await Room()
    var setups = 0
    room.keeper.showSetup = { _ in setups += 1 }
    room.ask("a"); await room.wait(1.5); room.keeper.open()
    #expect(room.mac.opened == [terminal] && room.keeper.popUp == nil)
    room.need = .password; room.update(); await room.wait(31)
    #expect(room.keeper.popUp == .yawn(.password))
    room.keeper.open(); room.keeper.open()
    #expect(setups == 1 && room.mac.opened.count == 1)
}

@MainActor @Test func eachAgentCanHaveItsOwnButton() async {
    let room = await Room()
    let editor = HostApp(pid: 20, name: "Editor", url: URL(fileURLWithPath: "/E.app"))
    room.ask("a"); await room.wait(1.5)
    room.keeper.open(PopUp.Asker(session: "b", agent: .codex, app: editor))
    #expect(room.mac.opened == [editor] && room.keeper.popUp?.button == "Open Terminal", "the other one still waits")
    room.keeper.open()
    #expect(room.mac.opened == [editor, terminal] && room.keeper.popUp == nil)
}

@MainActor @Test func stoppingTakesItAwayForGood() async {
    let room = await Room()
    room.ask("a"); await room.wait(1.5)
    #expect(room.keeper.popUp != nil)
    room.keeper.stop()
    #expect(room.keeper.popUp == nil)
    room.ask("b"); await room.wait(5)
    #expect(room.keeper.popUp == nil && room.clock.waiting == 0)
}
