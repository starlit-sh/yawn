import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// A pretend Mac with its lid closed. Looks every 2 s, as the monitor does, and uses the real tracker and the real rule.
private struct Mac {
    var tracker = SessionTracker()
    var events: [AgentEvent] = []
    /// When Yawn would have let the Mac sleep, in seconds, and what it listed at the end.
    var slept: [Double] = [], last: [AgentSession] = []

    static func event(_ name: String, _ at: Double, _ agent: AgentKind = .claude, session: String = "s", pid: pid_t = 7, by: String? = nil,
                      shells: Int? = nil, tasks: Int? = nil) -> AgentEvent {
        AgentEvent(agent: agent, session: session, event: name, time: 1_000_000 + at, total: 7000 + at, awake: 5000 + at, boot: "b",
                   pid: pid, started: Double(pid), by: by, shells: shells, tasks: tasks)
    }
    static func process(_ agent: AgentKind = .claude, pid: pid_t = 7, cpu: Double = 0, commands: [AgentProcess.Command] = []) -> AgentProcess {
        AgentProcess(agent: agent, pid: pid, started: Double(pid), cpu: cpu, commands: commands)
    }
    static func command(_ pid: pid_t = 9, at: Double, cpu: Double) -> AgentProcess.Command { .init(pid: pid, started: 5000 + at, cpu: cpu, listens: false) }

    /// Only the newest event of each kind is there, as in the folder.
    mutating func run(from: Double = 0, until end: Double, _ processes: (Double) -> [AgentProcess]) {
        for t in stride(from: from, through: end, by: 2) {
            var files: [String: AgentEvent] = [:]
            for e in events where e.awake <= 5000 + t {
                if e.event == "SessionEnd" { files = files.filter { $0.value.session != e.session } }
                if e.event == "SubagentStop" { files = files.filter { $0.value.by != e.by } }
                files["\(e.agent) \(e.session) \(e.event) \(e.event == "SubagentStop" ? "" : e.by ?? "")"] = e
            }
            last = tracker.sessions(events: Array(files.values), processes: processes(t), hooked: [.claude, .codex],
                                    clock: Clock(now: Moment(time: 1_000_000 + t, total: 7000 + t, awake: 5000 + t), boot: "b"))
            if case .allowSleep = decide(sessions: last, phoneSeen: nil, mac: MacState(lidClosedSince: .distantPast), settings: YawnSettings(),
                                         now: Date(timeIntervalSince1970: 1_000_000 + t)) { slept.append(t) }
        }
    }
}

@Suite struct AwakeTests {
    /// `claude -p "one"; claude -p "two"` or `codex exec`, with 20 s in between (a push, a test, starting up).
    @Test(arguments: AgentKind.main, [true, false]) func aScriptThatStartsAnAgentSeveralTimes(agent: AgentKind, tells: Bool) {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1, agent, session: "one"), Mac.event("Stop", 60, agent, session: "one"),
                      Mac.event("UserPromptSubmit", 81, agent, session: "two", pid: 8)]
        if tells { mac.events.append(Mac.event("SessionEnd", 60.2, agent, session: "one")) }
        mac.run(from: 2, until: 120) { t in t < 61 ? [Mac.process(agent)] : t > 79 ? [Mac.process(agent, pid: 8)] : [] }
        #expect(mac.slept.isEmpty)
    }

    /// The last run is over, so the Mac may sleep 5 minutes later, and nothing is left in the list after an hour.
    @Test(arguments: AgentKind.main, [true, false]) func aScriptThatIsDone(agent: AgentKind, tells: Bool) {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1, agent), Mac.event("Stop", 60, agent)]
        if tells { mac.events.append(Mac.event("SessionEnd", 60.2, agent)) }
        mac.run(from: 2, until: 3700) { t in t < 61 ? [Mac.process(agent)] : [] }
        #expect(mac.slept.first.map { (358...364).contains($0) } == true && mac.last.isEmpty)
        #expect(mac.slept == Array(stride(from: mac.slept[0], through: 3700, by: 2)))
    }

    /// Quitting Claude by hand after its answer, or an agent that crashed in the middle of its work, leaves nothing to wait for.
    @Test func quittingByHandEndsTheWait() {
        var mac = Mac()
        var end = Mac.event("SessionEnd", 70)
        end.byHand = true
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("Stop", 60), end]
        mac.run(from: 2, until: 72) { t in t < 71 ? [Mac.process()] : [] }
        #expect(mac.slept.contains(72))
        var crashed = Mac()
        crashed.events = [Mac.event("UserPromptSubmit", 1)]
        crashed.run(from: 2, until: 72) { t in t < 71 ? [Mac.process()] : [] }
        #expect(crashed.slept == [72])
    }

    /// Codex doesn't say who ended it. The wait still counts from its answer, not from the end.
    @Test func closingAnIdleAgentStartsNoNewWait() {
        var mac = Mac()
        var end = Mac.event("SessionEnd", 2000, .codex)
        end.idle = 1940
        mac.events = [Mac.event("UserPromptSubmit", 1, .codex), Mac.event("Stop", 60, .codex), end]
        mac.run(from: 1900, until: 2100) { t in t < 2000 ? [Mac.process(.codex)] : [] }
        #expect(mac.slept.count == 101)
    }

    /// Another Stop hook or `/goal` sends Claude back to work. The reply said that no commands are left, no new prompt
    /// follows, and the next event only comes after the first command, or a little after it.
    @Test func aCommandAfterAnotherHookSentClaudeBack() {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("Stop", 60, shells: 0, tasks: 0), Mac.event("PostToolBatch", 1275)]
        mac.run(from: 2, until: 1300) { t in [Mac.process(cpu: t * 0.0004, commands: t > 71 && t < 1270 ? [Mac.command(at: 70, cpu: (t - 70) * 0.8)] : [])] }
        #expect(mac.slept.isEmpty)
    }

    /// An idle agent that starts something short every 4 minutes doesn't keep the Mac awake.
    @Test func shortCommandsOfAnIdleAgentDoNotRestartTheWait() {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("Stop", 60, shells: 0, tasks: 0)]
        mac.run(from: 2, until: 3000) { t in
            let round = (t / 240).rounded(.down)
            return [Mac.process(commands: t - round * 240 < 20 ? [Mac.command(pid_t(100 + round), at: round * 240, cpu: 1)] : [])]
        }
        #expect(mac.slept.contains { $0 < 400 } && mac.slept.count > 1100)
    }

    /// The same while a subagent in the background is still busy. Its end lists no commands either.
    @Test func aSubagentThatEndsDoesNotHideThatCommand() {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("Stop", 60, shells: 0, tasks: 1), Mac.event("PostToolBatch", 100, by: "one"),
                      Mac.event("SubagentStop", 200, by: "one", shells: 0, tasks: 0), Mac.event("PostToolBatch", 1275)]
        mac.run(from: 2, until: 1300) { t in [Mac.process(cpu: t * 0.0004, commands: t > 71 && t < 1270 ? [Mac.command(at: 70, cpu: (t - 70) * 0.8)] : [])] }
        #expect(mac.slept.isEmpty)
    }

    /// And one that Claude waits for there: once it goes on after it, it works, and a pause of 5 minutes isn't the end.
    @Test func claudeThatWentOnIsNotDoneWhenASubagentIs() {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("Stop", 60, shells: 0, tasks: 0), Mac.event("PostToolBatch", 70),
                      Mac.event("PostToolBatch", 100, by: "one"), Mac.event("SubagentStop", 200, by: "one", shells: 0, tasks: 0)]
        mac.run(from: 2, until: 700) { t in [Mac.process(cpu: t * 0.006)] }
        #expect(mac.slept.isEmpty && mac.last.map(\.state) == [.working])
    }

    /// Two chats in ChatGPT. The older one was left with an MCP question for hours. Closing the newer one doesn't bring it back.
    @Test func closingAChatDoesNotReviveAnOlderOne() {
        var mac = Mac()
        var end = Mac.event("SessionEnd", 4700, .codex, session: "new")
        end.idle = 400
        mac.events = [Mac.event("UserPromptSubmit", 1, .codex, session: "old"), Mac.event("ToolRequest", 2, .codex, session: "old"),
                      Mac.event("UserPromptSubmit", 4000, .codex, session: "new"), Mac.event("Stop", 4300, .codex, session: "new"), end]
        // The process is busy while the new chat answers.
        mac.run(until: 9000) { t in [Mac.process(.codex, cpu: min(max(0, t - 4000), 300) * 0.01)] }
        #expect(stride(from: 4702.0, through: 9000, by: 2).allSatisfy(mac.slept.contains))
    }

    /// The chat asks while a subagent runs its first command, which isn't the one that was asked for.
    @Test func aQuestionWhileASubagentRunsItsFirstCommand() {
        var mac = Mac()
        mac.events = [Mac.event("UserPromptSubmit", 1), Mac.event("SubagentStart", 5, by: "one"), Mac.event("PermissionRequest", 10)]
        mac.run(from: 2, until: 200) { t in [Mac.process(commands: t > 16 ? [Mac.command(at: 15, cpu: t * 0.5)] : [])] }
        #expect(mac.last.first?.question != nil)
        // The subagent is done, so the next command is the approved one.
        mac.events.append(Mac.event("SubagentStop", 201, by: "one"))
        mac.run(from: 202, until: 220) { t in [Mac.process(commands: t > 210 ? [Mac.command(10, at: 209, cpu: t * 0.5)] : [])] }
        #expect(mac.last.first.map { $0.question == nil && $0.runningCommands == 1 } == true)
    }
}
