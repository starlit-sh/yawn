import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

@MainActor struct WakeAgentViewTests {
    private static let minute = 60.0, day = 86_400.0
    static func agent(_ platform: WakePlatform, _ wakes: [Date] = [], added: Date = Date()) -> WakeAgent {
        var agent = WakeAgent(id: platform.rawValue, platform: platform, added: added)
        agent.wakes = wakes
        return agent
    }
    static let request: AgentRequest = {
        let values = [("v", "1"), ("server", "https://wake.example.com"), ("return", WakePlatform.claude.returnAddresses[0]), ("client", "c"),
                      ("challenge", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"), ("state", "s")]
        let link = URL(string: "sh.starlit.yawn://agent?" + values.map { "\($0)=\(AgentRequest.encoded($1))" }.joined(separator: "&"))!
        return try! AgentRequest.read(link, server: URL(string: "https://wake.example.com")!, picked: .claude).get()
    }()

    private static func fake(_ page: AgentAdding.Page = .closed, _ agents: [WakeAgent] = [], offered: [WakePlatform] = WakePlatform.allCases) -> FakeController {
        let fake = SettingsTests.full(false)
        (fake.offeredAgents, fake.wakeAgents, fake.agentAdding) = (offered, agents, page)
        return fake
    }
    private static func lost(_ agents: [WakePlatform]) -> FakeController {
        let fake = fake()
        fake.lostAgents = agents
        return fake
    }
    private static func read(_ fake: FakeController) -> [String] { SettingsTests.read(fake, .cloud) }

    static let woke: YawnStatus = {
        var status = YawnStatus(decision: .hold(.agentWoke))
        status.agentWake = AgentWake(platform: .claude, at: Date())
        return status
    }()

    /// Every state of the place and of the page that adds an agent.
    static var states: [(name: String, view: SettingsView)] {
        func view(_ fake: FakeController, mayAllow: Bool = false) -> SettingsView { SettingsView(controller: fake, place: .cloud, mayAllowAgent: mayAllow) }
        let now = Date(), some = [agent(.claude, [now - 3 * minute]), agent(.chatgpt)]
        let pages: [(String, AgentAdding.Page)] = [
            ("preparing", .preparing(.claude)), ("Claude", .steps(.claude, address: "x")), ("ChatGPT", .steps(.chatgpt, address: "x")), ("Grok Bot", .steps(.grok, address: "x")),
            ("the question", .asking(request)), ("finishing", .finishing(.claude)), ("added", .added(.claude)), ("added Dots", .added(.chatgpt)), ("added Grok Bot", .added(.grok)),
            ("trying Claude", .trying(.claude)), ("trying ChatGPT", .trying(.chatgpt)), ("trying Grok Bot", .trying(.grok)), ("worked", .worked(.claude)),
            ("not finished", .failed(.notFinished, .claude)), ("too many", .failed(.tooMany, .claude))]
        return [
            ("no agent yet", view(fake())),
            ("some agents", view(fake(.closed, some))),
            ("all agents", view(fake(.closed, some + [agent(.grok, [now - minute, now - 2 * minute, now - 3 * minute, now - 4 * minute])]))),
            ("agent, Claude again", view({ let fake = fake(.steps(.claude, address: "x")); fake.agentWasOpened = true; return fake }())),
            ("agents in trouble", view({ let fake = fake(.closed, some); (fake.agentTrouble, fake.agentThatStays) = (.vpnOrCable, .grok); return fake }())),
            ("one lost agent", view(lost([.claude]))),
            ("lost agents", view(lost([.claude, .chatgpt, .grok]))),
            ("lost agents, one is back", view({ let fake = lost([.claude, .grok]); (fake.wakeAgents, fake.agentTrouble) = ([agent(.chatgpt)], .vpnOrCable); return fake }())),
        ] + pages.map { page in ("agent, \(page.0)", view(fake(page.1), mayAllow: true)) }
    }

    // MARK: Off

    /// While no agent is offered, Settings has no place for them.
    @Test func nothingShowsWhileNoAgentIsOffered() {
        for trouble in [true, false] {
            let fake = SettingsTests.full(trouble)
            fake.offeredAgents = []
            let said = Accessible.elements(SettingsView(controller: fake, place: .cloud)).map(\.label)
            #expect(!said.contains("Cloud agents") && !said.contains(WakeAgentWords.heading) && !said.contains { $0.contains("agents again") })
        }
        // Whoever has one keeps the place, but can't add another.
        let said = Self.read(Self.fake(.closed, [Self.agent(.claude)], offered: []))
        #expect(said.contains(WakeAgentWords.heading) && said.contains("Remove Duet") && !said.contains { $0.hasPrefix("Connect") })
    }

    // MARK: The place

    /// One button for each, and it does everything.
    @Test func oneButtonForEachAgent() {
        let fake = Self.fake(), all = WakePlatform.allCases
        let said = Self.read(fake)
        #expect(said.filter { $0.hasPrefix("Connect ") } == all.map { "Connect \($0.agent)" } && !said.contains { $0.hasPrefix("Remove ") })
        for agent in all { #expect(Accessible.press("Connect \(agent.agent)", in: SettingsView(controller: fake, place: .cloud))) }
        #expect(fake.agentClicks == all.map { "add \($0.rawValue)" })
        // An agent that is there has "Remove" instead.
        let some = Self.fake(.closed, [Self.agent(.chatgpt)]), then = Self.read(some)
        #expect(!then.contains("Connect Dots") && then.contains("Remove Dots") && then.contains("Connect Duet"))
        #expect(Accessible.press("Remove Dots", in: SettingsView(controller: some, place: .cloud)) && some.agentClicks == ["remove chatgpt"])
    }

    /// Connecting one doesn't change their order, and each button is beside its name.
    @Test(arguments: [1, 1.3]) func theyStayInOrder(scale: Double) throws {
        func buttons(_ agents: [WakeAgent]) -> [Accessible.Element] {
            Accessible.elements(SettingsView(controller: Self.fake(.closed, agents), place: .cloud).environment(\.textScale, scale))
                .filter { $0.label.hasPrefix("Connect ") || $0.label.hasPrefix("Remove ") }
        }
        let none = buttons([]), one = buttons([Self.agent(.chatgpt)])
        #expect(none.map(\.label) == ["Connect Duet", "Connect Dots", "Connect Grok Bot"] && one.map(\.label) == ["Connect Duet", "Remove Dots", "Connect Grok Bot"])
        for (before, after) in zip(none, one) { #expect(before.frame.minX == after.frame.minX && abs(before.frame.width - after.frame.width) < 1) }
        #expect(abs(none[1].frame.midY - one[1].frame.midY) < 1)
    }

    /// A question may come from the browser while somebody looks at something else.
    @Test func settingsGoesToTheQuestion() async throws {
        let fake = Self.fake(), view = SettingsView(controller: fake, place: .yawn), window = HostWindow(title: "Test") { _ in view }.window
        func chosen() -> [String] { Accessible.elements(in: window).filter(\.isSelected).map(\.label) }
        #expect(chosen() == ["Yawn"])
        fake.agentAdding = .asking(Self.request)
        for _ in 0..<100 where chosen() != ["Cloud agents"] { try await Task.sleep(for: .milliseconds(20)) }
        #expect(chosen() == ["Cloud agents"] && Accessible.elements(in: window).contains { $0.label == "Let Duet wake this Mac?" })
        // Looking at another place meanwhile answers nothing.
        Accessible.press("Agents", in: window)
        #expect(!Accessible.elements(in: window).contains { $0.label == "Allow" } && fake.agentClicks.isEmpty)
        Accessible.press("Cloud agents", in: window)
        #expect(Accessible.elements(in: window).contains { $0.label == "Allow" })
    }

    @Test func everyAgentHasItsSign() {
        #expect(WakeAgentSign.grokBot.representations.first.map { [$0.pixelsWide, $0.pixelsHigh] } == [36, 36])
        for path in [AgentLogo.claude, AgentLogo.chatGPT] { #expect(!path.isEmpty && path.boundingRect.width > 10) }
    }

    @Test func theLineSaysWhatTheAgentDid() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_798_812_300), english = Locale(identifier: "en_GB")     // 1 January 2027, 14:05
        func line(_ wakes: [Date], added: Date = now) -> String { WakeAgentWords.line(Self.agent(.claude, wakes, added: added), now: now, in: calendar, locale: english) }
        #expect(line([]) == "Added today." && line([], added: now - Self.day) == "Added yesterday." && line([], added: now - 3 * Self.day) == "Added on 29 December.")
        #expect(line([now - 60 * Self.minute, now - 5 * Self.minute]) == "Last wake: today at 14:00.")
        let four = (1...4).map { now - Double($0) * 10 * Self.minute }
        #expect(line(four).hasPrefix("It can wake your Mac again ") && line(four).contains("14:25"), "\(line(four))")
    }

    /// After this Mac got new keys. Nothing else tells whoever missed it that the agents are gone.
    @Test func saysWhoHasToBeConnectedAgain() {
        let old = "The old Wake Mac doesn’t work anymore, so remove it there first."
        for (agents, words) in [([.chatgpt], "Dots has to be connected again. \(old)"), ([.claude, .grok], "Duet and Grok Bot have to be connected again. \(old)"),
                                (WakePlatform.allCases, "Duet, Dots and Grok Bot have to be connected again. \(old)")] as [([WakePlatform], String)] {
            #expect(Self.read(Self.lost(agents)) == [WakeAgentWords.heading] + WakePlatform.allCases.map { "Connect \($0.agent)" } + [words])
        }
        #expect(!Self.read(Self.fake()).contains { $0.contains("connected again") })
        // The page for connecting has its own words about an old Wake Mac.
        let fake = Self.lost([.claude])
        (fake.agentAdding, fake.agentWasOpened) = (.steps(.claude, address: "x"), true)
        #expect(Self.read(fake).filter { $0.contains("Wake Mac") }.count == 1 && !Self.read(fake).contains { $0.contains(old) })
    }

    // MARK: The page

    @Test(arguments: WakePlatform.allCases) func saysWhatIsLeftToDo(agent: WakePlatform) {
        let fake = Self.fake(.steps(agent, address: "https://wake.example.com/mcp")), said = Self.read(fake)
        let steps = WakeAgentWords.steps(agent)
        #expect(steps.indices.allSatisfy { said.contains("\($0 + 1). \(steps[$0])") } && steps.last!.contains("browser open Yawn"), "\(said)")
        #expect(!said.contains { $0.contains("https://") }, "nobody has to type or read the address")
        #expect(steps.contains { $0.localizedCaseInsensitiveContains("paste") } == (agent != .claude) && steps.contains { $0.contains("Yawn copied") } == (agent == .grok))
        for button in ["Open it again", "Cancel"] { #expect(Accessible.press(button, in: SettingsView(controller: fake))) }
        #expect(fake.agentClicks == ["open", "close"])
    }

    /// The page opens by itself, so this isn't the next step.
    @Test(arguments: [(AgentAdding.Page.steps(.claude, address: "x"), "Cancel"), (.trying(.claude), "Done")]) func openingItAgainIsNoBigButton(page: AgentAdding.Page, other: String) throws {
        let all = Accessible.elements(SettingsView(controller: Self.fake(page))), again = try #require(all.first { $0.label == "Open it again" }), beside = try #require(all.first { $0.label == other })
        #expect(again.frame.height == beside.frame.height && again.frame.minY == beside.frame.minY, "\(again.frame) \(beside.frame)")
    }

    @Test func theQuestionSaysWhoAndWhat() {
        let fake = Self.fake(.asking(Self.request)), said = Self.read(fake)
        #expect(said.contains("Let Duet wake this Mac?") && said.contains("Only allow this if you just connected Wake Mac in Claude."), "\(said)")
        #expect(!said.contains { $0.contains("times a day") || $0.contains("chats") }, "\(said)")
        func isOn(_ mayAllow: Bool) -> Bool? { Accessible.elements(SettingsView(controller: fake, mayAllowAgent: mayAllow)).first { $0.label == "Allow" }?.isOn }
        #expect(isOn(false) == false && isOn(true) == true, "not in the first second")
        #expect(Accessible.press("Allow", in: SettingsView(controller: fake, mayAllowAgent: true)))
        #expect(Accessible.press("Don’t Allow", in: SettingsView(controller: fake)))
        #expect(fake.agentClicks == ["allow", "refuse"])
    }

    /// "You already have a connector with this URL", says Claude to whoever clicked Don’t Allow or removed Duet here.
    @Test(arguments: WakePlatform.allCases, [false, true]) func saysWhatToDoIfClaudeHasItAlready(agent: WakePlatform, again: Bool) {
        let fake = Self.fake(.steps(agent, address: "x")), flow = SetupFlow(controller: fake, page: .alwaysOn)
        fake.agentWasOpened = again
        flow.showForPicture(sentTo: .cloud(agent))
        for said in [Self.read(fake), Accessible.elements(SmallSetup(flow: flow, settled: true)).map(\.label)] {
            #expect(said.contains { $0.contains("Already there? Remove Wake Mac in Claude, then open it again.") } == (again && agent == .claude), "\(said)")
        }
    }

    /// The question is about the agent that was clicked, and the way there about the site.
    @Test func theAgentAndItsSiteHaveTheirOwnNames() {
        #expect(WakePlatform.allCases.map(\.agent) == ["Duet", "Dots", "Grok Bot"] && WakePlatform.allCases.map(\.name) == ["Claude", "ChatGPT", "Grok Bot"])
        #expect(Self.read(Self.fake(.steps(.claude, address: "x"))).contains("Go on in Claude"))
    }

    /// One click sends the user to the agent with the first message, and nobody has to write or copy it.
    @Test(arguments: WakePlatform.allCases) func oneClickOpensTheAgent(agent: WakePlatform) {
        let added = Self.fake(.added(agent)), said = Self.read(added)
        #expect(said.contains("\(agent.agent) is connected") && said.contains(WakeAgentWords.permission(agent)) && !said.contains("Copy"))
        #expect(Accessible.press(["Open Duet", "Open ChatGPT", "Open Grok Bot"][WakePlatform.allCases.firstIndex(of: agent)!], in: SettingsView(controller: added)) && Accessible.press("Not now", in: SettingsView(controller: added)) && added.agentClicks == ["try", "close"])
        let trying = Self.fake(.trying(agent)), then = Self.read(trying)
        #expect(then.contains(WakeAgentWords.goOn(agent)) && WakeAgentWords.numbered(WakeAgentWords.trial(agent)).allSatisfy(then.contains), "\(then)")
        #expect(then.contains { $0.contains(agent == .claude ? "Click Add rule." : "Always allow") } && then.contains { $0.contains("Yawn copied") }, "or it asks when nobody is there")
        #expect(Accessible.press("Open it again", in: SettingsView(controller: trying)) && Accessible.press("Done", in: SettingsView(controller: trying)) && trying.agentClicks == ["try", "close"])
        let worked = Self.fake(.worked(agent))
        #expect(Self.read(worked).contains("\(agent.agent) can wake this Mac") && Self.read(worked).contains { $0.contains("Add rule") } == (agent == .claude) && Accessible.press("Done", in: SettingsView(controller: worked)) && worked.agentClicks == ["close"])
    }

    @Test func eachProblemHasItsOwnWords() {
        let all: [AgentProblem] = [.offline, .noServer, .serverTooOld, .yawnTooOld, .otherServer, .tooMany, .notFinished, .notSaved, .diskFull]
        #expect(Set(all.map { $0.text(.claude, ownServer: false) }).count == all.count)
        #expect(AgentProblem.serverTooOld.text(.claude, ownServer: true).contains("own server"))
        for problem in all {
            let fake = Self.fake(.failed(problem, .chatgpt)), said = Self.read(fake)
            #expect(said.contains(problem.text(.chatgpt, ownServer: false)) && said.contains("Cancel"))
            #expect(Accessible.press("Try again", in: SettingsView(controller: fake)) == ![.tooMany, .yawnTooOld].contains(problem))
            #expect(fake.agentClicks == ([.tooMany, .yawnTooOld].contains(problem) ? [] : ["add chatgpt"]))
        }
    }

    /// Whoever closes the window instead of clicking "Not now" finds their settings there the next time. A sign-in goes on, because
    /// Settings opens again for its question.
    @Test func theEndOfAnOldSignInIsNotThereTheNextTime() {
        for (page, ends) in [(.added(.claude), true), (.trying(.claude), true), (.worked(.claude), true), (.failed(.notFinished, .claude), true),
                             (.closed, false), (.steps(.claude, address: "x"), false), (.asking(Self.request), false), (.finishing(.claude), false)] as [(AgentAdding.Page, Bool)] {
            let fake = Self.fake(page)
            YawnWindows.settingsClosed(fake)
            #expect(fake.agentClicks == (ends ? ["close"] : []), "\(page)")
        }
    }

    // MARK: Elsewhere

    @Test func theMenuSaysWhoWokeIt() {
        let fake = FakeController(status: Self.woke, steps: Dictionary(uniqueKeysWithValues: SetupStep.allCases.map { ($0, .done) }))
        let said = Accessible.elements(MenuShot.view(fake)).map(\.label)
        #expect(said.contains { $0.contains("Claude woke it \(WakeAgentWords.time(Self.woke.agentWake!.at)).") }, "\(said)")
    }

    /// 4. New keys end the agents, so Yawn says so first.
    @Test func saysBeforeTheAgentsAreLost() {
        func server(_ agents: [WakeAgent], phone: Bool) -> [String] {
            let fake = Self.fake(.closed, agents)
            fake.phoneIsPaired = phone
            return Accessible.elements(SettingsView(controller: fake, place: .phone, opensServer: true)).map(\.label)
        }
        #expect(server([Self.agent(.claude)], phone: true).contains { $0.contains(SettingsView.addAgain) && $0.contains("You’ll have to add your agents again too.") })
        #expect(server([Self.agent(.claude)], phone: false).contains("You’ll have to add your agents again."))
        #expect(!server([], phone: true).contains { $0.contains("your agents again") })
        for hasAgent in [true, false] {
            let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done], phoneLink: FakeController.link)
            fake.wakeAgents = hasAgent ? [Self.agent(.claude)] : []
            fake.phoneIsTaken = true
            let flow = SetupFlow(controller: fake, page: .phone)
            flow.showForPicture(looksAway: false, movesOn: false, stars: [], part: .code, usesCode: true)
            let said = Accessible.elements(SetupView(flow: flow, settled: true) {}).map(\.label)
            #expect(said.contains { $0.contains("wakes another Mac") } && said.contains { $0.contains("This also disconnects Duet.") } == hasAgent, "\(said)")
        }
    }
}
