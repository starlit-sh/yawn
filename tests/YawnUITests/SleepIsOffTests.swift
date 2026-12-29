import AppKit
import Testing
import YawnCore
@testable import YawnUI

/// Something other than Yawn turned sleep off on this Mac.
@MainActor struct SleepIsOffTests {
    static func off(_ status: YawnStatus = .init(), _ steps: [SetupStep: StepState] = [:], known: Bool = false, trouble: SleepTrouble? = nil,
                    oldHelper: Bool = false) -> FakeController {
        let done = Dictionary(uniqueKeysWithValues: SetupStep.usual.map { ($0, StepState.done) })
        let fake = FakeController(status: status, steps: done.merging(oldHelper ? [.keepAwake: .waiting] : [:]) { $1 }.merging(steps) { $1 })
        fake.helperIsOutdated = oldHelper
        fake.sleepIsOffElsewhere = true
        fake.knowsSleepIsOff = known
        fake.sleepTrouble = trouble
        return fake
    }
    private func card(_ fake: FakeController, turnSleepOn: @escaping () -> Void = {}) -> MenuCard {
        MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}, turnSleepOn: turnSleepOn)
    }
    private let choices = ["Turn sleep back on", "Leave it", "Settings", "Quit Yawn"]
    private let short = "Sleep is turned off on this Mac, so it stays awake."

    @Test func asksUntilTheUserHasSaidSo() throws {
        let fake = Self.off()
        #expect(card(fake).words == .init(title: "Sleep is turned off on this Mac", text: "It stays awake with the lid closed."))
        #expect(card(fake).face == .sleep, "the icon stays as it is")
        #expect(card(fake).choices.map(\.title) == choices)
        try #require(card(fake).later).press()
        #expect(fake.knowsSleepIsOff && fake.sleepTurnedOn == 0)
        #expect(card(fake).words == .init(title: "No agents are working", text: short))
        #expect(card(fake).choices.map(\.title) == ["Turn sleep back on", "Settings", "Quit Yawn"] && card(fake).main == nil)
        fake.sleepIsOffElsewhere = false
        #expect(card(fake).words.text == "Your Mac goes to sleep when you close the lid.")
        #expect(card(fake).choices.map(\.title) == ["Settings", "Quit Yawn"])
    }

    /// The menu around it knows whether macOS has to ask for the password first.
    @Test(arguments: [true, false]) func theButtonIsTheSameInBothPlaces(known: Bool) throws {
        var pressed = 0
        let card = card(Self.off(known: known)) { pressed += 1 }
        try #require(card.choices.first).press()
        #expect(pressed == 1)
    }

    @Test(arguments: [(SleepTrouble.offAgain, "Another app turned it off again."), (.failed, "Yawn couldn’t turn it back on.")])
    func saysWhyItIsStillOff(trouble: SleepTrouble, text: String) {
        for known in [false, true] {
            let fake = Self.off(known: known, trouble: trouble)
            #expect(card(fake).words == .init(title: "Sleep is turned off on this Mac", text: text) && card(fake).choices.map(\.title) == choices)
            card(fake).later?.press()
            #expect(card(fake).words.text == short, "and then it's the user's choice")
        }
    }

    /// Without any helper, or with an old one, the same button asks for the password.
    @Test func asksAlsoWithoutAWorkingHelper() {
        #expect(card(Self.off(.init(), [.keepAwake: .waiting])).choices.map(\.title) == choices)
        #expect(card(Self.off(oldHelper: true)).choices.map(\.title) == choices)
        let known = card(Self.off(known: true, oldHelper: true))
        #expect(known.words.text == "\(short) Yawn’s helper needs an update." && known.choices.map(\.title) == ["Enter password", "Settings", "Quit Yawn"])
        #expect(card(Self.off(.init(), [.keepAwake: .failed("No.")], oldHelper: true)).words.text == "No.")
    }

    @Test func otherThingsToDoStayInReach() {
        #expect(card(Self.off(.init(), [.codex: .waiting], known: true)).choices.map(\.title) == ["Finish setup", "Settings", "Quit Yawn"])
        #expect(card(Self.off(.init(decision: .allowSleep(.turnedOff)), known: true)).choices.map(\.title) == ["Turn it on", "Settings", "Quit Yawn"])
        #expect(card(Self.off(.init(decision: .allowSleep(.turnedOff)), [.codex: .waiting], known: true)).choices.map(\.title) == ["Turn it on", "Finish setup", "Settings", "Quit Yawn"])
    }

    @Test func neverPromisesSleep() {
        let ask = AgentQuestion(session: "a", agent: .claude, asked: 1)
        for reason in [SleepReason.agentsDone, .batteryFloor, .heat, .turnedOff, .yawnFailed, .choseSleep] {
            for (known, oldHelper) in [(false, false), (true, false), (false, true), (true, true)] {
                for questions in [[], [ask]] {
                    for steps in [[:], [SetupStep.codex: StepState.waiting]] {
                        var status = YawnStatus(decision: .allowSleep(reason), mac: .init(onBattery: true, batteryPercent: 9), lastSleep: .heat)
                        status.questions = questions
                        let card = card(Self.off(status, steps, known: known, oldHelper: oldHelper))
                        #expect(!card.words.text.contains("goes to sleep") && card.words.text.contains("stays awake"), "\(card.words)")
                        // 32 around the words of the one, 8 between them, and 8 around the other.
                        let row = [card.main, card.later].compactMap { $0 }.map { ($0.title as NSString).size(withAttributes: [.font: NSFont.fat(14, 800)]).width + 24 }
                        #expect(MenuCard.side + row.reduce(0, +) < card.width - card.reach - card.pillow * 0.36, "\(card.choices.map(\.title)) reach the pillow")
                        #expect(card.height < PopUpStage.size.height - 35, "\(card.height) \(card.words) \(card.choices.map(\.title))")
                    }
                }
            }
        }
    }

    /// Then it isn't what matters, or not what is going on.
    @Test func otherThingsComeFirst() {
        let holding = YawnStatus(decision: .hold(.agentsWorking), workingAgents: [.claude]), trouble = YawnStatus(problem: "Something new.")
        for (status, steps) in [(holding, [:]), (trouble, [:]), (.init(), [SetupStep.keepAwake: StepState.failed("")])] {
            let usual = Self.off(status, steps)
            usual.sleepIsOffElsewhere = false
            #expect(card(Self.off(status, steps)) == card(usual))
        }
    }
}

/// The same in setup, right after the password.
@MainActor struct SleepInSetupTests {
    private func setup(_ steps: [SetupStep: StepState] = [:], only: [AgentKind]? = nil) -> (FakeController, SetupFlow) {
        let fake = FakeController(steps: steps)
        fake.delay = .milliseconds(1)
        fake.opensClaude = true
        fake.sleepIsOffElsewhere = true
        return (fake, SetupFlow(controller: fake, pace: SetupFlowTests().quick, only: only))
    }
    private func wait(_ what: Comment, until done: () -> Bool) async throws { try await SetupFlowTests().wait(what, until: done) }

    @Test(arguments: [true, false]) func comesAfterThePasswordAndGoesOn(turnsItOn: Bool) async throws {
        let (fake, flow) = setup()
        flow.start()
        #expect(flow.page == .password && flow.pages == [.password, .sleep, .agents, .phone])
        flow.enterPassword()
        try await wait("the page") { flow.page == .sleep }
        try await Task.sleep(for: .milliseconds(30))
        #expect(flow.page == .sleep && fake.sleepTurnedOn == 0 && flow.stars == [.password], "it waits for an answer")
        if turnsItOn { flow.turnSleepBackOn(); flow.turnSleepBackOn() } else { flow.leaveSleepOff() }
        try await wait("goes on") { flow.page != .sleep }
        #expect(flow.pages.count == 4, "the stars stay where they are")
        try await wait("finishes") { flow.page == .finish }
        #expect(fake.sleepTurnedOn == (turnsItOn ? 1 : 0) && fake.knowsSleepIsOff == !turnsItOn && fake.sleepIsOffElsewhere == !turnsItOn)
        #expect(flow.stars == (turnsItOn ? [.password, .sleep, .agents, .phone] : [.password, .agents, .phone]))
        #expect(fake.ran.count == 4, "no page came twice")
    }

    @Test func nobodyElseSeesIt() async throws {
        for (off, known) in [(false, false), (true, true)] {
            let (fake, flow) = setup()
            fake.sleepIsOffElsewhere = off
            fake.knowsSleepIsOff = known
            flow.start()
            #expect(flow.pages == [.password, .agents, .phone])
            flow.enterPassword()
            var pages: Set<SetupFlow.Page> = []
            try await wait("finishes") { pages.insert(flow.page); return flow.page == .finish }
            #expect(!pages.contains(.sleep) && flow.pages == [.password, .agents, .phone])
        }
    }

    /// The button needs the helper. The menu still offers it.
    @Test func notWithoutThePasswordAndNotWhenOnlyAnAgentIsConnectedAgain() async throws {
        let (_, flow) = setup()
        flow.start()
        flow.skip()
        #expect(flow.page == .agents)
        let (_, again) = setup([.keepAwake: .done, .codex: .done, .phone: .done], only: [.claude])
        again.start()
        #expect(again.page == .agents && !again.pages.contains(.sleep))
        try await wait("finishes") { again.page == .finish }
    }

    @Test(arguments: [SleepTrouble.offAgain, .failed]) func saysWhyItIsStillOff(trouble: SleepTrouble) async throws {
        let (fake, flow) = setup([.keepAwake: .done])
        var said: [String] = []
        flow.announce = { said.append($0) }
        fake.sleepEnds = trouble
        flow.start()
        #expect(flow.page == .sleep, "nothing else is missing before it")
        for times in 1...2 {
            flow.turnSleepBackOn()
            try await wait("says so") { said.count == times }
        }
        let text = MenuWords.sleepIsOff(trouble).text
        #expect(said == [text, text] && flow.page == .sleep)
        #expect(Accessible.elements(SetupView(flow: flow, settled: true) {}).map(\.label).filter { !$0.isEmpty }
            == ["Step 2 of 4", "Sleep is turned off on this Mac", text, "Turn sleep back on", "Leave it"])
        flow.leaveSleepOff()
        #expect(flow.page == .agents && fake.knowsSleepIsOff)
        flow.close()
    }

    /// The page is already gone by then, so it comes once more, and setup goes on where it was.
    @Test func comesBackIfAnotherAppTurnsItOffAgain() async throws {
        let (fake, flow) = setup([.keepAwake: .done])
        fake.results = [.codex: [.needsYou("Approve it.")], .phone: [.needsYou("")]]
        flow.start()
        flow.turnSleepBackOn()
        try await wait("goes on") { flow.page == .agents }
        #expect(flow.stars.contains(.sleep))
        fake.sleepIsOffElsewhere = true
        fake.sleepTrouble = .offAgain
        flow.skip()
        #expect(flow.page == .sleep)
        #expect(!flow.stars.contains(.sleep))
        flow.leaveSleepOff()
        #expect(flow.page == .phone, "the agents were skipped, and stay skipped")
        flow.skip()
        #expect(flow.page == .finish)
    }

    /// The menu does the same, and setup may be open behind it.
    @Test func goesOnIfItWasDoneInTheMenu() async throws {
        let (fake, flow) = setup([.keepAwake: .done])
        fake.results = [.claude: [.needsYou("")]]       // or the next page is over before the test looks
        flow.start()
        fake.sleepIsOffElsewhere = false
        try await wait("goes on") { flow.page == .agents }
        flow.close()
    }

    /// Someone who didn't want to enter it at first, and did on the last page.
    @Test func comesAlsoAfterALatePassword() async throws {
        let (fake, flow) = setup()
        fake.results = [.phone: [.needsYou("")]]
        flow.start()
        flow.skip()
        try await wait("the end") { flow.page == .finish }
        #expect(flow.ending == .notAllowed)
        flow.enterPassword()
        try await wait("the page") { flow.page == .sleep }
        flow.turnSleepBackOn()
        try await wait("the iPhone is next") { flow.page == .phone }
        #expect(!fake.sleepIsOffElsewhere)
        flow.close()
    }
}
