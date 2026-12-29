import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Commands the agent is still waiting for, hours after its last event.
@Suite struct LongCommandTests {
    private static let start = Moment(time: 1_800_000_000, total: 100_000, awake: 100_000)
    /// The clock may be set right after the prompt, before the command starts.
    private var tracker = SessionTracker(), slept = 0.0, clockMoved = 0.0

    /// Looks every 10 s, as the monitor does, and returns whether the Mac would stay awake at the end. `command` gives its CPU seconds and last output.
    private mutating func holds(_ agent: AgentKind, from: Double = 0, to: Double, listens: Bool = false,
                                _ command: (Double) -> (cpu: Double, output: Double?)) throws -> Bool {
        let start = Self.start
        let prompt = AgentEvent(agent: agent, session: "s", event: "UserPromptSubmit", time: start.time, total: start.total, awake: start.awake,
                                boot: "boot", pid: 1, started: 1, shells: nil, tasks: nil)
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONEncoder().encode(prompt).write(to: folder.appending(path: "s_UserPromptSubmit.json"))
        var sessions: [AgentSession] = [], now = start
        for t in stride(from: from, through: to, by: 10) {
            now = Moment(time: start.time + t + slept + clockMoved, total: start.total + t + slept, awake: start.awake + t)
            let (cpu, output) = command(t)
            let own = AgentProcess.Command(pid: 50, started: start.awake + 1, cpu: cpu, listens: listens, output: output)
            let running = [AgentProcess(agent: agent, pid: 1, started: 1, commands: [own])], clock = Clock(now: now, boot: "boot")
            sessions = tracker.sessions(events: AgentEvent.readAndTidy(folder, clock, running), processes: running, hooked: [agent], clock: clock)
        }
        return decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: now.time)) == .hold(.agentsWorking)
    }
    private static let hour = 3600.0

    @Test(arguments: AgentKind.main, [false, true]) mutating func aHangingCommandStopsCountingAfterThreeHours(agent: AgentKind, listens: Bool) throws {
        #expect(try holds(agent, to: 2.95 * Self.hour, listens: listens) { _ in (0, nil) })
        #expect(try !holds(agent, from: 2.95 * Self.hour + 10, to: 3.05 * Self.hour, listens: listens) { _ in (0, nil) })
    }

    @Test mutating func timeAsleepIsNotQuietTime() throws {
        #expect(try holds(.claude, to: 2 * Self.hour) { _ in (0, 5) })
        slept = 10 * Self.hour
        #expect(try holds(.claude, from: 2 * Self.hour + 10, to: 2.9 * Self.hour) { _ in (0, 5) })
        #expect(try !holds(.claude, from: 2.9 * Self.hour + 10, to: 3.1 * Self.hour) { _ in (0, 5) })
    }

    @Test(arguments: [-86_400.0, -5, 5, 86_400]) mutating func aChangedClockMakesNoDifference(seconds: Double) throws {
        clockMoved = seconds
        #expect(try holds(.claude, to: 2.95 * Self.hour) { _ in (0, nil) })
        #expect(try !holds(.claude, from: 2.95 * Self.hour + 10, to: 3.05 * Self.hour) { _ in (0, nil) })
    }

    /// A command may work for days, as long as it shows a sign of life now and then.
    @Test mutating func workNeverRunsOut() throws {
        #expect(try holds(.codex, to: 40 * Self.hour) { ($0 * 0.01, nil) })
    }
    @Test mutating func anOutputNowAndThenStartsItOver() throws {
        #expect(try holds(.codex, to: 12.9 * Self.hour) { (0, ($0 / (2.5 * Self.hour)).rounded(.down)) })
        #expect(try !holds(.codex, from: 12.9 * Self.hour + 10, to: 16 * Self.hour) { _ in (0, 5) })
    }
    @Test mutating func aBurstOfWorkNowAndThenStartsItOver() throws {
        // 30 s of work every 2.5 hours.
        #expect(try holds(.codex, to: 39.9 * Self.hour) { (($0 / (2.5 * Self.hour)).rounded(.down) * 30, nil) })
    }

    /// The start has to be on the same scale as the events, which YawnHook writes.
    @Test func aCommandsStartIsTimeAwake() throws {
        let command = Process(), before = Clock.read().now.awake
        command.executableURL = URL(filePath: "/bin/cat")
        command.standardInput = Pipe()
        try command.run()
        defer { command.terminate(); command.waitUntilExit() }
        let started = try #require(ProcessSnapshot.started(command.processIdentifier))
        #expect(started > before && started < Clock.read().now.awake)
    }

    /// A script that runs many short programs does nothing itself, and each program is gone before the next look.
    @Test func workOfProgramsThatEndedCounts() throws {
        let shell = Process(), out = Pipe()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", "/bin/sh -c 'i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done'; echo; read wait"]
        shell.standardInput = Pipe(); shell.standardOutput = out
        try shell.run()
        defer { shell.terminate(); shell.waitUntilExit() }
        _ = out.fileHandleForReading.availableData      // the program has ended, the shell hasn't
        let own = ProcessSnapshot.cpu(of: shell.processIdentifier)
        #expect(own > 0 && ProcessSnapshot.cpu(of: shell.processIdentifier, withEnded: true) > own + 0.05)
    }
}

/// Whoever listens takes long silence for a monitor that is stuck.
@Test func theListIsRepeatedAsASignOfLife() async {
    #expect(AgentMonitor.Pace().report < 60)
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder)
    let busy = AgentProcess(agent: .claude, pid: 1, started: 1, commands: [.init(pid: 2, started: 1, cpu: 0, listens: false)])
    let monitor = AgentMonitor(paths: paths, pace: .init(working: 0.02, report: 0.1), hooksWork: { _ in false }, processes: { [busy] })
    var lists: [[AgentSession]] = []
    for await list in monitor.sessions() { lists.append(list); if lists.count == 3 { break } }
    #expect(lists.allSatisfy { $0 == lists[0] } && lists[0].map(\.state) == [.working])
}
