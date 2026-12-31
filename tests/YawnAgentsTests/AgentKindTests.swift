import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// What setup hears about the agents that have a type of their own.
@Suite struct AgentKindTests {
    @Test(arguments: AgentKind.newer) func saysWhetherItIsConnectedAndWhetherItCanBe(agent: AgentKind) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID().uuidString)"), home = root.appending(path: "home")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let program = root.appending(path: "YawnHook")
        try Data("program".utf8).write(to: program)
        func hooks(_ newer: [AgentKind: URL]) -> HookInstaller {
            HookInstaller(paths: AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "Yawn"), newer: newer), program: program) { _ in throw HookError.agentMissing(.codex) }
        }
        #expect(hooks([:]).status(of: agent) == .agentMissing && hooks([:]).foundNewer().isEmpty)
        let hooks = hooks([agent: home])
        #expect(hooks.status(of: agent) == .agentMissing, "never opened")
        #expect(HookError.agentMissing(agent).errorDescription == "Open \(agent.name) once so it can set itself up, then try again.")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(hooks.status(of: agent) == .notInstalled)
        try hooks.install(for: agent); try hooks.install(for: agent)
        #expect(hooks.status(of: agent) == .installed && hooks.foundNewer().contains(agent) == AgentKind.offered.contains(agent))
        hooks.refresh()
        try hooks.uninstall(for: agent)
        #expect(hooks.status(of: agent) == .notInstalled && !FileManager.default.fileExists(atPath: hooks.paths.hook.path), "the last one takes YawnHook with it")
    }

    @Test func aListOfNames() {
        #expect([AgentKind]().names() == "" && [.grok].names() == "Grok Build" && [.claude, .codex].names("or") == "Claude Code or Codex")
        #expect(AgentKind.allCases.names() == "Claude Code, Codex, Grok Build, Antigravity and OpenCode")
    }

    @Test func grokBotIsNotConnected() { #expect(!(AgentKind.allCases + AgentKind.offered).contains(.grokBot)) }

    /// Setup finds an agent's step by its name.
    @Test func everyAgentHasAStep() {
        #expect(AgentKind.allCases.allSatisfy { SetupStep($0).agent == $0 } && SetupStep.keepAwake.agent == nil && SetupStep.phone.agent == nil)
        #expect(Set(AgentKind.offered).isSubset(of: AgentKind.allCases) && Set(AgentKind.offered).count == AgentKind.offered.count)
    }
}
