import Foundation
import Testing
import YawnCore
@testable import Yawn

@MainActor struct BetaTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-app-test-\(UUID())")
    private func app(_ betas: [AgentKind: PretendBeta]) -> Controller {
        Controller(Pieces(agents: QuietMac(), hooks: PretendHooks(.agentMissing), betas: betas, installedAgents: { [:] }, sensors: QuietMac(), blocker: WorkingHelper(),
                          login: PretendLogin(), folder: folder, sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
    }
    private func end(_ app: Controller) async { await app.stop(); try? FileManager.default.removeItem(at: folder) }
    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }

    @Test(arguments: AgentKind.betas) func offUntilSomebodyTurnsItOn(kind: AgentKind) async {
        let beta = PretendBeta(), app = app([kind: beta])
        #expect(app.betas.isEmpty)
        await app.start()
        #expect(await until { app.betas == [kind: BetaState(isOn: false)] })
        #expect(beta.state.withLock { $0.work } == [], "looking changes nothing")
        app.turn(kind, on: true)
        #expect(app.betas[kind]?.isOn == true, "the switch moves at once")
        #expect(await until { beta.state.withLock { $0.isOn } })
        app.turn(kind, on: false); app.turn(kind, on: true); app.turn(kind, on: false)
        #expect(await until { beta.state.withLock { $0.work.count } == 4 })
        #expect(beta.state.withLock { $0.work } == ["on", "off", "on", "off"] && app.betas[kind]?.isOn == false)
        #expect(!beta.state.withLock { $0.onMain }, "files may be slow")
        await end(app)
    }

    @Test func goesBackAndSaysWhy() async {
        let beta = PretendBeta(), app = app([.opencode: beta])
        beta.state.withLock { $0.fails = true }
        await app.start()
        #expect(await until { app.betas[.opencode]?.isOn == false })
        app.turn(.opencode, on: true)
        #expect(await until { app.betas[.opencode]?.isOn == false })
        let why = "Yawn isn't allowed to change a file that OpenCode uses (yawn.js). Unlock that file, then try again."
        #expect(app.betas[.opencode]?.problem == why)
        app.cameToFront()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(app.betas[.opencode]?.problem == why, "still there after the user has looked at that file")
        beta.state.withLock { $0.fails = false }
        app.turn(.opencode, on: true)
        #expect(app.betas[.opencode] == BetaState(isOn: true))
        await end(app)
    }

    /// Installed or uninstalled while Yawn is open, or its file deleted by hand.
    @Test func looksAgainWhenYawnComesToTheFront() async {
        let beta = PretendBeta(), app = app([.opencode: beta])
        beta.state.withLock { $0.isFound = false }
        await app.start()
        app.turn(.opencode, on: true)
        #expect(app.betas.isEmpty && beta.state.withLock { $0.work } == [])
        beta.state.withLock { $0.isFound = true; $0.isOn = true }
        app.cameToFront()
        #expect(await until { app.betas[.opencode]?.isOn == true })
        beta.state.withLock { $0.isFound = false }
        app.cameToFront()
        #expect(await until { app.betas.isEmpty })
        await end(app)
    }

    @Test(arguments: [false, true]) func removingYawnTakesItOut(fails: Bool) async {
        let beta = PretendBeta(), app = app([.opencode: beta])
        await app.start()
        #expect(await until { app.betas[.opencode]?.isOn == false })
        app.turn(.opencode, on: true)
        #expect(await until { beta.state.withLock { $0.isOn } })
        beta.state.withLock { $0.fails = fails }
        await app.remove()
        #expect(beta.state.withLock { $0.work } == ["on", "off"])
        if case .left(let left) = app.removal {
            #expect(fails && left.first == "Yawn is still in OpenCode's settings. That does nothing once the app is gone.")
        } else { #expect(!fails && beta.state.withLock { !$0.isOn } && app.removal == .done("Your Mac goes to sleep as usual again.")) }
        app.turn(.opencode, on: true)
        #expect(beta.state.withLock { $0.work.count } == 2)
        await end(app)
    }
}
