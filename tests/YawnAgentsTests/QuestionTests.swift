import Foundation
import os
import Testing
import YawnCore
@testable import YawnAgents

private func event(_ name: String, _ seconds: Double, by: String? = nil) -> AgentEvent {
    AgentEvent(agent: .claude, session: "s", event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 1, by: by)
}

/// How many seconds after the start the question was asked, 20 seconds in.
private func question(_ events: [(String, Double)], commandAt: Double? = nil) -> Double? {
    var tracker = SessionTracker()
    let commands = commandAt.map { [AgentProcess.Command(pid: 9, started: 5000 + $0, cpu: 0, listens: false)] } ?? []
    let clock = Clock(now: Moment(time: 1_000_020, total: 7020, awake: 5020), boot: "b")
    let session = tracker.sessions(events: [event("UserPromptSubmit", 0)] + events.map { event($0.0, $0.1) },
                                   processes: [AgentProcess(agent: .claude, pid: 7, started: 1, commands: commands)], hooked: [.claude], clock: clock).first
    #expect(session?.question.map { $0.pid == 7 && $0.started == 1 } ?? true)
    return session?.question.map { $0.asked - 5000 }
}

@Test func onlyRealQuestionsCount() {
    #expect(question([]) == nil)
    #expect(question([("Stop", 5)]) == nil, "done isn't a question")
    #expect(question([("Stop", 5), ("IdleReminder", 9)]) == nil)
    #expect(question([("IdleReminder", 9)]) == nil)
    #expect(question([("ModelRequestFailed", 9)]) == nil)
    #expect(question([("Notification", 6)]) == 6)
}

@Test func aReminderIsTheSameQuestion() {
    #expect(question([("PermissionRequest", 5), ("RequestReminder", 11)]) == 5)
    #expect(question([("ToolRequest", 5), ("RequestReminder", 11)]) == 5)
}

@Test func anAnswerEndsTheQuestion() {
    #expect(question([("PermissionRequest", 5), ("PostToolBatch", 11)]) == nil)
    #expect(question([("ToolRequest", 5), ("PostToolBatch", 11)]) == nil)
    #expect(question([("PermissionRequest", 5)], commandAt: 8) == nil, "approved, so it runs")
    #expect(question([("PermissionRequest", 5)], commandAt: 3) == 5, "that one was running before")
    #expect(question([("PostToolBatch", 1), ("RequestReminder", 11)], commandAt: 3) == 11, "the running command itself asks, for the network")
}

/// Nothing says when a command is approved, and the lid may be closed right after. An old question matters as much as a new one.
/// Here the next look for any other reason would come after hours, so this ends only because Yawn keeps looking.
@Test(.timeLimit(.minutes(5)), arguments: [10.0, 7000]) func approvalIsNoticedWithinSeconds(age: Double) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder), now = Clock.read()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
    for (name, seconds) in [("UserPromptSubmit", age + 1), ("PermissionRequest", age)] {
        let event = AgentEvent(agent: .claude, session: "s", event: name, time: now.now.time - seconds, total: now.now.total - seconds,
                               awake: now.now.awake - seconds, boot: now.boot, pid: 7, started: 1)
        try JSONEncoder().encode(event).write(to: paths.events.appending(path: "claude_s_\(name).json"))
    }
    let monitor = AgentMonitor(paths: paths, pace: .init(working: 0.05, waiting: 9999, idle: 9999), hooksWork: { _ in true }, processes: {
        let approved = Clock.read().now.awake - now.now.awake > 0.5
        return [AgentProcess(agent: .claude, pid: 7, started: 1, commands: approved ? [.init(pid: 9, started: now.now.awake + 0.5, cpu: 0, listens: false)] : [])]
    })
    for await list in monitor.sessions() where list.first?.runningCommands == 1 { break }
}

/// Before a closed Mac may sleep. No event says that this command began, and the next look would only come after hours.
@Test(.timeLimit(.minutes(5))) func aLookFindsWhatNoEventSaid() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())"), began = OSAllocatedUnfairLock(initialState: false)
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder), now = Clock.read()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
    let event = AgentEvent(agent: .claude, session: "s", event: "Stop", time: now.now.time, total: now.now.total, awake: now.now.awake, boot: now.boot, pid: 7, started: 1)
    try JSONEncoder().encode(event).write(to: paths.events.appending(path: "claude_s_Stop.json"))
    let monitor = AgentMonitor(paths: paths, pace: .init(working: 9999, waiting: 9999, idle: 9999, report: 9999), hooksWork: { _ in true }, processes: {
        [AgentProcess(agent: .claude, pid: 7, started: 1, commands: began.withLock { $0 } ? [.init(pid: 9, started: now.now.awake, cpu: 0, listens: false)] : [])]
    })
    #expect(await monitor.look() == nil, "nobody listens yet")
    var updates = monitor.sessions().makeAsyncIterator()
    #expect(await updates.next()?.first?.isBusy == false)
    began.withLock { $0 = true }
    #expect(await monitor.look()?.first?.isBusy == true)
    #expect(await updates.next()?.first?.isBusy == true, "those who listen hear of it too")
}

/// While it is listed, Yawn looks every 2 seconds and so notices the answer.
@Test(arguments: [true, false]) func aQuestionStaysForADay(processKnown: Bool) {
    func unknown(_ event: AgentEvent) -> AgentEvent { var event = event; event.pid = nil; event.started = nil; return event }
    var tracker = SessionTracker(), listed: [Double] = []
    for hours in stride(from: 0.0, to: 30, by: 0.05) {
        let now = hours * 3600, clock = Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b")
        let sessions = tracker.sessions(events: [event("UserPromptSubmit", 0), event("PermissionRequest", 0)].map { processKnown ? $0 : unknown($0) },
                                        processes: processKnown ? [AgentProcess(agent: .claude, pid: 7, started: 1)] : [],
                                        hooked: [.claude], clock: clock)
        if sessions.first?.question != nil { listed.append(hours) }
    }
    let hours = processKnown ? 24.0 : 2         // the agent may be long gone
    #expect(listed.last.map { abs($0 - hours) < 0.1 } ?? false)
}

/// Subagents send the same events as the chat itself, in the same session.
@Suite struct SubagentQuestionTests {
    /// The question that is listed 100 seconds in, and whether the session counts as working.
    private func look(_ events: [AgentEvent], commandAt: Double? = nil) -> (asked: Double?, working: Bool) {
        var tracker = SessionTracker()
        let commands = commandAt.map { [AgentProcess.Command(pid: 9, started: 5000 + $0, cpu: 0, listens: false)] } ?? []
        let session = tracker.sessions(events: [event("UserPromptSubmit", 0)] + events, processes: [AgentProcess(agent: .claude, pid: 7, started: 1, commands: commands)],
                                       hooked: [.claude], clock: Clock(now: Moment(time: 1_000_100, total: 7100, awake: 5100), boot: "b"))[0]
        return (session.question.map { $0.asked - 5000 }, session.state == .working)
    }

    @Test(arguments: [nil, "one"]) func stepsOfOthersDontAnswer(asker: String?) {
        let asked = [event("PostToolBatch", 5, by: "one"), event("PostToolBatch", 6, by: "two"), event("PermissionRequest", 10, by: asker)]
        #expect(look(asked).asked == 10)
        #expect(look(asked + [event("RequestReminder", 16), event("PostToolBatch", 20, by: "two")]) == (10, true))
        #expect(look(asked + [event("PostToolBatch", 20, by: asker), event("PostToolBatch", 21, by: "two")]) == (nil, true), "answered")
        #expect(look(asked + [event("PostToolBatch", 20, by: "two"), event("SubagentStop", 30, by: "two")]) == (10, false), "only the question is left")
        #expect(look(asked + [event("Interrupt", 20)]) == (nil, false))
    }

    @Test func approvalWhileOthersWork() {
        let asked = [event("PermissionRequest", 10), event("PostToolBatch", 6, by: "one")]
        #expect(look(asked, commandAt: 15).asked == 10, "it may be the subagent's own")
        #expect(look(asked + [event("PostToolBatch", 20, by: "one")], commandAt: 15).asked == nil, "that one went on, so it isn't")
        #expect(look(asked + [event("PostToolBatch", 20, by: "one")], commandAt: 25).asked == 10)
        #expect(look(asked + [event("SubagentStop", 20, by: "one")], commandAt: 25).asked == nil)
        let subagent = [event("PostToolBatch", 5), event("PermissionRequest", 10, by: "one")]
        #expect(look(subagent, commandAt: 15).asked == nil, "the chat only waits for its subagent")
        #expect(look(subagent + [event("PostToolBatch", 12)], commandAt: 15).asked == 10, "it goes on beside it, so it may be the chat's own")
    }

    /// The user's own hook can send it back to work, and nothing says so before its next step. A closed Mac must not sleep until then.
    @Test func whoHandedOverStillCountsAsWork() {
        var last = event("PostToolBatch", 21, by: "one"); last.handedOver = true
        var end = event("Stop", 10), stopped = event("SubagentStop", 20, by: "one")
        end.tasks = 1; end.shells = 0; stopped.tasks = 0; stopped.shells = 0
        #expect(look([end, stopped, last]).working)
        #expect(look([event("PermissionRequest", 30), stopped, last], commandAt: 40) == (nil, false))
    }

    /// Older versions of Yawn left such files behind, and those don't say what they are. The end of a turn without subagents settles them.
    @Test func oldLeftoversEndWithTheTurn() {
        var end = event("Stop", 10); end.tasks = 0; end.shells = 0
        let old = [event("SubagentStop", 4, by: "two"), event("PostToolBatch", 5, by: "one"), end]
        #expect(!look(old).working)
        #expect(look(old + [event("PermissionRequest", 30)], commandAt: 40).asked == nil)
    }

    @Test func twoQuestions() {
        let both = [event("PermissionRequest", 10, by: "one"), event("ToolRequest", 12, by: "two")]
        #expect(look(both).asked == 10)
        #expect(look(both + [event("PostToolBatch", 20, by: "one")]).asked == 12)
        #expect(look(both + [event("SubagentStop", 20, by: "two")]).asked == 10)
    }

    /// An MCP tool may be running since it was asked for, whatever the subagents do.
    @Test func aToolThatMayBeRunningStillCounts() {
        let asked = [event("PostToolBatch", 5, by: "one"), event("ToolRequest", 10)]
        #expect(look(asked + [event("SubagentStop", 20, by: "one")]) == (10, true))
        #expect(look(asked + [event("PermissionRequest", 20, by: "one")]) == (10, true))
        #expect(look(asked + [event("PermissionRequest", 20, by: "one"), event("PostToolBatch", 30)]).asked == 20)
    }

    /// The agent was killed while a subagent asked, and the chat goes on in a new process.
    @Test func questionsEndWithTheirProcess() {
        func later(_ name: String, _ seconds: Double, pid: pid_t?) -> AgentEvent {
            var event = event(name, seconds)
            event.pid = pid; event.started = pid.map { _ in 1 }
            return event
        }
        var old = event("ToolRequest", 10, by: "one")
        old.pid = 6
        #expect(look([old, event("PostToolBatch", 30)]) == (nil, true))
        #expect(look([old, event("PermissionRequest", 30)]) == (30, false))
        #expect(look([event("PermissionRequest", 10), later("RequestReminder", 16, pid: nil)]).asked == 10, "the process wasn't found")
        #expect(look([later("PermissionRequest", 10, pid: nil), event("PostToolBatch", 30, by: "one")]).asked == 10)
    }

    /// One that works on in the background may ask after the chat's reply. The reply says if none is left.
    @Test func afterTheReply() {
        var reply = event("Stop", 20)
        reply.tasks = 1
        #expect(look([event("PermissionRequest", 10, by: "one"), reply]).asked == 10)
        reply.tasks = 0
        #expect(look([event("PermissionRequest", 10, by: "one"), reply]).asked == nil)
    }
}
