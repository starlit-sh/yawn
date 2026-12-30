import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The end of setup. It must never claim more than is true.
@MainActor struct LastPageTests {
    private let quick = SetupFlow.Pace(lookAway: .zero, look: .zero, done: .milliseconds(1), search: .milliseconds(5))

    /// Everything is done, except `steps`. Codex is on this Mac too unless it says otherwise.
    private func fake(_ steps: [SetupStep: StepState] = [:]) -> FakeController {
        let done = Dictionary(uniqueKeysWithValues: SetupStep.usual.map { ($0, StepState.done) })
        let fake = FakeController(steps: done.merging(steps) { $1 })
        fake.delay = .milliseconds(1)
        return fake
    }

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done(), what)
    }

    /// What VoiceOver reads, in its order.
    private func read(_ fake: FakeController, scale: Double = 1) -> [String] {
        Accessible.elements(SetupView(flow: SetupFlow(controller: fake, page: .finish), settled: true) {}.environment(\.textScale, scale))
            .map(\.label).filter { !$0.isEmpty }
    }

    private static let title = "Yawn is ready", menuBar = "Yawn is in your menu bar", tap = "Your Mac wakes up when you tap Wake Mac on your iPhone", starts = "To start work from your iPhone, "
    private static func awake(_ who: String) -> String { "Your closed Mac stays awake while \(who) is working" }
    private static let notConnected = "Yawn isn’t connected to Claude Code or Codex yet"
    private static let sleeps = "Your Mac will sleep when you close the lid, even if an agent is working."
    private static let mightSleep = "Your Mac might sleep when you close the lid, even if an agent is working."

    @Test func namesOnlyConnectedAgents() {
        let both = [Self.title, Self.awake("Claude Code or Codex"), "\(Self.starts)turn on Remote Control in both", "Open Claude", "Open ChatGPT", Self.tap, "Done"]
        #expect(read(fake()) == both && read(fake(), scale: 1.3) == both)
        #expect(read(fake([.codex: .notNeeded]))[1] == Self.awake("Claude Code"))
        #expect(read(fake([.claude: .notNeeded]))[1] == Self.awake("Codex"))
        for state in [StepState.waiting, .needsYou("Allow Yawn."), .failed("No."), .working] {
            #expect(read(fake([.codex: state]))[1] == Self.awake("Claude Code"), "Codex is there but doesn't tell Yawn anything")
        }
        let off = fake()
        off.settings.enabled = false
        #expect(read(off)[1] == "Staying awake while agents work is off")
    }

    @Test func saysOnlyWhatTheIPhoneCanDo() {
        func phone(_ fake: FakeController) -> [String] { Array(read(fake).dropFirst(2).dropLast(2)) }
        let not = ["Your iPhone can’t wake it yet", "Set up your iPhone"]
        #expect(phone(fake([.phone: .notNeeded])).isEmpty)
        for state in [StepState.waiting, .working, .needsYou(""), .failed("No.")] { #expect(phone(fake([.phone: state])) == not) }
        let taken = fake(), off = fake(), trouble = fake()
        taken.phoneIsTaken = true
        off.settings.wakesFromPhone = false
        trouble.phoneTrouble = .network
        #expect(phone(taken) == not && phone(off) == not)
        let awakeIsOff = fake()
        awakeIsOff.settings.enabled = false
        #expect(phone(awakeIsOff) == ["\(Self.starts)turn on Remote Control in both", "Open Claude", "Open ChatGPT"])
        awakeIsOff.phoneTrouble = .network
        #expect(phone(awakeIsOff) == ["Your iPhone can’t wake your Mac right now"])
        awakeIsOff.phoneIsTaken = true
        #expect(phone(awakeIsOff) == ["Your iPhone can’t wake your Mac yet", "Set up your iPhone"])
        #expect(phone(trouble) == ["Your iPhone can’t wake it right now"], "setting it up again wouldn't help")
        trouble.phoneTrouble = .vpnOrCable
        #expect(phone(trouble) == ["Your iPhone can’t wake it over a VPN or network cable"])
        trouble.phoneTrouble = .noKey
        #expect(phone(trouble) == ["Your iPhone might not wake it", "Set up your iPhone"])
        trouble.settings.enabled = false
        #expect(phone(trouble) == ["Your iPhone might not wake your Mac", "Set up your iPhone"])
    }

    /// Only if it is true now. Where the line about the iPhone already says it, nothing says it again.
    @Test func saysWhatWakesTheMac() {
        func lines(_ change: (FakeController) -> Void = { _ in }, _ steps: [SetupStep: StepState] = [:]) -> [String] {
            let fake = fake(steps)
            change(fake)
            return read(fake).dropLast()
        }
        #expect(lines().last == Self.tap && lines({ $0.settings.enabled = false }).last == Self.tap)
        for trouble in [PhoneTrouble.network, .noKey, .vpnOrCable] { #expect(lines { $0.phoneTrouble = trouble }.last == Self.menuBar) }
        #expect(lines({ $0.phoneIsTaken = true }).last == Self.menuBar && lines({ $0.settings.wakesFromPhone = false }).last == Self.menuBar)
        #expect(lines({ _ in }, [.phone: .waiting]).last == Self.menuBar && lines({ _ in }, [.phone: .notNeeded]).last == Self.menuBar)
        #expect(lines({ _ in }, [.claude: .notNeeded, .codex: .notNeeded, .grok: .done]) == [Self.title, Self.awake("Grok Build"), Self.tap, Self.menuBar])
    }

    /// Only an iPhone that has just woken the Mac by opening an app does that for sure. Tapping Wake Mac always works. An agent
    /// that isn't connected isn't named.
    @Test(arguments: [false, true], [([:], "Claude or ChatGPT"), ([.claude: .notNeeded], "ChatGPT"), ([.claude: .waiting], "ChatGPT"), ([.codex: .failed("No.")], "Claude"),
                                     ([.claude: .notNeeded, .codex: .notNeeded, .grok: .done], "Grok Build")] as [([SetupStep: StepState], String)])
    func namesTheAppOnlyIfItWakesTheMac(usesCode: Bool, agents: ([SetupStep: StepState], String)) async throws {
        let fake = fake(agents.0)
        fake.phoneShowsList = !usesCode
        let flow = SetupFlow(controller: fake, pace: quick, page: .phone)
        flow.showForPicture(part: .automate, usesCode: usesCode, showsList: !usesCode)
        #expect(flow.wakes?.replacing("\n", with: " ") == Self.tap)
        fake.lastPhoneAutomation = Date()
        try await wait("the automation came") { flow.page == .finish }
        let line = usesCode ? Self.tap : "Your Mac wakes up when you open \(agents.1) on your iPhone"
        for scale in [1, 1.1, 1.15, 1.2, 1.3] {
            let page = SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale)
            #expect(Accessible.elements(page).filter { $0.label == line }.count == 1)
            #expect(touching(page, scale) == nil)
        }
        flow.close()
    }

    /// What the iPhone needs before it can start an agent, and only for the agents that Yawn is connected to.
    @Test(arguments: [1, 1.3]) func saysHowTheIPhoneStartsAnAgent(scale: Double) {
        func line(_ steps: [SetupStep: StepState], inTerminal: [AgentKind] = []) -> [String] {
            let fake = fake(steps)
            (fake.claudeIsInTerminal, fake.codexIsInTerminal) = (inTerminal.contains(.claude), inTerminal.contains(.codex))
            return read(fake, scale: scale).dropFirst(2).dropLast(2).map { $0.replacing(Self.starts, with: "") }
        }
        let claude = ["turn on Remote Control in Claude", "Open Claude"], codex = ["turn on Remote Control in ChatGPT", "Open ChatGPT"]
        #expect(line([.codex: .notNeeded]) == claude && line([.claude: .notNeeded]) == codex)
        #expect(line([.codex: .needsYou("")]) == claude && line([.claude: .waiting]) == codex, "Yawn doesn't hear from the other one")
        #expect(line([:], inTerminal: [.codex]) == claude && line([:], inTerminal: [.claude]) == codex, "one with an app is enough")
        #expect(line([.codex: .notNeeded], inTerminal: [.claude]) == ["run claude remote-control in your project"])
        #expect(line([.claude: .notNeeded], inTerminal: [.codex]) == ["get the ChatGPT app for Mac", "Get ChatGPT"])
        #expect(line([:], inTerminal: [.claude, .codex]) == ["run claude remote-control in your project"])
    }

    /// Before the iPhone can wake the Mac, there is nothing to start.
    @Test func anIPhoneThatCannotWakeComesFirst() {
        let taken = fake(), off = fake(), trouble = fake(), noKey = fake()
        taken.phoneIsTaken = true
        off.settings.wakesFromPhone = false
        (trouble.phoneTrouble, noKey.phoneTrouble) = (.network, .noKey)
        for fake in [taken, off, trouble, noKey, fake([.phone: .waiting]), fake([.phone: .needsYou("")]), fake([.phone: .failed("No.")]), fake([.phone: .notNeeded])] {
            #expect(!read(fake).contains { $0.contains("Remote Control") || $0.hasPrefix("Open") || $0.hasPrefix("Get") })
        }
        #expect(read(noKey).contains("Set up your iPhone"))
    }

    /// The settings open beside a small window that says what to look for. Yawn never hears that it is done.
    @Test func theButtonsOpenTheSettings() async throws {
        let fake = fake()
        var pace = quick
        pace.reopen = .milliseconds(60)
        let flow = SetupFlow(controller: fake, pace: pace, page: .finish)
        func small() -> [String] { Accessible.elements(SmallSetup(flow: flow, settled: true)).map(\.label).filter { !$0.isEmpty } }
        #expect(Accessible.press("Open ChatGPT", in: SetupView(flow: flow, settled: true) {}))
        #expect(fake.openedRemoteControl == [.codex] && flow.sentTo == .remoteControl(.codex))
        #expect(small() == ["Turn on Remote Control", RemoteStart.setting(.codex).sentence, "Back"])
        // Signed out or older, the app shows something else.
        try await wait("can open it again") { flow.isSlow }
        #expect(small() == ["Turn on Remote Control", RemoteStart.setting(.codex).sentence, PhoneWords.openAgain, "Back"])
        #expect(Accessible.press(PhoneWords.openAgain, in: SmallSetup(flow: flow, settled: true)))
        #expect(fake.openedRemoteControl == [.codex, .codex] && !flow.isSlow && flow.page == .finish)
        #expect(Accessible.press("Back", in: SmallSetup(flow: flow, settled: true)))
        #expect(flow.sentTo == nil && flow.page == .finish && flow.ending == .ready)
        try await Task.sleep(for: .milliseconds(120))
        #expect(!flow.isSlow, "the clock stops")
        #expect(Accessible.press("Open Claude", in: SetupView(flow: flow, settled: true) {}))
        #expect(fake.openedRemoteControl.last == .claude && small().contains(RemoteStart.setting(.claude).sentence))
        flow.close()
        #expect(flow.sentTo == nil && fake.ran.isEmpty)
    }

    /// Nothing leads further than to the page, so people look for these names there.
    @Test func theSmallWindowNamesTheSettingWordForWord() {
        #expect(RemoteStart.setting(.claude).sentence == "Find “Use Remote Control from your phone and other devices”. Choose “Continue and start new sessions”.")
        #expect(RemoteStart.setting(.codex).sentence == "Find “Devices that can control this Mac”. Click “Set up” or “Add”.")
    }

    @Test func withoutAnAgentItSaysSo() {
        let none: [SetupStep: StepState] = [.claude: .notNeeded, .codex: .needsYou("Allow Yawn.")]
        #expect(read(fake(none.merging([.phone: .notNeeded]) { $1 })) == ["Yawn isn’t connected to Codex yet", Self.mightSleep, "Go back", "Done"])
        #expect(read(fake(none.merging([.phone: .waiting]) { $1 }))[1] == Self.mightSleep)
        #expect(read(fake(none))[1] == "Your iPhone can wake your Mac, but it might not stay awake for an agent.")
        let trouble = fake(none)
        trouble.phoneTrouble = .helper
        #expect(read(trouble)[1] == Self.mightSleep)
        let neither = read(fake(none.merging([.keepAwake: .waiting, .phone: .waiting]) { $1 }))
        #expect(neither == ["Yawn can’t keep your Mac awake yet", Self.sleeps, "Enter password", "Done"], "the password comes first")
        #expect(read(fake([.keepAwake: .failed(Shots.wrongPlace)])) == ["Yawn can’t keep your Mac awake yet", Shots.wrongPlace, "Done"], "the password doesn't help")
    }

    /// The page before this one has just said that it can.
    @Test func doesNotForgetAnAgentInTheCloud() {
        let none: [SetupStep: StepState] = [.claude: .notNeeded, .codex: .notNeeded, .phone: .waiting]
        func said(_ steps: [SetupStep: StepState], _ agents: [WakePlatform]) -> [String] {
            let fake = fake(none.merging(steps) { $1 })
            fake.wakeAgents = agents.map { WakeAgent(id: $0.rawValue, platform: $0, added: Date()) }
            return Array(read(fake).prefix(2))
        }
        #expect(said([:], [.claude]) == ["Yawn isn’t connected to an agent on this Mac yet", "Duet can wake your Mac, but it might not stay awake for an agent."])
        #expect(said([.codex: .waiting], [.claude, .grok]) == ["Yawn isn’t connected to Codex yet", "Duet and Grok Bot can wake your Mac, but it might not stay awake for an agent."])
        #expect(said([:], []) == ["Yawn isn’t connected to an agent yet", Self.mightSleep])
        let trouble = fake(none)
        (trouble.wakeAgents, trouble.agentTrouble) = ([WakeAgent(id: "a", platform: .claude, added: Date())], .helper)
        #expect(read(trouble)[1] == Self.mightSleep)
        let all = fake(none)
        all.wakeAgents = WakePlatform.allCases.map { WakeAgent(id: $0.rawValue, platform: $0, added: Date()) }
        let page = SetupView(flow: SetupFlow(controller: all, page: .finish), settled: true) {}.environment(\.textScale, 1.3)
        #expect(Accessible.elements(page).filter { !$0.label.isEmpty }.allSatisfy { $0.frame.maxX < 372 && $0.frame.maxY < 440 })
    }

    @Test func namesOnlyTheAgentThatIsThere() {
        func title(_ steps: [SetupStep: StepState]) -> String { read(fake(steps))[0] }
        func picture(_ steps: [SetupStep: StepState]) -> SetupPicture { SetupView(flow: SetupFlow(controller: fake(steps), page: .finish), settled: true) {}.picture }
        #expect(picture([.claude: .notNeeded, .codex: .needsYou("")]) == .agents(claude: nil, codex: false) && picture([.claude: .waiting, .codex: .notNeeded]) == .agents(claude: false, codex: nil))
        #expect(picture([.claude: .waiting, .codex: .waiting]) == .agents(claude: false, codex: false) && picture([.claude: .notNeeded, .codex: .notNeeded]) == .notConnected)
        #expect(title([.claude: .notNeeded, .codex: .needsYou("")]) == "Yawn isn’t connected to Codex yet")
        #expect(title([.claude: .waiting, .codex: .notNeeded]) == "Yawn isn’t connected to Claude Code yet")
        #expect(title([.claude: .waiting, .codex: .waiting]) == Self.notConnected && title([.claude: .notNeeded, .codex: .notNeeded]) == "Yawn isn’t connected to an agent yet")
        #expect(title([.claude: .notNeeded, .codex: .notNeeded, .antigravity: .waiting]) == "Yawn isn’t connected to Antigravity yet")
    }

    /// Someone skipped both the password and the agents, and does both after all.
    @Test func fromNeitherToReady() async throws {
        let fake = fake([.keepAwake: .waiting, .claude: .waiting, .codex: .notNeeded, .phone: .waiting])
        fake.results = [.claude: [.failed("No."), .done], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        flow.skip()
        #expect(flow.page == .agents)
        try await wait("fails") { flow.problem == "No." }
        flow.skip()
        #expect(flow.page == .finish && flow.ending == .notAllowed)
        flow.enterPassword()
        try await wait("the iPhone needed the password") { flow.page == .phone && fake.ran.last == .phone }
        flow.skip()
        #expect(flow.page == .finish && flow.ending == .notConnected)
        flow.connectAgents()
        #expect(flow.page == .agents)
        try await wait("comes back") { flow.page == .finish }
        #expect(flow.ending == .ready && flow.connected == [.claude] && flow.phone == .notYet)
        #expect(fake.ran.filter { $0 == .phone }.count == 1, "a skipped iPhone isn't asked about again")
    }

    /// The password was just given, and the page about it comes in a moment. Until then the old words stay.
    @Test func neverFlashesUpAfterThePassword() {
        let flow = SetupFlow(controller: fake(), page: .finish)
        flow.showForPicture(looksAway: true)
        #expect(flow.ending == .notAllowed)
        flow.showForPicture()
        #expect(flow.ending == .ready)
    }

    /// Yawn was updated, and the old helper goes on until the new one is there.
    @Test func anOldHelperStillWorks() async throws {
        let fake = fake([.keepAwake: .waiting, .phone: .notNeeded]), update = "Yawn’s helper needs an update"
        fake.helperIsOutdated = true
        let old = [update, "Until then, the old one keeps your Mac awake while an agent is working.", "Enter password", "Done"]
        #expect(read(fake) == old)
        fake.results[.keepAwake] = [.needsYou(""), .done]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        #expect(flow.page == .password && flow.isUpdate)
        flow.enterPassword()        // and Cancel
        try await wait("skips") { flow.page == .finish }
        #expect(flow.isUpdate && flow.ending == .notAllowed && read(fake) == old)
        flow.enterPassword()
        fake.helperIsOutdated = false
        #expect(flow.isUpdate, "the words stay while Yawn looks away")
        try await wait("is allowed") { flow.ending == .ready }
        #expect(flow.isUpdate, "nor do they change once it is done")
    }

    @Test func goingBackAndSkippingAgainEndsHere() async throws {
        let fake = fake([.claude: .notNeeded, .codex: .waiting])
        fake.results[.codex] = [.needsYou("Allow Yawn.")]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("asks") { flow.request != nil }
        flow.skip()
        #expect(flow.ending == .notConnected)
        flow.connectAgents()
        flow.connectAgents()        // a double click
        try await wait("asks again") { flow.page == .agents && flow.request != nil }
        flow.skip()
        #expect(flow.page == .finish && flow.ending == .notConnected)
        fake.steps[.codex] = .done      // approved a little later
        #expect(flow.ending == .ready)
    }

    @Test func theIPhoneCanBeSetUpFromHere() async throws {
        let fake = fake([.phone: .waiting])
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("reaches the iPhone") { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
        flow.skip()
        #expect(flow.page == .finish && flow.phone == .notYet)
        flow.setUpPhone()
        #expect(flow.page == .phone && flow.phonePart == .add)
        flow.skip()
        #expect(flow.page == .finish && flow.phone == .notYet, "it can be left again")
        flow.setUpPhone()
        try await wait("waits for the press") { fake.ran.count == 2 && fake.steps[.phone] == .needsYou("") }
        fake.steps[.phone] = .done
        try await wait("the automation") { flow.phonePart == .automate }
        flow.skip()
        #expect(flow.page == .finish)
        #expect(flow.phone == .works && flow.stars.contains(.phone))
        #expect(fake.newKeys.isEmpty && fake.phoneStepsClosed == 0)
    }

    /// It was set up once, but its last try failed.
    @Test func aFailedIPhoneCountsAsNotSetUp() async throws {
        let fake = fake([.phone: .waiting])
        fake.results[.phone] = [.failed("No.")]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("fails") { flow.problem == "No." }
        flow.skip()
        #expect(flow.phone == .notYet && read(fake)[2] == "Your iPhone can’t wake it yet")
    }

    /// The step was done before, so only a new press may end it. Otherwise Yawn would say at once that the iPhone reached the Mac.
    @Test(arguments: [true, false]) func aSwitchedOffIPhoneNeedsANewPress(closes: Bool) async throws {
        let fake = fake()
        fake.settings.wakesFromPhone = false
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        #expect(flow.page == .finish && flow.phone == .notYet)
        flow.setUpPhone()
        try await wait("waits") { fake.steps[.phone] == .needsYou("") }
        #expect(flow.page == .phone && !flow.movesOn && fake.newKeys == [false])
        if closes { flow.close() } else {
            fake.settings.wakesFromPhone = true
            fake.steps[.phone] = .done
            try await wait("the automation") { flow.phonePart == .automate }
            fake.lastPhoneAutomation = Date()
            try await wait("comes back") { flow.page == .finish }
            #expect(flow.phone == .works)
            flow.close()
        }
        #expect(fake.phoneStepsClosed == 1)
    }

    @Test func theEndShowsWhereYawnIs() {
        for ending in [SetupFlow.Ending.ready, .notConnected] {
            #expect(YawnWindows.goodbye(ending, still: false) == .flight && YawnWindows.goodbye(ending, still: true) == .menu)
        }
        #expect(YawnWindows.goodbye(.notAllowed, still: false) == .close && YawnWindows.goodbye(.notAllowed, still: true) == .close)
    }

    /// The menu opens more than two seconds after Done. By then someone may be typing in another app.
    @Test func theLastMenuLeavesTheKeyboardWhereItIs() {
        #expect(!YawnPopUp.takesKeyboard(byItself: true, yawnIsActive: false, voiceOver: false))
        #expect(YawnPopUp.takesKeyboard(byItself: true, yawnIsActive: true, voiceOver: false), "nobody else has it")
        #expect(YawnPopUp.takesKeyboard(byItself: true, yawnIsActive: false, voiceOver: true))
        #expect(YawnPopUp.takesKeyboard(byItself: false, yawnIsActive: false, voiceOver: false), "someone clicked the icon")
    }

    /// Return presses the black button, and the other one is there for Tab.
    @Test func theKeyboardWorks() throws {
        var closed = 0
        func press(_ flow: SetupFlow) throws {
            let host = NSHostingView(rootView: SetupView(flow: flow, settled: true) { closed += 1 })
            let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            Shots.settle()
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = window.performKeyEquivalent(with: key)
            Shots.settle()
        }
        try press(SetupFlow(controller: fake([.phone: .waiting]), page: .finish))
        #expect(closed == 1)
        let ready = fake()
        try press(SetupFlow(controller: ready, page: .finish))
        #expect(closed == 2 && ready.openedRemoteControl.isEmpty)
        closed = 1
        let flow = SetupFlow(controller: fake([.claude: .waiting, .codex: .notNeeded]), page: .finish)
        try press(flow)
        #expect(closed == 1 && flow.page == .agents)
        flow.close()
    }

    // MARK: - The picture

    private static let looks = [SetupPicture.ready(phone: true), .ready(phone: true, startsWork: false), .ready(phone: false), .ready(phone: nil)]

    /// Whatever was there before, everything is in its place in the end, and nothing is left over.
    @Test func thePillowComesUpFromBelow() {
        for before in [SetupPicture.phoneDone, .phone, .allowed, .notAllowed, .notConnected, .agents(claude: true, codex: true)] {
            for ready in Self.looks {
                let stage = Stage()
                stage.show(before, atOnce: true)
                for _ in 0..<30 { stage.advance(by: 1 / 60) }
                stage.show(ready)
                var lowest = 0.0, last = stage.pillow.y, wasOut = false
                for _ in 0..<240 {
                    let size = stage.pillow.size
                    stage.advance(by: 1 / 60)
                    let now = stage.pillow
                    if now.size != size || now.y < last - 40 { #expect(min(now.y - now.size * 0.42, last - size * 0.42) > 500, "it only jumps where nobody sees it") }
                    if now.y - now.size * 0.42 > 500 { wasOut = true }
                    lowest = max(lowest, now.y); last = now.y
                }
                let end = Stage.pillow(in: ready, textScale: 1)
                #expect(wasOut && abs(stage.pillow.x - end.x) < 0.5 && abs(stage.pillow.y - end.y) < 0.5 && abs(stage.pillow.size - end.size) < 0.5)
                #expect(stage.wayLeft < 0.5)
                stage.show(.phone)
                for _ in 0..<240 { stage.advance(by: 1 / 60) }
                #expect(stage.wayLeft < 0.5)
            }
        }
    }

    /// The iPhone may start or stop working while the page is there.
    @Test func newsAboutTheIPhoneMovesNothing() {
        let stage = Stage()
        stage.show(.ready(phone: false), atOnce: true)
        let before = stage.pillow
        stage.show(.ready(phone: true))
        for _ in 0..<60 { stage.advance(by: 1 / 60); #expect(abs(stage.pillow.y - before.y) < 0.01 && stage.pillow.size == before.size) }
    }

    /// Nothing touches the pillow or its star, not even large words.
    @Test(arguments: [1, 1.1, 1.15, 1.2, 1.3]) func theLinesStayClearOfThePillow(scale: Double) throws {
        let terminal = fake([.codex: .notNeeded]), noApp = fake([.claude: .notNeeded]), off = fake()
        terminal.claudeIsInTerminal = true
        noApp.codexIsInTerminal = true
        off.settings.enabled = false
        let newer = fake([.claude: .notNeeded, .codex: .notNeeded, .grok: .done, .antigravity: .done])
        for fake in [fake(), fake([.phone: .waiting]), fake([.phone: .notNeeded]), fake([.codex: .notNeeded]), fake([.claude: .notNeeded]), terminal, noApp, off, newer] {
            #expect(touching(SetupView(flow: SetupFlow(controller: fake, page: .finish), settled: true) {}.environment(\.textScale, scale), scale) == nil)
        }
    }

    /// The first words on the last page that touch the pillow or leave the window.
    private func touching(_ page: some View, _ scale: Double) -> String? {
        let elements = Accessible.elements(page).filter { !$0.label.isEmpty }
        #expect(elements.count >= 4)
        let pillow = Stage.pillow(in: .ready(phone: nil), textScale: scale), unit = pillow.size / Shapes.box
        let outline = CGAffineTransform(translationX: pillow.x, y: pillow.y + (433 - 256) * unit).rotated(by: pillow.tilt * .pi / 180)
            .scaledBy(x: unit, y: unit).translatedBy(x: -256, y: -433)
        let star = Shapes.star.applying(.init(translationX: Shapes.starPlace.x, y: Shapes.starPlace.y))
        var shape = Path()
        for path in [Shapes.pillow, star] { shape.addPath(path); shape.addPath(path.strokedPath(.init(lineWidth: 36, lineJoin: .round))) }
        let drawn = shape.applying(outline)
        return elements.first { element in
            let room = element.frame.insetBy(dx: -8, dy: -4)
            return !CGRect(origin: .zero, size: SetupView.size).contains(room) || stride(from: room.minX, through: room.maxX, by: 3).contains { x in
                stride(from: room.minY, through: room.maxY, by: 3).contains { drawn.contains(.init(x: x, y: $0)) }
            }
        }?.label
    }

    /// Each picture is in the middle of its line.
    @Test(arguments: [1, 1.3]) func thePicturesStandInFrontOfTheirLines(scale: Double) {
        for phone in [StepState.done, .notNeeded] {
            let fake = fake([.phone: phone])
            let flow = SetupFlow(controller: fake, page: .finish)
            let lines = Accessible.elements(SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale)).filter { $0.label.hasPrefix("You") || $0.label.hasPrefix("To start") || $0.label == Self.menuBar }
            let middles = LastPage.middles(LastPage.rows(phoneWakes: phone == .done ? true : nil), scale)
            #expect(lines.count == middles.count)
            for (line, middle) in zip(lines, middles) { #expect(abs(line.frame.midY - middle) < 1.5, "\(line.label)") }
        }
    }

    /// Set YAWN_LAST_FILM to a folder to see the page come. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_LAST_FILM"] != nil)) func film() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_LAST_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let fake = fake([.phone: .waiting])
            fake.results[.phone] = [.needsYou("")]
            fake.phoneLink = FakeController.link
            let flow = SetupFlow(controller: fake)
            flow.start()
            let host = NSHostingView(rootView: SetupView(flow: flow) {}.environment(\.moving, true).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            try await Task.sleep(for: .seconds(1.2))
            let begin = ContinuousClock.now
            for i in 0..<60 {
                try await Task.sleep(until: begin + .milliseconds(60 * i))
                if i == 2 { flow.skip() }
                if i == 52 { flow.setUpPhone() }
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "\(name)-%03d.png", i)))
            }
            flow.close()
        }
    }
}
