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

    static func view(_ page: AgentAdding.Page = .closed, _ agents: [WakePlatform] = [], offered: [WakePlatform] = WakePlatform.allCases, scale: Double = 1) -> AnyView {
        let flow = SetupFlow(controller: fake(page, agents, offered: offered), page: .alwaysOn)
        flow.showForPicture(stars: agents.isEmpty ? [.password, .agents] : [.password, .agents, .alwaysOn])
        return AnyView(SetupView(flow: flow, settled: true, mayAllowAgent: true) {}.environment(\.textScale, scale))
    }

    /// Every state that somebody can see in setup's window.
    static func moments(scale: Double) -> [Shots.Moment] {
        [("alwayson", view(scale: scale)), ("alwaysonaddedchatgpt", view(.added(.chatgpt), [.chatgpt], scale: scale)), ("alwaysonadded", view(.added(.claude), [.claude], scale: scale)), ("alwaysonworked", view(.worked(.claude), [.claude], scale: scale)), ("alwaysonthree", view(.closed, WakePlatform.allCases, scale: scale)),
         ("alwaysonone", view(offered: [.grok], scale: scale)), ("alwaysontwo", view(offered: [.claude, .grok], scale: scale)), ("alwaysonasks", view(.asking(request), scale: scale)),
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

    /// Nobody can get stuck: every end leads back to the cards, and from there one click leads on.
    @Test(arguments: [AgentAdding.Page.closed, .failed(.noServer, .chatgpt)]) func whateverGoesWrongTheCardsAreThereAgain(end: AgentAdding.Page) async throws {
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

    @Test func closingTheWindowEndsIt() {
        let fake = Self.fake(), flow = arrive(fake)
        fake.agentAdding = .steps(.grok, address: Self.address)
        flow.close()
        #expect(fake.agentClicks.last == "close")
    }

    // MARK: What it says

    @Test func theCardsAreTheButtons() {
        let fake = Self.fake(.closed, [.grok]), flow = SetupFlow(controller: fake, page: .alwaysOn), said = read(SetupView(flow: flow, settled: true) {})
        #expect(["Your agents can wake this Mac", "Connect Duet", "Connect Dots", "Grok Bot, connected", "Next"].allSatisfy(said.contains), "\(said)")
        #expect(Accessible.press("Connect Dots", in: SetupView(flow: flow, settled: true) {}) && fake.agentClicks == ["add chatgpt"])
        #expect(!said.contains { $0.localizedCaseInsensitiveContains("connector") || $0.localizedCaseInsensitiveContains("always-on") || $0.contains("Claude") || $0.contains("ChatGPT") || $0.localizedCaseInsensitiveContains("developer") || $0.contains("MCP") })
        #expect(read(Self.view()).contains("Not now") && !read(Self.view(offered: [.claude])).contains { $0.contains("Dots") || $0.contains("Grok") })
    }

    @Test func whileOneIsBeingConnectedNoOtherCanBeClicked() {
        let cards = Accessible.elements(Self.view(.preparing(.claude))).filter { $0.label.hasPrefix("Connect ") || $0.label == "Not now" }
        #expect(cards.count == 4 && cards.allSatisfy { !$0.isOn })
    }

    @Test(arguments: WakePlatform.allCases) func theSmallWindowSaysWhatToDo(agent: WakePlatform) {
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
        #expect(read(Self.view(.worked(.claude), [.claude])).contains("Duet woke this Mac") && !read(Self.view(.worked(.claude), [.claude])).contains("Open Duet"))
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
            #expect(said.contains("Duet woke this Mac") && said.contains(trouble.agentText) && !said.contains(WakeAgentWords.worked(.claude)), "\(said)")
        }
    }

    // MARK: Room

    /// The words stay left of the picture and above the stars, at every size.
    @Test(arguments: [1, 1.15, 1.3]) func everythingFits(scale: Double) {
        for moment in Self.moments(scale: scale) {
            let all = Accessible.elements(moment.view).filter { !$0.label.isEmpty && !$0.label.hasPrefix("Step ") }
            for one in all where !one.label.hasPrefix("Connect ") && !one.label.hasSuffix(", connected") {
                #expect(one.frame.maxX < 372 && one.frame.maxY < 440, "\(moment.picture): \(one.label) \(one.frame)")
            }
            let cards = all.filter { $0.label.hasPrefix("Connect ") || $0.label.hasSuffix(", connected") }.map(\.frame)
            for (i, card) in cards.enumerated() {
                #expect(CGRect(x: 380, y: 0, width: 380, height: 220).contains(card), "\(moment.picture): \(card)")
                #expect(!cards.dropFirst(i + 1).contains { $0.intersects(card) })
            }
        }
    }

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
                    for one in Accessible.elements(view) where !one.label.isEmpty && !one.label.hasPrefix("Step ") && !one.label.hasPrefix("Connect ") && !one.label.hasSuffix(", connected") {
                        #expect(one.frame.minY > 30 && one.frame.maxX < 372 && one.frame.maxY < 440, "\(page): \(one.label) \(one.frame)")
                    }
                }
            }
        }
    }

    // MARK: The picture

    private func settled(_ stage: Stage, _ seconds: Double = 3) { for _ in 0..<Int(seconds * 60) { stage.advance(by: 1 / 60) } }
    private func wakers(on: Set<WakePlatform>) -> SetupPicture { .alwaysOn(WakePlatform.allCases.map { .init(platform: $0, isOn: on.contains($0)) }) }

    @Test func eachWakesItOnceAndThenItSleeps() {
        let stage = Stage()
        stage.show(.addShortcut, atOnce: true)
        stage.show(wakers(on: []))
        var awake: [Bool] = []
        for _ in 0..<60 * 14 { stage.advance(by: 1 / 60); awake.append(stage.isAwake) }
        #expect(zip(awake, awake.dropFirst()).count { !$0 && $1 } == WakePlatform.allCases.count)
        #expect(!awake.last!, "then it stays asleep")
        #expect((0..<3).allSatisfy { stage.waker($0).cord < 0.01 && abs(stage.waker($0).y - WakerCards.y) < 1 })
    }

    @Test func aPluggedCordWakesItAndTheMacStaysClosed() {
        let stage = Stage()
        stage.show(wakers(on: []), atOnce: true)
        stage.show(wakers(on: [.chatgpt]))
        settled(stage, 12)
        #expect(stage.waker(1).cord > 0.98 && stage.waker(0).cord < 0.02 && stage.isAwake && stage.macIsClosed)
        stage.show(.ready(phone: nil))
        settled(stage)
        #expect((0..<3).allSatisfy { stage.waker($0).y < -100 }, "they leave at the top")
    }

    @Test func theCardUnderThePointerGrows() {
        let stage = Stage()
        stage.show(wakers(on: [.grok]), atOnce: true)
        func sizes() -> [Double] { settled(stage); return (0..<3).map { (stage.waker($0).size * 100).rounded() / 100 } }
        stage.pickWaker(.chatgpt); #expect(sizes() == [0, 1, 0])
        stage.pickWaker(.grok); #expect(sizes() == [0, 0, 0], "nothing to click there")
    }

    @Test func withoutMovementNothingFlies() {
        let stage = Stage()
        stage.still = true
        stage.show(wakers(on: []))
        #expect(stage.waker(2).y == WakerCards.y)
        settled(stage, 6)
        #expect(!stage.isAwake)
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
