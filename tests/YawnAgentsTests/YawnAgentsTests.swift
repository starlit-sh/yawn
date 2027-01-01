import CryptoKit
import AppKit
import os
import Testing
import YawnCore
@testable import YawnAgents

/// A temporary stand-in for the home folder. Nothing here touches the real one.
private struct Sandbox {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)")
    var paths: AgentPaths { AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "it's Yawn")) }
    var program: URL { root.appending(path: "YawnHook") }
    var config: URL { paths.codex.appending(path: "config.toml") }
    var installer: HookInstaller {
        var installer = HookInstaller(paths: paths, program: program, codex: pretendCodex)
        installer.claudeCode = { AgentVersion(3, 0, 0) }
        return installer
    }

    /// Does what Codex's own program does with the plugin (seen with codex-cli 0.179.0).
    func pretendCodex(_ arguments: [String]) throws {
        let copy = paths.codex.appending(path: "plugins/cache/yawn/yawn")
        var toml = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        func drop(_ header: String) {
            var inside = false
            toml = toml.split(separator: "\n", omittingEmptySubsequences: false).filter {
                inside = $0 == header || (inside && $0.contains(/^\w+ =/))
                return !inside
            }.joined(separator: "\n")
        }
        switch arguments.dropFirst().prefix(2).joined(separator: " ") {
        case "marketplace add":
            #expect(FileManager.default.fileExists(atPath: arguments[3] + "/.agents/plugins/marketplace.json"))
            toml += "[marketplaces.yawn]\nsource_type = \"local\"\nsource = \"\(arguments[3])\"\n"
        case "marketplace remove":
            guard toml.contains("[marketplaces.yawn]") else { throw HookError.codexTooOld }
            drop("[marketplaces.yawn]")
        case "add yawn@yawn":
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: paths.yawn.appending(path: "codex-plugin/yawn"), to: copy.appending(path: "1.0.0"))
            drop("[plugins.\"yawn@yawn\"]")
            toml += "[plugins.\"yawn@yawn\"]\nenabled = true\n"
        case "remove yawn@yawn":
            try? FileManager.default.removeItem(at: copy)
            drop("[plugins.\"yawn@yawn\"]")
        default: Issue.record("Codex doesn't know \(arguments)")
        }
        try Data(toml.utf8).write(to: config)
    }

    /// What ChatGPT's "Trust all" on Yawn's page writes.
    func approve() throws {
        let file = paths.codex.appending(path: "plugins/cache/yawn/yawn/1.0.0/hooks/hooks.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: [[String: Any]]]]
        var toml = try String(contentsOf: config, encoding: .utf8)
        for (event, groups) in try #require(json?["hooks"]) {
            let name = event.replacing(/([a-z])([A-Z])/) { "\($0.1)_\($0.2)" }.lowercased()
            var identity = groups[0], handler = try #require((identity["hooks"] as? [[String: Any]])?.first)
            handler["async"] = false
            identity["hooks"] = [handler]
            identity["event_name"] = name
            let data = try JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys, .withoutEscapingSlashes])
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            toml += "\n[hooks.state.\"yawn@yawn:hooks/hooks.json:\(name):0:0\"]\ntrusted_hash = \"sha256:\(hash)\"\ntrusted_content_hash = \"sha256:1\"\n"
        }
        try Data(toml.utf8).write(to: config)
    }

    init() throws {
        for folder in [paths.claude, paths.codex, paths.events] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("program".utf8).write(to: program)
    }
    func write(_ text: String, _ agent: AgentKind) throws { try Data(text.utf8).write(to: paths.settings(agent)) }
    func text(_ agent: AgentKind) throws -> String { try String(contentsOf: paths.settings(agent), encoding: .utf8) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// A Mac that started 100,000 s ago.
private let start = Moment(time: 1_800_000_000, total: 100_000, awake: 100_000)

/// `after` seconds awake, then maybe a sleep, and maybe a changed clock.
private func clock(after: Double = 0, slept: Double = 0, clockMoved: Double = 0) -> Clock {
    Clock(now: Moment(time: start.time + after + slept + clockMoved, total: start.total + after + slept, awake: start.awake + after), boot: "boot")
}
private let now = Date(timeIntervalSince1970: start.time)

private func event(_ name: String, _ secondsAgo: Double, _ agent: AgentKind = .claude, session: String = "s",
                   pid: pid_t? = 1, shells: Int? = nil, tasks: Int? = nil) -> AgentEvent {
    AgentEvent(agent: agent, session: session, event: name, time: start.time - secondsAgo, total: start.total - secondsAgo,
               awake: start.awake - secondsAgo, boot: "boot", pid: pid, started: pid.map { Double($0) }, shells: shells, tasks: tasks)
}

private func process(_ agent: AgentKind, pid: pid_t = 1, parent: pid_t = 0, started: Double? = nil, cpu: Double = 0,
                     commands: [AgentProcess.Command] = []) -> AgentProcess {
    AgentProcess(agent: agent, pid: pid, parent: parent, started: started ?? Double(pid), cpu: cpu, commands: commands)
}

/// Started before everything else, unless said otherwise.
private func command(_ pid: pid_t = 50, started: Double = 0, cpu: Double = 0, listens: Bool = false, output: Double? = nil, steps: UInt64 = 0, isConnected: Bool = false, isDetached: Bool = false) -> AgentProcess.Command {
    .init(pid: pid, started: started, cpu: cpu, listens: listens, output: output, steps: steps, isConnected: isConnected, isDetached: isDetached)
}

extension SessionTracker {
    /// Looks every 2 s, as the monitor does, and returns the last answer.
    fileprivate mutating func watch(_ events: [AgentEvent], from: Double = 0, for seconds: Double, hooked: Set<AgentKind> = [.claude, .codex],
                                    processes: (Double) -> [AgentProcess]) -> [AgentSession] {
        var result: [AgentSession] = []
        for t in stride(from: from, through: from + seconds, by: 2) {
            result = sessions(events: events, processes: processes(t), hooked: hooked, clock: clock(after: t))
        }
        return result
    }
}

@Suite struct TrackerTests {
    private func look(_ events: [AgentEvent], _ processes: [AgentProcess]? = nil, _ time: Clock = clock()) -> [AgentSession] {
        var tracker = SessionTracker()
        let running = processes ?? AgentKind.main.filter { kind in events.contains { $0.agent == kind } }.map { process($0) }
        return tracker.sessions(events: events, processes: running, hooked: [.claude, .codex], clock: time)
    }

    @Test(arguments: AgentKind.main) func ordinaryTurn(agent: AgentKind) {
        let working = look([event("Stop", 90, agent), event("UserPromptSubmit", 30, agent), event("PreModelRequest", 5, agent)])
        #expect(working.map(\.state) == [.working])
        #expect(working[0].since == now.addingTimeInterval(-30))
        let done = look([event("UserPromptSubmit", 30, agent), event("Stop", 3, agent)])
        #expect(done.map(\.state) == [.waitingForUser])
        #expect(done[0].since == now.addingTimeInterval(-3))
    }

    @Test(arguments: ["PermissionRequest", "PreToolUse", "Interrupt", "StopFailure", "ModelRequestFailed", "Notification"])
    func waits(name: String) {
        #expect(look([event("UserPromptSubmit", 30), event(name, 3)]).map(\.state) == [.waitingForUser])
    }

    @Test func lateReminderDoesNotRestartTheGracePeriod() {
        let sessions = look([event("UserPromptSubmit", 90), event("Stop", 63, tasks: 1), event("Notification", 3)])
        #expect(sessions[0].since == now.addingTimeInterval(-63))
        #expect(sessions[0].runningCommands == 1)
    }

    @Test func workAfterTheTurn() {
        let turn = [event("UserPromptSubmit", 90, .codex), event("Stop", 60, .codex), event("PreModelRequest", 30, .codex)]
        #expect(look(turn).map(\.state) == [.working])
        for end in ["SubagentStop", "ModelRequestDone"] {
            #expect(look(turn + [event(end, 5, .codex)]).map(\.state) == [.waitingForUser])
            #expect(look([event("UserPromptSubmit", 90), event("PreModelRequest", 30), event(end, 5)]).map(\.state) == [.working])
        }
    }

    /// A subagent of Codex may wait for its model for more than 5 minutes after the chat's reply or Esc. Seen with 26.1218.
    @Test(arguments: ["Stop", "Interrupt", "PermissionRequest"]) func codexsSubagentsThinkOnAfterTheReply(end: String) {
        func by(_ id: String, _ name: String, _ secondsAgo: Double) -> AgentEvent { var e = event(name, secondsAgo, .codex); e.by = id; return e }
        let both = [event("UserPromptSubmit", 700, .codex), by("a", "PreModelRequest", 690), by("b", "PreModelRequest", 690)], reply = event(end, 600, .codex)
        #expect(decision(look(both + [reply])) == .hold(.agentsWorking))
        #expect(decision(look(both + [reply, by("a", "ModelRequestDone", 500)])) == .hold(.agentsWorking), "the other one goes on")
        for over in ["ModelRequestDone", "ModelRequestFailed", "SubagentStop"] {
            #expect(decision(look(both + [reply, by("a", over, 500), by("b", over, 400)])) == .allowSleep(.agentsDone))
        }
        #expect(decision(look(both + [event("Stop", 600, .codex), by("a", "ModelRequestDone", 500), by("b", "ModelRequestDone", 60)])) == .hold(.waitingForYou), "the wait begins at its end")
        // Its end got lost.
        #expect(decision(look([event("UserPromptSubmit", 1900, .codex), by("a", "PreModelRequest", 1890), event(end, 1880, .codex)])) == .allowSleep(.agentsDone))
    }

    @Test func requestTriedAgainAfterAFailure() {
        let failed = [event("UserPromptSubmit", 90, .codex), event("ModelRequestFailed", 60, .codex)]
        #expect(look(failed).map(\.state) == [.waitingForUser])
        #expect(look(failed + [event("PreModelRequest", 30, .codex), event("ModelRequestDone", 5, .codex)]).map(\.state) == [.working])
    }

    @Test func endedAndResumed() {
        var end = event("SessionEnd", 10)
        end.byHand = true
        let ended = [event("Stop", 30), end]
        #expect(look(ended).isEmpty)
        #expect(look(ended + [event("UserPromptSubmit", 5)]).map(\.state) == [.working])
    }

    /// Claude Code keeps commands and subagents going after `/clear`, `/resume` and `/branch`, and the new chat sends nothing before its first prompt.
    @Test func whatGoesOnAfterClearStillCounts() {
        var end = event("SessionEnd", 10)
        end.byHand = true
        let working = [process(.claude, commands: [command()])], ended = [event("Stop", 30, shells: 1), end]
        #expect(decision(look(ended, working)) == .hold(.agentsWorking))
        #expect(look(ended, [process(.claude)]).isEmpty)
        end.tasks = 1
        #expect(decision(look([event("Stop", 30, tasks: 1), end], [process(.claude)])) == .hold(.agentsWorking))
        #expect(look([event("Stop", 30, tasks: 1), end], [process(.claude)], clock(after: 3700)).isEmpty)
        #expect(look([event("Stop", 30, tasks: 1), end], []).isEmpty)
        // From its first event on, the new chat tells about both.
        let new = look([event("Stop", 30, tasks: 1), end, event("Stop", 5, session: "new", shells: 1, tasks: 0)], working)
        #expect(new.map(\.id) == ["claude-new"] && new[0].runningCommands == 1)
    }

    /// Codex says the same however it is closed, and Claude Code when its Terminal window is.
    @Test(arguments: AgentKind.main) func anAgentThatIsGoneIsNotWaiting(agent: AgentKind) {
        let done = [event("UserPromptSubmit", 60, agent), event("Stop", 30, agent)]
        #expect(decision(look(done)) == .hold(.waitingForYou))
        #expect(decision(look(done + [event("SessionEnd", 10, agent)], [])) == .hold(.agentEnded))
        #expect(decision(look(done + [event("SessionEnd", 10, agent)], []), after: 301) == .allowSleep(.agentsDone))
    }

    @Test func commandsStillRunning() {
        #expect(look([event("Stop", 5, .codex)], [process(.codex, commands: [command()])])[0].runningCommands == 1)
        #expect(look([event("PermissionRequest", 5)], [process(.claude, commands: [command()])])[0].runningCommands == 1)   // approved, now running
        #expect(look([event("Stop", 5, shells: 0, tasks: 0)], [process(.claude, commands: [command()])])[0].runningCommands == 0)
        #expect(look([event("Stop", 5, shells: 1, tasks: 1)], [process(.claude, commands: [command()])])[0].runningCommands == 2)
        #expect(look([event("Stop", 5, shells: 1, tasks: 0)], [process(.claude)])[0].runningCommands == 0)                  // it has finished since
        #expect(look([event("Stop", 5, pid: nil, shells: 1, tasks: 1)])[0].runningCommands == 2)
        // Nobody can tell what they do then, and it may be a server that was forgotten.
        #expect(look([event("Stop", 2.9 * 3600, pid: nil, shells: 1)]).first?.runningCommands == 1)
        #expect(look([event("Stop", 3.1 * 3600, pid: nil, shells: 1)]).isEmpty)
        let two = look([event("Stop", 50, .codex, session: "a"), event("Stop", 5, .codex, session: "b")], [process(.codex, commands: [command()])])
        #expect(two.map(\.runningCommands) == [0, 1])
    }

    @Test(arguments: AgentKind.main) func crashedAgentDisappears(agent: AgentKind) {
        let events = [event("UserPromptSubmit", 30, agent)]
        let other = process(agent, pid: 2, commands: [command()])          // another session of the same agent, hard at work
        #expect(look(events, [process(agent), other]).contains { $0.id == "\(agent.rawValue)-s" })
        // Yawn never saw it alive.
        #expect(!look(events, [other]).contains { $0.id == "\(agent.rawValue)-s" })
        // Its process ID was given to something else.
        #expect(!look(events, [process(agent, started: 99)]).contains { $0.id == "\(agent.rawValue)-s" })
        // Not recognised by the hook, so there is nothing to check.
        #expect(look([event("UserPromptSubmit", 30, agent, pid: nil)], []).count == 1)
    }

    @Test func sleepAndClockChangesInTheMiddleOfATurn() {
        let turn = [event("Stop", 60), event("UserPromptSubmit", 30)]
        #expect(look(turn, nil, clock(slept: 3 * 3600)).map(\.state) == [.working])
        for moved in [-3600.0, 3600] {
            let sessions = look(turn, nil, clock(clockMoved: moved))
            #expect(sessions.map(\.state) == [.working])
            #expect(sessions[0].since == now.addingTimeInterval(moved - 30))
        }
        // The clock went back an hour between the reply and the next prompt.
        var prompt = event("UserPromptSubmit", 30)
        prompt.time -= 3600
        #expect(look([event("Stop", 60), prompt], nil, clock(clockMoved: -3600)).map(\.state) == [.working])
        #expect(look([event("Stop", 60)], nil, clock(slept: 3 * 3600))[0].since == now.addingTimeInterval(-60))
    }

    /// Some networks take a request and never answer, and Codex waits for good. The sign in its window that it works keeps moving.
    @Test(arguments: AgentKind.main) func aRequestThatNeverEndsStopsCountingAfterThreeHours(agent: AgentKind) {
        let turn = [event("UserPromptSubmit", 0, agent)], hour = 3600.0
        func state(after end: Double, _ commands: @escaping (Double) -> [AgentProcess.Command] = { _ in [] }) -> [AgentSession.State] {
            var tracker = SessionTracker()
            return tracker.watch(turn, for: end) { [process(agent, cpu: $0 * 0.016, commands: commands($0))] }.map(\.state)
        }
        #expect(state(after: 2.9 * hour) == [.working])
        #expect(state(after: 3.1 * hour) == [])
        // It thinks about the result of a build that took 4 hours.
        let build = { (now: Double) in now > 10 && now < 4 * hour ? [command(started: start.awake + 10, cpu: now * 0.5)] : [] }
        #expect(state(after: 4.5 * hour, build) == [.working])
        #expect(state(after: 7.1 * hour, build) == [])
    }

    @Test func oldEvents() {
        let old = [event("UserPromptSubmit", 3700)]
        var quiet = SessionTracker(), busy = SessionTracker()
        #expect(quiet.watch(old, for: 3700) { _ in [process(.claude)] }.isEmpty)
        #expect(busy.watch(old, for: 3700) { [process(.claude, cpu: $0 * 0.0025)] }.map(\.state) == [.working])
        #expect(look([event("UserPromptSubmit", 7300, pid: nil)], []).isEmpty)
        var before = event("UserPromptSubmit", 30)
        before.boot = "previous"
        #expect(look([before]).isEmpty)
    }

    /// Blocked prompts and, before Claude 2.1.335, interrupts leave no event behind.
    @Test(arguments: AgentKind.main) func turnThatNeverSaysItEnded(agent: AgentKind) {
        var idle = SessionTracker(), streaming = SessionTracker(), command = SessionTracker()
        let events = [event("UserPromptSubmit", 0, agent)]
        #expect(idle.watch(events, for: 3500) { [process(agent, cpu: $0 * 0.001)] }.map(\.state) == [.working])
        #expect(idle.watch(events, from: 3502, for: 200) { [process(agent, cpu: $0 * 0.001)] }
            == [AgentSession(id: "\(agent.rawValue)-s", agent: agent, state: .waitingForUser, since: now)])
        #expect(streaming.watch(events, for: 9000) { [process(agent, cpu: $0 * 0.0025)] }.map(\.state) == [.working])
        // However quiet, and even if it has a port open, the agent is waiting for it.
        let own = YawnAgentsTests.command(started: start.awake + 1, listens: true)
        #expect(command.watch(events, for: 9000) { _ in [process(agent, commands: [own])] }.map(\.runningCommands) == [1])
        #expect(command.watch(events, from: 9002, for: 2) { _ in [process(agent, commands: [own])] }.map(\.state) == [.working])
    }

    // MARK: Problems people reported in similar apps

    /// Uses the real rule, so these show whether the Mac would sleep.
    private func decision(_ sessions: [AgentSession], after: Double = 0) -> Decision {
        decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: now.addingTimeInterval(after))
    }

    @Test(arguments: [(AgentKind.claude, "PermissionRequest"), (.codex, "PermissionRequest"), (.codex, "PreToolUse")])
    func unansweredQuestionStopsHolding(agent: AgentKind, question: String) {
        #expect(decision(look([event("UserPromptSubmit", 700, agent), event(question, 290, agent)])) == .hold(.waitingForYou))
        #expect(decision(look([event("UserPromptSubmit", 700, agent), event(question, 310, agent)])) == .allowSleep(.agentsDone))
        // Claude's own reminder must not start the wait again.
        #expect(decision(look([event(question, 310, agent), event("Notification", 304, agent)])) == .allowSleep(.agentsDone))
    }

    /// Nothing says when one is approved, and unlike a command it has no process to see.
    @Test(arguments: AgentKind.main) func toolThatMayBeRunningHoldsForAnHour(agent: AgentKind) {
        let request = [event("UserPromptSubmit", 1, agent), event("ToolRequest", 0, agent)]
        var tracker = SessionTracker()
        func after(_ seconds: Double, from: Double, _ events: [AgentEvent]) -> Decision {
            decision(tracker.watch(events, from: from, for: seconds - from) { _ in [process(agent)] }, after: seconds)
        }
        #expect(after(3500, from: 0, request + [event("RequestReminder", -6, agent)]) == .hold(.agentsWorking))
        #expect(after(3700, from: 3502, request) == .allowSleep(.agentsDone))
        #expect(decision(look([event("PermissionRequest", 700, agent), event("ToolRequest", 650, agent)])) == .hold(.agentsWorking))
        // The tool itself asks something.
        #expect(decision(look([event("ToolRequest", 700, agent), event("Notification", 610, agent)])) == .allowSleep(.agentsDone))
        #expect(decision(look([event("PermissionRequest", 610, agent), event("RequestReminder", 604, agent)])) == .allowSleep(.agentsDone))
    }

    @Test(arguments: AgentKind.main) func clearedContextLeavesNothingBehind(agent: AgentKind) {
        let new = [event("UserPromptSubmit", 650, agent, session: "new"), event("Stop", 620, agent, session: "new")]
        #expect(decision(look([event("UserPromptSubmit", 700, agent), event("SessionEnd", 690, agent)] + new)) == .allowSleep(.agentsDone))
        // Even if the old session never says it ended, its last question runs out.
        #expect(decision(look([event("PermissionRequest", 690, agent)] + new)) == .allowSleep(.agentsDone))
    }

    @Test(arguments: AgentKind.main) func workThatOutlivesTheReplyKeepsHolding(agent: AgentKind) {
        let reply = event("Stop", 1000, agent, shells: agent == .claude ? 1 : nil, tasks: agent == .claude ? 0 : nil)
        #expect(decision(look([reply], [process(agent, commands: [command()])])) == .hold(.agentsWorking))
        #expect(decision(look([reply], [process(agent)])) == .allowSleep(.agentsDone))
        let subagent = [reply, event("PreModelRequest", 900, agent)]
        #expect(decision(look(subagent)) == .hold(.agentsWorking))
        #expect(decision(look(subagent + [event("SubagentStop", 700, agent)])) == .allowSleep(.agentsDone))
    }

    @Test(arguments: AgentKind.main) func forgottenCommandsStopHoldingButABuildDoesNot(agent: AgentKind) {
        let reply = event("Stop", 0, agent, shells: agent == .claude ? 1 : nil)
        func after(_ seconds: Double, cpu: Double, listens: Bool, prints: Bool = false, writes: Bool = false, isConnected: Bool = false) -> Decision {
            var tracker = SessionTracker()
            let sessions = tracker.watch([reply], for: seconds) { [process(agent, commands: [command(cpu: $0 * cpu, listens: listens, output: prints ? $0 : 5, steps: writes ? UInt64($0) : 5, isConnected: isConnected)])] }
            return decision(sessions, after: seconds)
        }
        #expect(after(700, cpu: 0.01, listens: true) == .allowSleep(.agentsDone))
        #expect(after(200, cpu: 0.01, listens: true) == .hold(.agentsWorking))
        #expect(after(7000, cpu: 0.5, listens: true) == .hold(.agentsWorking))     // tests that start their own server
        #expect(after(7000, cpu: 0.01, listens: false, writes: true) == .hold(.agentsWorking))   // a slow download
        #expect(after(7000, cpu: 0.01, listens: false, isConnected: true) == .hold(.agentsWorking))   // a silent upload
        #expect(after(7000, cpu: 0.5, listens: false) == .hold(.agentsWorking))
        #expect(after(3500, cpu: 0.03, listens: false) == .hold(.agentsWorking))
        #expect(after(3700, cpu: 0.03, listens: false) == .allowSleep(.agentsDone))   // `esbuild --watch`
        #expect(after(7000, cpu: 0, listens: false, prints: true) == .hold(.agentsWorking))
        #expect(after(3500, cpu: 0, listens: false) == .hold(.agentsWorking))
        #expect(after(3700, cpu: 0, listens: false) == .allowSleep(.agentsDone))   // `tail -f`
    }

    /// `nohup python train.py &`: Claude Code answers at once and says that nothing runs in the background.
    @Test func aProgramStartedWithNohupKeepsTheMacAwake() {
        var step = event("PostToolBatch", 4)
        step.left = [[start.awake - 20, start.awake + 1]]
        let turn = [event("UserPromptSubmit", 20), step, event("Stop", 0, shells: 0, tasks: 0)]
        func after(_ seconds: Double, startedAgo: Double = 5, until end: Double = .infinity, cpu: Double = 0.5, listens: Bool = false, events: [AgentEvent]? = nil) -> Decision {
            var tracker = SessionTracker()
            let sessions = tracker.watch(events ?? turn, for: seconds) {
                [process(.claude, commands: $0 < end ? [command(started: start.awake - startedAgo, cpu: $0 * cpu, listens: listens, isDetached: true)] : [])]
            }
            return decision(sessions, after: seconds)
        }
        #expect(after(7000) == .hold(.agentsWorking))
        #expect(after(7000, startedAgo: 60) == .allowSleep(.agentsDone), "it started before that command")
        #expect(after(7000, events: [turn[0], event("PostToolBatch", 4), turn[2]]) == .allowSleep(.agentsDone), "no command had a `&`, so it isn't Claude Code's")
        #expect(after(200, cpu: 0, listens: true) == .hold(.agentsWorking))
        #expect(after(700, cpu: 0, listens: true) == .allowSleep(.agentsDone), "a dev server that nobody uses")
        #expect(after(3500, cpu: 0) == .hold(.agentsWorking))
        #expect(after(3700, cpu: 0) == .allowSleep(.agentsDone), "it does nothing")
        #expect(after(1100, until: 1000) != .allowSleep(.agentsDone), "the grace period begins when it ends")
        #expect(after(1500, until: 1000) == .allowSleep(.agentsDone))
        var early = event("PostToolBatch", 7)       // the program started after it, as one in Claude Code's own background can
        early.left = step.left
        #expect(after(4000, cpu: 0, listens: true, events: [turn[0], early]) == .allowSleep(.agentsDone), "an unfinished turn doesn't wait for it")
    }

    /// The Claude app restarts for its own update, or Claude Code crashes, and a command in the background goes on. Its Claude Code
    /// ends at second `gone`, and if `isOpenedAgain`, a new one has the chat from second 20.
    private func afterARestart(_ seconds: Double, gone: Double = 10, last: String = "SessionEnd", byHand: Bool = false, isOpenedAgain: Bool = false, shells: Int = 1, until end: Double = .infinity,
                               cpu: Double = 0.5, listens: Bool = false, isCodex: Bool = false, eventsUntil: Double = .infinity) -> Decision {
        let agent = isCodex ? AgentKind.codex : .claude, ran = command(started: start.awake - 5, listens: listens)
        var tracker = SessionTracker(), sessions: [AgentSession] = [], closing = event("SessionEnd", 2 - gone, agent)
        closing.byHand = byHand
        for t in stride(from: 0, through: seconds, by: 2) {
            var ran = ran
            ran.cpu = t * cpu
            tracker.lookAgain = { old in t < end && (old.pid, old.started) == (ran.pid, ran.started) ? ran : nil }
            var events = [event("UserPromptSubmit", 20, agent)] + (last == "PostToolBatch" ? [event(last, 1, agent)] : [event("Stop", 1, agent, shells: shells, tasks: 0)])
            // The event comes while the old program and its command are still there.
            if last == "SessionEnd", t >= gone - 2 { events.append(closing) }
            if isOpenedAgain, t >= 20 { events += [event("UserPromptSubmit", -19, pid: 2), event("Stop", -20, pid: 2, shells: 1, tasks: 0)] }
            let running = t < gone ? [process(agent, commands: [ran])] : isOpenedAgain && t >= 20 ? [process(agent, pid: 2)] : []
            sessions = tracker.sessions(events: t < eventsUntil ? events : [], processes: running, hooked: [.claude, .codex], clock: clock(after: t))
        }
        return decision(sessions, after: seconds)
    }

    @Test(arguments: ["SessionEnd", "Stop", "PostToolBatch"]) func aCommandThatOutlivesItsClaudeCodeKeepsTheMacAwake(last: String) {
        #expect(afterARestart(7000, last: last) == .hold(.agentsWorking))
        #expect(afterARestart(7000, last: last, eventsUntil: 3600) == .hold(.agentsWorking), "Yawn deletes the events after a while")
        #expect(afterARestart(7000, last: last, isOpenedAgain: true) == .hold(.agentsWorking))
        #expect(afterARestart(1100, last: last, until: 1000) == .hold(.agentEnded), "the grace period begins when it ends")
        #expect(afterARestart(1100, last: last, isOpenedAgain: true, until: 1000) == .hold(.waitingForYou))
        #expect(afterARestart(1310, last: last, until: 1000) == .allowSleep(.agentsDone))
        #expect(afterARestart(3500, last: last, cpu: 0) == .hold(.agentsWorking))
        #expect(afterARestart(3700, last: last, cpu: 0) == .allowSleep(.agentsDone), "it was quiet for an hour, also before the restart")
        #expect(afterARestart(3700, last: last, isOpenedAgain: true, cpu: 0) == .allowSleep(.agentsDone))
        #expect(afterARestart(700, last: last, cpu: 0, listens: true) == .allowSleep(.agentsDone), "a dev server that nobody uses")
    }

    @Test(arguments: [408.0, 410, 412]) func aRestartLongAfterTheReplyLeavesNoGap(second: Double) {
        #expect(afterARestart(second, gone: 410) == .hold(.agentsWorking))
    }

    @Test func whatElseGoesOnWithoutAnAgentDoesNotCount() {
        #expect(afterARestart(700, shells: 0) == .allowSleep(.agentsDone), "Claude Code said that it is no command")
        #expect(afterARestart(410, gone: 410, byHand: true) == .allowSleep(.agentsDone), "the user quit Claude Code")
        #expect(afterARestart(700, last: "Stop", isCodex: true) == .allowSleep(.agentsDone))
        var tracker = SessionTracker()      // one that Yawn never saw as a command
        tracker.lookAgain = { _ in command(cpu: 500) }
        #expect(decision(tracker.watch([event("Stop", 1, shells: 1)], for: 700) { _ in [process(.claude)] }, after: 700) == .allowSleep(.agentsDone))
    }

    /// Claude Code says that no command runs, but it has another busy child process. A server that nobody uses must not make that one count.
    @Test func anIdleServerStartedWithNohupLetsNothingElseCount() {
        var step = event("PostToolBatch", 4)
        step.left = [[start.awake - 20, start.awake + 1]]
        var tracker = SessionTracker()
        let sessions = tracker.watch([event("UserPromptSubmit", 20), step, event("Stop", 0, shells: 0, tasks: 0)], for: 700) {
            [process(.claude, commands: [command(60, cpu: $0 * 0.5), command(started: start.awake - 5, listens: true, isDetached: true)])]
        }
        #expect(decision(sessions, after: 700) == .allowSleep(.agentsDone))
    }

    /// Most of them are started by subagents, whose events are deleted when they stop. And only the Claude Code that ran the command counts.
    @Test(arguments: [1, 2]) func aProgramStartedWithNohupStaysWithItsClaudeCode(pid: pid_t) {
        var tracker = SessionTracker(), step = event("PostToolBatch", 4, session: pid == 1 ? "a" : "b", pid: pid)
        step.by = "one"; step.left = [[start.awake - 20, start.awake + 1]]
        let begun = [event("UserPromptSubmit", 20, session: "a"), event("UserPromptSubmit", 20, session: "b", pid: 2)]
        let done = [event("Stop", 0, session: "a", shells: 0, tasks: 0), event("Stop", 0, session: "b", pid: 2, shells: 0, tasks: 0)]
        /// The program isn't there yet at the first look, because it is less than a second old.
        func look(_ events: [AgentEvent], from: Double) -> [Int] {
            tracker.watch(events, from: from, for: 4) { seconds in
                [1, 2].map { process(.claude, pid: $0, commands: seconds < 5 ? [] : [command(started: start.awake - 5, isDetached: true)]) }
            }.map(\.runningCommands)
        }
        _ = look(begun + [step], from: 0)
        #expect(look(begun + done, from: 6) == (pid == 1 ? [1, 0] : [0, 1]))
    }

    /// Claude asks something while a subagent starts a program with `nohup`. That program isn't what the user was asked about.
    @Test func aProgramStartedWithNohupAnswersNoQuestion() {
        var step = event("PostToolBatch", 2)
        step.by = "one"; step.left = [[start.awake - 8, start.awake + 3]]
        let events = [event("UserPromptSubmit", 60), event("PermissionRequest", 10), step]
        var tracker = SessionTracker()
        let sessions = tracker.watch(events, for: 4) { _ in [process(.claude, commands: [command(started: start.awake - 5, isDetached: true)])] }
        #expect(sessions.map { $0.question != nil } == [true])
    }

    /// Yawn deletes a chat's events an hour after `/clear`, or after a day without news. The command and Claude Code still run.
    @Test(arguments: ["SessionEnd", "Stop"], [(true, false), (true, true), (false, false)])
    func aForgottenCommandDoesNotCountAgainWithoutItsEvents(last: String, _ how: (isHooked: Bool, isDetached: Bool)) {
        var tracker = SessionTracker(), step = event("PostToolBatch", 4), end = event("SessionEnd", 0)
        step.left = [[start.awake - 20, start.awake + 1]]; end.byHand = true
        let events = [step, event("Stop", 1, shells: how.isDetached ? 0 : 1)] + (last == "SessionEnd" ? [end] : [])
        func look(_ events: [AgentEvent], from: Double, for seconds: Double, cpu: Double = 0.03) -> Decision {
            let sessions = tracker.watch(events, from: from, for: seconds, hooked: how.isHooked ? [.claude] : []) {
                [process(.claude, commands: [command(started: start.awake - 5, cpu: $0 * cpu, output: 5, steps: 5, isDetached: how.isDetached)])]
            }
            return decision(sessions, after: from + seconds)
        }
        #expect(look(events, from: 0, for: 3500) == .hold(.agentsWorking))
        #expect((look(events, from: 3502, for: 500) == .hold(.agentsWorking)) == !how.isHooked)
        #expect((look([], from: 4004, for: 3000) == .hold(.agentsWorking)) == !how.isHooked, "without hooks nobody knows whether it is forgotten")
        #expect(look([], from: 7006, for: 600, cpu: 0.5) == .hold(.agentsWorking), "it works again")
    }

    /// Yawn is updated or opened again days after the last news of a chat, whose events are long deleted. It left `esbuild --watch` running.
    @Test func aForgottenFileWatcherEndsAlsoAfterYawnWasOpenedAgain() {
        func after(_ seconds: Double, cpu: Double = 0.03, isHooked: Bool = true, goesOn: Bool = false) -> Decision {
            var tracker = SessionTracker()
            return decision(tracker.watch([], for: seconds, hooked: isHooked ? [.claude] : []) {
                [process(.claude, commands: [command(started: start.awake - 5, cpu: $0 * cpu, output: 5, steps: goesOn ? UInt64($0 / 60) : 5)])]
            }, after: seconds)
        }
        #expect(after(10_700) == .hold(.agentsWorking), "in case Claude Code waits for it")
        #expect(after(11_200) == .allowSleep(.agentsDone))
        #expect(after(11_200, cpu: 0.5) == .hold(.agentsWorking) && after(11_200, goesOn: true) == .hold(.agentsWorking), "it does something")
        #expect(after(11_200, isHooked: false) == .hold(.agentsWorking), "without hooks nobody knows whether it is forgotten")
    }

    /// Neither what it takes of the processor nor that it reads and writes nothing ends that sooner. The second is a subagent whose chat is done.
    @Test(arguments: AgentKind.main, [false, true]) func aCommandThatAnAgentWaitsForKeepsItsHours(agent: AgentKind, bySubagent: Bool) {
        var step = event("PostToolBatch", 0, agent); step.by = "one"
        let turn = bySubagent ? [event("UserPromptSubmit", 20, agent), event("Stop", 10, agent, tasks: agent == .claude ? 1 : nil), step] : [event("UserPromptSubmit", 0, agent)]
        func after(_ seconds: Double, cpu: Double, goesOn: Bool = false) -> Decision {
            var tracker = SessionTracker()
            let sessions = tracker.watch(turn, for: seconds) { [process(agent, commands: $0 < 2 ? [] : [command(started: start.awake + 2, cpu: $0 * cpu, steps: goesOn ? UInt64($0 / 60) : 5)])] }
            return decision(sessions, after: seconds)
        }
        for cpu in [0, 0.0005, 0.03] { #expect(after(10_700, cpu: cpu) == .hold(.agentsWorking), "\(cpu)") }
        #expect(after(11_200, cpu: 0) == .allowSleep(.agentsDone))
        #expect(after(20_000, cpu: 0.0005, goesOn: true) == .hold(.agentsWorking))
    }

    /// A slow download with `curl -s`, or a loop with `sleep 60`, takes too little of the processor to show that it does something.
    @Test(arguments: AgentKind.main) func aCommandThatDoesLittleButGoesOnKeepsHolding(agent: AgentKind) {
        let reply = event("Stop", 0, agent, shells: agent == .claude ? 1 : nil)
        func after(_ seconds: Double, listens: Bool = false, isConnected: Bool = false, steps: @escaping (Double) -> UInt64) -> Decision {
            var tracker = SessionTracker()
            let sessions = tracker.watch([reply], for: seconds) { [process(agent, commands: [command(cpu: $0 * 0.0005, listens: listens, steps: steps($0), isConnected: isConnected)])] }
            return decision(sessions, after: seconds)
        }
        #expect(after(20_000) { UInt64($0) } == .hold(.agentsWorking), "a download")
        #expect(after(20_000) { UInt64($0 / 60) } == .hold(.agentsWorking), "a loop")
        #expect(after(5500) { $0 < 2000 ? 1 : 2 } == .hold(.agentsWorking), "an hour from the last step")
        #expect(after(5700) { $0 < 2000 ? 1 : 2 } == .allowSleep(.agentsDone))
        #expect(after(3700, isConnected: true) { _ in 5 } == .allowSleep(.agentsDone), "a server that never answers")
        #expect(after(700, listens: true) { UInt64($0 / 30) } == .allowSleep(.agentsDone), "a forgotten server that writes a log")
    }

    /// A script fetches one page after the other for two hours and is without a connection in between. Codex's commands print into a
    /// pipe, which Yawn can't see.
    @Test(arguments: AgentKind.main) func aCommandThatConnectsAgainAndAgainKeepsHolding(agent: AgentKind) {
        let reply = event("Stop", 0, agent, shells: agent == .claude ? 1 : nil)
        /// `every` is how many seconds after one connection the next one begins. Each lasts for 4 seconds.
        func after(_ seconds: Double, every: Int) -> Decision {
            var tracker = SessionTracker()
            let sessions = tracker.watch([reply], for: seconds) { [process(agent, commands: [command(cpu: $0 * 0.003, isConnected: $0 < 7200 && Int($0) % every < 4)])] }
            return decision(sessions, after: seconds)
        }
        #expect(after(7000, every: 60) == .hold(.agentsWorking), "between two pages")
        #expect(after(8000, every: 60) == .hold(.agentsWorking), "less than 15 minutes from the last page")
        #expect(after(8100, every: 60) == .allowSleep(.agentsDone))
        #expect(after(5000, every: 3600) == .allowSleep(.agentsDone), "a forgotten program that looks for news once an hour")
    }

    /// A subagent fails while the chat works on a message that was written ahead. Its events are left out then, and the chat isn't an older one.
    @Test func whatASubagentLeavesDoesNotMakeItsChatOld() {
        var tracker = SessionTracker(), stop = event("Stop", 0, tasks: 2), step = event("PostToolBatch", -100)
        stop.begins = true; step.by = "one"
        func look(_ events: [AgentEvent], from: Double, for seconds: Double) -> [Bool] {
            tracker.watch(events, from: from, for: seconds) { [process(.claude, cpu: $0 * 0.01)] }.map(\.isBusy)
        }
        #expect(look([stop, step], from: 100, for: 100) == [true])
        stop.tasks = 1
        #expect(look([stop], from: 202, for: 1200) == [true], "the chat and the other one work")
    }

    @Test(arguments: AgentKind.main, [true, false]) func agentWithoutEvents(agent: AgentKind, hooksInstalled: Bool) {
        var tracker = SessionTracker()
        let hooked: Set<AgentKind> = hooksInstalled ? [.claude, .codex] : []
        // Another session that does send events must not hide it.
        let events = hooksInstalled ? [event("Stop", 0, agent, pid: 1)] : []
        func watch(from: Double, for seconds: Double, commands: [AgentProcess.Command] = [], cpu: @escaping (Double) -> Double) -> AgentSession? {
            tracker.watch(events, from: from, for: seconds, hooked: hooked) { [process(agent, pid: 1), process(agent, pid: 2, cpu: cpu($0), commands: commands)] }
                .first { $0.id == "\(agent.rawValue)-processes" }
        }
        #expect(watch(from: 0, for: 1000) { $0 * 0.001 } == nil)                    // idle
        #expect(watch(from: 1002, for: 100) { _ in 3 } == nil)                      // a short burst
        #expect(watch(from: 1500, for: 600) { 3 + ($0 - 1500) * 0.0025 }?.state == .working)
        #expect(watch(from: 2102, for: 600) { _ in 4.5 }?.state == .waitingForUser)
        #expect(watch(from: 2704, for: 2, commands: [command()]) { _ in 4.5 }?.state == .working)
    }
}

@Suite struct ProcessTests {
    @Test func recognisesAgents() {
        #expect(ProcessSnapshot.agent(at: "/Applications/Claude.app/Contents/MacOS/Claude") == nil)
        #expect(ProcessSnapshot.agent(at: "/x/claude.app/Contents/MacOS/claude") == .claude)
        #expect(ProcessSnapshot.agent(at: "/x/.local/share/claude/versions/2.1.354") == .claude)
        #expect(ProcessSnapshot.agent(at: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex") == .codex)
        #expect(ProcessSnapshot.agent(at: "/x/codex-code-mode-host") == nil)
        #expect(ProcessSnapshot.agent(at: "/x/node_modules/@anthropic-ai/claude-code/bin/claude.exe") == .claude)
        #expect(ProcessSnapshot.agent(at: "/nix/store/x-claude-code-2.1.340/bin/.claude-wrapped") == .claude)
        #expect(ProcessSnapshot.agent(at: "/nix/store/x-codex-0.179.0/bin/.codex-wrapped") == .codex)
    }

    /// Claude Code starts a shell in a process session of its own. Here Perl does that, in a child, because Swift's `Process` starts
    /// Perl as the leader of a process group, and then macOS refuses `setsid`.
    @Test(arguments: [("setsid; system('/bin/sleep 60 >/dev/null 2>&1 & echo $!')", true),              // `nohup … &`
                      ("setsid; $| = 1; print $$; exec '/bin/sleep', 60", false)])                      // the shell itself, or a service
    func noticesAProgramWhoseShellIsGone(script: String, isDetached: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-left-\(UUID())"), claude = Process()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        claude.executableURL = folder.appending(path: "claude"); claude.standardInput = Pipe()
        try FileManager.default.copyItem(at: HookTests.hook, to: claude.executableURL!)     // any program will do
        try claude.run()
        kill(claude.processIdentifier, SIGSTOP)                                             // or it would end after 2 seconds
        let perl = Process(), out = Pipe()
        perl.executableURL = URL(filePath: "/usr/bin/perl"); perl.arguments = ["-MPOSIX", "-e", "if (fork) { wait; exit } " + script]
        perl.standardOutput = out
        try perl.run()
        let pid = try #require(pid_t(String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        if isDetached { perl.waitUntilExit() }
        #expect(getsid(pid) != getsid(getpid()) && (kill(getsid(pid), 0) != 0) == isDetached)
        #expect(ProcessSnapshot.isDetached(pid, living: [pid]) == isDetached)
        #expect(!ProcessSnapshot.isDetached(pid, living: [pid, getsid(pid)]))
        Thread.sleep(forTimeInterval: 1.2)                                                  // younger ones don't count yet
        let found = ProcessSnapshot.now().first { $0.pid == claude.processIdentifier }
        #expect(found?.commands.contains { $0.pid == pid && $0.isDetached } == isDetached)
        kill(claude.processIdentifier, SIGKILL); claude.waitUntilExit()
        kill(pid, SIGKILL)
        if !isDetached { perl.waitUntilExit() }
    }

    /// Here the parent of a command ends, as Claude Code does when the Claude app restarts. The command leads its own process session.
    @Test func findsACommandAgainWithoutItsParent() throws {
        let perl = Process(), out = Pipe()
        perl.executableURL = URL(filePath: "/usr/bin/perl")
        perl.arguments = ["-MPOSIX", "-e", "if (fork) { exit } setsid; $| = 1; print $$; exec '/bin/sleep', 60"]
        perl.standardOutput = out
        try perl.run()
        let pid = try #require(pid_t(String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)))
        defer { kill(pid, SIGKILL) }
        perl.waitUntilExit()
        let started = try #require(ProcessSnapshot.started(pid))
        let old = AgentProcess.Command(pid: pid, started: started, cpu: 0, listens: false)
        #expect(SessionTracker().lookAgain(old)?.pid == pid)
        #expect(ProcessSnapshot.again(pid, started - 1) == nil, "another process that had its number before")
        kill(pid, SIGKILL); usleep(300_000)
        #expect(SessionTracker().lookAgain(old) == nil)
    }

    /// ChatGPT's crash helper, for example, outlives the program that started it and looks just like something from `nohup … &`.
    @Test func knowsPartsOfAnotherApp() throws {
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep"); child.arguments = ["60"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let own = ProcessSnapshot.group(of: getpid())
        #expect(own != 0 && ProcessSnapshot.group(of: child.processIdentifier) == own)
        // The Dock is an app that always runs, and no test was ever started from it.
        let dock = try #require(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first)
        #expect(![0, own].contains(ProcessSnapshot.group(of: dock.processIdentifier)))
    }

    /// macOS still has the file in memory, so nothing comes from the disk.
    @Test func noticesReadingAndConnections() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-read-\(UUID().uuidString)")
        try Data(count: 1 << 20).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // `cat` stands still when nobody takes what it has read.
        let cat = Process(), out = Pipe()
        cat.executableURL = URL(filePath: "/bin/cat"); cat.arguments = [file.path]; cat.standardOutput = out
        try cat.run()
        defer { cat.terminate(); cat.waitUntilExit() }
        usleep(300_000)
        let before = ProcessSnapshot.steps(of: cat.processIdentifier)
        usleep(200_000)
        #expect(ProcessSnapshot.steps(of: cat.processIdentifier) == before)
        var taken = 0
        while taken < 400_000 { taken += try out.fileHandleForReading.read(upToCount: 60_000)?.count ?? 400_000 }
        usleep(300_000)
        #expect(ProcessSnapshot.steps(of: cat.processIdentifier) > before)
        #expect(!ProcessSnapshot.isConnected(cat.processIdentifier))
    }

    /// `esbuild --watch` opens its folders again and again. Seen in between, that isn't reading.
    @Test func lookingThroughFoldersIsNoReading() throws {
        let perl = Process()
        perl.executableURL = URL(filePath: "/usr/bin/perl")
        perl.arguments = ["-e", "while (1) { opendir D, '/usr/bin'; readdir D; select undef, undef, undef, 0.02; closedir D; select undef, undef, undef, 0.02 }"]
        try perl.run()
        defer { perl.terminate(); perl.waitUntilExit() }
        usleep(500_000)
        let seen = (0..<40).map { _ in usleep(7000); return ProcessSnapshot.steps(of: perl.processIdentifier) }
        #expect(perl.isRunning && Set(seen).count == 1)
    }

    @Test func noticesFilesWrittenAndProgramsThatEnd() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-steps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let shell = Process(), ask = Pipe(), said = Pipe()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", "while read -r line; do case $line in write) echo hello >> \"$0\";; run) /bin/ls / >/dev/null;; esac; echo; done", file.path]
        shell.standardInput = ask; shell.standardOutput = said
        try shell.run()
        defer { shell.terminate(); shell.waitUntilExit() }
        func steps(after order: String) throws -> UInt64 {
            try ask.fileHandleForWriting.write(contentsOf: Data((order + "\n").utf8))
            _ = said.fileHandleForReading.availableData
            return ProcessSnapshot.steps(of: shell.processIdentifier)
        }
        let before = try steps(after: "nothing")
        #expect(try steps(after: "nothing") == before)
        let written = try steps(after: "write")
        #expect(written > before)
        #expect(try steps(after: "run") > written)
    }

    @Test func noticesOutput() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "yawn-output-\(UUID().uuidString)")
        #expect(FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8)))
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        func output(to handle: FileHandle) throws -> Double? {
            let run = Process()
            run.executableURL = URL(fileURLWithPath: "/bin/sleep"); run.arguments = ["20"]
            run.standardOutput = handle; run.standardError = FileHandle.nullDevice
            try run.run()
            defer { run.terminate(); run.waitUntilExit() }
            return ProcessSnapshot.output(run.processIdentifier)
        }
        #expect(try output(to: FileHandle(forWritingTo: file)) == 1_000_000)
        #expect(try output(to: .nullDevice) == nil)
    }

    @Test func noticesOpenPorts() throws {
        #expect(!ProcessSnapshot.listens(getpid()))
        let port = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(port) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                                  sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(port, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0 && !ProcessSnapshot.listens(getpid()), "it has a port, but nobody can connect to it yet")
        #expect(listen(port, 1) == 0)
        #expect(ProcessSnapshot.listens(getpid()))
    }
}

/// Runs the real YawnHook, which SwiftPM builds next to the tests.
@Suite struct HookTests {
    private final class Marker {}
    static let hook = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "YawnHook")
    /// A shell with this name stands for an agent.
    static func program(named name: String, in folder: URL) throws -> String {
        let program = folder.appending(path: name).path
        try FileManager.default.copyItem(atPath: "/bin/bash", toPath: program)
        let sign = Process()        // macOS doesn't run a copy with Apple's signature
        sign.executableURL = URL(filePath: "/usr/bin/codesign"); sign.arguments = ["-f", "-s", "-", program]; sign.standardError = FileHandle.nullDevice
        try sign.run(); sign.waitUntilExit()
        return program
    }

    private func fire(_ box: Sandbox, _ json: String, agent: String = "claude") throws {
        let run = Process(), input = Pipe(), output = Pipe()
        run.executableURL = Self.hook; run.arguments = [agent, box.paths.events.path]
        run.standardInput = input; run.standardOutput = output; run.standardError = output
        try run.run()
        input.fileHandleForWriting.write(Data(json.utf8)); try input.fileHandleForWriting.close()
        run.waitUntilExit()
        #expect(run.terminationStatus == 0)
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }
    private func names(_ box: Sandbox) throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: box.paths.events.path)) }

    @Test func hookToMonitor() async throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        // If the tests themselves were started by an agent, the hook finds that one.
        let events = box.paths.events
        let alive: @Sendable () -> [AgentProcess] = {
            AgentEvent.read(from: events).prefix(1).compactMap { _, e in e.pid.map { process(e.agent, pid: $0, started: e.started, commands: [command()]) } }
        }
        var updates = AgentMonitor(paths: box.paths, pace: .init(working: 0.02, report: 9999), hooksWork: { _ in true }, processes: alive).sessions().makeAsyncIterator()
        #expect(await updates.next() == [])
        try fire(box, #"{"session_id":"../x/1","hook_event_name":"UserPromptSubmit","prompt":"SECRET","cwd":"/SECRET"}"#)
        let first = await updates.next()
        #expect(first?.map(\.id) == ["claude-x1"] && first?.map(\.state) == [.working])
        try fire(box, #"{"session_id":"../x/1","hook_event_name":"Stop","last_assistant_message":"SECRET","background_tasks":[{"type":"shell","command":"SECRET"},{"type":"subagent"},{"type":"cloud session"}]}"#)
        #expect(await updates.next()?.map(\.runningCommands) == [2])
        for bad in ["", "not json", "[]", "{}", #"{"session_id":5}"#] { try fire(box, bad, agent: "codex") }
        #expect(try names(box) == ["claude_x1_UserPromptSubmit.json", "claude_x1_Stop.json"])
        for (file, event) in AgentEvent.read(from: box.paths.events) {
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET"))
            #expect(event.boot == Clock.read().boot && (0...60).contains(Clock.read().age(of: event.moment)))
        }
    }

    /// It runs the hooks in Claude Code's settings. The fields are from its source (xai-grok-hooks/src/event.rs).
    @Test func grokBuildCountsAsWorkButNotAsClaudeCode() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func say(_ name: String, _ more: String = "") throws {
            try fire(box, #"{"hookEventName":"x","sessionId":"g","session_id":"g","hook_event_name":"\#(name)"\#(more)}"#)
        }
        func look() -> AgentSession? {
            // If the tests themselves were started by an agent, the hook finds that one, and otherwise none.
            let events = AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = nil; e.started = nil; return e }
            #expect(events.allSatisfy { $0.version == nil }, "it would be taken for a very old Claude Code")
            var tracker = SessionTracker()
            return tracker.sessions(events: events, processes: [], hooked: [.claude], clock: Clock.read()).first
        }
        try say("UserPromptSubmit", #","prompt":"SECRET""#)
        #expect(look()?.state == .working)
        try say("Notification", #","notificationType":"permission_prompt","message":"SECRET""#)
        #expect(look()?.state == .working && look()?.question == nil, "nothing says when the user has answered")
        try say("Notification", #","notificationType":"permission_prompt","notification_type":"permission_prompt""#)
        #expect(look()?.state == .working && look()?.question == nil, "it gives most of its fields both names, and maybe this one some day")
        try say("Notification", #","notificationType":"idle_prompt","message":"SECRET""#)
        #expect(look()?.state == .waitingForUser && look()?.question == nil, "after a stopped turn")
        try say("UserPromptSubmit"); try say("Stop", #","reason":"end_turn""#)
        #expect(look()?.state == .waitingForUser)
        let since = look()?.since
        try say("SessionEnd", #","reason":"shutdown""#); try say("Stop", #","reason":"shutdown""#)
        #expect(look()?.hasEnded == true)
        #expect(try abs(#require(look()).since.timeIntervalSince(#require(since))) < 0.1, "closing it starts no new wait")
        try say("UserPromptSubmit"); try say("Stop")
        #expect(look()?.state == .waitingForUser && look()?.hasEnded == false, "opened again")

        // The app, if it sends Claude Code's names. By its guide it has its own.
        try fire(box, #"{"session_id":"g","hook_event_name":"UserPromptSubmit","cursor_version":"3.24.9"}"#)
        #expect(look()?.state == .working)
        for (file, _) in AgentEvent.read(from: box.paths.events) { #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET")) }
    }

    @Test func whetherClaudeGoesOnIsKeptAndNothingAboutIt() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func goesOn(_ more: String) throws -> Bool? {
            try fire(box, #"{"session_id":"s","hook_event_name":"Stop"\#(more)}"#)
            let (file, event) = try #require(AgentEvent.read(from: box.paths.events).first)
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET"))
            return event.goesOn
        }
        #expect(try goesOn(#","background_tasks":[],"session_crons":[]"#) == false)
        #expect(try goesOn(#","background_tasks":[],"session_crons":[{"id":"SECRET","schedule":"SECRET","prompt":"SECRET"}]"#) == true)
        #expect(try goesOn(#","background_tasks":[{"type":"monitor","description":"SECRET"}],"session_crons":[]"#) == true)
        for unknown in ["", #","session_crons":[]"#, #","background_tasks":[]"#, #","background_tasks":null,"session_crons":"SECRET""#] { #expect(try goesOn(unknown) == nil) }
    }

    @Test func onlyTheTimesOfPlannedRunsAreKept() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func runs(_ crons: String, event: String = "Stop", more: String = "") throws -> [Double]? {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)"\#(more),"session_crons":\#(crons)}"#)
            for (file, _) in AgentEvent.read(from: box.paths.events) { #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET")) }
            return AgentEvent.read(from: box.paths.events).first { $0.event.event == event }?.event.runs
        }
        let now = Date().timeIntervalSince1970.rounded(), day = 86_400.0
        func at(_ seconds: Double) -> String { "{\"next_fire_at\":\(Int((now + seconds) * 1000))}" }
        #expect(try runs(#"[{"id":"SECRET","schedule":"SECRET","recurring":true,"prompt":"SECRET","next_fire_at":\#(Int(now + 600) * 1000 + 250)},\#(at(6 * day))]"#)
            == [now + 600.25, now + 6 * day])
        #expect(try runs("[]") == [])
        #expect(try runs(#"[{"id":"a","schedule":"*/5 * * * *","recurring":true,"prompt":"x"}]"#) == [], "an older Claude Code")
        // Whatever else may come one day, the end of the turn still counts.
        let odd = [#""SECRET""#, #""\#(Int(now + 600) * 1000)""#, "null", "true", "{}", "[1]", "0", "-1", "1e300", "\(Int(now + 600))"].map { #"{"next_fire_at":\#($0)}"# }
        #expect(try runs("[\((odd + ["{}", at(-5), at(8 * day), at(60)]).joined(separator: ","))]") == [now + 60])
        #expect(try runs("[\(Array(repeating: at(60), count: 80).joined(separator: ","))]")?.count == 50)
        for odd in [#""SECRET""#, "null", "7", #"["SECRET"]"#] { #expect(try runs(odd) == nil) }
        #expect(try runs("[\(at(60))]", event: "SubagentStop", more: #","agent_id":"x""#) == nil)
    }

    @Test func subagentsAreKeptApartUntilTheyStop() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        for (name, by) in [("PermissionRequest", ""), ("PostToolBatch", ""), ("PostToolBatch", "one"), ("PermissionRequest", "two"), ("PostToolBatch", "two")] {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(name)","agent_id":"\#(by)"}"#)
        }
        let own: Set = ["claude_s_PermissionRequest.json", "claude_s_PostToolBatch.json"]
        #expect(try names(box) == own.union(["claude_s_PostToolBatch_one.json", "claude_s_PermissionRequest_two.json", "claude_s_PostToolBatch_two.json"]))
        try fire(box, #"{"session_id":"s","hook_event_name":"SubagentStop","agent_id":"two"}"#)
        #expect(try names(box) == own.union(["claude_s_PostToolBatch_one.json", "claude_s_SubagentStop.json"]))
        #expect(Set(AgentEvent.read(from: box.paths.events).map(\.event.by)) == [nil, "one", "two"])
    }

    /// Claude Code's subagents hand over their report with a tool, and the event for it may come before, while or after the one that says
    /// they stopped. Gone or not, none of them is running the command that the user has just allowed.
    @Test(arguments: [1, 2, 5, 20]) func subagentsThatHandedOverDontHideAnAnswer(count: Int) async throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func say(_ name: String, _ by: String = "", tool: String = "Bash") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(name)","agent_id":"\#(by)","tool_calls":[{"tool_name":"Read"},{"tool_name":"\#(tool)"}]}"#)
        }
        func look() throws -> AgentSession {
            // If the tests themselves were started by an agent, the hook finds that one, and otherwise none.
            let events = AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = 7; e.started = 1; return e }, clock = Clock.read()
            let allowed = AgentProcess(agent: .claude, pid: 7, started: 1, commands: [.init(pid: 9, started: clock.now.awake, cpu: 0, listens: false)])
            var tracker = SessionTracker()
            return try #require(tracker.sessions(events: events, processes: [allowed], hooked: [.claude], clock: clock).first)
        }
        try say("UserPromptSubmit")
        for i in 0..<count { try say("SubagentStart", "a\(i)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<count {
                group.addTask { try say("SubagentStop", "a\(i)") }
                group.addTask { try say("PostToolBatch", "a\(i)", tool: "SubagentHandback") }
            }
            try await group.waitForAll()
        }
        try say("PermissionRequest")
        #expect(try look().question == nil)
        // One that was sent back to work may be the one that runs the command.
        try say("PostToolBatch", "a0"); try say("PermissionRequest")
        #expect(try look().question != nil)
    }

    /// npm and Homebrew delete the old Claude Code or Codex during an update, also while somebody works with it.
    @Test(arguments: [(AgentKind.claude, "claude.exe"), (.codex, "codex")]) func anAgentIsStillThereAfterItsUpdate(agent: AgentKind, name: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-updated-\(UUID())"), program = folder.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.copyItem(at: Self.hook, to: program)        // any program will do
        let run = Process()
        run.executableURL = program; run.standardInput = Pipe()
        try run.run()
        kill(run.processIdentifier, SIGSTOP)                                // or it would end after 2 seconds
        func found() -> AgentProcess? { ProcessSnapshot.now().first { $0.pid == run.processIdentifier } }
        let before = found()
        try FileManager.default.removeItem(at: folder)
        let after = found()
        kill(run.processIdentifier, SIGKILL); run.waitUntilExit()
        #expect(before?.agent == agent && after?.agent == agent && after?.started == before?.started)
        #expect(found() == nil)
    }

    /// Only the times are saved, never the command.
    @Test(arguments: [("nohup python3 train.py > log 2>&1 &", true), ("npm run dev &", true), ("(./job & disown)", true), ("nohup ./job", true), ("./start &\necho ok", true),
                      ("make && ./run 2>&1", false), ("make &> log", false), ("make >& log", false), ("curl example.com", false)]) func noticesCommandsThatLeaveSomething(text: String, leaves: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func step(_ command: String, by: String) throws -> (left: [[Double]]?, awake: Double?) {
            let call = try JSONSerialization.data(withJSONObject: [["tool_name": "Bash", "tool_input": ["command": command + "\necho password"]]])
            try fire(box, #"{"session_id":"s","hook_event_name":"PostToolBatch","agent_id":"\#(by)","tool_calls":\#(String(decoding: call, as: UTF8.self))}"#)
            let event = try saved(box, by.isEmpty ? "claude_s_PostToolBatch" : "claude_s_PostToolBatch_\(by)")
            return (event?["left"] as? [[Double]], event?["awake"] as? Double)
        }
        let before = Clock.read().now.awake
        try fire(box, #"{"session_id":"s","hook_event_name":"UserPromptSubmit"}"#)
        try fire(box, #"{"session_id":"s","hook_event_name":"SubagentStart","agent_id":"one"}"#)
        for by in ["", "one"] {
            let first = try step(text, by: by), awake = try #require(first.awake)
            #expect((first.left != nil) == leaves)
            if let time = first.left?.first { #expect(first.left?.count == 1 && time[0] > before && time[0] < awake && abs(time[1] - awake - 5) < 0.001) }
            #expect(try step("ls", by: by).left == first.left, "the next step keeps it")
            #expect(try step(text, by: by).left?.count == (leaves ? 2 : nil))
        }
        let files = AgentEvent.read(from: box.paths.events)
        #expect(files.count == 4)
        for (file, _) in files { #expect(try !String(contentsOf: file, encoding: .utf8).contains("password")) }
        try fire(box, #"{"session_id":"s","hook_event_name":"SubagentStart","agent_id":"two"}"#)
        _ = try step(text, by: "two")
        for (by, count) in [("one", 2), ("two", 3)] {
            try fire(box, #"{"session_id":"s","hook_event_name":"SubagentStop","agent_id":"\#(by)"}"#)
            #expect((try saved(box, "claude_s_SubagentStop")?["left"] as? [[Double]])?.count == (leaves ? count : nil), "its own events are gone")
        }
    }

    /// While the command runs, the user writes the next message or a subagent is done. That event replaces the one of the prompt that began the turn.
    @Test func aPromptDuringACommandKeepsWhatItLeft() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func prompt(_ turn: Int) throws { try fire(box, #"{"session_id":"s","hook_event_name":"UserPromptSubmit","prompt_id":"\#(turn)"}"#) }
        func step(_ command: String = "./job & sleep 60") throws -> [Double]? {
            try fire(box, #"{"session_id":"s","hook_event_name":"PostToolBatch","tool_calls":[{"tool_name":"Bash","tool_input":{"command":"\#(command)"}}]}"#)
            return (try saved(box, "claude_s_PostToolBatch")?["left"] as? [[Double]])?.last
        }
        try prompt(1)
        let first = Clock.read().now.awake
        try prompt(1); try prompt(1)
        #expect(try #require(try step())[0] < first)
        let second = Clock.read().now.awake
        try prompt(1)
        let time = try #require(try step())
        #expect(time[0] > first && time[0] < second, "from the step before")
        try fire(box, #"{"session_id":"s","hook_event_name":"Stop","prompt_id":"1"}"#)
        let third = Clock.read().now.awake
        try prompt(2)
        #expect(try #require(try step())[0] > third, "a new turn begins with its own prompt")
    }

    private func saved(_ box: Sandbox, _ name: String) throws -> [String: Any]? {
        let file = box.paths.events.appending(path: name + ".json")
        return FileManager.default.fileExists(atPath: file.path) ? try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] : nil
    }

    /// The texts are those of Claude Code 2.1.355.
    @Test func theEndOfAUsedUpLimitIsKept() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func end(_ text: String, error: String = "rate_limit", more: String = "") throws -> [Double]? {
            try fire(box, #"{"session_id":"s","hook_event_name":"StopFailure","error":"\#(error)"\#(more),"last_assistant_message":"\#(text)"}"#)
            for (file, _) in AgentEvent.read(from: box.paths.events) { #expect(try !String(contentsOf: file, encoding: .utf8).contains("hit your")) }
            return try saved(box, "claude_s_StopFailure")?["limitEnds"].map { [$0 as! Double] }
        }
        let minute = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60
        func says(_ at: Double, _ zone: String) -> String {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: zone)!
            let time = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSince1970: at)), hour = time.hour!, minute = time.minute!
            return "resets \((hour + 11) % 12 + 1)\(minute == 0 ? "" : String(format: ":%02d", minute))\(hour < 12 ? "am" : "pm") (\(zone))"
        }
        // Every hour of a day, so also noon, midnight, tomorrow and whole hours.
        let hour = (minute / 3600).rounded(.down) * 3600
        for at in (1...23).map({ hour + Double($0) * 3600 + 3600 }).filter({ $0 < minute + 86_400 }) + [minute + 60 * 7, minute + 23 * 3600] {
            for zone in ["UTC", "Asia/Katmandu", "America/Argentina/Buenos_Aires"] {      // where the clocks never change
                #expect(try end("You've hit your 5-hour limit · \(says(at, zone))") == [at], "\(at - minute) \(zone)")
            }
        }
        let later = says(minute + 7200, "UTC")
        #expect(try end("You've hit your weekly limit · \(later)") == [minute + 7200])
        #expect(try end("You've hit your weekly limit · \(later.replacing("resets ", with: "resets Jan 5 at "))") == nil, "more than a day away")
        #expect(try end("You've hit your 5-hour limit · \(says(Date().timeIntervalSince1970, "UTC"))") == nil, "now, not tomorrow")
        #expect(try end("You've hit your 5-hour limit · \(later)", error: "server_error") == nil)
        // From 2.1.358, for a user who pays for extra usage and has used that up too.
        let spent = "You've hit your monthly spend limit · raise it at clau.de/usage-credits"
        for paid in ["You've hit your 5-hour limit · \(later) · out of usage credits", "You're out of usage credits · \(later)", "\(spent) · your 5-hour limit \(later)"] {
            #expect(try end(paid) == [minute + 7200], "\(paid)")
        }
        #expect(try end("\(spent) · your weekly limit resets Jan 5 at 3pm (UTC)") == nil && end(spent) == nil)
        for odd in ["API Error: Rate limit reached", "", "You've hit your 5-hour limit", "limit · resets 3pm", "limit · resets 13pm (UTC)", "limit · resets 0am (UTC)", "limit · resets 3pm (Nowhere/Else)",
                    "limit · resets 15:00 (UTC)"] { #expect(try end(odd) == nil, "\(odd)") }
        // Digits of other scripts are digits too, but no numbers to Swift.
        for odd in ["٣pm", "12:٣٠pm", "3:99pm"] { #expect(try end("limit · resets \(odd) (UTC)") == nil, "\(odd)") }
        try fire(box, #"{"session_id":"t","hook_event_name":"StopFailure","error":"rate_limit","agent_id":"x","last_assistant_message":"You've hit your 5-hour limit · \#(later)"}"#)
        let bySubagent = try saved(box, "claude_t_StopFailure_x")
        #expect(bySubagent?["limitEnds"] as? Double == minute + 7200, "the agents of a workflow wait too")
    }

    /// The texts are those of Claude Code 2.1.355. With `/goal` it tries again 1, 5 and 15 minutes after an error, and then gives up.
    @Test func aGoalThatTriesAgainAfterAnErrorIsPlanned() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func send(_ event: String, _ more: String = "") throws { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)"\#(more)}"#) }
        func again() throws {
            try send("UserPromptSubmit", #","prompt":"<task-notification>\n<summary>Goal check-in: continuing after the last turn ended early</summary>\n</task-notification>\nGoal check-in: SECRET""#)
        }
        /// In how many minutes it goes on, as far as Yawn knows.
        func fails(_ error: String = "server_error") throws -> [Double]? {
            try send("StopFailure", #","error":"\#(error)","last_assistant_message":"API Error: SECRET""#)
            for (file, _) in AgentEvent.read(from: box.paths.events) { #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET")) }
            let now = Date().timeIntervalSince1970
            return try (saved(box, "claude_s_StopFailure")?["runs"] as? [Double])?.map { (($0 - now) / 60).rounded() }
        }
        try send("UserPromptSubmit", #","prompt":"/goal SECRET""#)
        #expect(try fails() == nil, "after a minute, and nothing says so")
        try again(); #expect(try fails() == [5])
        try again(); try send("PostToolBatch", #","tool_calls":[]"#); #expect(try fails() == [15], "a step in between changes nothing")
        try again(); #expect(try fails() == nil, "that was the last one")
        // The user writes, and it begins to count again.
        try send("UserPromptSubmit", #","prompt":"go on""#); #expect(try fails() == nil)
        try again(); #expect(try fails("rate_limit") == nil, "it waits for the user then")
        try send("UserPromptSubmit", #","prompt":"go on""#); #expect(try fails() == nil)
        try again(); try send("Stop"); #expect(try fails() == nil)
    }

    private func inTwoHours() -> String {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let end = calendar.dateComponents([.hour, .minute], from: Date(timeIntervalSinceNow: 7200)), hour = end.hour!
        return "resets \((hour + 11) % 12 + 1):\(String(format: "%02d", end.minute!))\(hour < 12 ? "am" : "pm") (UTC)"
    }

    /// Seen with 2.1.346: once Claude published an artifact, it watches the page for the rest of the chat. That entry says "running" after every turn.
    @Test func aPublishedPageThatClaudeWatchesIsNoWork() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func stop(_ list: String, _ event: String = "Stop") throws -> AgentEvent {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":\#(event == "Stop" ? "null" : #""one""#),"background_tasks":[\#(list)],"session_crons":[]}"#)
            let (file, saved) = try #require(AgentEvent.read(from: box.paths.events).first { $0.event.event == event })
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET"))
            return saved
        }
        func monitor(_ about: String) -> String { #"{"id":"a","type":"monitor","status":"running","description":"\#(about)"}"# }
        let page = monitor("live updates for artifact https://claude.ai/artifact/SECRET (auto-armed on publish)"), people = monitor("presence on artifact https://claude.ai/artifact/SECRET")
        let mine = monitor("errors in SECRET.log")
        for watched in [page, people, "\(page),\(people)"] {
            let event = try stop(watched)
            #expect(event.tasks == 0 && event.shells == 0 && event.goesOn == false)
            #expect(try stop(watched, "SubagentStop").tasks == 0)
        }
        // Whatever else runs still counts, also a monitor that Claude was asked for.
        let both = try stop("\(page),\(mine)")
        #expect(both.tasks == 1 && both.goesOn == true)
        #expect(try stop(#"\#(page),{"id":"b","type":"shell","command":"SECRET","description":"live updates for artifact"}"#).shells == 1)
        // One that runs a command is real, whatever Claude calls it.
        #expect(try stop(#"{"id":"b","type":"monitor","command":"SECRET","description":"live updates for artifact SECRET"}"#).shells == 1)
    }

    /// Otherwise the last one would count as work until the chat's next turn, and at a used-up limit there is none.
    @Test func aSubagentThatEndsIsNotLeftInItsOwnList() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func tasks(_ event: String, _ list: String) throws -> Int? {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"one","background_tasks":[\#(list)]}"#)
            return AgentEvent.read(from: box.paths.events).first { $0.event.event == event }?.event.tasks
        }
        let one = #"{"id":"one","type":"subagent","status":"running"}"#, two = #"{"id":"two","type":"subagent"}"#, none = #"{"type":"subagent"}"#
        #expect(try tasks("SubagentStop", one) == 0)
        #expect(try tasks("SubagentStop", "\(one),\(two),\(none)") == 2)
        #expect(try tasks("SubagentStop", #"\#(two),{"id":"three","type":"shell","command":"x"}"#) == 1)
        #expect(try tasks("StopFailure", one) == 1, "only its end")
    }

    /// Whoever works on after the limit keeps the Mac awake, also when the news before was left out.
    @Test func workAfterAUsedUpLimitIsSeen() async throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let events = box.paths.events, news = #","prompt":"<task-notification>""#
        let alive: @Sendable () -> [AgentProcess] = {
            AgentEvent.read(from: events).prefix(1).compactMap { _, e in e.pid.map { process(e.agent, pid: $0, started: e.started, commands: [command()]) } }
        }
        var updates = AgentMonitor(paths: box.paths, pace: .init(working: 0.02, report: 9999), hooksWork: { _ in true }, processes: alive).sessions().makeAsyncIterator()
        _ = await updates.next()
        func send(_ event: String, _ more: String = "") throws { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)"\#(more)}"#) }
        let limit = #","error":"rate_limit","last_assistant_message":"You've hit your 5-hour limit · \#(inTwoHours())""#
        try send("UserPromptSubmit"); #expect(await updates.next()?.first?.state == .working)
        for more in [("PostToolBatch", ""), ("PostToolBatch", #","agent_id":"x""#), ("UserPromptSubmit", #","prompt":"Your claude.ai usage limit has reset.""#)] {
            try send("StopFailure", limit); #expect(await updates.next()?.first?.state != .working)
            try send("UserPromptSubmit", news)
            try send(more.0, more.1); #expect(await updates.next()?.first?.state == .working, "\(more)")
        }
        // Turns that news starts later count again.
        try send("Stop"); #expect(await updates.next()?.first?.state != .working)
        try send("UserPromptSubmit", news); #expect(await updates.next()?.first?.state == .working)
    }

    /// Seen with 2.1.355: a subagent or a command in the background is done while the chat is at its limit. Claude Code tells of
    /// a prompt, the limit refuses it at once, and no event says that the turn ended.
    @Test func newsStartsNoTurnAtAUsedUpLimit() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func send(_ event: String, _ more: String = "") throws { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)"\#(more)}"#) }
        func prompt(_ text: String) throws { try send("UserPromptSubmit", #","prompt":"\#(text)""#) }
        /// Whether Yawn hears of the news that something in the background is done.
        func newsCounts() throws -> Bool {
            let before = try saved(box, "claude_s_UserPromptSubmit")?["awake"] as? Double
            try prompt(#"<task-notification>\n<task-id>a</task-id>"#)
            return try saved(box, "claude_s_UserPromptSubmit")?["awake"] as? Double != before
        }
        func fail(_ text: String, _ more: String = "") throws { try send("StopFailure", #","error":"rate_limit","last_assistant_message":"\#(text)"\#(more)"#) }
        let limit = "You've hit your 5-hour limit · \(inTwoHours())"

        try prompt("hello")
        #expect(try newsCounts())
        try fail(limit, #","agent_id":"x""#)
        #expect(try newsCounts(), "only a subagent hit it, so the chat will too, or goes on")
        try fail(limit)
        #expect(try !newsCounts())
        #expect(try !newsCounts(), "nor that of the next one")

        // Whatever may begin a turn again.
        try prompt("Your claude.ai usage limit has reset. Continue the task")
        #expect(try newsCounts())
        for event in ["Stop", "Interrupt"] {
            try fail(limit); try send(event)
            #expect(try newsCounts(), "\(event)")
        }
        try fail("API Error: Rate limit reached")
        #expect(try newsCounts(), "no used-up limit")
        // The limit ended, and nothing went on yet.
        try fail(limit)
        #expect(try !newsCounts())
        let file = box.paths.events.appending(path: "claude_s_StopFailure.json")
        var old = try #require(try saved(box, "claude_s_StopFailure"))
        old["limitEnds"] = Date().timeIntervalSince1970 - 1
        try JSONSerialization.data(withJSONObject: old).write(to: file)
        #expect(try newsCounts())
    }

    /// An event that lands in the middle of a look must not make its agent pass for one without hooks.
    @Test func eventInTheMiddleOfALook() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let file = box.paths.events.appending(path: "s.json"), now = Clock.read()
        let e = AgentEvent(agent: .claude, session: "s", event: "UserPromptSubmit", time: now.now.time, total: now.now.total,
                           awake: now.now.awake, boot: now.boot, pid: 1, started: 1)
        let monitor = AgentMonitor(paths: box.paths, pace: .init(working: 0.02), hooksWork: { _ in true }, processes: {
            try? JSONEncoder().encode(e).write(to: file, options: .atomic)
            return [process(.claude, commands: [command()])]
        })
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.id) == ["claude-s"])
    }

    @Test(arguments: [
        (#""hook_event_name":"PermissionRequest","tool_name":"mcp__SECRET__x""#, "ToolRequest"),
        (#""hook_event_name":"PermissionRequest","tool_name":"Bash""#, "PermissionRequest"),
        (#""hook_event_name":"Notification","notification_type":"permission_prompt""#, "RequestReminder"),
        (#""hook_event_name":"PostToolUse","tool_name":"SECRET""#, "PostToolBatch"),
        (#""hook_event_name":"Notification","notification_type":"elicitation_dialog""#, "Notification"),
    ]) func tellsRequestsApart(json: String, name: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        try fire(box, #"{"session_id":"s",\#(json)}"#)
        #expect(try names(box) == ["claude_s_\(name).json"])
        #expect(try !String(contentsOf: box.paths.events.appending(path: "claude_s_\(name).json"), encoding: .utf8).contains("SECRET"))
    }

    @Test(arguments: [
        (#""thread_id":"s","kind":"sampling","status":"completed""#, "ModelRequestDone"),
        (#""thread_id":"SECRET","kind":"sampling","status":"completed""#, "ReviewRequestDone"),
        (#""thread_id":"SECRET","kind":"foreground_compaction","status":"completed""#, "ReviewRequestDone"),
        (#""thread_id":"SECRET","kind":"sampling","status":"failed","error":"SECRET""#, "ModelRequestFailed"),
        (#""thread_id":"SECRET","agent_id":"x","kind":"sampling","status":"completed""#, "ModelRequestDone_x"),
        (#""thread_id":"s","kind":"foreground_compaction","status":"completed""#, "CompactionDone"),
        (#""status":"completed""#, "ModelRequestDone"),     // before 0.172
        (#""thread_id":"s","kind":"background_compaction","status":"completed""#, nil),
    ]) func tellsCodexThreadsApart(json: String, name: String?) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        try fire(box, #"{"session_id":"s","turn_id":"019-t","hook_event_name":"PostModelRequest",\#(json)}"#, agent: "codex")
        let saved = AgentEvent.read(from: box.paths.events)
        guard let name else { return #expect(saved.isEmpty) }
        #expect(saved.map(\.file.lastPathComponent) == ["codex_s_\(name).json"] && saved.map(\.event.turn) == ["019-t"])
        #expect(try !String(contentsOf: saved[0].file, encoding: .utf8).contains("SECRET"))
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    /// By itself it would look again after hours.
    @Test(.timeLimit(.minutes(5))) func looksOnlyWhenSomethingHappens() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try FileManager.default.removeItem(at: box.paths.events)
        func save(_ name: String) throws {
            try FileManager.default.createDirectory(at: box.paths.events, withIntermediateDirectories: true)
            let now = Clock.read()
            let e = AgentEvent(agent: .claude, session: "s", event: name, time: now.now.time, total: now.now.total, awake: now.now.awake, boot: now.boot)
            try JSONEncoder().encode(e).write(to: box.paths.events.appending(path: "s_\(name).json"), options: .atomic)
        }
        let looks = Counter()
        let monitor = AgentMonitor(paths: box.paths, pace: .init(working: 0.02, waiting: 9999, idle: 9999), hooksWork: { _ in true }, processes: { looks.add(); return [] })
        var updates: AsyncStream<[AgentSession]>.Iterator? = monitor.sessions().makeAsyncIterator()
        /// Half a second without a look. What just changed may cause a few more first, however long a slow Mac takes for them.
        func quiet() async throws -> Bool {
            let first = looks.count
            while looks.count <= first + 5 {
                let before = looks.count
                try await Task.sleep(for: .milliseconds(500))
                if looks.count == before { return true }
            }
            return false
        }
        #expect(await updates?.next() == [])
        #expect(try await quiet())

        // The folder appears, goes away and comes back, as when hooks are removed and installed again.
        for _ in 0..<2 {
            try save("UserPromptSubmit")
            #expect(await updates?.next()?.map(\.state) == [.working])
            let before = looks.count                          // working, so it keeps an eye on it
            while looks.count < before + 5 { try await Task.sleep(for: .milliseconds(10)) }
            try save("Stop")
            #expect(await updates?.next()?.map(\.state) == [.waitingForUser])
            #expect(try await quiet())
            try FileManager.default.removeItem(at: box.paths.events)
            #expect(await updates?.next() == [])
            #expect(try await quiet())
        }
        updates = nil                                         // nobody listens any more
        try save("UserPromptSubmit")
        #expect(try await quiet())
    }

    /// Hooks that start working are used from their first event, not half a minute later.
    @Test func noticesThatHooksWorkNow() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let trusted = Counter()
        let monitor = AgentMonitor(paths: box.paths, pace: .init(working: 0.02, report: 9999), hooksWork: { _ in trusted.count > 0 }, processes: { [] })
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next() == [])
        trusted.add()
        let now = Clock.read()
        let e = AgentEvent(agent: .codex, session: "s", event: "Stop", time: now.now.time, total: now.now.total, awake: now.now.awake, boot: now.boot)
        try JSONEncoder().encode(e).write(to: box.paths.events.appending(path: "s_Stop.json"), options: .atomic)
        #expect(await updates.next()?.map(\.agent) == [.codex])
        #expect(Clock.read().now.awake - now.now.awake < 25, "the next look by itself would find it too")
    }

    /// While somebody saves Claude Code's settings, or writes a mistake into them, Yawn can't read them. The agent goes on
    /// and still sends its events. Hooks that stay broken say nothing any more, so then its processes count.
    @Test(arguments: [true, false]) func unreadableSettingsDoNotEndATurnAtOnce(justNow: Bool) async throws {
        let box = try Sandbox(); defer { box.remove() }
        let broken = Counter()
        let monitor = AgentMonitor(paths: box.paths, pace: .init(working: 0.02, report: 0.1, forget: justNow ? 1000 : 0),
                                   hooksWork: { $0 == .claude && broken.count == 0 }, processes: { [] })
        func save(_ name: String) throws {
            let now = Clock.read()
            let e = AgentEvent(agent: .claude, session: "s", event: name, time: now.now.time, total: now.now.total, awake: now.now.awake, boot: now.boot)
            try JSONEncoder().encode(e).write(to: box.paths.events.appending(path: "s_\(name).json"), options: .atomic)
        }
        try save("UserPromptSubmit")
        var updates = monitor.sessions().makeAsyncIterator()
        #expect(await updates.next()?.map(\.state) == [.working])
        broken.add()
        var seen: [[AgentSession.State]] = []
        for _ in 1...20 where seen.last != [] {
            try save("PostToolBatch")
            seen.append(try #require(await updates.next()).map(\.state))
        }
        #expect(justNow ? seen.allSatisfy { $0 == [.working] } : seen.last == [])
    }

    @Test(arguments: [#"\ud83d"#, #"\ud83d x"#, #"\ude00"#, #"\ud83d\ud83d\ude00"#, #"\\\ud83d"#, #"\ud83d\n"#])
    func textCutThroughAnEmoji(text: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        try fire(box, #"{"last_assistant_message":"\#(text)","session_id":"s","hook_event_name":"Stop"}"#)
        #expect(try names(box) == ["claude_s_Stop.json"])
    }

    @Test func doesNothingOnceYawnIsDeleted() throws {
        let box = try Sandbox(); defer { box.remove() }
        let stop = #"{"session_id":"s","hook_event_name":"Stop"}"#
        try fire(box, stop)
        #expect(try names(box).isEmpty)
        box.paths.noteApp(box.program)
        try FileManager.default.removeItem(at: box.program)
        try fire(box, stop)
        #expect(try names(box).isEmpty)
    }

    @Test func filesDoNotPileUp() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        for name in ["UserPromptSubmit", "Stop", "SessionEnd"] { try fire(box, #"{"session_id":"s","hook_event_name":"\#(name)"}"#) }
        #expect(try names(box) == ["claude_s_SessionEnd.json"])
        for i in 0..<600 { try Data().write(to: box.paths.events.appending(path: "old\(i)")) }
        try fire(box, #"{"session_id":"new","hook_event_name":"UserPromptSubmit"}"#)
        #expect(try names(box).count == 400)
        #expect(try names(box).contains("claude_new_UserPromptSubmit.json"))
    }

    /// A script's run leaves how long it had been done, for the wait after it. Quitting by hand after the answer ends that wait.
    @Test func tellsHowASessionEnded() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func end(_ reason: String, after events: [String]) throws -> AgentEvent {
            for name in events + ["SessionEnd"] { try fire(box, #"{"session_id":"s","hook_event_name":"\#(name)","reason":"\#(reason)"}"#) }
            return try #require(AgentEvent.read(from: box.paths.events).first?.event)
        }
        let done = try end("other", after: ["UserPromptSubmit", "Stop"])
        #expect(done.byHand == false && (0.0001...5).contains(done.idle ?? 0) && done.leftSince != nil)
        #expect(try end("other", after: ["Stop", "UserPromptSubmit"]).idle == nil)      // in the middle of a turn
        for reason in ["prompt_input_exit", "clear", "resume", "logout"] {
            #expect(try end(reason, after: ["UserPromptSubmit", "Stop"]).leftSince == nil)
        }
    }

    /// Seen with 2.1.358: `/background` ends the chat with the same reason as `/exit`, and Claude Code goes on in a new chat. That one
    /// sends no event before its next step, and a closed Mac slept in the middle of the answer.
    @Test func backgroundInTheMiddleOfATurnStartsTheUsualWait() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func look(_ events: [String], _ reason: String = "prompt_input_exit", after seconds: TimeInterval = 20) throws -> Decision {
            for name in events + ["SessionEnd"] { try fire(box, #"{"session_id":"s","prompt_id":"1","hook_event_name":"\#(name)","reason":"\#(reason)"}"#) }
            var tracker = SessionTracker(), clock = Clock.read()
            clock.now = Moment(time: clock.now.time + seconds, total: clock.now.total + seconds, awake: clock.now.awake + seconds)
            let sessions = tracker.sessions(events: AgentEvent.read(from: box.paths.events).map(\.event), processes: [], hooked: [.claude], clock: clock)
            return decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: clock.now.time))
        }
        // In the last one, the second message was sent during the first turn. It begins the next turn, and no event says so.
        for events in [["UserPromptSubmit"], ["UserPromptSubmit", "PostToolBatch"], ["Stop", "UserPromptSubmit"], ["UserPromptSubmit", "UserPromptSubmit", "Stop"]] {
            #expect(try look(events) == .hold(.agentEnded))
            #expect(AgentEvent.read(from: box.paths.events).first?.event.idle == nil, "the wait begins when the chat ends")
            #expect(try look(events, after: 301) == .allowSleep(.agentsDone))
        }
        #expect(try look(["UserPromptSubmit", "Interrupt"]) == .allowSleep(.agentsDone), "Ctrl-C until Claude Code quits")
        #expect(try look(["UserPromptSubmit", "Stop"]) == .allowSleep(.agentsDone), "`/exit` after the answer")
        #expect(try look(["UserPromptSubmit"], "clear") == .allowSleep(.agentsDone))
    }

    /// Seen with 2.1.355: `claude --continue` in a second window goes on with the same chat. Closing the first one said that the chat
    /// had ended, and a closed Mac slept in the middle of the answer.
    @Test(arguments: ["UserPromptSubmit", "PermissionRequest", "Stop"]) func aChatThatIsOpenTwiceEndsWithTheLastWindow(news: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        /// What another process of the chat sent last. A window that is still there is played by these tests, so its start is looked up.
        func other(_ pid: pid_t, started: Double) throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(news)"}"#)
            var event = try #require(try saved(box, "claude_s_\(news)"))
            event["pid"] = Int(pid); event["started"] = started
            try JSONSerialization.data(withJSONObject: event).write(to: box.paths.events.appending(path: "claude_s_\(news).json"))
        }
        func close() throws -> Set<String> {
            try fire(box, #"{"session_id":"s","hook_event_name":"SessionEnd","reason":"prompt_input_exit"}"#)
            return try names(box)
        }
        var info = proc_bsdinfo()
        _ = proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
        try other(getpid(), started: started)
        #expect(try close() == ["claude_s_\(news).json"], "the other window goes on")
        try other(getpid(), started: started - 60)
        #expect(try close() == ["claude_s_SessionEnd.json"], "a later program with the same number")
        try other(99_999_999, started: started)
        #expect(try close() == ["claude_s_SessionEnd.json"], "the other one is gone too")
    }

    @Test func clearKeepsHowManySubagentsGoOn() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func clear() throws -> AgentEvent {
            try fire(box, #"{"session_id":"s","hook_event_name":"SessionEnd","reason":"clear"}"#)
            return try #require(AgentEvent.read(from: box.paths.events).first?.event)
        }
        try fire(box, #"{"session_id":"s","hook_event_name":"Stop","background_tasks":[{"id":"a","type":"subagent"},{"id":"b","type":"subagent"},{"id":"c","type":"shell"}]}"#)
        #expect(try clear().tasks == 2)
        try fire(box, #"{"session_id":"s","hook_event_name":"Stop","background_tasks":[{"id":"a","type":"subagent"}]}"#)
        try fire(box, #"{"session_id":"s","hook_event_name":"SubagentStop","agent_id":"a","background_tasks":[{"id":"a","type":"subagent"}]}"#)
        #expect(try clear().tasks == 0)
        #expect(try clear().tasks == nil)
    }

    /// What the user stopped a while before `/clear` doesn't count again after it.
    @Test func clearKeepsWhatTheUserStoppedBefore() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents"), files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, at seconds: TimeInterval) throws {
            let file = folder.appending(path: "agent-\(id).meta.json")
            try Data(#"{"stoppedByUser":true}"#.utf8).write(to: file)
            try files.setAttributes([.modificationDate: Date(timeIntervalSinceNow: seconds)], ofItemAtPath: file.path)
        }
        try fire(box, #"{"session_id":"s","hook_event_name":"Stop","transcript_path":"\#(chat.path).jsonl","background_tasks":[{"id":"a","type":"subagent"},{"id":"b","type":"subagent"},{"id":"c","type":"subagent"}]}"#)
        // The turn ended ten minutes ago. One was stopped since, one before that and it goes on.
        let stop = box.paths.events.appending(path: "claude_s_Stop.json")
        var old = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: stop)) as? [String: Any])
        for key in ["time", "awake", "total"] { old[key] = try #require(old[key] as? Double) - 600 }
        try JSONSerialization.data(withJSONObject: old).write(to: stop)
        try note("a", at: -300); try note("b", at: -900)
        func left() -> [Int?] { AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)).map(\.tasks) }
        #expect(left() == [2])
        try fire(box, #"{"session_id":"s","hook_event_name":"SessionEnd","reason":"clear"}"#)
        #expect(left() == [2])
        try note("c", at: 0)
        #expect(left() == [1])
    }

    /// Esc and a failed request don't stop a workflow, and don't list it either. After `/clear` it goes on. Seen with 2.1.355.
    @Test(arguments: ["Interrupt", "StopFailure"]) func clearKeepsAWorkflowAfterACutOffTurn(event: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func send(_ event: String, by: String = "", _ more: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","transcript_path":"\#(chat.path).jsonl"\#(more)}"#)
        }
        func left() throws -> Int? {
            try send("SessionEnd", by: "", #","reason":"clear""#)
            let events = AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)); try FileManager.default.removeItem(at: box.paths.events)
            return events.map(\.tasks) == [nil] ? nil : events.compactMap(\.tasks).reduce(0, +)
        }
        let list = #","background_tasks":[{"id":"flow","type":"workflow"},{"id":"one","type":"subagent"}]"#
        try send("SubagentStart", by: "one"); try Data("{}".utf8).write(to: folder.appending(path: "agent-one.meta.json"))
        try send("SubagentStart", by: "inFlow"); try send("Stop", list); try send(event)
        #expect(try left() == 2, "the workflow once, and the subagent")
        try send("Stop", #","background_tasks":[{"id":"flow","type":"workflow"}]"#); try send(event)
        #expect(try left() == 1, "between two of its agents")
        try send("Stop", list); try send(event); try send("Stop", #","background_tasks":[]"#); try send(event)
        #expect(try left() == 0, "it was over before")
    }

    /// A subagent that started another one and waits for it is noted as finished. The chat's list names only the first. After `/clear` the second still works.
    @Test func clearKeepsTheSubagentOfASubagent() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: "agent-\(id).meta.json")) }
        func send(_ event: String, _ more: String) throws { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","transcript_path":"\#(chat.path).jsonl"\#(more)}"#) }
        try send("SubagentStart", #","agent_id":"two""#); try note("two", "{}")
        try send("SubagentStop", #","agent_id":"one","background_tasks":[{"id":"one","type":"subagent"},{"id":"two","type":"subagent"}]"#)
        try note("one", #"{"finished":true}"#)
        try send("Stop", #","background_tasks":[{"id":"one","type":"subagent"}]"#); try send("SessionEnd", #","reason":"clear""#)
        func left() -> [Int?] { AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)).map(\.tasks) }
        #expect(left() == [1])
        try note("two", #"{"stoppedByUser":true}"#)
        #expect(left() == [0])
    }

    /// The Mac was started again, and a chat went on before Yawn was open and could tidy up. Seconds awake begin again at 0 then,
    /// so what is left from before looks newer than everything.
    @Test func whatIsLeftFromBeforeARestartCountsNoMore() throws {
        let one = #"{"id":"a","type":"subagent"}"#, limit = #","error":"rate_limit","last_assistant_message":"You've hit your 5-hour limit · \#(inTwoHours())""#
        /// A chat whose events are from before a restart.
        func chat(_ old: (event: String, more: String)...) throws -> (box: Sandbox, send: (String, String) throws -> Void) {
            let box = try Sandbox()
            box.paths.noteApp(box.program)
            func send(_ event: String, _ more: String) throws { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)"\#(more)}"#) }
            for (event, more) in old { try send(event, more) }
            for (file, event) in AgentEvent.read(from: box.paths.events) {
                var event = event
                event.boot = "before"; event.awake += 500_000; event.total += 500_000
                try JSONEncoder().encode(event).write(to: file)
            }
            return (box, send)
        }
        /// Claude is still open after `/clear`.
        func goesOn(_ box: Sandbox) -> Bool {
            let events = AgentEvent.read(from: box.paths.events).map { var e = $0.event; (e.pid, e.started) = (1, 1); return e }
            var tracker = SessionTracker()
            return tracker.sessions(events: events, processes: [process(.claude)], hooked: [.claude], clock: .read()).contains { $0.isBusy }
        }
        for (old, new) in [("", one), (one, "")] {
            let (box, send) = try chat(("SubagentStop", #","agent_id":"x","background_tasks":[\#(old)]"#)); defer { box.remove() }
            try send("UserPromptSubmit", "")
            try send("Stop", #","background_tasks":[\#(new)]"#)
            try send("SessionEnd", #","reason":"clear""#)
            #expect(goesOn(box) == !new.isEmpty, "\(new)")
        }
        do {
            let (box, send) = try chat(("StopFailure", "")); defer { box.remove() }
            for (event, more) in [("UserPromptSubmit", ""), ("Stop", ""), ("SessionEnd", #","reason":"other""#)] { try send(event, more) }
            #expect(try saved(box, "claude_s_SessionEnd")?["idle"] != nil, "the wait goes on")
        }
        do {
            let (box, send) = try chat(("Stop", "")); defer { box.remove() }
            try send("UserPromptSubmit", ""); try send("StopFailure", limit)
            let before = try saved(box, "claude_s_UserPromptSubmit")?["awake"] as? Double
            try send("UserPromptSubmit", #","prompt":"<task-notification>""#)
            #expect(try saved(box, "claude_s_UserPromptSubmit")?["awake"] as? Double == before, "at a used-up limit news starts no turn")
        }
    }

    /// Claude Code sends no event when the user stops subagents with Ctrl-C, in the app, or by going back to an older message.
    /// Its notes about each are what 2.1.355 writes.
    @Test func subagentsTheUserStoppedAreNoWork() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents"), old = Date(timeIntervalSinceNow: -100)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ more: String = "", at date: Date = .now) throws {
            let file = folder.appending(path: "agent-\(id).meta.json")
            try Data(#"{"agentType":"general-purpose","description":"SECRET"\#(more)}"#.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        // Opening one of these for reading would wait forever, so nobody does.
        for file in [chat.appendingPathExtension("jsonl"), folder.appending(path: "agent-a.jsonl"), folder.appending(path: "agent-b.jsonl")] { try #require(mkfifo(file.path, 0o600) == 0) }
        func ends(_ list: String, event: String = "Stop", by: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","transcript_path":"\#(chat.path).jsonl","background_tasks":[\#(list)]}"#)
        }
        func left(_ event: String = "Stop") throws -> Int? {
            try #require(AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)).first { $0.event == event }).tasks
        }
        let stopped = #","stoppedByUser":true"#, finished = #","finished":true"#, two = #"{"id":"a","type":"subagent","description":"SECRET"},{"id":"b","type":"subagent"}"#
        try ends(two + #",{"id":"m","type":"monitor"},{"id":"w","type":"workflow"}"#)
        #expect(try left() == 4, "no notes at all")
        try note("a"); try note("b"); try note("unknown", stopped)
        #expect(try left() == 4, "both work")
        try note("a", stopped, at: old)
        #expect(try left() == 4, "from before, and it goes on since")
        try note("a", stopped)
        #expect(try left() == 3, "only one was stopped")
        try note("b", finished)
        #expect(try left() == 2, "what else runs isn't theirs")
        try note("a")
        #expect(try left() == 3, "it goes on")
        // Nothing but a small file of its own counts.
        for text in ["", "[]", #"{"stoppedByUser":true"#, #"{"stoppedByUser":true,"description":"\#(String(repeating: "x", count: 70_000))"}"#] {
            try Data(text.utf8).write(to: folder.appending(path: "agent-a.meta.json"))
            #expect(try left() == 3)
        }
        try FileManager.default.removeItem(at: folder.appending(path: "agent-a.meta.json"))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "agent-a.meta.json"), withDestinationURL: folder.appending(path: "agent-b.meta.json"))
        #expect(try left() == 3)
        try FileManager.default.removeItem(at: folder.appending(path: "agent-a.meta.json"))
        // The one that ends is in the list itself. What its chat left behind is known after `/clear` too.
        try note("b"); try ends(two, event: "SubagentStop", by: "a")
        try fire(box, #"{"session_id":"s","hook_event_name":"SessionEnd","reason":"clear"}"#)
        #expect(try left("SessionEnd") == 1)
        try note("b", stopped)
        #expect(try left("SessionEnd") == 0)
        for file in try FileManager.default.contentsOfDirectory(at: box.paths.events, includingPropertiesForKeys: nil) {
            #expect(try !String(contentsOf: file, encoding: .utf8).contains("SECRET"), "the title is never kept")
        }
    }

    /// After `/clear` a subagent's steps belong to the new chat, and Claude notes only there that the user stopped it. What else the old chat
    /// left running goes on: a command, another subagent. Seen with 2.1.355.
    @Test func stoppingASubagentAfterClearKeepsTheRest() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func note(_ chat: String, _ id: String, _ text: String) throws {
            let folder = box.root.appending(path: "chats/\(chat)/subagents")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appending(path: "agent-\(id).meta.json"))
        }
        func send(_ chat: String, _ event: String, _ more: String) throws {
            try fire(box, #"{"session_id":"\#(chat)","hook_event_name":"\#(event)","transcript_path":"\#(box.root.path)/chats/\#(chat).jsonl"\#(more)}"#)
        }
        var tracker = SessionTracker()
        func left(_ commands: [AgentProcess.Command] = []) -> Int {
            let events = AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = 7; e.started = 1; return e })
            return tracker.sessions(events: events, processes: [process(.claude, pid: 7, started: 1, commands: commands)], hooked: [.claude], clock: Clock.read())
                .reduce(0) { $0 + $1.runningCommands + ($1.state == .working ? 1 : 0) }
        }
        try note("old", "one", "{}"); try note("old", "two", "{}")
        try send("old", "Stop", #","background_tasks":[{"id":"one","type":"subagent"},{"id":"two","type":"subagent"}]"#)
        try send("old", "SessionEnd", #","reason":"clear""#)
        #expect(left() == 2)
        try note("new", "one", "{}"); try send("new", "PostToolBatch", #","agent_id":"one""#)
        #expect(left() > 0)
        try note("new", "one", #"{"stoppedByUser":true}"#)
        #expect(left() == 1, "the other one")
        #expect(left([command(started: Clock.read().now.awake - 60)]) == 2, "and a command")
        try note("new", "two", #"{"stoppedByUser":true}"#)
        #expect(left() == 0, "the other one was stopped too, before it took a step")
    }

    /// It had already taken a step after the turn or after Esc, which said that work goes on.
    @Test func aStoppedSubagentThatTookAStepIsNoWork() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: "agent-\(id).meta.json")) }
        func tell(_ event: String, by: String = "", _ more: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","transcript_path":"\#(chat.path).jsonl"\#(more)}"#)
        }
        func left() -> [AgentEvent] { AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)) }
        let stopped = #"{"stoppedByUser":true}"#
        for end in ["Stop", "Interrupt"] {
            try? FileManager.default.removeItem(at: box.paths.events)
            try note("one", "{}"); try note("two", "{}")
            try tell("UserPromptSubmit"); try tell(end, end == "Stop" ? #","background_tasks":[{"id":"one","type":"subagent"},{"id":"two","type":"subagent"}]"# : "")
            try tell("PostToolBatch", by: "one"); try tell("PostToolBatch", by: "two")
            #expect(SessionTracker.turnIsOpen(left()), "both work")
            try note("one", stopped)
            #expect(left().compactMap(\.by) == ["two"], "the other one goes on")
            #expect(SessionTracker.turnIsOpen(left()))
            try note("two", stopped)
            #expect(!SessionTracker.turnIsOpen(left()))
            try note("two", "{}"); try tell("PostToolBatch", by: "two")
            #expect(SessionTracker.turnIsOpen(left()), "it goes on since")
            try tell("SubagentStop", by: "two"); try note("two", #"{"finished":true}"#)
            #expect(left().contains { $0.event == "SubagentStop" }, "its end stays")
        }
    }

    /// Subagents go on in the background when the user presses Esc or the chat's request fails. The event doesn't list them, and one that
    /// takes long for a single step says nothing for minutes. Seen with 2.1.355.
    @Test(arguments: ["Interrupt", "StopFailure"]) func subagentsGoOnWhenTheTurnIsCutOff(event: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: "agent-\(id).meta.json")) }
        func send(_ event: String, by: String = "", _ more: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","transcript_path":"\#(chat.path).jsonl"\#(more)}"#)
        }
        func look(after seconds: Double = 0) throws -> AgentSession? {
            let events = AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = 7; e.started = 1; return e })
            var tracker = SessionTracker(), clock = Clock.read()
            clock.now = Moment(time: clock.now.time + seconds, total: clock.now.total + seconds, awake: clock.now.awake + seconds)
            return tracker.sessions(events: events, processes: [process(.claude, pid: 7, started: 1)], hooked: [.claude], clock: clock).first
        }
        try send("UserPromptSubmit")
        for id in ["works", "done", "stopped", "unknown"] { try send("SubagentStart", by: id) }
        for id in ["works", "done", "stopped"] { try note(id, "{}") }
        try send("SubagentStop", by: "done", #","background_tasks":[{"id":"works","type":"subagent"},{"id":"stopped","type":"subagent"}]"#)
        try note("stopped", #"{"stoppedByUser":true}"#)
        try send(event)
        #expect(try look(after: 1200)?.runningCommands == 1 && look()?.state == .waitingForUser)
        try send("PermissionRequest", by: "works"); try send(event)
        #expect(try look()?.runningCommands == 0 && look()?.question != nil, "it waits for its own answer")
        try send("PostToolBatch", by: "works"); try send(event)
        try note("works", #"{"stoppedByUser":true}"#)
        #expect(try look()?.runningCommands == 0)
        try note("works", "{}")
        try send("SessionEnd", #","reason":"clear""#)
        #expect(try look()?.runningCommands == 1, "and after /clear")
        try note("works", #"{"finished":true}"#)
        #expect(try look() == nil)
    }

    /// In the Claude app the chat waits for a subagent in front. Stop ends it, no event says so, and its note stays as it was. Seen with 2.1.355.
    @Test func aSubagentInFrontEndsWithTheTurn() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func begin(_ id: String, _ shape: String) throws {
            try send("SubagentStart", by: id)
            try Data(#"{"requestShape":"\#(shape)"}"#.utf8).write(to: folder.appending(path: "agent-\(id).meta.json"))
        }
        func send(_ event: String, by: String = "", _ more: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","tool_name":"Bash","transcript_path":"\#(chat.path).jsonl"\#(more)}"#)
        }
        func look() throws -> Int? {
            let events = AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = 7; e.started = 1; return e })
            var tracker = SessionTracker()
            return tracker.sessions(events: events, processes: [process(.claude, pid: 7, started: 1)], hooked: [.claude], clock: Clock.read()).first?.runningCommands
        }
        try send("UserPromptSubmit"); try begin("front", "foreground")
        try send("Interrupt")
        #expect(try look() == 0)
        try send("UserPromptSubmit"); try send("PermissionRequest")
        #expect(try look() == 0, "nor when a command needs an answer later")
        try begin("one", "foreground"); try begin("two", "foreground"); try send("PermissionRequest", by: "one")
        #expect(try look() == 1, "the other one works in this turn")
        try begin("back", "background"); try send("Interrupt")
        #expect(try look() == 1, "the one in the background goes on")
        try send("SessionEnd", by: "", #","reason":"clear""#)
        #expect(try look() == 1)
    }

    /// The chat or a subagent asks for a command, and the user is away. One that waits for its own answer does nothing.
    @Test(arguments: ["", "asks"]) func otherSubagentsGoOnWhileACommandNeedsAnAnswer(by: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ text: String) throws { try Data(text.utf8).write(to: folder.appending(path: "agent-\(id).meta.json")) }
        func send(_ event: String, by: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","tool_name":"Bash","transcript_path":"\#(chat.path).jsonl"}"#)
        }
        func look() throws -> AgentSession? {
            let events = AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map { var e = $0.event; e.pid = 7; e.started = 1; return e })
            var tracker = SessionTracker(), clock = Clock.read()
            clock.now = Moment(time: clock.now.time + 1200, total: clock.now.total + 1200, awake: clock.now.awake + 1200)
            return tracker.sessions(events: events, processes: [process(.claude, pid: 7, started: 1)], hooked: [.claude], clock: clock).first
        }
        try send("UserPromptSubmit")
        for id in ["works", by] where !id.isEmpty { try send("SubagentStart", by: id); try note(id, "{}") }
        try send("PermissionRequest", by: by)
        let one = try #require(try look())
        #expect(one.runningCommands == 1 && one.question != nil)
        try note("works", #"{"stoppedByUser":true}"#)
        #expect(try look()?.runningCommands == 0)
    }

    /// One that the user stopped long ago is still in the lists that Yawn makes itself. It doesn't stand in for one that is stopped now.
    @Test func whatWasStoppedLongAgoIsNoWorkLater() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        let chat = box.root.appending(path: "chats/s"), folder = chat.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func note(_ id: String, _ text: String, ago: TimeInterval = 0) throws {
            let file = folder.appending(path: "agent-\(id).meta.json")
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -ago)], ofItemAtPath: file.path)
        }
        func send(_ event: String, by: String = "", _ more: String = "") throws {
            try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","agent_id":"\#(by)","tool_name":"Bash","transcript_path":"\#(chat.path).jsonl"\#(more)}"#)
        }
        func tasks() -> Int? { AgentEvent.withoutStopped(AgentEvent.read(from: box.paths.events).map(\.event)).first { $0.event == "Stop" }?.tasks }
        try send("UserPromptSubmit"); try send("SubagentStart", by: "old"); try send("SubagentStart", by: "new")
        try note("old", #"{"stoppedByUser":true}"#, ago: 600); try note("new", "{}")
        try send("PermissionRequest"); try send("Stop", #","background_tasks":[{"id":"new","type":"subagent"}]"#)
        #expect(tasks() == 1)
        try note("new", #"{"stoppedByUser":true}"#)
        #expect(tasks() == 0)
    }

    /// Claude announces a message at once when the user writes it during a turn, but not that its turn begins, also after Esc.
    /// The numbers are the ids that 2.1.355 gave.
    @Test(arguments: ["Stop", "StopFailure", "Interrupt"]) func aMessageWrittenAheadStartsATurnWithoutAnEvent(event: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func send(_ events: (String, Int)...) throws {
            for (event, turn) in events { try fire(box, #"{"session_id":"s","hook_event_name":"\#(event)","prompt_id":"\#(turn)"}"#) }
        }
        func look(after seconds: Double = 0, drew: Double? = nil) throws -> AgentSession.State? {
            let events = AgentEvent.read(from: box.paths.events).map { file in
                var e = file.event; e.pid = 7; e.started = 1
                if e.event == "UserPromptSubmit" { e.awake -= 1 }       // nobody presses Esc as fast as this test
                return e
            }
            var tracker = SessionTracker(), clock = Clock.read()
            clock.now = Moment(time: clock.now.time + seconds, total: clock.now.total + seconds, awake: clock.now.awake + seconds)
            let claude = AgentProcess(agent: .claude, pid: 7, started: 1, cpu: 0, drew: drew.map { clock.now.time - $0 })
            return tracker.sessions(events: events, processes: [claude], hooked: [.claude], clock: clock).first?.state
        }
        try send(("UserPromptSubmit", 1), (event, 1))
        #expect(try look() == .waitingForUser)
        try send(("UserPromptSubmit", 2), ("UserPromptSubmit", 2), ("UserPromptSubmit", 2), (event, 2))
        #expect(try look() == .working && look(after: 100, drew: 1) == .working)
        #expect(try look(after: 100, drew: 90) == .waitingForUser, "the user took it back")
        try send((event, 3))
        #expect(try look() == .working, "the second one")
        try send((event, 4))
        #expect(try look() == .waitingForUser)
        try send(("UserPromptSubmit", 5), ("UserPromptSubmit", 5), ("PostToolBatch", 5), (event, 5))
        #expect(try look() == .waitingForUser, "read with what the tool said")
        try send(("UserPromptSubmit", 6), ("PostToolBatch", 6), ("UserPromptSubmit", 6), (event, 6))
        #expect(try look() == .working)
        try send((event, 7), ("UserPromptSubmit", 8), (event, 8))
        #expect(try look() == .waitingForUser)
        try send(("UserPromptSubmit", 9), ("UserPromptSubmit", 9), (event, 9), ("UserPromptSubmit", 10), (event, 10))
        #expect(try look() == .working, "written during a turn that began without an event itself")
        try send((event, 11))
        #expect(try look() == .waitingForUser)
        try send(("UserPromptSubmit", 12), ("UserPromptSubmit", 12), (event, 12))
        try fire(box, #"{"session_id":"s","hook_event_name":"Notification","notification_type":"idle_prompt"}"#)
        try send(("UserPromptSubmit", 13), (event, 13))
        #expect(try look() == .waitingForUser, "it was taken back, and Claude rested")

        // A command in the background is done during a turn. Claude reads that at once, so no other turn begins.
        func news(_ turn: Int) throws { try fire(box, #"{"session_id":"s","hook_event_name":"UserPromptSubmit","prompt":"<task-notification>\n<status>completed</status>","prompt_id":"\#(turn)"}"#) }
        try send(("UserPromptSubmit", 14), ("PostToolBatch", 14)); try news(14); try send((event, 14))
        #expect(try look() == .waitingForUser)
        try send(("UserPromptSubmit", 15), ("UserPromptSubmit", 15)); try news(15); try send((event, 15))
        #expect(try look() == .working, "the user's own message still waits")
        try send(("PostToolBatch", 16), (event, 16))        // that message's turn

        // The news comes during the last answer, and then the user writes. The news starts the next turn, and the message the one after it.
        try send(("UserPromptSubmit", 17), ("UserPromptSubmit", 17), (event, 17)); try news(18); try send((event, 18))
        #expect(try look() == .working, "the message begins a turn now")
        try send((event, 19))
        #expect(try look() == .waitingForUser)
    }

    /// A subagent was done during a turn, and the user presses Esc: the next turn begins in the same thousandth of a second.
    @Test func escDoesNotEndTheTurnThatBeginsWithIt() {
        func tell(_ name: String, _ at: Double, _ turn: String?) -> AgentEvent { var e = event(name, -at); e.turn = turn; return e }
        func isOpen(_ events: AgentEvent...) -> Bool { SessionTracker.turnIsOpen(events) }
        let first = tell("PostToolBatch", 5, "one"), news = tell("UserPromptSubmit", 32.279, "two")
        #expect(isOpen(first, news, tell("Interrupt", 32.28, "one")) && isOpen(first, tell("Interrupt", 32.27, "one"), news))
        #expect(!isOpen(first, news, tell("Interrupt", 32.3, "two")) && !isOpen(first, news, tell("Interrupt", 34, "one")))
        #expect(!isOpen(tell("UserPromptSubmit", 32.279, nil), tell("Interrupt", 32.28, nil)), "older ones don't say which turn")
    }

    /// It says that it is done while it waits for the one it started, and that one may be missing in the chat's own list.
    @Test func aSubagentOfASubagentStillCounts() throws {
        let box = try Sandbox(); defer { box.remove() }
        func tell(_ name: String, _ at: Double, by: String? = nil, _ subagents: [String]? = nil) -> AgentEvent {
            var e = event(name, -at, tasks: subagents?.count)
            e.by = by; e.subagents = subagents; e.chat = box.root.path; e.time = Date.now.timeIntervalSince1970 + at
            return e
        }
        let folder = box.root.appending(path: "subagents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"finished":true}"#.utf8).write(to: folder.appending(path: "agent-one.meta.json"))
        func left(_ others: AgentEvent...) -> Int? { AgentEvent.withoutStopped([tell("Stop", 0, ["one"])] + others)[0].tasks }
        #expect(left() == 0)
        #expect(left(tell("SubagentStop", -0.1, by: "one", ["two"])) == 1)
        #expect(left(tell("PostToolBatch", 3, by: "two")) == 1)
        try Data(#"{"stoppedByUser":true}"#.utf8).write(to: folder.appending(path: "agent-two.meta.json"))
        #expect(left(tell("PostToolBatch", 3, by: "two")) == 0)
    }

    /// Codex always says "other". An old chat that was only read, or one closed without a word, isn't work that ended.
    @Test func aChatThatDidNothingStartsNoWait() throws {
        let box = try Sandbox(); defer { box.remove() }
        box.paths.noteApp(box.program)
        func end(after events: [String]) throws -> AgentEvent {
            for name in events + ["SessionEnd"] {
                try fire(box, #"{"session_id":"s","hook_event_name":"\#(name)","reason":"other","kind":"sampling","status":"completed"}"#, agent: "codex")
            }
            return try #require(AgentEvent.read(from: box.paths.events).first { $0.event.session == "s" }?.event)
        }
        try fire(box, #"{"session_id":"another","hook_event_name":"Stop"}"#, agent: "codex")
        #expect(try end(after: []).leftSince == nil)
        let done = try #require(try end(after: ["UserPromptSubmit", "Stop"]).leftSince)
        for _ in 0..<2 {       // opened once more, and only read: the wait goes on, but doesn't start again
            let later = try #require(try end(after: []).leftSince)
            #expect(abs(later.awake - done.awake) < 0.001 && abs(later.total - done.total) < 0.1)
        }
        #expect(try end(after: ["PostModelRequest"]).leftSince != nil)      // `/compact` has no prompt
    }

    @Test func eventStillBeingWrittenIsNotRead() throws {
        let box = try Sandbox(); defer { box.remove() }
        let data = try JSONEncoder().encode(event("Stop", 1))
        try data.write(to: box.paths.events.appending(path: ".1.tmp"))
        #expect(AgentEvent.read(from: box.paths.events).isEmpty)
        try data.write(to: box.paths.events.appending(path: "s_Stop.json"))
        #expect(AgentEvent.read(from: box.paths.events).count == 1)
    }

    @Test func monitorTidies() throws {
        let box = try Sandbox(); defer { box.remove() }
        func save(_ e: AgentEvent) throws { try JSONEncoder().encode(e).write(to: box.paths.events.appending(path: "\(e.session)_\(e.event).json")) }
        try save(event("Stop", 3700, session: "ended")); try save(event("SessionEnd", 3610, session: "ended"))
        try save(event("Stop", 90_000, session: "old")); try save(event("Stop", 90, session: "live"))
        var before = event("Stop", 90, session: "previous")
        before.boot = "previous"
        try save(before)
        let leftover = box.paths.events.appending(path: ".1.tmp")
        try Data("half".utf8).write(to: leftover)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: leftover.path)
        _ = AgentEvent.readAndTidy(box.paths.events, clock(), [])
        #expect(try names(box) == ["live_Stop.json", ".1.tmp"])       // may still be being written
        _ = AgentEvent.readAndTidy(box.paths.events, clock(after: 60), [])
        #expect(try names(box) == ["live_Stop.json"])
    }

    /// The agent may be waiting for one command that runs for days.
    @Test func anUnfinishedTurnIsKeptWhileItsAgentRuns() throws {
        let box = try Sandbox(); defer { box.remove() }
        func save(_ name: String, _ secondsAgo: Double, session: String, pid: pid_t?) throws {
            try JSONEncoder().encode(event(name, secondsAgo, session: session, pid: pid)).write(to: box.paths.events.appending(path: "\(session)_\(name).json"))
        }
        try save("Stop", 90_100, session: "runs", pid: 1); try save("UserPromptSubmit", 90_000, session: "runs", pid: 1)
        try save("UserPromptSubmit", 90_100, session: "finished", pid: 1); try save("Stop", 90_000, session: "finished", pid: 1)
        try save("UserPromptSubmit", 90_100, session: "ended", pid: 1); try save("SessionEnd", 90_000, session: "ended", pid: 1)
        try save("UserPromptSubmit", 90_000, session: "closed", pid: 2)
        try save("UserPromptSubmit", 90_000, session: "reused", pid: 3)     // another program has this number now
        try save("UserPromptSubmit", 90_000, session: "unknown", pid: nil)
        let running = [process(.claude), process(.claude, pid: 3, started: 99)]
        _ = AgentEvent.readAndTidy(box.paths.events, clock(), running)
        #expect(try names(box) == ["runs_Stop.json", "runs_UserPromptSubmit.json"])
        _ = AgentEvent.readAndTidy(box.paths.events, clock(after: 2), [])
        #expect(try names(box).isEmpty)
    }
}

@Suite struct InstallerTests {
    static let files = [
        "{}", "{}\n", "{\n}\n",
        "{\"b\":1.0,\"a\":[1,2]}",
        "{\n    \"z\": 1.50,\n    \"url\": \"https:\\/\\/x\",\n    \"a\": { \"k\": [ ] }\n}\n",
        "{\n\t\"hooks\": {\n\t\t\"Stop\": [\n\t\t\t{ \"hooks\": [{ \"type\": \"command\", \"command\": \"say \\\"}\\\" done\" }] }\n\t\t],\n\t\t\"Interrupt\": []\n\t},\n\t\"model\": \"é\"\n}",
    ]

    @Test func codexGetsAPluginAndNothingElseChanges() throws {
        let box = try Sandbox(); defer { box.remove() }
        let theirs = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}"
        let before = "model = \"x\"\n\n[hooks.state.\"/a/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:1\"\n"
        try box.write(theirs, .codex)
        try Data(before.utf8).write(to: box.config)
        #expect(box.installer.status(of: .codex) == .notInstalled)
        try box.installer.install(for: .codex)
        #expect(box.installer.status(of: .codex) == .needsTrust)
        try box.approve()
        #expect(box.installer.status(of: .codex) == .installed)

        // Anything written again could need a new approval.
        let approved = try Data(contentsOf: box.config)
        try box.installer.install(for: .codex)
        try Data("newer program".utf8).write(to: box.program)
        #expect(box.installer.status(of: .codex) == .outdated)
        box.installer.refresh()
        #expect(box.installer.status(of: .codex) == .installed)
        #expect(try Data(contentsOf: box.config) == approved)

        try box.installer.uninstall(for: .codex)
        #expect(box.installer.status(of: .codex) == .notInstalled)
        #expect(try String(contentsOf: box.config, encoding: .utf8).trimmingCharacters(in: .newlines) == before.trimmingCharacters(in: .newlines))
        #expect(try box.text(.codex) == theirs)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.paths.yawn.path).filter { $0 != "bin" }.isEmpty)
    }

    /// Codex makes such a file for each plugin, and leaves it there when the plugin is removed.
    @Test(arguments: [true, false]) func onlyYawnsOwnNoteGoes(throughLink: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        #expect(CodexPlugin.note(for: "/Users/someone/.codex/config.toml") == "692cd414abaf904238315da8ce7b3d03acac00841c5b3c8f6acb2cbe514da443")
        var real = box.paths.codex
        if throughLink {
            real = box.root.appending(path: "real")
            try FileManager.default.moveItem(at: box.paths.codex, to: real)
            try FileManager.default.createSymbolicLink(at: box.paths.codex, withDestinationURL: real)
        }
        try box.installer.install(for: .codex)
        try box.approve()
        let folder = real.appending(path: ".hook-trust"), resolved = try #require(realpath(real.path, nil)); defer { free(resolved) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let others = [CodexPlugin.note(for: "/somewhere/else/config.toml"), "notes.txt"]
        for name in others + [box.config.path, String(cString: resolved) + "/config.toml"].map(CodexPlugin.note) {
            try Data("sha256:1".utf8).write(to: folder.appending(path: name))
        }
        try box.installer.uninstall(for: .codex)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == Set(others))
    }

    /// A changed plugin would have to be approved again by everyone. If this fails, that must be on purpose,
    /// and the plugin needs a new version number too.
    @Test func codexPluginStaysTheSame() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install(for: .codex)
        let folder = box.paths.codex.appending(path: "plugins/cache/yawn/yawn/1.0.0")
        let text = try ["hooks/hooks.json", ".codex-plugin/plugin.json"].map { try String(contentsOf: folder.appending(path: $0), encoding: .utf8) }
            .joined().replacing(box.root.path, with: "")
        #expect(SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() == "6aacdd421ea950f2f0512695da51be30391a4bf5697bd46815449abfe264b8cb")
    }

    /// The same for the command as everybody has it. In the test above it also names a folder.
    @Test func codexCommandStaysTheSameInTheUsualPlace() {
        let box = URL(filePath: "/nowhere"), hook = "'\(FileManager.default.homeDirectoryForCurrentUser.path)/Library/Application Support/Yawn/bin/yawn-hook'"
        let installer = HookInstaller(paths: AgentPaths(claude: box, codex: box, yawn: AgentPaths.usualYawn), program: box) { _ in }
        #expect(installer.command(.codex) == "if [ -x \(hook) ]; then \(hook) codex; else cat >/dev/null; fi")
    }

    @Test func codexThatCannotOrMayNot() throws {
        let box = try Sandbox(); defer { box.remove() }
        let old = HookInstaller(paths: box.paths, program: box.program) { _ in throw HookError.codexTooOld }
        #expect(throws: HookError.codexTooOld) { try old.install(for: .codex) }
        #expect(old.status(of: .codex) == .notInstalled)
        try Data("[features]\nhooks = false\n".utf8).write(to: box.config)
        #expect(throws: HookError.hooksTurnedOff("config.toml")) { try box.installer.install(for: .codex) }
        // Turned off by the user in ChatGPT.
        try Data().write(to: box.config)
        try box.installer.install(for: .codex)
        try Data(String(contentsOf: box.config, encoding: .utf8).replacing("enabled = true", with: "enabled = false").utf8).write(to: box.config)
        box.installer.refresh()
        #expect(box.installer.status(of: .codex) == .notInstalled)
    }

    /// The user can write anything into Codex's settings, before and after what Yawn's plugin adds.
    private static let theirs = "# my server, keep\n  [mcp_servers.mine]\n  command = \"npx\"\n  args = [\n    \"-y\",\n  ]\n"
        + "[plugins.\"calendar@theirs\"]\nenabled = true\n\n[marketplaces.theirs]\nsource = \"/x\"\n"

    private func change(_ box: Sandbox, _ change: (String) -> String) throws {
        try Data(change(String(contentsOf: box.config, encoding: .utf8)).utf8).write(to: box.config)
    }

    private func codexWorked(_ box: Sandbox) throws {
        let event = AgentEvent(agent: .codex, session: "s", event: "Stop", time: Date().timeIntervalSince1970 + 5, total: 1, awake: 1, boot: "b")
        try JSONEncoder().encode(event).write(to: box.paths.events.appending(path: "e.json"))
    }

    private func approved() throws -> Sandbox {
        let box = try Sandbox()
        try box.installer.install(for: .codex)
        try box.approve()
        #expect(box.installer.status(of: .codex) == .installed)
        return box
    }

    @Test(arguments: [true, false]) func removingThePluginKeepsEveryOtherByte(codexIsThere: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        let before = "model = \"x\"\r\n\n\n[hooks.state.\"/a/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:1\"\n"
        try Data(before.utf8).write(to: box.config)
        try box.installer.install(for: .codex)
        try box.approve()
        try change(box) { $0 + Self.theirs }
        let gone = HookInstaller(paths: box.paths, program: box.program) { _ in throw HookError.agentMissing(.codex) }
        try (codexIsThere ? box.installer : gone).uninstall(for: .codex)
        #expect(try String(contentsOf: box.config, encoding: .utf8) == before + Self.theirs)
        #expect(!FileManager.default.fileExists(atPath: box.paths.codex.appending(path: "plugins/cache/yawn").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.paths.yawn.path) == ["bin"])
    }

    /// A text over several lines can quote Yawn's own tables.
    @Test(arguments: ["\"\"\"", "\'\'\'"]) func textThatLooksLikeThePluginIsLeftAlone(quote: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        let before = "# not \"\"\" or \'\'\'\nnotes = \(quote)it's\n[plugins.\"yawn@yawn\"]\nenabled = true\n\(quote)\nmodel = \"x\"\n"
        try Data(before.utf8).write(to: box.config)
        let never = HookInstaller(paths: box.paths, program: box.program) { _ in Issue.record("Codex isn't needed here") }
        #expect(never.status(of: .codex) == .notInstalled)
        never.refresh()
        try never.uninstall(for: .codex)
        #expect(try String(contentsOf: box.config, encoding: .utf8) == before)
    }

    @Test func removingThePluginNeverLeavesHalfALineBreak() throws {
        let box = try approved(); defer { box.remove() }
        try change(box) { "model = \"x\"\n" + $0.trimmingCharacters(in: .newlines) }
        try change(box) { $0.replacing("\n", with: "\r\n") }
        let gone = HookInstaller(paths: box.paths, program: box.program) { _ in throw HookError.agentMissing(.codex) }
        try gone.uninstall(for: .codex)
        #expect(try String(contentsOf: box.config, encoding: .utf8) == "model = \"x\"\r\n")
    }

    @Test(arguments: [",", "=", "#"]) func removingThePluginKeepsATableWithAnOddName(sign: String) throws {
        let box = try approved(); defer { box.remove() }
        let odd = "[projects.\"/a\\\"\(sign)b\"]\ntrust_level = \"trusted\"\n"
        try change(box) { $0 + odd }
        try box.installer.uninstall(for: .codex)
        #expect(try String(contentsOf: box.config, encoding: .utf8) == odd)
    }

    @Test func pluginIsRemovedAfterItsMarketplaceWas() throws {
        let box = try approved(); defer { box.remove() }
        try box.pretendCodex(["plugin", "marketplace", "remove", "yawn"])
        try box.installer.uninstall(for: .codex)
        #expect(try !String(contentsOf: box.config, encoding: .utf8).contains("yawn"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.paths.yawn.path) == ["bin"])
    }

    /// An event only proves something when Codex writes approvals in a way Yawn doesn't know.
    @Test func codexWorkedIsNotAlwaysProof() throws {
        let box = try approved(); defer { box.remove() }
        let toml = try String(contentsOf: box.config, encoding: .utf8)
        try codexWorked(box)
        try change(box) { _ in toml + "enabled = false\n" }        // the last one
        #expect(box.installer.status(of: .codex) == .needsTrust)
        let first = try #require(toml.range(of: "sha256:"))
        try change(box) { _ in toml.replacingCharacters(in: first, with: "sha256:0") }
        #expect(box.installer.status(of: .codex) == .needsTrust)
        try change(box) { _ in toml.replacing("sha256:", with: "sha512:") }
        #expect(box.installer.status(of: .codex) == .installed)
    }

    /// Codex says "modified" and runs nothing, for example because a new version looks at more than the old one.
    @Test func aSilentCodexIsApprovedAgain() throws {
        let box = try approved(), hooks = box.installer; defer { box.remove() }
        try change(box) { $0 + Self.theirs }
        let plugin = box.paths.codex.appending(path: "plugins/cache/yawn/yawn/1.0.0/hooks/hooks.json"), before = try Data(contentsOf: plugin)
        try codexWorked(box)
        try FileManager.default.moveItem(at: box.paths.events.appending(path: "e.json"), to: box.paths.events.appending(path: "codex_s_Stop.json"))
        #expect(hooks.note(.codex, heard: false) && hooks.status(of: .codex) == .silent)
        hooks.refresh()
        #expect(hooks.status(of: .codex) == .silent, "only the user's own try changes anything")
        try hooks.install(for: .codex)
        #expect(hooks.status(of: .codex) == .needsTrust)
        #expect(try String(contentsOf: box.config, encoding: .utf8).contains(Self.theirs) && Data(contentsOf: plugin) == before)
        try box.approve()
        #expect(hooks.status(of: .codex) == .installed)
        try hooks.install(for: .codex)
        #expect(hooks.status(of: .codex) == .installed)
    }

    @Test func changedPluginNeedsANewApproval() throws {
        let box = try approved(); defer { box.remove() }
        let copies = box.paths.codex.appending(path: "plugins/cache/yawn/yawn")
        // The same files again keep the approval.
        try FileManager.default.removeItem(at: copies)
        box.installer.refresh()
        #expect(box.installer.status(of: .codex) == .installed)
        // As if another version of Yawn had put it there.
        try FileManager.default.moveItem(at: copies.appending(path: "1.0.0"), to: copies.appending(path: "0.9.0"))
        let manifest = copies.appending(path: "0.9.0/.codex-plugin/plugin.json")
        try Data(String(contentsOf: manifest, encoding: .utf8).replacing("1.0.0", with: "0.9.0").utf8).write(to: manifest)
        try change(box) { $0 + Self.theirs }
        box.installer.refresh()
        #expect(box.installer.status(of: .codex) == .needsTrust)
        let toml = try String(contentsOf: box.config, encoding: .utf8)
        #expect(!toml.contains("hooks.state") && toml.contains(Self.theirs))
    }

    /// A newer Codex may give the folder another name, or keep its plugins in another place. The approval must survive that.
    @Test(arguments: ["plugins/cache/yawn/yawn/0123abcd", "plugins/store/yawn"]) func codexMayKeepItsCopyElsewhere(place: String) throws {
        let box = try approved(); defer { box.remove() }
        let copy = box.paths.codex.appending(path: "plugins/cache/yawn/yawn/1.0.0"), new = box.paths.codex.appending(path: place)
        try FileManager.default.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: copy, to: new)
        let before = try Data(contentsOf: box.config)
        // It takes the plugin again, but Yawn never sees that.
        var hooks = HookInstaller(paths: box.paths, program: box.program) { #expect($0 == ["plugin", "add", "yawn@yawn"]) }
        hooks.claudeCode = { nil }
        #expect(hooks.status(of: .codex) == .installed && hooks.installed(.codex) != nil)
        hooks.refresh()
        #expect(hooks.status(of: .codex) == .installed)
        #expect(try Data(contentsOf: box.config) == before)
        // The first time on such a Codex.
        try change(box) { $0.replacing(/\n\[hooks\.state[^\[]*/, with: "") }
        try hooks.install(for: .codex)
        #expect(hooks.status(of: .codex) == .needsTrust)
    }

    @Test(arguments: [
        ("$\n[features]\nplugins = false\n", HookStatus.notInstalled),
        ("features.hooks = false\n$", .notInstalled),
        ("$\n[ features ] # mine\nhooks = false # off\n", .notInstalled),
        ("$\n[features] # hooks = false\n#plugins = false\n", .installed),
        ("notes = [\n  \"a\", # b\n]\n$", .installed),
    ]) func readsWhatPeopleWriteIntoCodexSettings(text: String, status: HookStatus) throws {
        let box = try approved(); defer { box.remove() }
        try change(box) { text.replacing("$", with: $0.replacing("[plugins.\"yawn@yawn\"]", with: "[ plugins.'yawn@yawn' ] # Yawn")) }
        #expect(box.installer.status(of: .codex) == status)
    }

    @Test func leavesReadOnlyCodexSettingsAlone() throws {
        let box = try Sandbox(); defer { box.remove() }
        func lock(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: box.config.path) }
        try Data("model = \"x\"\n".utf8).write(to: box.config)
        try lock(0o400)
        let old = HookInstaller(paths: box.paths, program: box.program) { _ in throw HookError.codexTooOld }
        #expect(throws: HookError.readOnly("config.toml")) { try old.install(for: .codex) }
        try lock(0o600)
        try box.installer.install(for: .codex)
        try lock(0o400)
        #expect(throws: HookError.readOnly("config.toml")) { try old.uninstall(for: .codex) }
        #expect(old.status(of: .codex) == .needsTrust)
    }

    private func script(_ text: String, at file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    /// An old one that npm once put in /usr/local/bin, or that nvm left with an older Node, comes before the one the user runs.
    @Test func anOldCodexBesideTheOneInUse() throws {
        let box = try Sandbox(); defer { box.remove() }
        let old = box.root.appending(path: "usr/local/bin/codex"), new = box.root.appending(path: ".nvm/versions/node/v24.1.0/bin/codex")
        let finder = AgentFinder(home: box.root, root: box.root, path: "", apps: { _ in [] })
        func isChosen(_ file: URL) -> Bool { finder.codex()?.resolvingSymlinksInPath() == file.resolvingSymlinksInPath() }
        #expect(finder.codex() == nil)
        try script("#!/bin/sh\necho codex-cli 0.150.0\n", at: old)
        #expect(isChosen(old), "the only one, so the user is told to update it")
        try script("#!/bin/sh\necho codex-cli 0.180.0\n", at: new)
        #expect(finder.installed().map(\.command?.path) == [old.path])
        #expect(isChosen(new))
        try script("#!/bin/sh\nexit 1\n", at: old)
        #expect(isChosen(new), "one that doesn't work any more")
        try script("#!/bin/sh\nexit 1\n", at: new)
        #expect(isChosen(old), "a version that can't be read is no reason to give up")
    }

    /// Adding Yawn asks for the program at each step. What else is called codex may do anything, and must not hold setup up each time.
    @Test func otherCodexesRunOnlyOnce() throws {
        let box = try Sandbox(); defer { box.remove() }
        let old = box.root.appending(path: "usr/local/bin/codex"), new = box.root.appending(path: ".nvm/versions/node/v24.1.0/bin/codex")
        let finder = AgentFinder(home: box.root, root: box.root, path: "", apps: { _ in [] }), chosen = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let runs = box.root.appending(path: "runs"), began = Date.now
        try script("#!/bin/sh\necho x >> '\(runs.path)'\nsleep 30 &\nexit 0\n", at: old)       // leaves something running that never answers
        try script("#!/bin/sh\necho codex-cli 0.180.0\n", at: new)
        for _ in 0..<5 { #expect(finder.codex(chosen)?.path.contains(".nvm") == true) }
        #expect(try String(contentsOf: runs, encoding: .utf8) == "x\n")
        #expect(Date.now.timeIntervalSince(began) < 20, "it doesn't wait for that one")
        try FileManager.default.removeItem(at: new)
        #expect(finder.codex(chosen)?.path.contains(".nvm") == false, "gone again")
    }

    @Test func codexFromNpmFindsItsNode() throws {
        let box = try Sandbox(); defer { box.remove() }
        let codex = box.root.appending(path: "Library/pnpm/codex")
        try script("#!/usr/bin/env yawn-test-node\n", at: codex)
        try script("#!/bin/sh\nexit 0\n", at: box.root.appending(path: ".nvm/versions/node/v1/bin/yawn-test-node"))
        let folders = AgentFinder(home: box.root, root: box.root, path: "", apps: { _ in [] }).folders()
        try CodexPlugin.run(codex, [], home: box.paths.codex, folders: folders)
    }

    @Test func readsTheVersionOfCodex() throws {
        let box = try Sandbox(); defer { box.remove() }
        for (name, text, version) in [("a", "echo codex-cli 0.163.0", AgentVersion(0, 163, 0)), ("b", "echo codex-cli 0.164.0-alpha.2", AgentVersion(0, 164, 0)),
                                      ("c", "echo hello", nil), ("d", ":", nil), ("e", "echo 0.170.0; exit 1", nil)] {
            let codex = box.root.appending(path: name)
            try script("#!/bin/sh\n[ \"$1\" = --version ] && \(text)\n", at: codex)
            #expect(CodexPlugin.version(of: codex) == version, "\(text)")
        }
    }

    @Test(.enabled(if: realCodex != nil)) func readsTheVersionOfTheRealCodex() {
        #expect(CodexPlugin.version(of: Self.realCodex!) != nil)
    }

    /// The one that is asked for its version is also the one that adds the plugin.
    @Test func asksTheCodexItFoundForItsVersion() throws {
        let box = try Sandbox(); defer { box.remove() }
        let codex = box.root.appending(path: "found")
        try script("#!/bin/sh\necho codex-cli 0.163.0\n", at: codex)
        let installer = HookInstaller(paths: box.paths, program: box.program, findCodex: { codex })
        #expect(installer.codexVersion() == AgentVersion(0, 163, 0))
        #expect(throws: HookError.codexTooOld) { try installer.install(for: .codex) }
        #expect(HookInstaller(paths: box.paths, program: box.program, findCodex: { nil }).codexVersion() == nil)
    }

    /// It would never list two of the hooks, so "Trust all" would never be enough.
    @Test func anOlderCodexIsToBeUpdatedFirst() throws {
        let box = try Sandbox(); defer { box.remove() }
        var installer = box.installer
        installer.codexVersion = { AgentVersion(0, 163, 0) }
        #expect(throws: HookError.codexTooOld) { try installer.install(for: .codex) }
        #expect(installer.status(of: .codex) == .notInstalled)
        #expect(!FileManager.default.fileExists(atPath: box.config.path))
        // One that already has the plugin, from a Yawn that didn't look.
        try box.installer.install(for: .codex)
        let before = try String(contentsOf: box.config, encoding: .utf8)
        #expect(throws: HookError.codexTooOld) { try installer.install(for: .codex) }
        #expect(try String(contentsOf: box.config, encoding: .utf8) == before)
        installer.codexVersion = { AgentVersion(0, 164, 0) }
        try installer.install(for: .codex)
        #expect(installer.status(of: .codex) == .needsTrust)
        try box.approve()
        installer.codexVersion = { Issue.record("Codex needn't run for this"); return nil }
        installer.refresh()
        #expect(installer.status(of: .codex) == .installed)
    }

    /// Every command of Codex 0.180.0 fails then, also one that only reads. Updating Codex doesn't help.
    @Test(arguments: [true, false]) func aMistakeInCodexsSettingsIsNoOldCodex(mistake: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        let text = mistake ? "model = gpt\n" : "model = \"gpt\"\n"
        try Data(text.utf8).write(to: box.config)
        let installer = HookInstaller(paths: box.paths, program: box.program) { arguments in
            if mistake || arguments != ["features", "list"] { throw HookError.codexTooOld }
        }
        #expect(throws: mistake ? HookError.unreadable("config.toml") : .codexTooOld) { try installer.install(for: .codex) }
        #expect(try String(contentsOf: box.config, encoding: .utf8) == text)
    }

    @Test func stopsACodexThatHangs() throws {
        let box = try Sandbox(); defer { box.remove() }
        let codex = box.root.appending(path: "codex-hangs")
        try script("#!/bin/sh\ntrap '' TERM\nwhile [ $SECONDS -lt 200 ]; do /bin/sleep 0.2; done\n", at: codex)
        // Left alone it would end well, only much later.
        #expect(throws: HookError.codexTooOld) { try CodexPlugin.run(codex, [], home: box.paths.codex, patience: 0.5) }
    }

    /// With the Codex on this Mac, in an empty folder of its own.
    @Test(.enabled(if: realCodex != nil)) func realCodexTakesThePlugin() throws {
        let box = try Sandbox(); defer { box.remove() }
        try Data("cli_auth_credentials_store = \"file\"\n[analytics]\nenabled = false\n".utf8).write(to: box.config)
        let home = box.paths.codex
        let installer = HookInstaller(paths: box.paths, program: box.program) { try CodexPlugin.run(Self.realCodex!, $0, home: home) }
        try installer.install(for: .codex)
        #expect(installer.status(of: .codex) == .needsTrust)
        try installer.install(for: .codex)
        try installer.uninstall(for: .codex)
        #expect(installer.status(of: .codex) == .notInstalled)
        #expect(try !String(contentsOf: box.config, encoding: .utf8).contains("yawn"))
    }
    @Test(.enabled(if: realCodex != nil)) func realCodexRemovesThePluginAndNothingElse() throws {
        let box = try Sandbox(); defer { box.remove() }
        let before = "cli_auth_credentials_store = \"file\"\n[analytics]\nenabled = false\n", home = box.paths.codex
        try Data(before.utf8).write(to: box.config)
        let codex: @Sendable ([String]) throws -> Void = { try CodexPlugin.run(Self.realCodex!, $0, home: home) }
        let installer = HookInstaller(paths: box.paths, program: box.program, codex: codex)
        try installer.install(for: .codex)
        try box.approve()
        #expect(installer.status(of: .codex) == .installed)
        try change(box) { $0 + Self.theirs }
        try codex(["plugin", "marketplace", "remove", "yawn"])
        try installer.uninstall(for: .codex)
        #expect(try String(contentsOf: box.config, encoding: .utf8) == before + Self.theirs)
    }
    /// An app cleaner took Yawn's folder along with Yawn, but not what is in Codex's. Then Yawn was installed again.
    @Test(.enabled(if: realCodex != nil)) func realCodexListsItsPluginsAfterYawnsFolderWasDeleted() throws {
        let box = try Sandbox(); defer { box.remove() }
        try Data("cli_auth_credentials_store = \"file\"\n[analytics]\nenabled = false\n".utf8).write(to: box.config)
        let home = box.paths.codex, codex: @Sendable ([String]) throws -> Void = { try CodexPlugin.run(Self.realCodex!, $0, home: home) }
        let installer = HookInstaller(paths: box.paths, program: box.program, codex: codex)
        try installer.install(for: .codex)
        try box.approve()
        let settings = try Data(contentsOf: box.config)
        try FileManager.default.removeItem(at: box.paths.yawn)
        #expect(throws: (any Error).self) { try codex(["plugin", "list"]) }
        installer.refresh()
        try codex(["plugin", "list"])
        #expect(installer.status(of: .codex) == .installed)
        #expect(try Data(contentsOf: box.config) == settings)
    }
    private static let realCodex = AgentFinder().codex()

    @Test(arguments: files) func addsAndRemovesWithoutTouchingAnythingElse(before: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write(before, .claude)
        #expect(box.installer.status(of: .claude) == .notInstalled)
        try box.installer.install(for: .claude)
        #expect(box.installer.status(of: .claude) == .installed)
        let installed = try box.text(.claude)
        #expect(try JSONSerialization.jsonObject(with: Data(installed.utf8)) is [String: Any])
        try box.installer.install(for: .claude)
        #expect(try box.text(.claude) == installed)

        try box.installer.uninstall(for: .claude)
        // A list or an object that was already empty isn't told apart from one Yawn emptied.
        let expected = before == "{\n}\n" ? "{}\n" : before.replacing(",\n\t\t\"Interrupt\": []", with: "")
        #expect(try box.text(.claude) == expected)
        for file in [box.paths.hook, box.paths.app, box.paths.events, box.paths.record(.claude)] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
    }

    /// Settings can hold API keys.
    @Test func keepsNoCopyOfTheSettings() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write("{\"key\": \"SECRET\"}", .claude)
        let folder = box.paths.folder(.claude), leftover = folder.appending(path: ".yawn-\(UUID().uuidString)"), other = folder.appending(path: ".yawn-mine")
        for file in [leftover, other] { try Data("SECRET".utf8).write(to: file) }   // the first as if a save had crashed
        try box.installer.install(for: .claude)
        let files = FileManager.default.enumerator(at: box.root, includingPropertiesForKeys: [.isRegularFileKey])!.compactMap { $0 as? URL }
        let copies = files.filter { (try? String(contentsOf: $0, encoding: .utf8))?.contains("SECRET") == true }.map(\.lastPathComponent)
        #expect(Set(copies) == [box.paths.settings(.claude).lastPathComponent, ".yawn-mine"])
    }

    /// The disk seems full halfway, and nothing in the folder can be deleted. So the unfinished copy stays as it was
    /// while it was being written, and must not have been readable for other users of this Mac even then.
    /// In a process of its own, because the limit is for all of its files.
    @Test func unfinishedCopyOfTheSettingsIsPrivate() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try InstallerTests().leavesAnUnfinishedCopy()
            exit(7)
        }
    }

    private func leavesAnUnfinishedCopy() throws {
        let box = try Sandbox(); defer { box.remove() }
        let half = 1 << 16, text = "{\"key\": \"" + String(repeating: "SECRET..", count: 2 * half / 8) + "\"}", folder = box.paths.claude.path
        try box.write(text, .claude)
        var limit = rlimit()
        getrlimit(RLIMIT_FSIZE, &limit)
        let usual = limit, action = signal(SIGXFSZ, SIG_IGN)
        limit.rlim_cur = rlim_t(half)
        #expect(chflags(folder, UInt32(UF_APPEND)) == 0 && setrlimit(RLIMIT_FSIZE, &limit) == 0)
        #expect(throws: (any Error).self) { try box.installer.install(for: .claude) }
        limit = usual
        setrlimit(RLIMIT_FSIZE, &limit)
        signal(SIGXFSZ, action)
        chflags(folder, 0)

        #expect(try box.text(.claude) == text)
        let copies = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0 != "settings.json" }
        #expect(copies.count == 1)
        for copy in copies {
            let attributes = try FileManager.default.attributesOfItem(atPath: folder + "/" + copy)
            #expect(attributes[.posixPermissions] as? Int == 0o600 && attributes[.size] as? Int == half)
        }
        // The next try cleans it up.
        try box.installer.install(for: .claude)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["settings.json"])
    }

    /// Rewrites what is installed as if an older Yawn had done it.
    private func makeOld(_ box: Sandbox) throws {
        for file in [box.paths.settings(.claude), box.paths.record(.claude)] {
            let text = try String(contentsOf: file, encoding: .utf8).replacing("\\/", with: "/")
            #expect(text.contains("else cat >/dev/null; fi"))
            try Data(text.replacing("else cat >/dev/null; fi", with: "fi").utf8).write(to: file)
        }
        try Data("newer program".utf8).write(to: box.program)
    }

    @Test func updateRefreshesOnlyWhatItMust() throws {
        let box = try Sandbox(); defer { box.remove() }
        func inode() throws -> Int? { try FileManager.default.attributesOfItem(atPath: box.paths.settings(.claude).path)[.systemFileNumber] as? Int }
        try box.write("{ \"a\": 1 }", .claude)
        box.installer.refresh()
        #expect(!FileManager.default.fileExists(atPath: box.paths.hook.path))         // never installed
        #expect(try box.text(.claude) == "{ \"a\": 1 }")

        try box.installer.install(for: .claude)
        let working = box.installer.status(of: .claude), text = try box.text(.claude), file = try inode()
        try Data("newer program".utf8).write(to: box.program)
        #expect(box.installer.status(of: .claude) == .outdated)
        box.installer.refresh()
        #expect(box.installer.status(of: .claude) == working)
        #expect(try box.text(.claude) == text)
        #expect(try inode() == file)                                                  // not even saved again

        try makeOld(box)
        #expect(box.installer.status(of: .claude) == .outdated)
        box.installer.refresh()
        #expect(box.installer.status(of: .claude) == working)
        #expect(try box.text(.claude) == text)
    }

    @Test(arguments: [false, true]) func updateNeverPutsBackWhatTheUserRemoved(older: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install(for: .claude)
        if older { try makeOld(box) }
        let fewer = try box.text(.claude).replacing("\"Stop\"", with: "\"Removed\"").replacing("yawn-hook", with: "gone", maxReplacements: 2)
        try box.write(fewer, .claude)
        box.installer.refresh()
        #expect(try box.text(.claude) == fewer)
        try box.write("{}", .claude)
        box.installer.refresh()
        #expect(try box.text(.claude) == "{}")
    }

    @Test(arguments: [false, true]) func removalLeavesNoEntriesBehind(older: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write("{ \"a\": 1 }", .claude)
        try box.installer.install(for: .claude)
        if older { try makeOld(box) }
        else {
            try box.write(box.text(.claude).replacing("\"timeout\": 3", with: "\"timeout\": 9"), .claude)
            try box.installer.install(for: .claude)
        }
        try box.installer.uninstall(for: .claude)
        #expect(try box.text(.claude) == "{ \"a\": 1 }")
    }

    @Test func keepsHardLinksTogether() throws {
        let box = try Sandbox(); defer { box.remove() }
        let other = box.root.appending(path: "other name")
        try box.write("{ \"a\": 1 }", .claude)
        try FileManager.default.linkItem(at: box.paths.settings(.claude), to: other)
        try box.installer.install(for: .claude)
        #expect(try box.text(.claude).contains("yawn-hook"))
        #expect(try String(contentsOf: other, encoding: .utf8) == box.text(.claude))
        try box.installer.uninstall(for: .claude)
        #expect(try box.text(.claude) == "{ \"a\": 1 }")                                // and nothing after it
        #expect(try String(contentsOf: other, encoding: .utf8) == box.text(.claude))
    }

    @Test func makesAndRemovesItsOwnFile() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install(for: .claude)
        #expect(try box.text(.claude).contains("UserPromptSubmit"))
        try box.installer.uninstall(for: .claude)
        #expect(!FileManager.default.fileExists(atPath: box.paths.settings(.claude).path))
    }

    @Test(arguments: ["{ \"a\": 1, ", "{ \"a\": 1, }", "{\"a\": {\"b\": [1, 2,\n]}, \"c\": 1}", "[]", "// note\n{}", "{\"hooks\": []}", "{\"hooks\": {\"Stop\": {}}}"])
    func refusesWhatItCannotUnderstand(text: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write(text, .claude)
        #expect(throws: HookError.unreadable(box.paths.settings(.claude).lastPathComponent)) { try box.installer.install(for: .claude) }
        #expect(try box.text(.claude) == text)
    }

    /// Claude Code then ignores the whole file and sends no more events, also from open chats.
    @Test func isNotConnectedWhileTheFileHasAnExtraComma() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write("{\n  \"model\": \"a comma, [in a text,]\",\n  \"list\": [1, 2]\n}\n", .claude)
        try box.installer.install(for: .claude)
        #expect(box.installer.status(of: .claude) == .installed)
        let good = try box.text(.claude)
        for bad in [good.replacing("[1, 2]", with: "[1, 2,]"), String(good.dropLast(3)) + ",\n}\n"] {
            try box.write(bad, .claude)
            #expect(box.installer.status(of: .claude) == .notInstalled)
            #expect(throws: HookError.unreadable("settings.json")) { try box.installer.install(for: .claude) }
            #expect(try box.text(.claude) == bad)
        }
        try box.write(good, .claude)
        #expect(box.installer.status(of: .claude) == .installed)
    }

    /// Only Yawn's entries go. The comma is the user's.
    @Test(arguments: ["{\n  \"list\": [1, 2,]\n}\n", "{\n  \"list\": [1, 2],\n}\n"]) func removesItsEntriesDespiteAnExtraComma(without: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write("{\n  \"list\": [1, 2]\n}\n", .claude)
        try box.installer.install(for: .claude)
        let good = try box.text(.claude)
        try box.write(without.contains("2,]") ? good.replacing("[1, 2]", with: "[1, 2,]") : String(good.dropLast(3)) + ",\n}\n", .claude)
        try box.installer.uninstall(for: .claude)
        #expect(try box.text(.claude) == without)
        #expect(!FileManager.default.fileExists(atPath: box.paths.hook.path))
    }

    /// Claude Code starts with one as if it wasn't there.
    @Test(arguments: ["", "\n", " \n\n"]) func anEmptyFileHasNoSettings(text: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write(text, .claude)
        #expect(box.installer.status(of: .claude) == .notInstalled)
        try box.installer.install(for: .claude)
        #expect(box.installer.status(of: .claude) == .installed)
        try box.installer.uninstall(for: .claude)
        #expect(try box.text(.claude) == "{}\n")
    }

    /// JSONSerialization can read it, so it could look fine.
    @Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf16]) func refusesUTF16(encoding: String.Encoding) throws {
        let box = try Sandbox(); defer { box.remove() }
        let data = try #require("{\n  \"model\": \"opus\"\n}\n".data(using: encoding)), file = box.paths.settings(.claude)
        try data.write(to: file)
        #expect(box.installer.status(of: .claude) != .installed)
        #expect(throws: HookError.unreadable("settings.json")) { try box.installer.install(for: .claude) }
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func keepsPermissionsLinksAndAttributes() throws {
        let box = try Sandbox(); defer { box.remove() }
        let real = box.root.appending(path: "dotfile"), link = box.paths.settings(.claude)
        #expect(FileManager.default.createFile(atPath: real.path, contents: Data("{}\n".utf8), attributes: [.posixPermissions: 0o640]))
        #expect(setxattr(real.path, "yawn.test", "hello", 5, 0, 0) == 0)
        let acl = acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n")
        #expect(acl_set_file(real.path, ACL_TYPE_EXTENDED, acl) == 0)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        func check() throws {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
            #expect(try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int == 0o640)
            #expect(getxattr(real.path, "yawn.test", nil, 0, 0, 0) == 5)
            let kept = acl_get_file(real.path, ACL_TYPE_EXTENDED)
            #expect(kept != nil)
            acl_free(UnsafeMutableRawPointer(kept))
        }
        try box.installer.install(for: .claude); try check()
        try box.installer.uninstall(for: .claude); try check()
        #expect(try String(contentsOf: real, encoding: .utf8) == "{}\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: real.path)
        #expect(throws: HookError.readOnly("settings.json")) { try box.installer.install(for: .claude) }   // not "dotfile"
        acl_free(UnsafeMutableRawPointer(acl))
    }

    @Test func leavesReadOnlyFilesAndBrokenLinksAlone() throws {
        let box = try Sandbox(); defer { box.remove() }
        let file = box.paths.settings(.claude), name = file.lastPathComponent
        try box.write("{}", .claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        #expect(throws: HookError.readOnly(name)) { try box.installer.install(for: .claude) }
        #expect(try box.text(.claude) == "{}")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/nowhere/\(UUID().uuidString)")
        #expect(throws: HookError.unreadable(name)) { try box.installer.install(for: .claude) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path).hasPrefix("/nowhere"))
    }

    @Test func leavesOtherPeoplesHooksAlone() throws {
        let box = try Sandbox(); defer { box.remove() }
        let before = "{ \"hooks\": { \"Stop\": [{ \"hooks\": [{ \"type\": \"command\", \"command\": \"/x/my-yawn-hook-logger.sh\" }] }] } }"
        try box.write(before, .claude)
        try box.installer.install(for: .claude)
        // The user adds something to one of Yawn's own commands.
        try box.write(box.text(.claude).replacing("/dev/null; fi", with: "/dev/null; fi; say hi", maxReplacements: 1), .claude)
        try box.installer.uninstall(for: .claude)
        let left = try box.text(.claude)
        #expect(left.contains("my-yawn-hook-logger.sh"))
        #expect(left.components(separatedBy: "/bin/yawn-hook' claude").count == 2 && left.contains("say hi"))
    }

    /// Claude Code puts a new hook into a group that is already there, which may be Yawn's.
    @Test(arguments: [true, false]) func keepsAHookInTheSameGroupAsYawns(isFirst: Bool) throws {
        let box = try Sandbox(); defer { box.remove() }
        let theirs = "{ \"type\": \"command\", \"command\": \"say done\" }"
        try box.write("{}", .claude)
        try box.installer.install(for: .claude)
        try box.write(isFirst ? box.text(.claude).replacing("\"hooks\": [{", with: "\"hooks\": [\(theirs), {", maxReplacements: 1)
                              : box.text(.claude).replacing(" }] }", with: " }, \(theirs)] }", maxReplacements: 1), .claude)
        try box.installer.uninstall(for: .claude)
        let left = try JSONSerialization.jsonObject(with: Data(box.text(.claude).utf8)) as? NSDictionary
        #expect(left == ["hooks": ["UserPromptSubmit": [["hooks": [["type": "command", "command": "say done"]]]]]])
    }

    @Test func neverLosesAnotherProgramsSave() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.write("{}", .claude)
        let file = box.paths.settings(.claude), theirs = Data("{\"theirs\": true}".utf8)
        var installer = box.installer
        installer.beforeSaving = { try? theirs.write(to: file, options: .atomic) }
        #expect(throws: HookError.changedMeanwhile(file.lastPathComponent)) { try installer.install(for: .claude) }
        #expect(try Data(contentsOf: file) == theirs)
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.paths.folder(.claude).path) == [file.lastPathComponent])
        try box.installer.install(for: .claude)
        #expect(try box.text(.claude).contains("theirs"))
    }

    /// Installed a moment ago and never opened, so there is no folder yet.
    @Test(arguments: AgentKind.main) func connectsAnAgentBeforeItsFirstStart(agent: AgentKind) throws {
        let box = try Sandbox(), folder = box.paths.folder(agent), files = FileManager.default; defer { box.remove() }
        try files.removeItem(at: folder)
        #expect(box.installer.status(of: agent) == .agentMissing)
        try box.installer.install(for: agent)
        #expect(box.installer.status(of: agent) == (agent == .claude ? .installed : .needsTrust))
        #expect(try files.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
        try box.installer.uninstall(for: agent)
        #expect(box.installer.status(of: agent) == (agent == .claude ? .agentMissing : .notInstalled))
    }

    @Test func leavesTheFolderItMadeOnceItIsUsed() throws {
        let box = try Sandbox(), files = FileManager.default; defer { box.remove() }
        try files.removeItem(at: box.paths.claude)
        try box.installer.install(for: .claude)
        try Data("theirs".utf8).write(to: box.paths.claude.appending(path: "history.jsonl"))
        try box.installer.install(for: .claude)
        try box.installer.uninstall(for: .claude)
        #expect(try files.contentsOfDirectory(atPath: box.paths.claude.path) == ["history.jsonl"])
        // One that was there and empty isn't Yawn's.
        try files.removeItem(at: box.paths.claude.appending(path: "history.jsonl"))
        try box.installer.install(for: .claude)
        try box.installer.uninstall(for: .claude)
        #expect(files.fileExists(atPath: box.paths.claude.path))
    }

    @Test(arguments: AgentKind.main) func leavesNoFolderIfItDidNotWork(agent: AgentKind) throws {
        let box = try Sandbox(), folder = box.paths.folder(agent), files = FileManager.default; defer { box.remove() }
        try files.removeItem(at: folder)
        // Codex isn't there any more, or a part of Yawn is missing.
        let gone = HookInstaller(paths: box.paths, program: agent == .codex ? box.program : box.root.appending(path: "nothing")) { _ in throw HookError.agentMissing(.codex) }
        #expect(throws: agent == .codex ? HookError.agentMissing(.codex) : .hookProgramMissing) { try gone.install(for: agent) }
        #expect(!files.fileExists(atPath: folder.path))
        // A link to a drive that isn't there.
        try files.createSymbolicLink(at: folder, withDestinationURL: box.root.appending(path: "away"))
        #expect(throws: HookError.agentMissing(agent)) { try box.installer.install(for: agent) }
        #expect(try files.destinationOfSymbolicLink(atPath: folder.path).hasSuffix("away") && !files.fileExists(atPath: box.root.appending(path: "away").path))
    }

    @Test func outdatedAndTurnedOff() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install(for: .claude)
        try Data("newer program".utf8).write(to: box.program)
        #expect(box.installer.status(of: .claude) == .outdated)
        try box.installer.install(for: .claude)
        #expect(box.installer.status(of: .claude) == .installed)
        try box.write(box.text(.claude).replacing("\"timeout\": 3", with: "\"timeout\": 9"), .claude)
        #expect(box.installer.status(of: .claude) == .outdated)
        try box.installer.install(for: .claude)
        #expect(box.installer.status(of: .claude) == .installed)

        try box.write("{\"disableAllHooks\": true}", .claude)
        #expect(box.installer.status(of: .claude) == .notInstalled)
        #expect(throws: HookError.hooksTurnedOff("settings.json")) { try box.installer.install(for: .claude) }
    }

    @Test func messagesNeverSayHook() {
        let files = ["settings.json", "hooks.json", "config.toml"]
        let errors = [HookError.agentMissing(.claude), .agentMissing(.codex), .hookProgramMissing]
            + [.codexTooOld, .notAllowed("/x/.claude"), .diskFull] + files.flatMap { [.unreadable($0), .readOnly($0), .changedMeanwhile($0), .hooksTurnedOff($0)] }
        for error in errors { #expect(error.localizedDescription.range(of: "hook", options: .caseInsensitive) == nil) }
    }

    /// For example after `sudo claude`, which leaves files that belong to somebody else.
    @Test func saysWhereItMayNotSave() throws {
        let box = try Sandbox(), files = FileManager.default, file = box.paths.settings(.claude); defer { box.remove() }
        func with(_ mode: Int, _ url: URL, _ body: () throws -> Void) throws {
            let before = try #require(try files.attributesOfItem(atPath: url.path)[.posixPermissions])
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            defer { try? files.setAttributes([.posixPermissions: before], ofItemAtPath: url.path) }
            try body()
        }
        // Without settings of its own, and with some.
        try with(0o500, box.paths.claude) {
            #expect(throws: HookError.notAllowed(box.paths.claude.path)) { try box.installer.install(for: .claude) }
        }
        try box.write("{ \"a\": 1 }", .claude)
        try with(0o500, box.paths.claude) {
            #expect(throws: HookError.notAllowed(box.paths.claude.path)) { try box.installer.install(for: .claude) }
        }
        try with(0, file) {
            #expect(throws: HookError.notAllowed(file.path)) { try box.installer.install(for: .claude) }
        }
        try with(0o500, box.paths.codex) {
            #expect(throws: HookError.notAllowed(box.paths.codex.path)) { try box.installer.install(for: .codex) }
        }
        #expect(try box.text(.claude) == "{ \"a\": 1 }" && files.contentsOfDirectory(atPath: box.paths.claude.path) == ["settings.json"])
        // Yawn's own folder, which isn't there yet.
        try files.removeItem(at: box.paths.yawn)
        try with(0o500, box.paths.yawn.deletingLastPathComponent()) {
            #expect(throws: HookError.notAllowed(box.paths.yawn.deletingLastPathComponent().path)) { try box.installer.install(for: .claude) }
        }
        try box.installer.install(for: .claude)
    }

    @Test func saysThatTheDiskIsFull() {
        #expect(HookError(CocoaError(.fileWriteOutOfSpace)) == .diskFull)
        #expect(HookError(CocoaError(.fileWriteUnknown)) == nil && HookError(HookError.codexTooOld) == .codexTooOld)
        #expect(HookError.notAllowed(NSHomeDirectory() + "/.claude").localizedDescription
            == "Yawn isn't allowed to change ~/.claude. Give yourself access to it, then try again.")
    }

    @Test func customAgentFolders() throws {
        let box = try Sandbox(); defer { box.remove() }
        let usual = AgentPaths.standard(environment: [:])
        #expect([usual.claude, usual.codex].map(\.lastPathComponent) == [".claude", ".codex"])
        var paths = AgentPaths.standard(environment: ["CLAUDE_CONFIG_DIR": box.paths.claude.path, "CODEX_HOME": box.paths.codex.path])
        #expect(paths.yawn == usual.yawn)
        paths.yawn = box.paths.yawn
        paths.home = nil        // or this connects the real Claude Code of whoever runs the tests
        let installer = HookInstaller(paths: paths, program: box.program)
        try installer.install(for: .claude)
        #expect(try box.text(.claude).contains("yawn-hook"))
    }

    @Test func codexEventProvesTrust() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install(for: .codex)
        #expect(box.installer.status(of: .codex) == .needsTrust)
        // One of Claude Code says nothing about Codex, nor does one from before.
        var proof = event("Stop", 0, .claude)
        proof.time = Date().timeIntervalSince1970 + 1
        try JSONEncoder().encode(proof).write(to: box.paths.events.appending(path: "claude.json"))
        proof.agent = .codex
        proof.time -= 1000
        try JSONEncoder().encode(proof).write(to: box.paths.events.appending(path: "old.json"))
        #expect(box.installer.status(of: .codex) == .needsTrust)
        proof.time += 1000
        try JSONEncoder().encode(proof).write(to: box.paths.events.appending(path: "proof.json"))
        #expect(box.installer.status(of: .codex) == .installed)
    }
}

@Suite struct FinderTests {
    private func finder(_ box: Sandbox, path: String = "", apps: [String: [URL]] = [:]) -> AgentFinder {
        AgentFinder(home: box.root.appending(path: "home"), root: box.root.appending(path: "root"), path: path, apps: { apps[$0] ?? [] })
    }
    private func add(_ file: URL, mode: Int = 0o755) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: [.posixPermissions: mode]))
    }

    @Test func knowsWhenCodexWasUpdated() throws {
        let box = try Sandbox(); defer { box.remove() }
        #expect(finder(box).codexUpdated() == nil)
        let app = box.root.appending(path: "root/Applications/ChatGPT.app"), program = app.appending(path: "Contents/Resources/codex")
        let version = box.root.appending(path: "home/versions/1/codex"), link = box.root.appending(path: "home/.local/bin/codex"), long = Date(timeIntervalSince1970: 1000)
        for file in [program, version] {
            try add(file)
            try FileManager.default.setAttributes([.modificationDate: long, .creationDate: long], ofItemAtPath: file.path)     // as in a download
        }
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: version)
        #expect(abs(try #require(finder(box).codexUpdated()).timeIntervalSinceNow) < 60, "the command")
        try FileManager.default.removeItem(at: link)
        #expect(finder(box).codexUpdated() == nil)
        #expect(abs(try #require(finder(box, apps: ["com.openai.codex": [app]]).codexUpdated()).timeIntervalSinceNow) < 60, "the one in ChatGPT")
    }

    @Test(arguments: [
        "home/.local/bin", "home/.claude/local", "root/opt/homebrew/bin", "root/usr/local/bin", "root/opt/local/bin", "home/.npm-global/bin",
        "home/.bun/bin", "home/Library/pnpm", "home/Library/pnpm/bin", "home/.yarn/bin", "home/.cargo/bin", "home/.volta/bin",
        "home/.nvm/versions/node/v24.1.0/bin", "home/.nodenv/shims", "home/.local/share/fnm/node-versions/v24.1.0/installation/bin",
        "home/Library/Application Support/fnm/node-versions/v24.1.0/installation/bin", "home/.local/share/mise/shims",
        "home/.local/share/mise/installs/node/24/bin", "home/.asdf/shims", "home/.asdf/installs/nodejs/24.1.0/bin", "home/.nix-profile/bin",
        "root/from/etc/paths", "root/from/etc/paths.d", "home/from/npmrc/bin", "root/from/PATH",
    ]) func commandsInEveryPlace(place: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        func write(_ text: String, _ file: String) throws {
            let url = box.root.appending(path: file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try write("/usr/bin\n/from/etc/paths\n", "root/etc/paths")
        try write("/from/etc/paths.d\n", "root/etc/paths.d/tool")
        try write("registry = x\nprefix=~/from/npmrc\n", "home/.npmrc")
        let finder = finder(box, path: "/usr/bin:\(box.root.path)/root/from/PATH")
        #expect(finder.installed().isEmpty)
        for (agent, name) in [(AgentKind.claude, "claude"), (.codex, "codex")] {
            let file = box.root.appending(path: place).appending(path: name)
            try add(file)
            #expect(finder.installed().map(\.agent) == (agent == .claude ? [.claude] : [.claude, .codex]))
            #expect(finder.installed().last?.command?.resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
            #expect(finder.installed().last?.app == nil)
        }
    }

    @Test func appsAndBoth() throws {
        let box = try Sandbox(); defer { box.remove() }
        let claude = box.root.appending(path: "home/Applications/Claude.app"), codex = box.root.appending(path: "root/Applications/AI/ChatGPT.app")
        let trashed = box.root.appending(path: "home/.Trash/Claude.app"), gone = box.root.appending(path: "root/Applications/Gone.app")
        for app in [claude, codex, trashed] { try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true) }
        func found(_ apps: [String: [URL]]) -> [InstalledAgent] { finder(box, apps: apps).installed() }
        #expect(found(["com.anthropic.claudefordesktop": [gone, trashed]]).isEmpty)
        #expect(finder(box, apps: ["com.anthropic.claudefordesktop": [gone, trashed]]).app(of: .claude) == nil, "never opened from the Trash")
        #expect(finder(box, apps: ["com.anthropic.claudefordesktop": [trashed, claude]]).app(of: .claude) == claude)
        #expect(found(["com.openai.chat": [codex]]).isEmpty)
        #expect(found(["com.anthropic.claudefordesktop": [trashed, claude]]) == [InstalledAgent(agent: .claude, app: claude)])
        #expect(found(["com.openai.codex": [codex]]) == [InstalledAgent(agent: .codex, app: codex)])
        try add(box.root.appending(path: "home/.local/bin/codex"))
        let both = found(["com.openai.codex": [codex], "com.anthropic.claudefordesktop": [claude]])
        #expect(both.map(\.agent) == [.claude, .codex])
        #expect(both[1].command != nil && both[1].app == codex)
    }

    /// macOS notices apps in any folder, and their makers choose what they are called.
    @Test(arguments: ["home/projects/something", "home/Downloads", "root/Volumes/Disk", "root/Applications Extra"])
    func neverRunsCodexFromAnAppLyingAround(place: String) throws {
        let box = try Sandbox(); defer { box.remove() }
        func codex(in place: String) throws -> URL {
            let app = box.root.appending(path: "\(place)/ChatGPT"), program = app.appending(path: "Contents/Resources/codex")
            try add(program)
            try Data("#!/bin/sh\necho ran > \"${0%/*}/ran\"\necho codex-cli 0.200.0\n".utf8).write(to: program)
            return app
        }
        let stray = try codex(in: place), apps = ["com.openai.codex": [stray]]
        #expect(finder(box, apps: apps).codex().flatMap(CodexPlugin.version) == nil)
        #expect(!FileManager.default.fileExists(atPath: stray.appending(path: "Contents/Resources/ran").path), "it was run")
        #expect(finder(box, apps: apps).app(of: .codex) == nil && finder(box, apps: apps).codexUpdated() == nil)
        // Also not if macOS names it before the real one.
        let real = try codex(in: "root/Applications")
        #expect(finder(box, apps: ["com.openai.codex": [stray, real]]).app(of: .codex) == real)
        #expect(CodexPlugin.version(of: try #require(CodexPlugin.program(in: real))) == AgentVersion(0, 200, 0))
    }

    @Test func leftoversDoNotCount() throws {
        let box = try Sandbox(); defer { box.remove() }
        let bin = box.root.appending(path: "home/.local/bin")
        try add(box.root.appending(path: "home/.claude/settings.json")); try add(box.root.appending(path: "home/.codex/config.toml"))
        try add(bin.appending(path: "codex"), mode: 0o644)
        try FileManager.default.createSymbolicLink(atPath: bin.appending(path: "claude").path, withDestinationPath: "/nowhere/claude")
        try FileManager.default.createDirectory(at: box.root.appending(path: "home/bin/claude"), withIntermediateDirectories: true)
        #expect(finder(box).installed().isEmpty)
    }
}
