import Foundation
import Testing
import YawnAgents
import YawnCore
import os
@testable import Yawn

/// Grok Build, Antigravity and OpenCode are connected like Claude Code, and without a click if setup was finished before.
@MainActor struct FiveAgentsTests {
    private struct Failure: LocalizedError { var errorDescription: String? { "Pretend failure." } }

    /// The agents' settings.
    private final class Settings: HookInstalling, @unchecked Sendable {
        struct State { var now: [AgentKind: HookStatus] = [:], work: [String] = [], fails = false, onMain = false }
        let state: OSAllocatedUnfairLock<State>
        init(_ now: [AgentKind: HookStatus]) { state = .init(initialState: State(now: now)) }
        var work: [String] { state.withLock { $0.work } }
        subscript(agent: AgentKind) -> HookStatus {
            get { status(of: agent) }
            set { state.withLock { $0.now[agent] = newValue } }
        }
        func status(of agent: AgentKind) -> HookStatus { state.withLock { $0.now[agent] ?? .agentMissing } }
        func install(for agent: AgentKind) throws { try change(agent, .installed, "in") }
        func uninstall(for agent: AgentKind) throws { try change(agent, .notInstalled, "out") }
        func refresh() {}
        private func change(_ agent: AgentKind, _ new: HookStatus, _ what: String) throws {
            let main = Thread.isMainThread
            try state.withLock {
                $0.work.append("\(agent.rawValue) \(what)")
                $0.onMain = $0.onMain || main
                if $0.fails { throw Failure() }
                if $0.now[agent] != nil { $0.now[agent] = new }
            }
        }
    }

    private struct Quick: TimeKeeping {
        var now: Date { Date() }
        var steady: Double { ProcessInfo.processInfo.systemUptime }
        var timeAsleep: Double { 0 }
        func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(seconds >= 8 ? 20 : 1)) }
    }

    private final class Installed { var agents: Set<AgentKind>; init(_ agents: Set<AgentKind>) { self.agents = agents } }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-app-test-\(UUID())")
    private func app(_ settings: Settings, _ installed: Installed) -> Controller {
        Controller(Pieces(agents: QuietMac(), hooks: settings, installedAgents: { Dictionary(uniqueKeysWithValues: installed.agents.map { ($0, .app) }) }, sensors: QuietMac(),
                          blocker: WorkingHelper(), login: PretendLogin(), clock: Quick(), folder: folder, sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
    }
    /// Someone who has finished setup with Claude Code.
    private func used(_ settings: Settings, _ installed: Installed) async {
        let app = app(settings, installed)
        await app.start()
        await app.run(.claude)
        app.finishSetup()
        await app.stop()
    }
    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    private func end(_ app: Controller) async { await app.stop(); try? FileManager.default.removeItem(at: folder) }

    @Test func setupConnectsEachLikeClaudeCode() async {
        let settings = Settings(Dictionary(uniqueKeysWithValues: AgentKind.withBetas.map { ($0, .notInstalled) })), app = app(settings, Installed(Set(AgentKind.withBetas)))
        await app.start()
        #expect(await until { AgentKind.offered.allSatisfy { app.steps[SetupStep($0)] == .waiting } })
        #expect(settings.work.isEmpty, "nothing before somebody goes through setup")
        for agent in AgentKind.offered { await app.run(SetupStep(agent)) }
        #expect(AgentKind.offered.allSatisfy { app.steps[SetupStep($0)] == .done } && settings.work == AgentKind.offered.map { "\($0.rawValue) in" })
        #expect(!settings.state.withLock { $0.onMain }, "files may be slow")
        await end(app)
    }

    @Test func oneIsEnoughForAFinishedSetup() async {
        let settings = Settings([.grok: .notInstalled]), app = app(settings, Installed([.grok]))
        await app.start()
        #expect(app.steps[.claude] == .notNeeded && app.steps[.codex] == .notNeeded && app.steps[.antigravity] == .notNeeded)
        await app.run(.grok)
        app.finishSetup()
        #expect(app.isSetUp)
        await end(app)
    }

    @Test func anUpdateConnectsWhatIsThere() async {
        let settings = Settings([.claude: .notInstalled]), installed = Installed([.claude])
        await used(settings, installed)
        for agent in AgentKind.betas { settings[agent] = .notInstalled }
        installed.agents.formUnion([.grok, .antigravity])
        let app = app(settings, installed)
        await app.start()
        #expect(await until { app.steps[.grok] == .done && app.steps[.antigravity] == .done })
        #expect(app.steps[.opencode] == .notNeeded && app.isSetUp && settings.work == ["claude in", "grok in", "antigravity in"], "OpenCode isn't there")
        await end(app)
    }

    /// Claude Code waits for a click in the menu, as before.
    @Test func whatIsInstalledLaterIsConnectedToo() async {
        let settings = Settings([.claude: .notInstalled]), installed = Installed([.claude]), app = app(settings, installed)
        await app.start()
        await app.run(.claude)
        app.finishSetup()
        installed.agents.insert(.grok)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(app.steps[.grok] == .notNeeded && app.isSetUp, "it was never opened, so it has no settings yet")
        settings[.grok] = .notInstalled
        #expect(await until { app.steps[.grok] == .done })
        await end(app)
    }

    @Test func nothingIsConnectedBeforeSetupIsFinished() async {
        let settings = Settings([.claude: .notInstalled, .grok: .notInstalled]), app = app(settings, Installed([.claude, .grok]))
        await app.start()
        await app.run(.claude)
        app.cameToFront()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(app.steps[.grok] == .waiting && settings.work == ["claude in"])
        await end(app)
    }

    @Test func takenOutByHandItStaysOut() async {
        let settings = Settings([.claude: .notInstalled, .grok: .notInstalled]), installed = Installed([.claude, .grok])
        await used(settings, installed)
        var app = app(settings, installed)
        await app.start()
        #expect(await until { app.steps[.grok] == .done })
        await app.stop()
        settings[.grok] = .notInstalled
        app = self.app(settings, installed)
        await app.start()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(app.steps[.grok] == .waiting && settings.work.filter { $0 == "grok in" }.count == 1)
        await end(app)
    }

    @Test func aFailureIsTriedOnceAndSetupSaysWhy() async {
        let settings = Settings([.claude: .notInstalled]), installed = Installed([.claude])
        await used(settings, installed)
        settings[.grok] = .notInstalled
        installed.agents.insert(.grok)
        settings.state.withLock { $0.fails = true }
        let app = app(settings, installed)
        await app.start()
        #expect(await until { app.steps[.grok] == .failed("Pretend failure.") })
        for _ in 0..<3 { app.cameToFront(); try? await Task.sleep(for: .milliseconds(20)) }
        #expect(!app.isSetUp && settings.work == ["claude in", "grok in"])
        settings.state.withLock { $0.fails = false }
        await app.run(.grok)
        #expect(app.steps[.grok] == .done && app.isSetUp)
        await end(app)
    }

    /// Alone it is asked for, because Yawn is of no use otherwise.
    @Test func oneThatWasNeverOpenedOnlyCountsAlone() async {
        let settings = Settings([:]), installed = Installed([.grok]), app = app(settings, installed)
        await app.start()
        #expect(app.steps[.grok] == .waiting)
        installed.agents.insert(.claude)
        settings[.claude] = .notInstalled
        app.cameToFront()
        #expect(await until { app.steps[.grok] == .notNeeded && app.steps[.claude] == .waiting })
        await end(app)
    }

    @Test(arguments: [false, true]) func removingYawnTakesItOutOfAll(fails: Bool) async {
        let settings = Settings(Dictionary(uniqueKeysWithValues: AgentKind.withBetas.map { ($0, .installed) })), app = app(settings, Installed(Set(AgentKind.withBetas)))
        await app.start()
        settings.state.withLock { $0.fails = fails }
        await app.remove()
        #expect(settings.work == AgentKind.withBetas.map { "\($0.rawValue) out" })
        if fails {
            guard case .left(let left) = app.removal else { Issue.record("says nothing"); return await end(app) }
            #expect(Array(left.prefix(5)) == AgentKind.withBetas.map { "Yawn is still in \($0.name)'s settings. That does nothing once the app is gone." })
        } else { #expect(app.removal == .done("Your Mac goes to sleep as usual again.")) }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(settings.work.count == 5, "and none comes back")
        await end(app)
    }
}
