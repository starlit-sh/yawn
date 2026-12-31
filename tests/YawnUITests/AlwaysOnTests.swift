import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The page of setup where agents in the cloud are connected.
@MainActor struct AlwaysOnTests {
    private static let address = "https://wake.example.com/mcp"
    private static let request = WakeAgentViewTests.request

    static func fake(_ page: AgentAdding.Page = .closed, _ agents: [WakePlatform] = [], offered: [WakePlatform] = WakePlatform.allCases) -> FakeController {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .waiting])
        fake.delay = .milliseconds(1)
        (fake.offeredAgents, fake.agentAdding, fake.wakeAgents) = (offered, page, agents.map { WakeAgentViewTests.agent($0) })
        return fake
    }

    static func view(_ page: AgentAdding.Page = .closed, _ agents: [WakePlatform] = [], offered: [WakePlatform] = WakePlatform.allCases,
                     chosen: Set<WakePlatform> = [], current: WakePlatform? = nil, stopped: WakePlatform? = nil, scale: Double = 1) -> AnyView {
        let flow = SetupFlow(controller: fake(page, agents, offered: offered), page: .alwaysOn)
        flow.showForPicture(stars: agents.isEmpty ? [.password, .agents] : [.password, .agents, .alwaysOn], chosen: chosen, current: current ?? stopped, stopped: stopped)
        return AnyView(SetupView(flow: flow, settled: true, mayAllowAgent: true) {}.environment(\.textScale, scale))
    }

    /// Every state that somebody can see in setup's window.
    static func moments(scale: Double) -> [Shots.Moment] {
        [("alwayson", view(scale: scale)), ("alwaysonaddedchatgpt", view(.added(.chatgpt), [.chatgpt], scale: scale)), ("alwaysonadded", view(.added(.claude), [.claude], scale: scale)), ("alwaysonworked", view(.worked(.claude), [.claude], scale: scale)), ("alwaysonthree", view(.closed, WakePlatform.allCases, scale: scale)),
         ("alwaysonone", view(offered: [.grok], scale: scale)), ("alwaysontwo", view(offered: [.claude, .grok], scale: scale)), ("alwaysonconnecting", view(.preparing(.claude), scale: scale)),
         ("alwaysonchosen", view(chosen: [.claude, .grok], scale: scale)), ("alwaysonstopped", view(chosen: [.claude, .grok], stopped: .claude, scale: scale)),
         ("alwaysonfailednext", view(.failed(.notFinished, .claude), chosen: [.claude, .grok], current: .claude, scale: scale)), ("alwaysonasks", view(.asking(request), scale: scale)),
         ("alwaysonfailed", view(.failed(.serverTooOld, .chatgpt), scale: scale))].map { .init(picture: $0.0, view: $0.1) }
    }

    private func read(_ view: some View) -> [String] { Accessible.elements(view).map(\.label).filter { !$0.isEmpty } }
    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done(), what)
    }

    /// Setup at this page, after the iPhone was skipped.
    private func arrive(_ fake: FakeController) -> SetupFlow {
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: .init(lookAway: .milliseconds(1), look: .milliseconds(1), done: .milliseconds(1), search: .milliseconds(5)))
        flow.start()
        #expect(flow.page == .phone)
        flow.skip()
        return flow
    }

    // MARK: Whether it comes

    @Test func oneClickSkipsItAndNothingRemains() {
        let fake = Self.fake(), flow = arrive(fake)
        #expect(flow.page == .alwaysOn && flow.pages.last == .alwaysOn)
        flow.skip()
        #expect(flow.page == .finish && flow.ending == .ready && fake.finished)
        let said = read(SetupView(flow: flow, settled: true) {})
        #expect(!said.contains { $0.contains("Duet") }, "\(said)")
        #expect(!YawnWindows.isUnfinished(flow))
        flow.close()
    }

    @Test func itOnlyComesIfThereIsSomethingToConnect() {
        for (offered, agents, comes) in [([], [], false), ([.grok], [], true), (WakePlatform.allCases, [.claude], false)] as [([WakePlatform], [WakePlatform], Bool)] {
            let flow = arrive(Self.fake(.closed, agents, offered: offered))
            #expect((flow.page == .alwaysOn) == comes && flow.pages.contains(.alwaysOn) == comes)
            flow.close()
        }
    }

    @Test func otherVisitsDoNotStopThere() async throws {
        let fake = Self.fake(), again = SetupFlow(controller: fake, pace: .init(lookAway: .milliseconds(1), look: .milliseconds(1), done: .milliseconds(1)), only: [.claude])
        fake.steps[.claude] = .waiting
        again.start()
        try await wait("the end") { again.page == .finish }
        #expect(!again.pages.contains(.alwaysOn))
        again.close()
        // Without the helper no agent could wake this Mac.
        let without = Self.fake()
        without.steps[.keepAwake] = .waiting
        let flow = SetupFlow(controller: without)
        flow.start()
        flow.skip()
        #expect(flow.page != .alwaysOn)
        flow.close()
    }

    /// The iPhone's page is over by then, so whoever clicks "Set up" beside the iPhone in Settings needs a new window.
    @Test func theIPhoneCanStillBeSetUpFromSettings() {
        let flow = arrive(Self.fake())
        #expect(YawnWindows.isInTheWay(flow, phoneAgain: true) && !YawnWindows.isInTheWay(flow, phoneAgain: false))
        flow.close()
    }

    // MARK: Connecting

    @Test func fromTheClickToTheEnd() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        var cameBack = 0
        flow.cameBack = { cameBack += 1 }
        flow.connect(.claude)
        #expect(fake.agentClicks.last == "add claude")
        fake.agentAdding = .preparing(.claude)
        let clicks = fake.agentClicks
        flow.connect(.grok)
        #expect(fake.agentClicks == clicks, "one after the other")
        fake.agentAdding = .steps(.claude, address: Self.address)
        try await wait("the small window") { flow.sentTo == .cloud(.claude) }
        fake.agentAdding = .asking(Self.request)
        try await wait("the question in the large one") { flow.sentTo == nil }
        fake.agentAdding = .finishing(.claude)
        try await Task.sleep(for: .milliseconds(30))
        #expect(cameBack == 0)
        fake.wakeAgents = [WakeAgentViewTests.agent(.claude)]
        fake.agentAdding = .added(.claude)
        try await wait("Yawn comes back by itself") { cameBack == 1 }
        #expect(flow.page == .alwaysOn && flow.stars.contains(.alwaysOn) && flow.isConnected(.claude), "there may be another one to connect")
        fake.agentAdding = .trying(.claude)
        try await wait("the small window beside the chat") { flow.sentTo == .chat(.claude) }
        fake.agentAdding = .worked(.claude)
        try await wait("and back once it has woken the Mac") { cameBack == 2 && flow.sentTo == nil }
        flow.connect(.claude)
        #expect(fake.agentClicks == clicks, "it is connected already")
        flow.connect(.grok)
        #expect(fake.agentClicks.last == "add grok")
        flow.skip()
        #expect(flow.page == .finish && fake.agentClicks.last == "close" && flow.pages.last == .alwaysOn)
        flow.close()
    }

    /// Nobody can get stuck: every end leads back to the list, and from there one click leads on.
    @Test(arguments: [AgentAdding.Page.closed, .failed(.noServer, .chatgpt), .failed(.notFinished, .chatgpt), .failed(.offline, .chatgpt)]) func whateverGoesWrongTheListIsThereAgain(end: AgentAdding.Page) async throws {
        let fake = Self.fake(), flow = arrive(fake)
        fake.agentAdding = .steps(.chatgpt, address: Self.address)
        try await wait("the small window") { flow.sentTo == .cloud(.chatgpt) }
        fake.agentAdding = end
        try await wait("the large one") { flow.sentTo == nil }
        flow.connect(.chatgpt)
        #expect(fake.agentClicks.last == "add chatgpt")
        flow.skip()
        #expect(flow.page == .finish)
        flow.close()
    }

    // MARK: More than one

    /// What `WakeAgentSwitch` shows, one after the other, until the agent is connected.
    private func connects(_ agent: WakePlatform, _ fake: FakeController, _ flow: SetupFlow) async throws {
        fake.agentAdding = .preparing(agent)
        fake.agentAdding = .steps(agent, address: Self.address)
        try await wait("the small window for \(agent)") { flow.sentTo == .cloud(agent) }
        fake.agentAdding = .finishing(agent)
        fake.wakeAgents.append(WakeAgentViewTests.agent(agent))
        fake.agentAdding = .added(agent)
        try await wait("\(agent) is connected") { flow.sentTo == nil && flow.isConnected(agent) }
    }

    private func page(_ flow: SetupFlow) -> [String] { read(SetupView(flow: flow, settled: true, mayAllowAgent: true) {}) }

    @Test func aClickOnlyTicks() {
        let fake = Self.fake(), flow = arrive(fake), clicks = fake.agentClicks
        #expect(page(flow).contains("Not now") && !page(flow).contains("Connect"))
        flow.choose(.grok); flow.choose(.claude)
        #expect(flow.waiting == [.claude, .grok] && fake.agentClicks == clicks, "in the order of the list, and nothing opens")
        let said = page(flow)
        #expect(["Duet, selected", "Dots, not selected", "Grok Bot, selected", "Connect", "Not now"].allSatisfy(said.contains) && !said.contains("Next"), "\(said)")
        flow.choose(.grok); flow.choose(.claude)
        #expect(flow.waiting.isEmpty && !page(flow).contains("Connect"))
        flow.close()
    }

    @Test func theyFollowEachOther() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.grok); flow.choose(.claude)
        #expect(Accessible.press("Connect", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add claude")
        fake.agentAdding = .preparing(.claude)
        let then = page(flow)
        #expect(["Connecting Duet…", "Duet, connecting", "Dots, not connected", "Grok Bot, waiting", "Not now"].allSatisfy(then.contains), "\(then)")
        let clicks = fake.agentClicks
        flow.choose(.chatgpt); flow.connect(.grok)
        #expect(flow.waiting == [.grok] && fake.agentClicks == clicks, "only one at a time")
        try await connects(.claude, fake, flow)
        let first = page(flow)
        #expect(["Duet is connected", "Open Duet", "Next", "Duet, connected", "Grok Bot, waiting"].allSatisfy(first.contains), "\(first)")
        #expect(Accessible.press("Next", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add grok" && flow.page == .alwaysOn)
        try await connects(.grok, fake, flow)
        #expect(flow.waiting.isEmpty)
        #expect(Accessible.press("Next", in: SetupView(flow: flow, settled: true) {}) && flow.page == .finish)
        #expect(Set(fake.wakeAgents.map(\.platform)) == [.claude, .grok])
        flow.close()
    }

    /// Also after its first message.
    @Test func theNextOneFollowsAfterTheFirstMessage() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.claude); flow.choose(.chatgpt); flow.connect(.claude)
        try await connects(.claude, fake, flow)
        fake.agentAdding = .trying(.claude)
        try await wait("the chat") { flow.sentTo == .chat(.claude) }
        fake.agentAdding = .worked(.claude)
        try await wait("back") { flow.sentTo == nil }
        #expect(page(flow).contains("Duet can wake this Mac"))
        #expect(Accessible.press("Next", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add chatgpt")
        flow.close()
    }

    /// The message was never sent, and nobody may be there. So nothing opens by itself, and the ones that wait keep their ticks.
    @Test func afterAMessageThatWasNeverSentTheListIsThere() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.claude); flow.choose(.grok); flow.connect(.claude)
        try await connects(.claude, fake, flow)
        fake.agentAdding = .trying(.claude)
        try await wait("the chat") { flow.sentTo == .chat(.claude) }
        fake.agentAdding = .closed
        try await wait("the list") { flow.current == nil }
        let said = page(flow)
        #expect(["Duet, connected", "Grok Bot, selected", "Connect", "Not now"].allSatisfy(said.contains) && fake.agentClicks.last == "add claude", "\(said)")
        flow.close()
    }

    /// Refused, "Back" in the small window or "Cancel" while it connects.
    @Test func oneThatStopsDoesNotStopTheOthers() async throws {
        for before in [AgentAdding.Page.asking(Self.request), .steps(.claude, address: Self.address), .finishing(.claude)] {
            let fake = Self.fake(), flow = arrive(fake)
            flow.choose(.claude); flow.choose(.chatgpt); flow.connect(.claude)
            fake.agentAdding = before
            try await wait("it began") { flow.current == .claude }
            try await Task.sleep(for: .milliseconds(20))
            fake.agentAdding = .closed
            try await wait("its page") { flow.stopped == .claude }
            let said = page(flow)
            #expect(["Duet isn’t connected", "Try again", "Next", "Duet, not connected", "Dots, waiting"].allSatisfy(said.contains), "\(said)")
            let count = fake.agentClicks.count
            #expect(Accessible.press("Try again", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.dropFirst(count) == ["add claude"])
            fake.agentAdding = before
            try await Task.sleep(for: .milliseconds(20))
            fake.agentAdding = .closed
            try await wait("its page again") { flow.stopped == .claude }
            #expect(Accessible.press("Next", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add chatgpt" && flow.stopped == nil)
            // The last one that stops leads back to the list, with its tick. The one that was left has none.
            fake.agentAdding = .steps(.chatgpt, address: Self.address)
            try await Task.sleep(for: .milliseconds(20))
            fake.agentAdding = .closed
            try await wait("the list") { flow.current == nil }
            #expect(flow.waiting == [.chatgpt] && page(flow).contains("Connect") && page(flow).contains("Duet, not selected"))
            flow.close()
        }
    }

    @Test(arguments: [AgentProblem.offline, .noServer, .notFinished, .tooMany]) func oneThatFailsDoesNotStopTheOthers(problem: AgentProblem) async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.claude); flow.choose(.grok); flow.connect(.claude)
        fake.agentAdding = .steps(.claude, address: Self.address)
        try await wait("the small window") { flow.sentTo == .cloud(.claude) }
        fake.agentAdding = .failed(problem, .claude)
        try await wait("the large one") { flow.sentTo == nil }
        let said = page(flow)
        #expect(said.contains("Next") && !said.contains("Cancel") && said.contains("Try again") == (problem != .tooMany) && said.contains("Duet, not connected") && said.contains("Grok Bot, waiting"), "\(said)")
        #expect(Accessible.press("Next", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add grok")
        // Nobody waits after this one, so it is as in Settings.
        fake.agentAdding = .failed(problem, .grok)
        try await Task.sleep(for: .milliseconds(20))
        #expect(page(flow).contains("Cancel") && !page(flow).contains("Next"))
        flow.close()
    }

    @Test func notNowInTheMiddleKeepsWhatIsConnected() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.claude); flow.choose(.grok); flow.connect(.claude)
        try await connects(.claude, fake, flow)
        flow.goOnAdding()
        fake.agentAdding = .preparing(.grok)
        #expect(Accessible.press("Not now", in: SetupView(flow: flow, settled: true) {}))
        #expect(flow.page == .finish && flow.chosen.isEmpty && flow.current == nil && fake.agentClicks.last == "close" && fake.wakeAgents.map(\.platform) == [.claude])
        flow.close()
        // The red button.
        let other = arrive(Self.fake())
        other.choose(.claude); other.choose(.grok); other.connect(.claude)
        other.close()
        #expect(other.chosen.isEmpty && other.current == nil)
    }

    /// Somebody who sees how easy it was can still tick another one.
    @Test func anotherOneCanBeTickedLater() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        flow.choose(.claude); flow.connect(.claude)
        try await connects(.claude, fake, flow)
        flow.choose(.chatgpt)
        flow.goOnAdding()
        #expect(fake.agentClicks.last == "add chatgpt" && flow.page == .alwaysOn)
        flow.close()
    }

    @Test func aloneThereIsNothingToTick() {
        let fake = Self.fake(offered: [.grok]), flow = arrive(fake)
        flow.choose(.grok)
        #expect(flow.chosen.isEmpty)
        #expect(!Accessible.press("Grok Bot, not connected", in: SetupView(flow: flow, settled: true) {}) || !fake.agentClicks.contains("add grok"))
        #expect(Accessible.press("Connect Grok Bot", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks.last == "add grok")
        flow.close()
    }

    /// Also while Yawn waits for its server, which can take long.
    @Test func whileItConnectsTheUserCanGoOn() {
        let fake = Self.fake(.preparing(.grok)), flow = SetupFlow(controller: fake, page: .alwaysOn)
        #expect(Accessible.press("Not now", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks == ["close"] && flow.page == .finish)
        flow.close()
    }

    /// In Settings, while setup is still open.
    @Test func oneThatIsRemovedCanBeConnectedAgain() async throws {
        let fake = Self.fake(), flow = arrive(fake)
        fake.wakeAgents = [WakeAgentViewTests.agent(.claude)]
        fake.agentAdding = .added(.claude)
        try await wait("connected") { flow.stars.contains(.alwaysOn) }
        let clicks = fake.agentClicks.count
        fake.wakeAgents = []
        try await wait("not any more") { fake.agentClicks.dropFirst(clicks) == ["close"] && !flow.stars.contains(.alwaysOn) }
        fake.agentAdding = .closed
        let said = read(SetupView(flow: flow, settled: true) {})
        #expect(said.contains("Duet, not selected") && said.contains("Not now"), "\(said)")
        flow.connect(.claude)
        #expect(fake.agentClicks.last == "add claude")
        // Another one that goes changes nothing for the one that was just added.
        fake.wakeAgents = [WakeAgentViewTests.agent(.claude), WakeAgentViewTests.agent(.grok)]
        fake.agentAdding = .added(.claude)
        try await wait("connected again") { flow.stars.contains(.alwaysOn) }
        let then = fake.agentClicks
        fake.wakeAgents.removeLast()
        try await Task.sleep(for: .milliseconds(30))
        #expect(fake.agentClicks == then && flow.isConnected(.claude) && !flow.isConnected(.grok) && flow.stars.contains(.alwaysOn))
        flow.close()
    }

    @Test func itIsTickedAtOnceWhenItIsAdded() {
        let flow = SetupFlow(controller: Self.fake(.added(.grok)), page: .alwaysOn)
        #expect(flow.isConnected(.grok) && !flow.isConnected(.claude) && read(SetupView(flow: flow, settled: true) {}).contains("Grok Bot, connected"))
    }

    @Test func closingTheWindowEndsIt() {
        let fake = Self.fake(), flow = arrive(fake)
        fake.agentAdding = .steps(.grok, address: Self.address)
        flow.close()
        #expect(fake.agentClicks.last == "close")
    }

    // MARK: What it says

    @Test func theRowsAreTheCheckboxes() {
        let fake = Self.fake(.closed, [.grok]), flow = SetupFlow(controller: fake, page: .alwaysOn), said = read(SetupView(flow: flow, settled: true) {})
        #expect(["Choose which agents can wake this Mac", "Duet, not selected", "Dots, not selected", "Grok Bot, connected", "Next"].allSatisfy(said.contains) && !said.contains("Not now"), "\(said)")
        #expect(Accessible.press("Dots, not selected", in: SetupView(flow: flow, settled: true) {}) && flow.chosen == [.chatgpt] && fake.agentClicks.isEmpty)
        #expect(!said.contains { $0.localizedCaseInsensitiveContains("connector") || $0.localizedCaseInsensitiveContains("always-on") || $0.contains("Claude") || $0.contains("ChatGPT") || $0.localizedCaseInsensitiveContains("developer") || $0.contains("MCP") })
    }

    /// The words for every number of agents, before and after.
    @Test(arguments: [[WakePlatform.grok], [.claude], [.claude, .grok], [.chatgpt, .grok], WakePlatform.allCases]) func itSaysWhatThereIsToChoose(offered: [WakePlatform]) {
        let none = read(Self.view(offered: offered)), all = read(Self.view(.closed, offered, offered: offered)), one = offered[0].agent
        #expect(none.contains(offered.count == 1 ? "Let \(one) wake this Mac" : "Choose which agents can wake this Mac") && none.contains("Not now") && !none.contains("Next") && none.contains("Connect \(one)") == (offered.count == 1), "\(none)")
        #expect(all.contains(offered.count == 1 ? "\(one) can wake this Mac" : "Your agents can wake this Mac") && all.contains("Next") && !all.contains("Not now"), "\(all)")
        let why = "If you use \(offered.count == 1 ? "it" : "one of these"), it can wake your Mac when it needs it."
        #expect(none.contains(why) && all.contains(why), "it says whom this is for")
        for agent in WakePlatform.allCases {
            #expect(none.contains("\(agent.agent), not \(offered.count == 1 ? "connected" : "selected")") == offered.contains(agent) && all.contains("\(agent.agent), connected") == offered.contains(agent))
        }
    }

    @Test func whileOneIsBeingConnectedNoOtherCanBeClicked() {
        let all = Accessible.elements(Self.view(.preparing(.claude))), rows = all.filter { $0.label.hasSuffix("connected") || $0.label.hasSuffix("connecting") }
        #expect(rows.map(\.label) == ["Duet, connecting", "Dots, not connected", "Grok Bot, not connected"] && rows.allSatisfy { !$0.isOn })
        #expect(all.contains { $0.label == "Not now" && $0.isOn })
    }

    /// Dots has a guide with pictures instead, see `DotsGuideTests`.
    @Test(arguments: [WakePlatform.claude, .grok]) func theSmallWindowSaysWhatToDo(agent: WakePlatform) {
        let fake = Self.fake(.steps(agent, address: Self.address)), flow = SetupFlow(controller: fake, page: .alwaysOn)
        flow.showForPicture(sentTo: .cloud(agent))
        let said = read(SmallSetup(flow: flow, settled: true))
        #expect(said.contains("Go on in \(agent.name)") && WakeAgentWords.numbered(agent).allSatisfy(said.contains), "\(said)")
        #expect(Accessible.press("Open it again", in: SmallSetup(flow: flow, settled: true)) && Accessible.press("Back", in: SmallSetup(flow: flow, settled: true)))
        #expect(fake.agentClicks == ["open", "close"])
    }

    @Test(arguments: WakePlatform.allCases) func theSmallWindowStaysBesideTheFirstMessage(agent: WakePlatform) {
        let fake = Self.fake(.trying(agent), [agent]), flow = SetupFlow(controller: fake, page: .alwaysOn)
        flow.showForPicture(sentTo: .chat(agent))
        let said = read(SmallSetup(flow: flow, settled: true))
        #expect(said.contains(WakeAgentWords.goOn(agent)) && WakeAgentWords.numbered(WakeAgentWords.trial(agent)).allSatisfy(said.contains), "\(said)")
        #expect(Accessible.press("Open it again", in: SmallSetup(flow: flow, settled: true)) && Accessible.press("Back", in: SmallSetup(flow: flow, settled: true)))
        #expect(fake.agentClicks == ["try", "close"])
    }

    @Test func afterConnectingTheMainButtonTriesIt() {
        let fake = Self.fake(.added(.claude), [.claude]), flow = SetupFlow(controller: fake, page: .alwaysOn), view = SetupView(flow: flow, settled: true) {}
        #expect(read(view).contains(WakeAgentWords.permission(.claude)) && read(view).contains("Next") && Accessible.press("Open Duet", in: view) && fake.agentClicks == ["try"])
        #expect(read(Self.view(.worked(.claude), [.claude])).contains("Duet can wake this Mac") && !read(Self.view(.worked(.claude), [.claude])).contains("Open Duet"))
    }

    @Test func theQuestionAndEveryProblemTakeThePlaceOfTheWords() {
        let asked = read(Self.view(.asking(Self.request)))
        #expect(asked.contains("Let Duet wake this Mac?") && asked.contains("Allow") && asked.contains("Don’t Allow") && !asked.contains("Not now"), "\(asked)")
        for problem in AgentProblem.allCases {
            let said = read(Self.view(.failed(problem, .claude)))
            #expect(said.contains(problem.text(.claude, ownServer: false)) && said.contains("Cancel"), "\(said)")
        }
    }

    /// With a VPN, the first message arrives because the Mac is awake. Asleep it wouldn't, so Yawn must not say that it works.
    @Test(arguments: [PhoneTrouble.vpnOrCable, .network]) func itDoesNotPromiseWhatTheNetworkForbids(trouble: PhoneTrouble) {
        let fake = Self.fake(.worked(.claude), [.claude])
        fake.agentTrouble = trouble
        let flow = SetupFlow(controller: fake, page: .alwaysOn)
        for said in [read(SetupView(flow: flow, settled: true) {}), read(SettingsView(controller: fake))] {
            #expect(said.contains("Duet is connected") && said.contains(trouble.agentText) && !said.contains(WakeAgentWords.canWake(.claude)), "\(said)")
        }
    }

    // MARK: Room

    /// The words stay left of the picture and above the stars, at every size.
    @Test(arguments: [1, 1.15, 1.3]) func everythingFits(scale: Double) {
        for moment in Self.moments(scale: scale) {
            let all = Accessible.elements(moment.view).filter { !$0.label.isEmpty && !$0.label.hasPrefix("Step ") }
            for one in all where !Self.isRow(one) { #expect(one.frame.maxX < 372 && one.frame.maxY < 440, "\(moment.picture): \(one.label) \(one.frame)") }
            let rows = all.filter(Self.isRow).map(\.frame)
            #expect(!rows.isEmpty)
            for (i, row) in rows.enumerated() {
                #expect(CGRect(x: 380, y: 180, width: 350, height: 290).contains(row), "\(moment.picture): \(row)")
                #expect(!rows.dropFirst(i + 1).contains { $0.intersects(row) })
            }
        }
    }

    private static func isRow(_ one: Accessible.Element) -> Bool { ["connected", "not connected", "connecting", "waiting", "selected", "not selected"].contains { one.label.hasSuffix(", \($0)") } }

    /// The same for the longest names and every problem.
    @Test(arguments: [1, 1.15, 1.3]) func everyAgentAndEveryProblemFits(scale: Double) throws {
        for agent in WakePlatform.allCases {
            let values = [("v", "1"), ("server", "https://wake.example.com"), ("return", agent.returnAddresses[0]), ("client", "c"),
                          ("challenge", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"), ("state", "s")]
            let link = URL(string: "sh.starlit.yawn://agent?" + values.map { "\($0)=\(AgentRequest.encoded($1))" }.joined(separator: "&"))!
            let request = try AgentRequest.read(link, server: URL(string: "https://wake.example.com")!, picked: agent).get()
            for page in [.asking(request), .finishing(agent), .added(agent), .worked(agent)] + AgentProblem.allCases.map({ AgentAdding.Page.failed($0, agent) }) {
                for trouble in [nil, PhoneTrouble.vpnOrCable, .noServer, .network, .helper, .macOS] {
                    guard trouble == nil || page == .worked(agent) else { continue }
                    let fake = Self.fake(page, [agent])
                    fake.agentTrouble = trouble
                    let flow = SetupFlow(controller: fake, page: .alwaysOn), view = SetupView(flow: flow, settled: true, mayAllowAgent: true) {}.environment(\.textScale, scale)
                    for one in Accessible.elements(view) where !one.label.isEmpty && !one.label.hasPrefix("Step ") && !Self.isRow(one) {
                        #expect(one.frame.minY > 30 && one.frame.maxX < 372 && one.frame.maxY < 440, "\(page): \(one.label) \(one.frame)")
                    }
                }
            }
        }
    }

    // MARK: The picture

    private func settled(_ stage: Stage, _ seconds: Double = 3) { for _ in 0..<Int(seconds * 60) { stage.advance(by: 1 / 60) } }
    private func list(_ states: SetupPicture.Waker.State...) -> SetupPicture { .alwaysOn(zip(WakePlatform.allCases, states).map { .init(platform: $0, state: $1) }) }

    /// From every page before it: the list comes from below, nothing jumps, and Yawn ends up asleep on its first row.
    @Test(arguments: [SetupPicture.addShortcut, .phone, .press, .send, .phoneDone, .automated, .phoneTaken, .noSleep, .agents(claude: true, codex: true)], [1, 2, 3]) func yawnGetsOntoTheList(old: SetupPicture, count: Int) {
        let stage = Stage(), rows = AgentRows(count)
        stage.show(old, atOnce: true)
        stage.show(.alwaysOn(WakePlatform.allCases.prefix(count).map { .init(platform: $0, state: .off) }))
        #expect((0..<count).allSatisfy { stage.row($0).y > 560 })
        var pillow = stage.pillow, last = stage.row(0).y
        for _ in 0..<180 {
            stage.advance(by: 1 / 60)
            #expect(hypot(stage.pillow.x - pillow.x, stage.pillow.y - pillow.y) < 32 && abs(stage.row(0).y - last) < 60)
            #expect(stage.pillow.y - stage.pillow.size * 0.38 > 0, "its star stays in the window")
            (pillow, last) = (stage.pillow, stage.row(0).y)
        }
        #expect(stage.wayLeft < 1 && !stage.isAwake)
        for i in 0..<count { #expect(abs(stage.row(i).y - rows.places[i]) < 1) }
    }

    @Test func theTickComesAndYawnWakesUp() {
        let stage = Stage()
        stage.show(list(.off, .off, .off), atOnce: true)
        stage.show(list(.off, .connecting, .off))
        settled(stage, 2)
        #expect(stage.row(1).dots > 0.98 && stage.row(1).tick < 0.02 && stage.row(0).dots < 0.02 && !stage.isAwake)
        stage.show(list(.off, .on, .off))
        var ticks: [Double] = [], heights: [Double] = []
        for _ in 0..<120 { stage.advance(by: 1 / 60); ticks.append(stage.row(1).tick); heights.append(stage.pillow.y) }
        #expect(ticks.max()! > 1.02 && abs(ticks.last! - 1) < 0.02, "it bounces")
        #expect(heights.min()! < AgentRows(3).pillow.y - 8, "Yawn hops")
        #expect(stage.row(1).dots < 0.02 && stage.row(0).tick < 0.02 && stage.isAwake && stage.wayLeft < 1)
        stage.show(list(.off, .off, .off))
        settled(stage)
        #expect(stage.row(1).tick < 0.02 && !stage.isAwake, "it was removed again")
    }

    /// Black is for the ones that wait, pink for the ones that are connected.
    @Test func theTicksDiffer() {
        let stage = Stage()
        stage.show(list(.off, .off, .on), atOnce: true)
        stage.show(list(.chosen, .off, .on))
        settled(stage)
        #expect(stage.row(0).tick > 0.98 && !stage.row(0).isPink && stage.row(2).isPink && stage.isAwake)
        stage.show(list(.off, .off, .off))
        for _ in 0..<60 { stage.advance(by: 1 / 60); #expect(!stage.row(0).isPink && (stage.row(2).tick < 0.02 || stage.row(2).isPink), "the color stays until the tick is gone") }
        stage.show(list(.chosen, .chosen, .off))
        stage.show(list(.connecting, .chosen, .off))
        settled(stage, 2)
        #expect(stage.row(0).tick < 0.02 && stage.row(0).dots > 0.98 && !stage.row(1).isPink && !stage.isAwake)
        stage.show(list(.on, .chosen, .off))
        stage.advance(by: 1 / 60)
        #expect(stage.row(0).isPink && !stage.row(1).isPink)
    }

    @Test func theListLeavesAsItWas() {
        for new in [SetupPicture.ready(phone: nil), .notConnected, .agents(claude: true, codex: false), .phone] {
            let stage = Stage()
            stage.show(list(.on, .off, .on), atOnce: true)
            stage.show(new)
            settled(stage)
            #expect((0..<3).allSatisfy { stage.row($0).y > 560 } && stage.row(0).tick > 0.98 && stage.row(1).tick < 0.02)
            stage.show(list(.off, .off, .off))
            #expect((0..<3).allSatisfy { stage.row($0).tick == 0 && stage.row($0).y > 560 })
            settled(stage)
            #expect(abs(stage.row(2).y - AgentRows(3).places[2]) < 1)
        }
    }

    @Test func theRowUnderThePointerGrows() {
        let stage = Stage()
        stage.show(list(.off, .chosen, .on), atOnce: true)
        func sizes() -> [Double] { settled(stage); return (0..<3).map { abs((stage.row($0).size * 100).rounded() / 100) } }
        stage.pickWaker(.chatgpt); #expect(sizes() == [0, 1, 0])
        stage.pickWaker(.grok); #expect(sizes() == [0, 0, 0], "nothing to click there")
    }

    @Test func withoutMovementEverythingIsThereAtOnce() {
        let stage = Stage()
        stage.still = true
        stage.show(list(.off, .on, .connecting))
        #expect((0..<3).allSatisfy { stage.row($0).y == AgentRows(3).places[$0] } && stage.row(1).tick == 1 && stage.row(2).dots == 1 && stage.isAwake)
        let pillow = stage.pillow
        settled(stage, 6)
        #expect(stage.pillow.y == pillow.y && stage.pillow.squash == pillow.squash)
    }

    /// Every sign can be drawn, also the picture that make-app.sh copies.
    @Test(arguments: WakePlatform.allCases) func everyAgentHasItsSign(agent: WakePlatform) throws {
        let view = Canvas { context, _ in AgentLogo.draw(AgentLogo.sign(agent), in: context.at(60, 60), size: 90) }.frame(width: 120, height: 120).background(.white)
        let image = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: view).cgImage))
        let inked = (0..<120 * 120).count { image.colorAt(x: $0 % 120, y: $0 / 120)?.usingColorSpace(.sRGB).map { min($0.redComponent, $0.greenComponent, $0.blueComponent) < 0.9 } ?? false }
        #expect(inked > 1200, "\(inked)")
    }

    // MARK: Pictures

    /// Set YAWN_ALWAYS_ON to a folder to save the page as pictures. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_ALWAYS_ON"] != nil)) func savePictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_ALWAYS_ON"]!)
        for (name, var view) in WakeAgentViewTests.states where name.contains("ChatGPT") {
            view.room = .init(width: 1014, height: 460)
            try Shots.write(Shots.render(view.environment(\.textScale, 1.3), .light), "settings-chatgpt-large", to: folder)
        }
        for (name, view) in WakeAgentViewTests.states where name == "some agents" {
            for scheme in [ColorScheme.light, .dark] { try Shots.write(Shots.render(view, scheme), "settings" + (scheme == .dark ? "-dark" : ""), to: folder) }
        }
        for (name, var view) in WakeAgentViewTests.states where ["agent, added", "agent, worked"].contains(name) || name.hasPrefix("agent, trying") {
            view.room = .init(width: 1014, height: 460)
            for scheme in [ColorScheme.light, .dark] { try Shots.write(Shots.render(view, scheme), "settings-\(name.dropFirst(7).replacing(" ", with: "-"))" + (scheme == .dark ? "-dark" : ""), to: folder) }
        }
        for (scheme, scale, end) in [(ColorScheme.light, 1.0, ""), (.dark, 1, "-dark"), (.light, 1.3, "-large")] {
            for moment in Self.moments(scale: scale) { try Shots.write(Shots.render(moment.view, scheme), moment.picture + end, to: folder) }
            for agent in WakePlatform.allCases {
                let flow = SetupFlow(controller: Self.fake(.steps(agent, address: Self.address)), page: .alwaysOn)
                flow.showForPicture(sentTo: .cloud(agent))
                try Shots.write(Shots.render(SmallSetup(flow: flow, settled: true).environment(\.textScale, scale), scheme), "small-\(agent.rawValue)" + end, to: folder)
                flow.showForPicture(sentTo: .chat(agent))
                try Shots.write(Shots.render(SmallSetup(flow: flow, settled: true).environment(\.textScale, scale), scheme), "small-try-\(agent.rawValue)" + end, to: folder)
            }
        }
    }
}
