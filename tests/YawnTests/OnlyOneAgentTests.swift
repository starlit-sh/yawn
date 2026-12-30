import Foundation
import os
import Testing
import YawnCore
@testable import Yawn
@testable import YawnAgents
@testable import YawnUI

// A Mac without Claude Code and Codex. Setup, the app, the agents' settings and YawnHook are the real ones, in a temporary home
// folder. The programs themselves are empty files, and what they tell Yawn is written as in their guides.

/// What somebody may have installed.
enum Alone: String, CaseIterable, CustomTestStringConvertible {
    case agy, antigravityApp, antigravityBoth, grok, grokApp, grokBoth, opencode, opencodeApp
    var testDescription: String { rawValue }

    static let offered = allCases.filter { AgentKind.offered.contains($0.agent) }
    var agent: AgentKind {
        switch self {
        case .agy, .antigravityApp, .antigravityBoth: .antigravity
        case .grok, .grokApp, .grokBoth: .grok
        case .opencode, .opencodeApp: .opencode
        }
    }
    var commands: [String] {
        switch self {
        case .agy, .antigravityBoth: ["agy"]
        case .grok, .grokBoth: ["grok"]
        case .opencode: ["opencode"]
        case .antigravityApp, .grokApp, .opencodeApp: []
        }
    }
    var app: String? {
        switch self {
        case .antigravityApp, .antigravityBoth: "com.google.antigravity"
        case .grokApp, .grokBoth: "com.todesktop.230313mzl4w4u92"
        case .opencodeApp: "ai.opencode.desktop"
        case .agy, .grok, .opencode: nil
        }
    }
    /// The folders that the program makes at its first start.
    var homes: [String] {
        switch self {
        case .agy, .antigravityApp, .antigravityBoth: [".gemini"]
        case .grok: [".grok"]
        case .grokApp: [".cursor"]
        case .grokBoth: [".grok", ".cursor"]
        case .opencode, .opencodeApp: [".config/opencode"]
        }
    }
}

@MainActor private final class Mac: Sendable {
    let home = FileManager.default.temporaryDirectory.appending(path: "yawn-alone-\(UUID())")
    let clock = PatientClock(step: 5, from: Date()), apps = OSAllocatedUnfairLock<[String]>(initialState: [])
    private(set) var app: Controller!
    var hooks: HookInstaller!

    private final class Marker {}
    static let hook = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appending(path: "YawnHook")

    init() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let folder = { [home] (name: String) in home.appending(path: name) }
        let paths = AgentPaths(claude: folder(".claude"), codex: folder(".codex"), yawn: folder("Yawn"), home: home,
                               newer: [.antigravity: folder(".gemini"), .grok: folder(".grok"), .opencode: folder(".config/opencode")], grokApp: folder(".cursor"))
        hooks = HookInstaller(paths: paths, program: Self.hook) { _ in throw HookError.agentMissing(.codex) }
        hooks.finder = AgentFinder(home: home, root: home, path: "", apps: { [apps, home] id in apps.withLock { $0.contains(id) } ? [home.appending(path: "Applications/\(id).app")] : [] })
    }

    func install(_ one: Alone) throws {
        let files = FileManager.default, bin = home.appending(path: ".local/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        for command in one.commands { _ = files.createFile(atPath: bin.appending(path: command).path, contents: nil, attributes: [.posixPermissions: 0o755]) }
        if let app = one.app {
            try files.createDirectory(at: home.appending(path: "Applications/\(app).app"), withIntermediateDirectories: true)
            apps.withLock { $0.append(app) }
        }
    }
    func openFirst(_ one: Alone) throws { for folder in one.homes { try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true) } }

    func open(chatsIn chats: AgentKind? = nil) async {
        await app?.stop()
        let monitor = AgentMonitor(paths: hooks.paths, pace: .init(working: 0.02, waiting: 0.02, idle: 0.02, report: 0.02), hooksWork: hooks.works, processes: { [] })
        app = Controller(Pieces(agents: monitor, hooks: hooks, installedAgents: { [hooks] in
            Dictionary(uniqueKeysWithValues: hooks!.foundNewer().map { ($0, .app) } + (chats.map { [($0, .app)] } ?? []))
        }, sensors: QuietMac(), blocker: WorkingHelper(), login: PretendLogin(), clock: clock, folder: hooks.paths.yawn, sleepIsOff: { false }, open: { _ in },
                                forgetPreferences: {}, trashYawn: {}, quit: {}, surroundings: QuietMac()))
        // Yawn writes down where it is once it is open. On a slow Mac that could otherwise come after Yawn was removed again.
        try? FileManager.default.removeItem(at: hooks.paths.app)
        await app.start()
        _ = await until { FileManager.default.fileExists(atPath: self.hooks.paths.app.path) }
    }
    func setUp() -> SetupFlow {
        let flow = SetupFlow(controller: app, pace: .init(lookAway: .zero, look: .zero, done: .milliseconds(20), search: .milliseconds(10), listen: .seconds(5)))
        flow.start()
        return flow
    }

    /// Tells Yawn that a turn begins or ends, with the command that Yawn wrote into the agent's settings.
    func tell(_ one: Alone, begins: Bool) throws {
        func json(_ file: String) throws -> [String: Any] { try JSONSerialization.jsonObject(with: Data(contentsOf: home.appending(path: file))) as! [String: Any] }
        func first(_ list: Any?) -> [String: Any] { (list as! [[String: Any]])[0] }
        let command: String, news: String
        switch one.agent {
        case .antigravity:
            let event = begins ? "PreInvocation" : "Stop"
            command = first((try json(".gemini/config/hooks.json")["yawn"] as! [String: Any])[event])["command"] as! String
            news = #"{"hookEventName":"\#(event)","conversationId":"a","fullyIdle":true}"#
        case .grok where one == .grokApp:
            let event = begins ? "beforeSubmitPrompt" : "stop"
            command = first((try json(".cursor/hooks.json")["hooks"] as! [String: Any])[event])["command"] as! String
            news = #"{"hook_event_name":"\#(event)","conversation_id":"a","generation_id":"1","cursor_version":"3.9.8","status":"completed"}"#
        case .grok:
            let event = begins ? "UserPromptSubmit" : "Stop"
            command = first(first((try json(".grok/hooks/yawn.json")["hooks"] as! [String: Any])[event])["hooks"])["command"] as! String
            news = #"{"hook_event_name":"\#(event)","hookEventName":"\#(begins ? "user_prompt_submit" : "stop")","session_id":"a","sessionId":"a","promptId":"1"}"#
        default:
            // OpenCode's plugin starts the program itself, without a shell.
            #expect(FileManager.default.fileExists(atPath: home.appending(path: ".config/opencode/plugins/yawn.js").path))
            command = ""
            news = #"{"event":"\#(begins ? "Works" : "Waits")"}"#
        }
        let run = Process(), input = Pipe(), output = Pipe()
        (run.executableURL, run.arguments) = command.isEmpty ? (hooks.paths.hook, ["opencode", hooks.paths.events.path]) : (URL(filePath: "/bin/sh"), ["-c", command])
        run.standardInput = input; run.standardOutput = output; run.standardError = output
        try run.run()
        input.fileHandleForWriting.write(Data(news.utf8)); try input.fileHandleForWriting.close()
        _ = output.fileHandleForReading.readDataToEndOfFile()
        run.waitUntilExit()
        #expect(run.terminationStatus == 0)
    }

    /// Everything but Yawn's own folder.
    func files() throws -> Set<String> { Set(try FileManager.default.subpathsOfDirectory(atPath: home.path)).filter { $0 != "Yawn" && !$0.hasPrefix("Yawn/") } }
    func end() async { await app.stop(); try? FileManager.default.removeItem(at: home) }
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<1500 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
    return false
}

@MainActor @Suite(.serialized) struct OnlyOneAgentTests {
    /// From the first page until Yawn is removed.
    @Test(arguments: Alone.offered, [false, true]) func fromSetupToRemoval(one: Alone, wasOpened: Bool) async throws {
        let mac = try Mac()
        try mac.install(one)
        if wasOpened { try mac.openFirst(one) }
        let before = try mac.files()
        await mac.open()
        #expect(try mac.files() == before, "nothing before setup")
        let flow = mac.setUp()
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [one.agent] && flow.ending == .ready && flow.problem == nil && flow.present == [one.agent])
        #expect(flow.remoteStart == nil && !mac.app.needsSetup && mac.app.isSetUp)
        flow.close()
        #expect(!(try mac.files()).contains { $0.hasPrefix(".claude") || $0.hasPrefix(".codex") })

        #expect(await until { if case .allowSleep = mac.app.status.decision { true } else { false } })
        try mac.tell(one, begins: true)
        #expect(await until { mac.app.status.decision == .hold(.agentsWorking) } && mac.app.status.workingAgents == [one.agent])
        try mac.tell(one, begins: false)
        #expect(await until { [.hold(.waitingForYou), .hold(.agentEnded)].contains(mac.app.status.decision) })
        #expect(await mac.clock.until(within: 420) { if case .allowSleep = mac.app.status.decision { true } else { false } }, "after five minutes")

        await mac.open()
        #expect(mac.app.isSetUp && mac.app.steps[SetupStep(one.agent)] == .done, "also when Yawn is opened again")
        await mac.app.remove()
        #expect(mac.app.removal == .done("Your Mac goes to sleep as usual again."))
        #expect(try mac.files() == before)
        await mac.end()
    }

    /// Setup waits on its page, and goes on by itself.
    @Test(arguments: Alone.offered) func installedDuringSetup(one: Alone) async throws {
        let mac = try Mac()
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .agents } && flow.agents.isEmpty)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(flow.page == .agents && flow.problem == nil)
        try mac.install(one)
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [one.agent])
        flow.close()
        await mac.end()
    }

    /// Nobody has to open setup again, and Yawn notices it within a minute.
    @Test(arguments: Alone.offered, [false, true]) func installedAfterSetup(one: Alone, wasOpened: Bool) async throws {
        let mac = try Mac()
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .agents })
        flow.skip()
        #expect(flow.page == .finish && flow.ending == .notConnected && flow.present.isEmpty)
        flow.close()
        try mac.install(one)
        if wasOpened { try mac.openFirst(one) }
        #expect(await mac.clock.until(within: 60) { mac.app.steps[SetupStep(one.agent)] == .done })
        #expect(!mac.app.needsSetup)
        await mac.end()
    }

    /// Both are connected before their first start.
    @Test func twoThatNobodyOpenedYet() async throws {
        let mac = try Mac()
        try mac.install(.antigravityApp); try mac.install(.grok)
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [.grok, .antigravity])
        flow.close()
        await mac.end()
    }

    /// Nobody only chats in the app of a newer agent. In Claude and ChatGPT many do.
    @Test(arguments: Alone.offered, AgentKind.main) func besidesAnAppForChatting(one: Alone, chats: AgentKind) async throws {
        let mac = try Mac()
        try mac.install(one)
        await mac.open(chatsIn: chats)
        let flow = mac.setUp()
        #expect(await until { flow.page == .finish })
        #expect(flow.connected == [one.agent] && flow.agents == [SetupStep(one.agent)] && !mac.app.needsSetup)
        flow.close()
        await mac.end()
    }

    /// The Terminal command keeps the Mac awake without a restart of Yawn, also if only the app was there during setup.
    @Test(arguments: [Alone.grok, .grokApp]) func theOtherGrokBuildCameLater(first: Alone) async throws {
        let mac = try Mac(), second = first == .grok ? Alone.grokApp : .grok
        try mac.install(first)
        await mac.open()
        let flow = mac.setUp()
        #expect(await until { flow.page == .finish })
        flow.close()
        try mac.install(second); try mac.openFirst(second)
        mac.hooks.connectNew()      // AgentMonitor does this every 30 seconds
        try mac.tell(second, begins: true)
        #expect(await until { mac.app.status.decision == .hold(.agentsWorking) } && mac.app.status.workingAgents == [.grok])
        await mac.end()
    }
}
