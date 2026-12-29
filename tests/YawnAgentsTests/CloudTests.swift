import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// A chat in the cloud, such as a ChatGPT Dot, that may use this Mac. ChatGPT keeps two helpers running for it, and no event comes from any of it.
@Suite struct CloudTests {
    private static let begin = 1_800_000_000.0, idle = 0.000005, hour = 3600.0

    /// Looks every 10 s and says when the Mac may first sleep. The helper takes 0.2 s of CPU when it starts, and then very little.
    private func letsGo(within seconds: Double, cpu: (Double) -> Double = { _ in 0 }, steps: (Double) -> UInt64 = { _ in 7 },
                        commands: (Double) -> [AgentProcess.Command] = { _ in [] }) -> Double? {
        var tracker = SessionTracker()
        for t in stride(from: 0, through: seconds, by: 10) {
            let helper = AgentProcess.Command(pid: 50, started: 5000, cpu: min(t, 10) * 0.02 + t * Self.idle + cpu(t), listens: false, steps: steps(t), isHelper: true)
            let hand = AgentProcess(agent: .codex, pid: 7, started: 7, cpu: t * 0.0009, commands: [helper] + commands(t), role: .hand)
            let now = Moment(time: Self.begin + t, total: 7000 + t, awake: 5001 + t)
            let sessions = tracker.sessions(events: [], processes: [hand], hooked: [.codex], clock: Clock(now: now, boot: "b"))
            if decide(sessions: sessions, phoneSeen: nil, mac: MacState(), settings: YawnSettings(), now: Date(timeIntervalSince1970: now.time)) == .allowSleep(.agentsDone) { return t }
        }
        return nil
    }

    /// 5 minutes after it was last asked for something, and then the usual wait.
    @Test func beingConnectedIsNoWork() throws {
        let end = try #require(letsGo(within: Self.hour))
        #expect(end > 600 && end < 1000)
    }

    /// Measured: a Node program in which only a timer runs, once a second, takes 0.011% of a core, and one every 5 seconds 0.0032%.
    @Test(arguments: [0.000032, 0.00011, 0.0009]) func aHelperWithATimerDoesNotHoldTheMacForGood(share: Double) throws {
        let end = try #require(letsGo(within: 12 * Self.hour) { $0 * share })
        #expect(end < 4 * Self.hour)
    }

    @Test func usingAppsOrTheBrowserIsWork() {
        #expect(letsGo(within: 3 * Self.hour) { ($0 / 10).rounded(.down) * 0.0005 } == nil, "a click every 10 seconds")
        #expect(letsGo(within: 3 * Self.hour) { ($0 / 240).rounded(.down) * 0.0045 } == nil, "a picture every 4 minutes")
    }

    @Test func itsCommandsAreWork() {
        #expect(letsGo(within: 3 * Self.hour, steps: { UInt64($0 / 240) }) == nil, "short ones that end between two looks")
        #expect(letsGo(within: 0.9 * Self.hour, commands: { _ in [.init(pid: 60, started: 5000, cpu: 0, listens: false)] }) == nil, "one that waits silently")
    }

    @Test func goesOnAfterAPause() {
        let end = letsGo(within: 3 * Self.hour) { $0 < 2000 ? ($0 / 10).rounded(.down) * 0.0005 : 0.1 }
        #expect(end.map { $0 > 2500 && $0 < 3100 } == true)
    }

    @Test(arguments: [
        ("/Applications/ChatGPT.app/Contents/Resources/x/bin/node", true), ("/bin/zsh", false), ("/opt/homebrew/bin/node", false),
        ("/Applications/ChatGPT.app.old/node", false), ("/Applications/Other.app/Contents/MacOS/Other", false), ("", false),
    ]) func knowsTheAppsOwnParts(program: String, isPart: Bool) {
        #expect(ProcessSnapshot.isPart(program, ofAppWith: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex") == isPart)
        #expect(!ProcessSnapshot.isPart(program, ofAppWith: "/opt/homebrew/bin/codex"))
    }

    @Test func noticesThatACommandEnded() throws {
        let shell = Process(), input = Pipe(), out = Pipe()
        shell.executableURL = URL(filePath: "/bin/sh"); shell.arguments = ["-c", "read go; /bin/ls / >/dev/null; echo; read wait"]
        shell.standardInput = input; shell.standardOutput = out
        try shell.run()
        defer { shell.terminate(); shell.waitUntilExit() }
        let before = ProcessSnapshot.ended(shell.processIdentifier)
        #expect(ProcessSnapshot.ended(shell.processIdentifier) == before)
        input.fileHandleForWriting.write(Data("\n".utf8))
        _ = out.fileHandleForReading.availableData
        #expect(ProcessSnapshot.ended(shell.processIdentifier) != before)
    }
}
