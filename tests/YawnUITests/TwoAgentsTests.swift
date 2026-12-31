import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// What the pop-up and the menu say and offer when two agents need the user.
@MainActor struct TwoAgentsTests {
    private static func app(_ name: String, _ pid: pid_t) -> HostApp { .init(pid: pid, name: name, url: URL(fileURLWithPath: "/\(name).app")) }
    private let claude = PopUp.Asker(session: "a", agent: .claude, app: app("Claude", 1))
    private let codex = PopUp.Asker(session: "b", agent: .codex, app: app("ChatGPT", 2))
    private let command = PopUp.Asker(session: "c", agent: .claude, app: app("Terminal", 3))

    private func ask(_ askers: PopUp.Asker...) -> PopUpStage.Ask { .init(askers) { _ in } }
    private func titles(_ askers: PopUp.Asker...) -> [String] { PopUpStage.Ask(askers) { _ in }.buttons.map(\.title) }

    @Test func saysWhoWaits() {
        #expect(ask(claude).text == "Claude Code is waiting for your answer")
        #expect(ask(codex, claude).text == "Claude Code and Codex are waiting for your answer")
        #expect(ask(claude, command).text == "Claude Code is waiting for 2 answers")
        #expect(ask(claude, command, codex).text == "Claude Code and Codex are waiting for 3 answers")
    }

    @Test func everyAgentHasItsButton() {
        #expect(titles(codex, claude) == ["Open Claude", "Open ChatGPT"], "in the order of the words")
        #expect(titles(claude, command) == ["Open Claude", "Open Terminal"])
        #expect(titles(claude, command, codex) == ["Open Claude", "Open ChatGPT"], "Codex isn't left out")
        #expect(titles(.init(session: "d", agent: .codex, app: claude.app), claude) == ["Open Claude"], "one for each app")
        #expect(titles(.init(session: "d", agent: .codex, app: nil), claude) == ["Open Claude"])
        #expect(titles(.init(session: "d", agent: .codex, app: nil)) == [])
        var opened: [String] = []
        PopUpStage.Ask([codex, claude]) { opened.append($0.session) }.buttons.forEach { $0.press() }
        #expect(opened == ["a", "b"])
    }

    /// A click on the way to "Open Claude" must not open ChatGPT because the words changed under it.
    @Test(arguments: [false, true]) func takesNoClickRightAfterAChange(calm: Bool) {
        let stage = PopUpStage()
        stage.isCalm = calm
        stage.show(.ask(ask(claude)))
        PopUpTests.run(stage, 2)
        #expect(stage.takesPresses)
        stage.show(.ask(ask(claude, codex)))
        #expect(!stage.takesPresses)
        PopUpTests.run(stage, 0.7)
        #expect(!stage.takesPresses && stage.ask == ask(claude, codex))
        PopUpTests.run(stage, 0.2)
        #expect(stage.takesPresses)
        stage.show(.ask(ask(codex)))
        PopUpTests.run(stage, 0.3)
        stage.hide()
        PopUpTests.run(stage, 1)
        stage.show(.ask(ask(claude)))
        #expect(stage.takesPresses, "nothing was there before")
    }

    @Test func theMenuSaysWhoWorksAndWhoWaits() {
        func words(_ decision: Decision, waiting: [AgentKind], working: [AgentKind] = [], last: SleepReason? = nil) -> [String] {
            var status = YawnStatus(decision: decision, workingAgents: working, lastSleep: last)
            status.questions = waiting.enumerated().map { .init(session: "\($0)", agent: $1, asked: 1) }
            let words = status.menuWords(.init())
            return [words.title, words.text]
        }
        #expect(words(.hold(.agentsWorking), waiting: [.claude], working: [.codex]) == ["Claude Code is waiting for you", "Codex is working."])
        #expect(words(.hold(.agentsWorking), waiting: [.claude], working: [.claude, .codex]) == ["Claude Code is waiting for you", "Codex is working."])
        #expect(words(.hold(.agentsWorking), waiting: [.claude], working: [.claude]) == ["Claude Code is waiting for you", "Your Mac is staying awake."])
        #expect(words(.hold(.agentsWorking), waiting: [], working: [.opencode])[1] == "OpenCode is working.")
        #expect(words(.hold(.agentsWorking), waiting: [], working: [.grok])[1] == "Grok Build is working.")
        #expect(words(.hold(.agentsWorking), waiting: [], working: [.grokBot])[1] == "Grok Bot is working.")
        #expect(words(.hold(.agentsWorking), waiting: [], working: AgentKind.allCases)[1] == "Claude Code, Codex, Grok Build, Antigravity and OpenCode are working.")
        #expect(words(.hold(.waitingForYou), waiting: [.codex, .claude])[0] == "Claude Code and Codex are waiting for you")
        #expect(words(.hold(.waitingForYou), waiting: [.claude, .claude])[0] == "Claude Code is waiting for 2 answers")
        #expect(words(.hold(.phoneInUse), waiting: [.codex]) == ["Codex is waiting for you", "Your Mac is staying awake."])
        #expect(words(.allowSleep(.agentsDone), waiting: [.codex], last: .heat) == ["Codex is waiting for you", "Your Mac goes to sleep when you close the lid."])
        #expect(words(.allowSleep(.agentsDone), waiting: []) == ["No agents are working", "Your Mac goes to sleep when you close the lid."])
    }
}
