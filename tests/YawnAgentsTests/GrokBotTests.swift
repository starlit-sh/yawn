import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Grok Bot works in the cloud and may run commands on this Mac. Its app starts them, and no event comes from any of it.
@Suite struct GrokBotTests {
    private typealias Command = AgentProcess.Command
    private static let begin = 1_800_000_000.0, hour = 3600.0

    /// The app's window and its helper, as `ProcessSnapshot` lists them, with the helper's commands.
    private static func app(helper: pid_t = 50, _ commands: [Command] = []) -> [AgentProcess] {
        [AgentProcess(agent: .grokBot, pid: 40, started: 40, role: .hand), AgentProcess(agent: .grokBot, pid: helper, parent: 40, started: Double(helper), commands: commands, role: .hand)]
    }
    private static func command(_ pid: pid_t = 60, from: Double = 0, cpu: Double = 0, listens: Bool = false) -> Command {
        .init(pid: pid, started: 5000 + from, cpu: cpu, listens: listens)
    }

    /// Looks as often as `AgentMonitor` does, and returns the times at which the Mac may sleep.
    private func sleeps(until end: Double, _ processes: (Double) -> [AgentProcess], check: (Double, [AgentSession]) -> Void = { _, _ in }) -> [Double] {
        var tracker = SessionTracker(), t = 0.0, sleeps: [Double] = []
        while t <= end {
            let now = Moment(time: Self.begin + t, total: 7000 + t, awake: 5000 + t)
            let sessions = tracker.sessions(events: [], processes: processes(t), hooked: [.claude, .codex], clock: Clock(now: now, boot: "b"))
            if decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: now.time)) == .allowSleep(.agentsDone) { sleeps.append(t) }
            check(t, sessions)
            t += sessions.contains(where: \.isBusy) ? 2 : sessions.isEmpty ? 60 : 15
        }
        return sleeps
    }

    @Test func beingConnectedIsNoWork() {
        #expect(sleeps(until: 60) { _ in Self.app() }.first == 0)
        let all = sleeps(until: 12 * Self.hour) { _ in Self.app() } check: { #expect($1.isEmpty) }
        #expect(all.count == 721, "at every look")
    }

    /// Such as `sleep 1200`, which does nothing that Yawn could see.
    @Test func aCommandHoldsTheMacUntilItEnds() throws {
        let asleep = sleeps(until: 2400) { t in Self.app(t < 1200 ? [Self.command()] : []) } check: { t, sessions in
            #expect(sessions.map(\.agent) == [.grokBot] && sessions[0].isBusy == (t < 1200) && sessions[0].hasEnded == (t >= 1200))
        }
        let first = try #require(asleep.first)
        #expect(first >= 1480 && first <= 1520, "the usual 5 minutes later")
        #expect(asleep == asleep.filter { $0 >= first }, "and not again")
    }

    @Test func aLongBuildHoldsItForHours() {
        #expect(sleeps(until: 8 * Self.hour) { t in Self.app([Self.command(cpu: t * 0.5)]) }.isEmpty)
    }

    /// 5 minutes of thinking are as long as the usual wait.
    @Test func severalCommandsOneAfterAnother() throws {
        let end = 40 * 60.0
        let asleep = sleeps(until: end + 600) { t in
            let n = (t / 240).rounded(.down), isRunning = t < end && t - n * 240 < 40
            return Self.app(isRunning ? [Self.command(60 + pid_t(n), from: n * 240)] : [])
        }
        #expect(try #require(asleep.first) > end)
    }

    /// One that somebody forgot, or a server that nobody uses.
    @Test func whatOnlyWaitsIsGivenUp() throws {
        let shell = try #require(sleeps(until: 24 * Self.hour) { _ in Self.app([Self.command()]) }.first)
        #expect(shell > Self.hour && shell < 1.2 * Self.hour)
        let server = try #require(sleeps(until: 24 * Self.hour) { _ in Self.app([Self.command(listens: true)]) }.first)
        #expect(server < 0.3 * Self.hour)
        let watcher = try #require(sleeps(until: 24 * Self.hour) { t in Self.app([Self.command(cpu: t * 0.01)]) }.first)
        #expect(watcher > 3 * Self.hour && watcher < 3.2 * Self.hour)
    }

    /// The app sometimes starts its helper again, which ends the commands too. The wait goes on.
    @Test func aNewHelperIsNoWork() throws {
        let first = try #require(sleeps(until: 2 * Self.hour) { t in t < 600 ? Self.app([Self.command()]) : Self.app(helper: t < 660 ? 51 : 52) }.first)
        #expect(first >= 880 && first <= 920)
        #expect(sleeps(until: 2 * Self.hour) { t in Self.app(helper: 50 + pid_t(t / 600)) }.count == 121, "over and over")
    }

    @Test func quittingTheAppEndsIt() {
        #expect(sleeps(until: 700) { t in t < 600 ? Self.app([Self.command()]) : [] }.first == 600)
    }

    @Test func theOtherAgentsStayAsTheyAre() {
        for (agent, role) in [(AgentKind.claude, AgentProcess.Role.worker), (.codex, .hand), (.codex, .worker)] {
            func run(withGrokBot: Bool) -> [Double] {
                sleeps(until: 3 * Self.hour) { t in
                    [AgentProcess(agent: agent, pid: 7, started: 7, cpu: t * 0.0009, commands: t < 1800 ? [Self.command(70)] : [], role: role)] + (withGrokBot ? Self.app() : [])
                }
            }
            #expect(run(withGrokBot: true) == run(withGrokBot: false) && run(withGrokBot: false).first! > 2000)
        }
    }

    @Test(arguments: [
        ("/Applications/Grok Bot.app/Contents/Frameworks/Grok Bot Helper.app/Contents/MacOS/Grok Bot Helper", true),
        ("/Users/me/Applications/Grok Bot.app/Contents/MacOS/Grok Bot", true),
        ("/Applications/Grok Bot.app/Contents/Resources/helpers/cursorsandbox", false),
        ("/Applications/Grok Build.app/Contents/MacOS/Grok Build", false), ("/Users/me/.grok/bin/grok", false), ("/bin/zsh", false), ("", false),
    ]) func knowsTheApp(path: String, isIt: Bool) {
        #expect(ProcessSnapshot.isGrokBot(path) == isIt)
        #expect(!isIt || ProcessSnapshot.agent(at: path) == nil && !ProcessSnapshot.isGrokApp(path))
    }

    /// The user's MCP servers and the app's own helpers only wait to be asked.
    @Test(arguments: [
        ("/bin/zsh", true), ("/bin/bash", true), ("/opt/homebrew/bin/bash", true), ("/opt/homebrew/bin/node", false), ("/usr/bin/python3", false),
        ("/Applications/Grok Bot.app/Contents/MacOS/Grok Bot", false), ("", false),
    ]) func onlyAShellIsACommand(path: String, isIt: Bool) { #expect(ProcessSnapshot.isGrokBotCommand(path, 0) == isIt) }

    @Test(arguments: [("COMMAND_EXIT_CODE=$?", true), ("server.js", false)]) func aSandboxIsOneWithTheAppsScript(argument: String, isIt: Bool) throws {
        let program = Process(), input = Pipe()
        program.executableURL = URL(filePath: "/bin/sh"); program.arguments = ["-c", "read wait", argument]
        program.standardInput = input
        try program.run()
        defer { try? input.fileHandleForWriting.close(); program.waitUntilExit() }
        #expect(ProcessSnapshot.isGrokBotCommand("/Applications/Grok Bot.app/Contents/Resources/helpers/cursorsandbox", program.processIdentifier) == isIt)
    }
}
