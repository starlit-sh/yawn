import Foundation
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ name: String, _ seconds: Double, _ agent: AgentKind, shells: Int? = nil, tasks: Int? = nil, by: String? = nil) -> AgentEvent {
    AgentEvent(agent: agent, session: "s", event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 1, by: by, shells: agent == .claude ? shells : nil, tasks: tasks)
}
private func command(_ pid: pid_t = 9, at start: Double, cpu: Double = 0, listens: Bool = false) -> AgentProcess.Command {
    .init(pid: pid, started: 5000 + start, cpu: cpu, listens: listens)
}

/// The usual 5 minutes, counted from the end of work that went on after the reply. Looks every 2 s, as the monitor does.
@Suite struct WaitTests {
    private var tracker = SessionTracker(), now = 0.0
    /// How hard the agent itself works.
    private var share = 0.0
    private static let grace = YawnSettings().graceMinutes * 60

    /// Goes on until `end` and returns the seconds in which Yawn would have let the Mac sleep.
    private mutating func asleep(_ agent: AgentKind, until end: Double, _ events: [AgentEvent],
                                 _ commands: (Double) -> [AgentProcess.Command]) -> [Double] {
        var asleep: [Double] = []
        while now < end {
            now += 2
            let clock = Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b")
            let sessions = tracker.sessions(events: events.filter { $0.awake <= 5000 + now },
                                            processes: [AgentProcess(agent: agent, pid: 7, started: 1, cpu: now * share, commands: commands(now))], hooked: [agent], clock: clock)
            if case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: 1_000_000 + now)) {
                asleep.append(now)
            }
        }
        return asleep
    }

    /// Claude goes on by itself when a command it left running ends.
    @Test(arguments: AgentKind.main, [420.0, 10_800.0]) mutating func startsWhenTheLastCommandEnds(agent: AgentKind, end: Double) {
        let events = [event("UserPromptSubmit", 0, agent), event("Stop", 3, agent, shells: 1)]
        let slept = asleep(agent, until: end + 1000, events) { $0 < end ? [command(at: 1, cpu: $0 * 0.1)] : [] }
        #expect(slept.first.map { abs($0 - end - Self.grace) <= 4 } ?? false)
        #expect(slept.count > 300, "and only once")
    }

    /// The same if nothing said that the turn ended, however long ago that was.
    @Test(arguments: AgentKind.main, [5000.0, 9000]) mutating func startsWhenTheLastCommandOfAForgottenTurnEnds(agent: AgentKind, end: Double) {
        let slept = asleep(agent, until: end + 1000, [event("UserPromptSubmit", 0, agent)]) { $0 < end ? [command(at: 1, cpu: $0 * 0.1)] : [] }
        #expect(slept.first.map { abs($0 - end - Self.grace) <= 4 } ?? false && slept.count > 300)
    }

    /// Yawn gave up on it, so its end is no news either.
    @Test(arguments: AgentKind.main, [false, true]) mutating func notWhenAForgottenCommandEnds(agent: AgentKind, listens: Bool) {
        let events = [event("UserPromptSubmit", 0, agent), event("Stop", 3, agent, shells: 1)]
        #expect(!asleep(agent, until: 3700, events) { _ in [command(at: 1, listens: listens)] }.isEmpty)
        #expect(asleep(agent, until: 5000, events) { $0 < 4000 ? [command(at: 1, listens: listens)] : [] }.count == 650)
    }

    /// Whatever an idle agent starts now and then, such as a slow status line, isn't the work that was asked for.
    @Test(arguments: AgentKind.main, ["Stop", "PermissionRequest"]) mutating func notForWhatStartsLater(agent: AgentKind, last: String) {
        let events = [event("UserPromptSubmit", 0, agent), event(last, 3, agent, shells: 1)]
        let slept = asleep(agent, until: 8000, events) { t in
            t.truncatingRemainder(dividingBy: 60) < 4 ? [command(pid_t(100 + t / 60), at: (t / 60).rounded(.down) * 60)] : []
        }
        #expect(slept.filter { $0 > 1500 }.count > 2800)
    }

    /// The agent's next event comes a moment after its command ended, and a look may fall in between.
    @Test(arguments: AgentKind.main, ["UserPromptSubmit", "PermissionRequest"]) mutating func notBetweenACommandAndTheNextEvent(agent: AgentKind, last: String) {
        let events = [event("UserPromptSubmit", 0, agent), event(last, 1, agent)]
        #expect(asleep(agent, until: 9008, events) { t in t < 4500 ? [command(at: 2, cpu: t)] : t > 4504 && t < 9000 ? [command(10, at: 4503, cpu: t)] : [] }.isEmpty)
        #expect(!asleep(agent, until: 9400, events) { _ in [] }.isEmpty)
    }

    /// Claude counts it among what still runs, also if it asked before the reply was there.
    @Test(arguments: [5.0, 15]) mutating func aSubagentThatAsksIsNoWork(asked: Double) {
        let events = [event("UserPromptSubmit", 0, .claude), event("SubagentStart", 2, .claude, by: "one"), event("PermissionRequest", asked, .claude, by: "one"),
                      event("Stop", 10, .claude, shells: 0, tasks: 1)]
        let slept = asleep(.claude, until: 1000, events) { _ in [] }
        #expect(slept.first.map { abs($0 - max(asked, 10) - Self.grace) <= 4 } ?? false)
    }

    @Test mutating func itWorksAgainWithTheAnswerAndSoDoTheOthers() {
        let asks = [event("UserPromptSubmit", 0, .claude), event("SubagentStart", 2, .claude, by: "one"), event("PermissionRequest", 5, .claude, by: "one")]
        let one = asks + [event("Stop", 10, .claude, shells: 0, tasks: 1)]
        #expect(asleep(.claude, until: 800, one) { $0 > 200 ? [command(at: 200, cpu: $0)] : [] }.isEmpty, "an approved command")
        self = WaitTests()
        #expect(asleep(.claude, until: 800, one + [event("PostToolBatch", 200, .claude, by: "one")]) { _ in [] }.isEmpty)
        self = WaitTests()
        #expect(asleep(.claude, until: 800, asks + [event("Stop", 10, .claude, shells: 0, tasks: 2)]) { _ in [] }.isEmpty, "another one works")
    }

    /// Codex may start a command before the request that asked for it is reported as done. It is still what the turn waits for.
    @Test mutating func aCommandMayStartBeforeItsRequestIsDone() {
        let events = [event("UserPromptSubmit", 0, .codex), event("PreModelRequest", 1, .codex), event("ModelRequestDone", 9, .codex)]
        #expect(asleep(.codex, until: 10_000, events) { $0 > 5 ? [command(at: 5)] : [] }.isEmpty)
        #expect(!asleep(.codex, until: 11_000, events) { _ in [command(at: 5)] }.isEmpty)
    }

    /// Nor does the turn stop waiting for a silent command because a subagent ends beside it.
    @Test mutating func aCommandOutlivesASubagent() {
        let events = [event("UserPromptSubmit", 0, .claude), event("SubagentStart", 2, .claude, by: "one"), event("SubagentStop", 60, .claude, by: "one")]
        #expect(asleep(.claude, until: 10_000, events) { $0 > 5 ? [command(at: 5)] : [] }.isEmpty)
        #expect(!asleep(.claude, until: 11_000, events) { _ in [command(at: 5)] }.isEmpty)
    }

    /// The latest event of each kind, as in the folder. A subagent's own are deleted once it stops, but a reminder that
    /// doesn't say who asks and the chat's reply stay.
    private static func left(_ events: [AgentEvent], at now: Double) -> [AgentEvent] {
        var files: [String: AgentEvent] = [:]
        for event in events where event.awake <= 5000 + now {
            if event.event == "SubagentStop" { files = files.filter { $0.value.by != event.by } }
            files[event.event + (event.event == "SubagentStop" ? "" : event.by ?? "")] = event
        }
        return Array(files.values)
    }
    private mutating func asleep(until end: Double, _ events: [AgentEvent]) -> [Double] {
        var asleep: [Double] = []
        while now < end { asleep += self.asleep(.claude, until: now + 2, Self.left(events, at: now + 2)) { _ in [] } }
        return asleep
    }

    /// It asked, got its answer and worked on for a while. Now the chat itself goes on.
    @Test mutating func notWhenASubagentThatAskedEnds() {
        let events = [event("UserPromptSubmit", 0, .claude), event("PermissionRequest", 60, .claude, by: "one"), event("RequestReminder", 66, .claude),
                      event("PostToolBatch", 70, .claude, by: "one"), event("SubagentStop", 640, .claude, shells: 0, tasks: 0, by: "one")]
        #expect(asleep(until: 1500, events).isEmpty)
    }

    /// The chat replied before, or it asks something itself.
    @Test(arguments: ["Stop", "PermissionRequest"]) mutating func startsWhenTheLastSubagentEnds(last: String) {
        let events = [event("UserPromptSubmit", 0, .claude), event(last, 10, .claude, shells: 0, tasks: 1), event("PostToolBatch", 600, .claude, by: "one"),
                      event("SubagentStop", 640, .claude, shells: 0, tasks: 0, by: "one")]
        let slept = asleep(until: 1500, events)
        #expect(slept.first.map { abs($0 - 640 - Self.grace) <= 4 } ?? false)
    }

    /// Claude notes that it is done in the same moment, a little before it goes on with the report.
    @Test mutating func startsWhenASubagentThatNotedItsEndEnds() throws {
        let chat = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: chat) }
        var stop = event("Stop", 10, .claude, shells: 0, tasks: 1)
        stop.subagents = ["one"]; stop.chat = chat.path
        let events = [event("UserPromptSubmit", 0, .claude), stop, event("SubagentStop", 640, .claude, shells: 0, tasks: 0, by: "one")]
        #expect(asleep(until: 638, AgentEvent.withoutStopped(events)).isEmpty)
        try Data(#"{"finished":true}"#.utf8).write(to: folder.appending(path: "agent-one.meta.json"))
        #expect(asleep(until: 1500, AgentEvent.withoutStopped(events)).first.map { abs($0 - 640 - Self.grace) <= 4 } ?? false)
    }

    /// Once the user looks away, Claude writes a short summary for later. It isn't a reply.
    @Test mutating func aSummaryStartsNoNewWait() {
        let events = [event("UserPromptSubmit", 0, .claude), event("Stop", 10, .claude, shells: 0, tasks: 0), event("SubagentStop", 190, .claude, shells: 0, tasks: 0, by: "one")]
        #expect(asleep(until: 1500, events).first.map { abs($0 - 10 - Self.grace) <= 4 } ?? false)
    }

    /// The reply came long after the command.
    @Test(arguments: AgentKind.main) mutating func notFromACommandThatEndedBeforeTheReply(agent: AgentKind) {
        let events = [event("UserPromptSubmit", 0, agent), event("PostToolBatch", 60, agent), event("Stop", 700, agent)]
        let slept = asleep(agent, until: 1500, events) { $0 < 60 ? [command(at: 2, cpu: $0)] : [] }
        #expect(slept.first.map { abs($0 - 700 - Self.grace) <= 4 } ?? false)
    }

    /// The MCP tool it asked for before is done, so nothing may be running.
    @Test mutating func aToolThatIsDoneDoesNotCount() {
        let events = [event("UserPromptSubmit", 0, .claude), event("ToolRequest", 10, .claude), event("PostToolBatch", 20, .claude), event("PermissionRequest", 30, .claude)]
        #expect(asleep(until: 1000, events).first.map { abs($0 - 30 - Self.grace) <= 4 } ?? false)
    }

    /// While it asks, Claude Code draws every second. That can take as much CPU as work does.
    @Test mutating func aToolThatNobodyApprovesDoesNotCountForever() {
        share = 0.004
        let events = [event("UserPromptSubmit", 0, .claude), event("ToolRequest", 10, .claude)]
        #expect(asleep(until: 3 * 3600, events).isEmpty, "it may have been approved and still run")
        #expect(asleep(until: 4 * 3600, events).count > 1790)
        let clock = Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b")
        let process = AgentProcess(agent: .claude, pid: 7, started: 1, cpu: now * share)
        #expect(tracker.sessions(events: events, processes: [process], hooked: [.claude], clock: clock).first?.question != nil)
    }

    /// The same if a subagent asks after the reply. Claude Code still lists it when another one stops, or when the chat replies.
    @Test(arguments: [5.0, 15]) mutating func aToolThatNobodyApprovesForASubagentDoesNotCountForever(asked: Double) {
        share = 0.004
        let events = [event("UserPromptSubmit", 0, .claude), event("SubagentStart", 2, .claude, by: "one"), event("SubagentStart", 2, .claude, by: "two"),
                      event("Stop", 10, .claude, shells: 0, tasks: 2), event("ToolRequest", asked, .claude, by: "one"),
                      event("SubagentStop", 60, .claude, shells: 0, tasks: 1, by: "two")].sorted { $0.awake < $1.awake }
        #expect(asleep(until: 3 * 3600, events).isEmpty, "it may have been approved and still run")
        #expect(asleep(until: 4 * 3600, events).count > 1760)
    }

    /// The workflow ends while the chat asks something. Claude Code still lists it when its last subagent stops, and says nothing
    /// after that until the question is answered. Seen with 2.1.358.
    @Test mutating func aWorkflowThatEndsDuringAQuestionDoesNotCountForever() {
        share = 0.004
        let events = [event("UserPromptSubmit", 0, .claude), event("SubagentStart", 2, .claude, by: "one"), event("SubagentStart", 2, .claude, by: "two"),
                      event("PermissionRequest", 30, .claude), event("SubagentStop", 400, .claude, shells: 0, tasks: 1, by: "two"),
                      event("SubagentStop", 440, .claude, shells: 0, tasks: 1, by: "one")]
        let slept = asleep(until: 4 * 3600, events).filter { $0 > 440 }
        #expect(slept.first.map { abs($0 - 440 - 3 * 3600) <= 4 } ?? false && slept.count > 1500)
    }

    /// Its end says nothing new about a chat that has ended or whose request failed.
    @Test(arguments: ["SessionEnd", "ModelRequestFailed", "IdleReminder"]) mutating func aSubagentRevivesNothing(last: String) {
        let events = [event("UserPromptSubmit", 0, .claude), event(last, 10, .claude), event("SubagentStop", 20, .claude, shells: 0, tasks: 0, by: "one")]
        #expect(asleep(until: 1000, events).filter { $0 > 24 + Self.grace }.count == 338, "all the time")
    }

    /// `/compact` after a rest, or right after a chat was opened again. No prompt comes, and nothing if it fails.
    @Test(arguments: [true, false], [true, false]) mutating func staysAwakeForCompact(afterATurn: Bool, ends: Bool) {
        let turn = [event("UserPromptSubmit", 0, .claude), event("Stop", 5, .claude, shells: 0, tasks: 0)]
        let events = (afterATurn ? turn : []) + [event("PreCompact", 1000, .claude)] + (ends ? [event("SubagentStop", 1200, .claude, shells: 0, tasks: 0, by: "one")] : [])
        let slept = asleep(until: 3000, events).filter { $0 > 1002 }
        #expect(slept.first.map { abs($0 - (ends ? 1200 + Self.grace : 1600)) <= 6 } ?? false, "10 minutes if no end comes")
    }

    /// Claude does it by itself in a long turn, and then goes on.
    @Test mutating func aTurnGoesOnAfterCompact() {
        let events = [event("UserPromptSubmit", 0, .claude), event("PreCompact", 1000, .claude), event("SubagentStop", 1060, .claude, shells: 0, tasks: 0, by: "one")]
        #expect(asleep(until: 3000, events).isEmpty)
    }

    /// Yawn was opened again and doesn't know how long the agent has been idle. An agent that works shows it within minutes.
    @Test(arguments: AgentKind.main, ["UserPromptSubmit", "ToolRequest"]) mutating func openingYawnDoesNotReviveAnOldTurn(agent: AgentKind, last: String) {
        now = 4000
        let slept = asleep(agent, until: 5000, [event("UserPromptSubmit", 0, agent), event(last, 1, agent)]) { _ in [] }
        #expect(slept.first.map { $0 < 4310 } ?? false && slept.count > 340)
        // One that streams an answer goes on.
        tracker = SessionTracker(); now = 4000; share = 0.0025
        #expect(asleep(agent, until: 5000, [event("UserPromptSubmit", 0, agent)]) { _ in [] }.isEmpty)
    }
}
