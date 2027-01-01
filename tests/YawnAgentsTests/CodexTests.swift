import Foundation
import Testing
import YawnCore
@testable import YawnAgents

// What Codex 0.180.0 sends, from its public source: core/src/hook_runtime.rs and hook_runtime/sampling.rs.

private func event(_ name: String, _ seconds: Double, turn: String? = "1", by: String? = nil, chat: String = "a") -> AgentEvent {
    AgentEvent(agent: .codex, session: chat, event: name, time: 1_000_000 + seconds, total: 7000 + seconds, awake: 5000 + seconds,
               boot: "b", pid: 7, started: 7, by: by, turn: turn)
}
private func command(from start: Double, to end: Double, at now: Double) -> [AgentProcess.Command] {
    now > start + 1 && now < end ? [.init(pid: 9, started: 5000 + start, cpu: 0, listens: false)] : []
}

/// A closed Mac with one Codex process, looked at every 2 s.
private struct Mac {
    var tracker = SessionTracker(), now = 0.0
    /// The seconds since the first event in which it would sleep, and those with a question.
    var asleep: [Double] = [], asking: [Double] = []

    /// Keeps one event of each kind, as the events folder does.
    @discardableResult
    mutating func run(until end: Double, _ events: [AgentEvent], commands: (Double) -> [AgentProcess.Command] = { _ in [] }) -> [AgentSession] {
        var sessions: [AgentSession] = []
        while now < end {
            now += 2
            var latest: [String: AgentEvent] = [:]
            for event in events where event.awake <= 5000 + now { latest["\(event.session) \(event.event) \(event.by ?? "")"] = event }
            sessions = tracker.sessions(events: Array(latest.values), processes: [AgentProcess(agent: .codex, pid: 7, started: 7, commands: commands(now))],
                                        hooked: [.codex], clock: Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b"))
            if !latest.isEmpty, case .allowSleep = decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(),
                                         now: Date(timeIntervalSince1970: 1_000_000 + now)) { asleep.append(now) }
            if sessions.contains(where: { $0.question != nil }) { asking.append(now) }
        }
        return sessions
    }
}

/// Codex sends no Stop after a review, or after it only shortened the chat.
@Suite struct CodexReviewTests {
    /// The reviewer's events have the chat's session, a turn of their own and no subagent.
    private let review = [event("UserPromptSubmit", 100, turn: "r"), event("PreModelRequest", 101, turn: "r"), event("ReviewRequestDone", 120, turn: "r"),
                          event("PreModelRequest", 125, turn: "r"), event("ReviewRequestDone", 300, turn: "r")]
    private let turn = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestDone", 20), event("Stop", 21)]

    @Test(arguments: [true, false]) func aFinishedReviewLetsTheMacSleep(afterATurn: Bool) throws {
        var mac = Mac()
        mac.run(until: 2000, (afterATurn ? turn : []) + review)
        let first = try #require(mac.asleep.first)
        #expect((880...1000).contains(first), "10 minutes after its last answer, not an hour, but it slept at \(first)")
        #expect(mac.asleep.count == Int((2000 - first) / 2) + 1)
    }

    @Test func aReviewIsNotCutOff() {
        var thinking = Mac(), testing = Mac(), tool = Mac()
        thinking.run(until: 3500, Array(review.prefix(4)))
        #expect(thinking.asleep.isEmpty, "waits for the model")
        testing.run(until: 3000, review + [event("PreModelRequest", 3000, turn: "r")]) { command(from: 301, to: 2995, at: $0) }
        #expect(testing.asleep.isEmpty, "runs the tests")
        tool.run(until: 880, review + [event("PreModelRequest", 880, turn: "r")])
        #expect(tool.asleep.isEmpty, "uses a tool that is no command")
    }

    /// Another thread's answer says nothing about a tool that the chat itself waits for, or a subagent.
    @Test func aThreadBesideATurnShortensNothing() {
        var chat = Mac(), subagent = Mac()
        chat.run(until: 3000, Array(turn.prefix(3)) + [event("PreModelRequest", 25, turn: "x"), event("ReviewRequestDone", 30, turn: "x")])
        #expect(chat.asleep.isEmpty)
        subagent.run(until: 3000, review + [event("PreModelRequest", 290, turn: "s", by: "s")])
        #expect(subagent.asleep.isEmpty)
    }

    @Test func escEndsAReview() {
        var mac = Mac()
        mac.run(until: 1000, Array(review.prefix(4)) + [event("Interrupt", 200, turn: "2"), event("ReviewRequestDone", 201, turn: "r")])
        #expect(mac.asleep.first == 500)
    }

    /// `/compact`, also as the first thing in a chat that was opened again, or after a turn that failed.
    @Test(arguments: [0, 1, 2]) func shorteningTheChatIsNoTurn(before: Int) {
        let failed = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestFailed", 5)]
        var mac = Mac()
        mac.run(until: 1000, [[], turn, failed][before] + [event("PreModelRequest", 100, turn: "c"), event("CompactionDone", 130, turn: "c")])
        #expect(mac.asleep.first == 430)
    }

    @Test func shorteningTheChatEndsNoTurn() {
        var first = Mac(), middle = Mac()
        first.run(until: 3000, [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("CompactionDone", 30), event("PreModelRequest", 31)])
        middle.run(until: 3000, Array(turn.prefix(3)) + [event("CompactionDone", 30)])
        #expect(first.asleep.isEmpty && middle.asleep.isEmpty)
    }
}

/// A subagent asks for permission, and nobody answers, while the chat itself waits for a long answer.
@Suite struct CodexQuestionBesideTheChatTests {
    private let before = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestDone", 9), event("PreModelRequest", 5, by: "s"),
                          event("ModelRequestDone", 60, by: "s"), event("PreModelRequest", 20), event("PermissionRequest", 62, by: "s")]

    @Test func theLongAnswerIsNotCutOff() {
        var mac = Mac()
        let after = [event("ModelRequestDone", 900), event("PreModelRequest", 1210), event("ModelRequestDone", 1300), event("Stop", 1301)]
        mac.run(until: 1700, before + after) { command(from: 902, to: 1205, at: $0) }
        #expect(mac.asleep.first == 1602, "5 minutes after the end")
        #expect(mac.asking.contains(880), "the question stays")
    }

    @Test(arguments: [("ModelRequestDone", nil), ("ModelRequestFailed", nil), ("Interrupt", nil), ("Interrupt", "s"), ("Stop", nil), ("PermissionRequest", nil)] as [(String, String?)])
    func itsEndBeginsTheWait(end: (event: String, by: String?)) {
        var mac = Mac()
        mac.run(until: 1000, before + [event(end.event, 600, by: end.by)])
        #expect(mac.asleep.first.map { (900...902).contains($0) } == true, "\(mac.asleep.first ?? 0)")
    }

    /// Nothing told its end. That holds no longer than a subagent's request.
    @Test func anEndThatGotLost() {
        var mac = Mac()
        mac.run(until: 4000, before)
        #expect(mac.asleep.first == 1820 && mac.asleep.count == (4000 - 1820) / 2 + 1)
    }

    /// The question isn't always the last news.
    @Test(arguments: ["SubagentStop", "ModelRequestFailed"]) func anotherSubagent(ends: String) {
        var mac = Mac()
        mac.run(until: 1500, before + [event("PreModelRequest", 30, by: "t"), event(ends, 100, by: "t")])
        #expect(mac.asleep.isEmpty)
    }
}

/// Without internet, Codex tries again after 5, 10, 20 and 40 seconds, and then every minute for as long as it runs.
@Suite struct CodexOfflineTests {
    private let before = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestDone", 9)]
    /// One try every minute, which fails after 3 seconds.
    private func tries(from start: Double, to end: Double, by: String? = nil) -> [AgentEvent] {
        stride(from: start, to: end, by: 63).flatMap { [event("PreModelRequest", $0, by: by), event("ModelRequestFailed", $0 + 3, by: by)] }
    }

    @Test(arguments: ["s", nil]) func theMacSleepsAfterTheUsualWait(by: String?) throws {
        var mac = Mac()
        mac.run(until: 3000, before + tries(from: 20, to: 3000, by: by))
        let first = try #require(mac.asleep.first)
        #expect((323...330).contains(first), "5 minutes after the first failure, but it slept at \(first)")
    }

    @Test func aShortOutageChangesNothing() {
        var thinking = Mac(), again = Mac()
        thinking.run(until: 1500, before + tries(from: 20, to: 200) + [event("PreModelRequest", 230)])
        #expect(thinking.asleep.isEmpty, "the last try got through, and the model thinks")
        let second = before + tries(from: 20, to: 200) + [event("PreModelRequest", 230), event("ModelRequestDone", 240)] + tries(from: 400, to: 1000)
        again.run(until: 1000, second)
        #expect(again.asleep.first == 704, "the next outage has a wait of its own")
    }

    /// Codex asks again after 1 to 4 seconds. The wait since the first time is long over then.
    @Test func anAnswerThatBreaksOffTwiceIsNotOver() {
        var mac = Mac()
        let broken = [(20.0, 400.0), (401, 781), (785, 1165)].flatMap { [event("PreModelRequest", $0), event("ModelRequestFailed", $1)] }
        mac.run(until: 1900, before + broken + [event("PreModelRequest", 1169), event("ModelRequestDone", 1549), event("Stop", 1550)])
        #expect(mac.asleep.first == 1850, "5 minutes after the end")
    }

    @Test func aNewMessageStartsAgain() {
        var mac = Mac()
        mac.run(until: 600, before + tries(from: 20, to: 250) + [event("UserPromptSubmit", 280, turn: "2")] + tries(from: 281, to: 600))
        #expect(mac.asleep.first == 584)
    }
}

/// With `/goal`, Codex goes on after a Stop, without a prompt.
@Suite struct CodexGoalTests {
    private let before = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestDone", 60), event("Stop", 61)]
    private let next = [event("PreModelRequest", 100, turn: "2"), event("ModelRequestDone", 110, turn: "2")]

    /// Nothing shows that such a tool runs: `clock.sleep`, or one from an MCP server that needs no approval.
    @Test func aLongToolInAGoalKeepsTheMacAwake() {
        var mac = Mac(), afterShortening = Mac(), reopened = Mac()
        mac.run(until: 1910, before + next + [event("PreModelRequest", 1910, turn: "2")])
        #expect(mac.asleep.isEmpty)
        let shortened = event("CompactionDone", 90, turn: "2")
        afterShortening.run(until: 1910, before + [event("PreModelRequest", 80, turn: "2"), shortened] + next)
        #expect(afterShortening.asleep.isEmpty)
        reopened.run(until: 1910, [shortened] + next)
        #expect(reopened.asleep.isEmpty)
    }

    /// In Persistent mode, which `/goal` turns on, Codex waits with `clock.sleep` between two looks at something, up to 12 hours.
    @Test func aRestInAGoalKeepsTheMacAwake() {
        let end = 110 + 2.9 * 3600, rest = before + next, goesOn = [event("PreModelRequest", end, turn: "2")]
        var mac = Mac(), beside = Mac(), helped = Mac()
        mac.run(until: end, rest + goesOn)
        #expect(mac.asleep.isEmpty)
        beside.run(until: end, rest + goesOn + [event("UserPromptSubmit", 200, chat: "b"), event("Stop", 210, chat: "b")])
        #expect(beside.asleep.isEmpty, "another chat in the same app is done")
        helped.run(until: end, rest + goesOn + [event("PreModelRequest", 200, turn: "s", by: "s"), event("SubagentStop", 300, turn: "s", by: "s")])
        #expect(helped.asleep.isEmpty)
    }

    /// The same events are left if the end of the turn got lost.
    @Test func aForgottenGoalLetsTheMacSleep() throws {
        var mac = Mac(), reopened = Mac()
        mac.run(until: 20_000, before + next)
        #expect(mac.asleep.first == 10_912 && mac.asleep.last == 20_000)
        reopened.now = 9000     // Yawn is opened again
        reopened.run(until: 20_000, before + next)
        #expect(try #require(reopened.asleep.first) <= 10_912 && reopened.asleep.last == 20_000)
    }

    /// It waits for the user, or for a request that will never end.
    @Test func anHourIsEnoughForAnythingElse() {
        var asked = Mac(), hangs = Mac()
        asked.run(until: 5000, before + [event("OpenQuestion", 90, turn: "2")] + next)
        #expect(asked.asleep.first == 3712)
        hangs.run(until: 5000, before + next + [event("PreModelRequest", 120, turn: "2")])
        #expect(hangs.asleep.first == 3722)
    }

    /// A question stays at an hour, also if a subagent asks it, or if it comes a moment before the end of the answer.
    @Test func aQuestionIsNoRest() throws {
        var helper = Mac(), early = Mac()
        helper.run(until: 13_000, before + next + [event("PreModelRequest", 112, turn: "s", by: "s"), event("PermissionRequest", 130, turn: "s", by: "s")])
        #expect(try #require(helper.asleep.first) <= 3732)
        early.run(until: 13_000, before + next.dropLast() + [event("PermissionRequest", 109, turn: "2")] + next.suffix(1))
        #expect(try #require(early.asleep.first) <= 3712)
    }

    @Test func theMacSleepsAfterTheGoal() {
        var mac = Mac()
        mac.run(until: 1000, before + next + [event("Stop", 200, turn: "2")])
        #expect(mac.asleep.first == 500)
    }

    /// Without a new turn it is something that went on after the reply. An older Yawn saved no turns.
    @Test(arguments: ["1", nil]) func theSameTurnStaysOver(turn: String?) {
        var mac = Mac()
        mac.run(until: 1000, before.dropLast() + [event("Stop", 61, turn: turn), event("PreModelRequest", 100, turn: turn), event("ModelRequestDone", 110, turn: turn)])
        #expect(mac.asleep.first == 410)
    }

    @Test func aSubagentStartsNoTurn() {
        var mac = Mac()
        mac.run(until: 1000, before + [event("PreModelRequest", 100, turn: "s", by: "s"), event("SubagentStop", 150, turn: "s", by: "s")])
        #expect(mac.asleep.first == 450)
    }
}

/// Somebody sets Yawn up while Codex works, and closes the lid. Codex tells Yawn about it from the next answer on. It waits 3 s
/// for Yawn's program, and the first start of that can take longer on a busy Mac. Then the end of the answer is all that comes.
@Suite struct CodexApprovedInTheMiddleTests {
    private let first = [event("ModelRequestDone", 10)]

    @Test func theCommandAfterItKeepsTheMacAwake() {
        var mac = Mac(), shortened = Mac()
        let test = { YawnAgentsTests.command(from: 11, to: 1800, at: $0) }
        mac.run(until: 2090, first + [event("PreModelRequest", 1801), event("ModelRequestDone", 1810), event("Stop", 1811)], commands: test)
        #expect(mac.asleep.isEmpty)
        shortened.run(until: 1800, first + [event("CompactionDone", 9)], commands: test)
        #expect(shortened.asleep.isEmpty)
        var review = Mac()
        review.run(until: 1800, [event("ReviewRequestDone", 10, turn: "r")], commands: test)
        #expect(review.asleep.isEmpty)
    }

    @Test func theMacSleepsIfThatWasTheEnd() {
        var mac = Mac()
        mac.run(until: 1000, first + [event("Stop", 11)])
        #expect(mac.asleep.first == 312)
        var closed = Mac()
        closed.run(until: 1000, [event("SessionEnd", 9)] + first)
        #expect(closed.asleep.contains(20), "the last answer was still being saved when the chat was closed")
    }
}

/// Codex asks for approval before another model decides, and doesn't say that nobody else has to.
@Suite struct CodexApprovalTests {
    private func asked(_ name: String = "PermissionRequest") -> [AgentEvent] {
        [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("ModelRequestDone", 9), event(name, 10)]
    }

    @Test func whatCodexApprovesItselfIsNoQuestion() {
        var command = Mac(), tool = Mac(), refused = Mac()
        command.run(until: 60, asked() + [event("PreModelRequest", 50)]) { YawnAgentsTests.command(from: 18, to: 50, at: $0) }
        tool.run(until: 28, asked("ToolRequest"))
        refused.run(until: 60, asked() + [event("PreModelRequest", 22)])
        #expect(command.asking.isEmpty && tool.asking.isEmpty && refused.asking.isEmpty)
    }

    @Test(arguments: ["PermissionRequest", "ToolRequest"]) func aRealQuestionShowsAfter20Seconds(name: String) {
        var mac = Mac()
        #expect(mac.run(until: 28, asked(name)).map(\.state) == [.working])
        let later = mac.run(until: 400, asked(name))
        #expect(mac.asking == Array(stride(from: 30, through: 400, by: 2)))
        #expect(later.first?.question?.asked == 5010, "the same question, whenever it is shown")
        // The 5 minutes still count from when Codex asked. An approved tool may be running.
        #expect(mac.asleep.first == (name == "PermissionRequest" ? 310 : nil))
    }

    /// `request_user_input` always means the user.
    @Test func codexsOwnQuestionShowsAtOnce() {
        var mac = Mac(), subagent = Mac()
        mac.run(until: 20, asked("PreToolUse"))
        #expect(mac.asking.first == 10)
        subagent.run(until: 20, asked("PreToolUse") + [event("PermissionRequest", 8, by: "s")])
        #expect(subagent.asking.first == 10, "whoever else asks")
    }
}

/// The newer models ask and go on. The answer is a prompt, also in the middle of the turn.
@Suite struct CodexOpenQuestionTests {
    @Test(arguments: [true, false]) func staysUntilThePrompt(turnEnds: Bool) throws {
        let events = [event("UserPromptSubmit", 0), event("PreModelRequest", 1), event("OpenQuestion", 10), event("PreModelRequest", 11)]
            + (turnEnds ? [event("ModelRequestDone", 60), event("Stop", 60)] : [])
        var mac = Mac()
        let asking = mac.run(until: 100, events)
        #expect(asking.first?.state == (turnEnds ? .waitingForUser : .working))
        #expect(mac.asking.first.map { $0 <= 12 } ?? false && mac.asking.last == 100)
        let answered = mac.run(until: 200, events + [event("UserPromptSubmit", 101, turn: turnEnds ? "2" : "1")])
        #expect(answered.first?.state == .working && mac.asking.last == 100)
    }
}

/// In Terminal, Codex runs a server in the background that does the work. The window's own program only draws, and that is busy enough to look like work.
@Suite struct CodexServerTests {
    private let turn = [event("UserPromptSubmit", 1), event("Stop", 300)]

    /// The server (7), which sends the events, and another Codex (8), looked at every 2 s. `busy` is until when that one is.
    private func look(until end: Double, busy: Double, as role: AgentProcess.Role = .window, started: Double = 800, server: Bool = true, _ events: [AgentEvent]) -> [AgentSession] {
        var tracker = SessionTracker(), sessions: [AgentSession] = []
        tracker.expected = [.codex: 500]
        for now in stride(from: 2, through: end, by: 2) {
            var latest: [String: AgentEvent] = [:]
            for event in events where event.awake <= 5000 + now { latest[event.event] = event }
            sessions = tracker.sessions(events: Array(latest.values), processes: [AgentProcess(agent: .codex, pid: 7, started: 7, role: server ? .server : .worker),
                                                                                  AgentProcess(agent: .codex, pid: 8, started: started, cpu: min(now, busy) * 0.02, role: role)],
                                        hooked: [.codex], clock: Clock(now: Moment(time: 1_000_000 + now, total: 7000 + now, awake: 5000 + now), boot: "b"))
        }
        return sessions
    }

    @Test func drawingALongAnswerIsNoWork() {
        #expect(look(until: 298, busy: 298, turn).map(\.state) == [.working])
        #expect(look(until: 304, busy: 300, turn).map(\.state) == [.waitingForUser])
        #expect(look(until: 600, busy: 600, turn).map(\.state) == [.waitingForUser], "typing for minutes")
    }

    /// While a model thinks for minutes, the server itself does nothing.
    @Test func workThatNothingTellsAboutIsStillNoticed() {
        let guessed: [AgentSession.State] = [.waitingForUser, .working]
        #expect(look(until: 600, busy: 600, []).map(\.state) == [.working], "the server tells nothing")
        #expect(look(until: 600, busy: 600, started: 400, turn).map(\.state) == guessed, "a window from before Yawn")
        #expect(look(until: 600, busy: 600, as: .worker, turn).map(\.state) == guessed, "one that does its own work")
        #expect(look(until: 600, busy: 600, server: false, turn).map(\.state) == guessed, "no server")
    }

    @Test(arguments: [
        ("app-server --listen unix://", AgentProcess.Role.server), ("-c features.x=true app-server --listen ws://127.0.0.1:1", .server),
        ("-c features.x=true app-server --analytics-default-enabled", .worker), ("app-server", .worker),
        ("-c features.x=true exec-server --remote https://example.com --environment-id x", .hand), ("exec --json x", .worker), ("--no-daemon resume --last", .worker), ("resume --last", .window), ("", .window),
    ]) func tellsThemApart(arguments: String, role: AgentProcess.Role) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-test-\(UUID())"), run = Process()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        run.executableURL = folder.appending(path: "codex")
        try FileManager.default.copyItem(at: HookTests.hook, to: run.executableURL!)       // any program will do
        run.arguments = arguments.split(separator: " ").map(String.init)
        run.standardInput = Pipe()
        try run.run()
        kill(run.processIdentifier, SIGSTOP)                                                // or it would end after 2 seconds
        let found = ProcessSnapshot.now().first { $0.pid == run.processIdentifier }
        kill(run.processIdentifier, SIGKILL); run.waitUntilExit()
        #expect(found?.role == role)
    }
}
