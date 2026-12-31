import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The iPhone page of setup: add the shortcut, press it, turn the automation on. Each part comes by itself.
@MainActor struct PhoneStepTests {
    private let quick = SetupFlow.Pace(lookAway: .zero, look: .zero, done: .milliseconds(20), search: .milliseconds(10), reopen: .seconds(60), listen: .seconds(60))
    /// Every part soon takes long.
    private var slow: SetupFlow.Pace { var pace = quick; (pace.reopen, pace.offer, pace.listen) = (.milliseconds(30), .milliseconds(30), .milliseconds(30)); return pace }

    private func start(_ pace: SetupFlow.Pace? = nil, _ change: (FakeController) -> Void = { _ in }) async throws -> (SetupFlow, FakeController) {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.delay = .zero
        fake.results[.phone] = [.needsYou("")]
        change(fake)
        let flow = SetupFlow(controller: fake, pace: pace ?? quick)
        flow.start()
        try await wait { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
        return (flow, fake)
    }

    private func wait(_ until: () -> Bool) async throws {
        for _ in 0..<600 {
            if until() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(until())
    }

    private func words(_ flow: SetupFlow) -> [String] {
        let (announce, cameBack) = (flow.announce, flow.cameBack)       // the window sets its own
        defer { (flow.announce, flow.cameBack) = (announce, cameBack) }
        return Accessible.elements(SetupView(flow: flow, settled: true) {}).map(\.label).filter { !$0.isEmpty }
    }

    @Test func fromAddingItToOpeningClaude() async throws {
        let (flow, fake) = try await start()
        var said: [String] = [], cameBack = 0
        flow.announce = { said.append($0) }
        flow.cameBack = { cameBack += 1 }
        #expect(flow.phonePart == .add && fake.ran == [.phone] && !flow.hasNext)
        #expect(words(flow).contains("Click Add Shortcut") && words(flow).contains(PhoneWords.reason), "it says what for")
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        #expect(cameBack == 1, "the user is in Shortcuts")
        #expect(words(flow).contains("Open Shortcuts on your iPhone, tap Wake Mac, then Allow"))
        #expect(!flow.stars.contains(.phone))
        fake.steps[.phone] = .done
        // The iPhone opened its automations and said nothing. So the star and what to do there come at once, not one after the other.
        try await wait { flow.stars.contains(.phone) || flow.movesOn }
        #expect(flow.phonePart == .automate && !flow.movesOn && cameBack == 2)
        #expect(words(flow).contains("Turn on Wake Mac, then open Claude") && words(flow).contains("Not now"))
        try await Task.sleep(for: .milliseconds(40))
        #expect(flow.phonePart == .automate && !flow.movesOn)
        fake.lastPhoneAutomation = Date()
        try await wait { flow.page == .finish }
        #expect(flow.phone == .works && fake.usedCode == 0)
        #expect(said == ["\(PhoneWords.works). \(PhoneWords.all(.automate, "Claude"))", PhoneWords.works])
    }

    /// Before iOS 27 there is no such automation, so nobody is asked for a switch that isn't there. Such an iPhone doesn't say
    /// that it was pressed.
    @Test(arguments: [true, false]) func beforeIOS27ThePressIsAll(isSlow: Bool) async throws {
        let (flow, fake) = try await start { $0.lastPhoneAutomation = Date(timeIntervalSinceNow: -60) }
        if isSlow { fake.shortcutWasAdded(); try await wait { flow.phonePart == .press } }
        fake.lastPhoneAutomation = Date()
        fake.steps[.phone] = .done
        try await wait { flow.movesOn || flow.phonePart == .automate }
        #expect(flow.movesOn && words(flow).contains(PhoneWords.works) && flow.stars.contains(.phone))
        #expect(!words(flow).contains { $0.contains("each time") })
        try await wait { flow.page == .finish }
        #expect(flow.phone == .works)
    }

    /// The button works by then, so nothing is lost.
    @Test func theAutomationCanWait() async throws {
        let (flow, fake) = try await start()
        fake.shortcutWasAdded()
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        flow.skip()
        #expect(flow.page == .finish && flow.phone == .works && flow.stars.contains(.phone))
    }

    /// Wake Mac from an older macOS comes without its automation. Nothing may say otherwise, whenever it was added.
    @Test(arguments: [false, true], ["Claude", "ChatGPT"]) func withoutTheAutomationThePressIsAll(wasAdded: Bool, app: String) async throws {
        let (flow, fake) = try await start {
            if app == "ChatGPT" { $0.steps[.claude] = .notNeeded }
            ($0.sendsAutomation, $0.phoneShowsList) = (false, false)
            if wasAdded { $0.phoneShortcut = .added; $0.shortcuts = [.added] }
        }
        var said: [String] = [], parts: Set<SetupFlow.PhonePart> = []
        flow.announce = { said.append($0) }
        if !wasAdded { fake.shortcutWasAdded() }
        try await wait { flow.phonePart == .press }
        fake.steps[.phone] = .done
        try await wait { flow.movesOn }
        #expect(words(flow).contains(PhoneWords.works) && flow.stars.contains(.phone))
        #expect(words(flow).contains("Tap Wake Mac each time before you open \(app)."), "\(words(flow))")
        try await wait { parts.insert(flow.phonePart); return flow.page == .finish }
        #expect(parts == [.press] && flow.phone == .works && said.last == "\(PhoneWords.works). \(PhoneWords.eachTime(app))")
        #expect(!said.contains { $0.contains("Turn on") || $0.contains("Automation") }, "\(said)")
    }

    @Test(arguments: SetupFlow.PhonePart.allCases.filter { ![.again, .find, .automate].contains($0) })
    func aPressCountsWhateverThePageShows(part: SetupFlow.PhonePart) async throws {
        let (flow, fake) = try await start()
        switch part {
        case .press: fake.shortcutWasAdded()
        case .send:
            fake.shortcutWasAdded()
            try await wait { flow.phonePart == .press }
            flow.sendShortcut()
        case .code:
            flow.showCode()
            try await wait { fake.ran.count == 2 && fake.steps[.phone] == .needsYou("") }
        default: break
        }
        try await wait { flow.phonePart == part }
        if part == .code { fake.lastPhoneAutomation = Date() }      // the shared Wake Mac never says that it was pressed
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == (part == .code ? .find : .automate) }
        #expect(flow.stars.contains(.phone))
        flow.close()
    }

    /// Yawn may not notice that the new one took the old one's place.
    @Test func oneThatWasThereBeforeNeedsAClick() async throws {
        let (flow, fake) = try await start { $0.shortcuts = [.open(mayReplace: true)] }
        #expect(flow.hasNext && words(flow).contains("Next"))
        flow.next()
        #expect(fake.phoneShortcut == .added)
        try await wait { flow.phonePart == .press }
        #expect(!flow.hasNext)
        flow.close()
    }

    /// Wake Mac only opens the automations after the first press. The answer to that one may have been lost.
    @Test func aLaterPressNeedsTheWayToTheSwitch() async throws {
        let (flow, fake) = try await start { $0.phoneShortcut = .added; $0.shortcuts = [.added]; $0.phoneShowsList = false }
        fake.steps[.phone] = .done
        try await wait { flow.movesOn }
        #expect(words(flow).contains(PhoneWords.works) && flow.stars.contains(.phone))
        try await wait { flow.phonePart == .find }
        #expect(flow.hasNext)
        flow.close()
    }

    @Test func aClosedWindowInShortcutsCanBeOpenedAgain() async throws {
        let (flow, fake) = try await start(slow)
        try await wait { flow.isSlow }
        #expect(words(flow).contains(PhoneWords.openAgain) && !flow.hasNext)
        flow.addShortcut()
        #expect(flow.phonePart == .add)
        try await wait { fake.ran.count == 2 && flow.isSlow }
        // If it doesn't open in Shortcuts at all, the code comes after the next page.
        #expect(flow.hasNext && words(flow).contains("Next") && words(flow).contains(PhoneWords.openAgain))
        flow.next()
        try await wait { flow.phonePart == .press }
        flow.close()
    }

    /// Nobody has to wait for a second Wake Mac, and the page only ever changes after a click or a press.
    @Test func whatICloudDoesNotBringComesWithAirDrop() async throws {
        let (flow, fake) = try await start(slow) { $0.sendings = [.sent] }
        var said: [String] = [], cameBack = 0
        flow.announce = { said.append($0) }
        flow.cameBack = { cameBack += 1 }
        flow.sendShortcut()
        #expect(flow.phonePart == .add && fake.sent == 0, "it is still open in Shortcuts here")
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        #expect(words(flow).contains(PhoneWords.notThere) && words(flow).contains("Not now"))
        try await wait { flow.isSlow }
        #expect(words(flow).contains(PhoneWords.notThere) && !words(flow).contains(PhoneWords.needs) && flow.phonePart == .press && fake.sent == 0)
        flow.sendShortcut()
        #expect(flow.phonePart == .send && words(flow).contains("Click your iPhone, then tap Accept and Add Shortcut on it"))
        try await wait { flow.phonePart == .press }
        #expect(fake.sent == 1 && cameBack == 2 && fake.ran == [.phone] && fake.usedCode == 0, "what waits for the press goes on")
        #expect(!flow.isSlow && !words(flow).contains(PhoneWords.needs))
        try await wait { flow.isSlow }
        #expect(said.last == PhoneWords.needs && words(flow).contains(PhoneWords.needs) && words(flow).contains(PhoneWords.notThere), "it can be sent again")
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        flow.close()
    }

    /// "Next" is all Yawn knows, so there may only be an older Wake Mac. There is one button for both, and never two of them.
    @Test func whatYawnDidNotSeeIsAddedAgainFirst() async throws {
        let (flow, fake) = try await start(slow) { $0.sawShortcut = false; $0.shortcuts = [.open(mayReplace: true)]; $0.sendings = [.sent] }
        flow.next()
        try await wait { flow.phonePart == .press }
        #expect(words(flow).contains(PhoneWords.addAgain) && !words(flow).contains(PhoneWords.notThere))
        try await wait { flow.isSlow }
        #expect(words(flow).contains(PhoneWords.addAgain) && !words(flow).contains(PhoneWords.notThere))
        flow.addAgain()
        #expect(flow.phonePart == .add && fake.openedAgain == 1 && fake.sent == 0)
        try await wait { flow.hasNext }
        #expect(fake.ran == [.phone, .phone])
        flow.next()
        try await wait { flow.phonePart == .press }
        #expect(words(flow).contains(PhoneWords.notThere) && !words(flow).contains(PhoneWords.addAgain))
        flow.addAgain()
        #expect(flow.phonePart == .press && fake.openedAgain == 1, "once is enough")
        flow.sendShortcut()
        try await wait { fake.sent == 1 && flow.phonePart == .press }
        #expect(words(flow).contains(PhoneWords.notThere))
        flow.close()
    }

    /// The iPhone wasn't in macOS's window. What it needs is there at once.
    @Test func aClosedAirDropWindowLeadsBack() async throws {
        let (flow, fake) = try await start { $0.sendings = [.closed, .sent] }
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.sendShortcut()
        try await wait { flow.phonePart == .press }
        #expect(flow.isSlow && words(flow).contains(PhoneWords.needs) && said.last?.hasSuffix(PhoneWords.needs) == true)
        flow.sendShortcut()
        #expect(!flow.isSlow)
        try await wait { flow.phonePart == .press }
        #expect(fake.sent == 2 && !flow.isSlow && !words(flow).contains(PhoneWords.needs))
        flow.close()
    }

    /// Nothing on the Mac says so until the user closes macOS's window.
    @Test func aPressCountsWhileTheAirDropWindowIsOpen() async throws {
        let (flow, fake) = try await start(slow)
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        flow.sendShortcut()
        try await wait { fake.sent == 1 && flow.isSlow }
        #expect(flow.hasNext && words(flow).contains("Next") && words(flow).contains(PhoneWords.needs))
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        fake.lastPhoneAutomation = Date()
        try await wait { flow.page == .finish }
    }

    @Test(arguments: [true, false]) func leavingTheAirDropPageEndsIt(next: Bool) async throws {
        let (flow, fake) = try await start(slow)
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        flow.sendShortcut()
        try await wait { fake.sent == 1 && flow.hasNext }
        if next { flow.next() } else { flow.skip() }
        #expect(next ? flow.phonePart == .press : flow.page == .finish)
        try await wait { fake.sendingsEnded == 1 }
        #expect(next ? flow.phonePart == .press : flow.page == .finish)
        flow.close()
    }

    /// The tap can arrive while the code is still there.
    @Test func whatWakeMacIsForGoesOnceItWorks() async throws {
        var pace = slow
        pace.done = .seconds(3600)      // or a busy Mac misses it
        let (flow, fake) = try await start(pace) { $0.sendings = [.notPossible] }
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        flow.sendShortcut()
        try await wait { flow.phonePart == .code && fake.ran.count == 2 }
        #expect(words(flow).contains(PhoneWords.reason))
        fake.lastPhoneAutomation = Date()       // as above, or the page about the switch comes instead
        fake.steps[.phone] = .done
        try await wait { flow.movesOn }
        #expect(flow.phonePart == .code && words(flow).contains(PhoneWords.works) && !words(flow).contains(PhoneWords.reason), "\(words(flow))")
        flow.close()
    }

    /// Without AirDrop or signing, the code is all there is.
    @Test func withoutAirDropTheCodeIsTheBackup() async throws {
        let (flow, fake) = try await start(slow) { $0.sendings = [.notPossible] }
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        flow.sendShortcut()
        try await wait { flow.phonePart == .code }
        #expect(fake.usedCode == 1)
        try await wait { fake.ran.count == 2 && words(flow).contains("QR code for Wake Mac") }
        flow.next()
        #expect(flow.phonePart == .press && flow.usesCode && !words(flow).contains(PhoneWords.notThere))
        flow.sendShortcut()
        #expect(flow.phonePart == .press && fake.sent == 1)
        try await wait { flow.isSlow }
        #expect(words(flow).contains(PhoneWords.nothing) && words(flow).contains(PhoneWords.scanAgain))
        fake.lastPhoneAutomation = Date()
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .find }      // this Wake Mac doesn't open the automations
        #expect(words(flow).contains("On your iPhone, tap the arrow at the top left, then Automation"))
        flow.next()
        #expect(flow.phonePart == .automate)
        fake.lastPhoneAutomation = Date()
        try await wait { flow.page == .finish }
    }

    /// Without a link there is no code either. What iCloud needs is there at once, and AirDrop can be tried again.
    @Test func withoutAirDropAndTheCodeThePageSaysWhatICloudNeeds() async throws {
        let (flow, fake) = try await start { ($0.hasPhoneCode, $0.sendings) = (false, [.notPossible, .sent]) }
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.sendShortcut()
        try await wait { flow.phonePart != .send }
        #expect(flow.phonePart == .press && !flow.usesCode && fake.usedCode == 0 && fake.ran == [.phone])
        #expect(words(flow).contains(PhoneWords.noAirDrop) && words(flow).contains(PhoneWords.notThere) && said.last?.hasSuffix(PhoneWords.noAirDrop) == true)
        flow.sendShortcut()
        try await wait { flow.airDrop == .sent && flow.phonePart == .press }
        #expect(!words(flow).contains(PhoneWords.noAirDrop))
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        flow.close()
    }

    /// Only without a link. The page has to offer the same as after a first try that worked.
    @Test func ifItCannotBeMadeItCanBeTriedAgain() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        (fake.delay, fake.hasPhoneCode, fake.results[.phone]) = (.zero, false, [.failed("Do this."), .needsYou("")])
        let flow = SetupFlow(controller: fake, pace: slow)
        flow.start()
        try await wait { flow.problem != nil }
        #expect(words(flow).contains(SetupFlow.failed) && words(flow).contains("Do this.") && words(flow).contains("Try again"))
        try await Task.sleep(for: .milliseconds(60))
        #expect(!flow.isSlow)
        flow.retry()
        try await wait { fake.ran == [.phone, .phone] && flow.problem == nil && flow.isSlow }
        #expect(words(flow).contains("Click Add Shortcut") && words(flow).contains(PhoneWords.openAgain))
        flow.close()
    }

    @Test func withoutTheCodeUsingThisMacOpensItsOwnWakeMac() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .done])
        (fake.delay, fake.hasPhoneCode, fake.phoneIsPaired, fake.phoneIsTaken, fake.results[.phone]) = (.zero, false, true, true, [.needsYou("")])
        let flow = SetupFlow(controller: fake, pace: quick, phoneAgain: true)
        flow.start()
        #expect(flow.phonePart == .again && words(flow).contains("Use this Mac") && fake.ran.isEmpty)
        flow.useThisMac()
        #expect(flow.phonePart == .add && !flow.usesCode && fake.usedCode == 0 && words(flow).contains("Click Add Shortcut"))
        try await wait { fake.steps[.phone] == .needsYou("") && flow.sentTo == .shortcuts }
        flow.close()
    }

    /// The iPhone left its list of automations, and shows a pop-up after another press. The page always says what comes next there.
    @Test func whoeverMissesTheListIsShownTheWay() async throws {
        let (flow, fake) = try await start()
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        var said: [String] = []
        flow.announce = { said.append($0) }
        fake.phoneShowsList = false
        try await wait { flow.phonePart == .find }
        #expect(said.isEmpty && flow.hasNext && !flow.movesOn && flow.stars.contains(.phone), "VoiceOver reads the new title by itself")
        flow.next()
        try await Task.sleep(for: .milliseconds(40))
        #expect(flow.phonePart == .automate && !flow.movesOn)
        fake.lastPhoneAutomation = Date()
        try await wait { flow.page == .finish }
    }

    /// Signing may not work on some Mac. Nobody has to do anything about it.
    @Test func ifItCannotBeMadeTheCodeComesByItself() async throws {
        let (flow, fake) = try await start { $0.shortcuts = [.code] }
        try await wait { flow.phonePart == .code }
        #expect(flow.usesCode && fake.ran == [.phone] && flow.problem == nil && words(flow).contains("QR code for Wake Mac"))
        flow.close()
    }

    /// Added in an earlier visit, never pressed.
    @Test func onlyThePressIsMissing() async throws {
        let (flow, _) = try await start { $0.phoneShortcut = .added; $0.shortcuts = [.added] }
        #expect(flow.phonePart == .press)
        flow.close()
    }

    @Test func someoneWithOnlyCodexOpensChatGPT() async throws {
        let (flow, fake) = try await start { $0.steps[.claude] = .notNeeded }
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        #expect(words(flow).contains("Turn on Wake Mac, then open ChatGPT"))
        #expect(PhoneWords.all(.automate, flow.phoneApp).hasPrefix("Turn on Wake Mac, then open ChatGPT. The switch is next to Wake Mac"), "the picture shows only the switch")
        flow.close()
    }

    /// Nobody needs to hear about an agent that isn't on this Mac.
    @Test func namesOnlyTheAppThatIsUsed() async throws {
        for (without, apps) in [(SetupStep?.none, "Claude or ChatGPT"), (.claude, "ChatGPT"), (.codex, "Claude")] {
            var said: [String] = []
            let (flow, fake) = try await start { if let without { $0.steps[without] = .notNeeded } }
            flow.announce = { said.append($0) }
            fake.steps[.phone] = .done
            try await wait { flow.phonePart == .automate }
            let sentence = "Opening \(apps) will then wake your Mac too."
            #expect(words(flow).contains(sentence))
            try await wait { said.contains { $0.hasSuffix(sentence) } }
            flow.close()
        }
    }

    /// They may not have Claude on the iPhone. Opening their own app ends this page just as well.
    @Test func whoOnlyHasOneOfTheNewerAgentsOpensThatOne() async throws {
        for agent in AgentKind.newer where AgentKind.offered.contains(agent) {
            let fake = FakeController(steps: [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded, SetupStep(agent): .waiting])
            (fake.delay, fake.results[.phone]) = (.zero, [.needsYou("")])
            let flow = SetupFlow(controller: fake, pace: quick)
            flow.start()
            #expect(flow.page == .agents)
            try await wait { flow.page == .phone && fake.steps[.phone] == .needsYou("") }
            fake.steps[.phone] = .done
            try await wait { flow.phonePart == .automate }
            #expect(words(flow).contains("Turn on Wake Mac, then open \(agent.name)") && words(flow).contains("Opening \(agent.name) will then wake your Mac too."))
            fake.steps[.claude] = .done
            #expect(flow.phoneApp == "Claude")
            flow.close()
        }
    }

    /// iPhones before iOS 27 have no such switch. Their owners must not get stuck here.
    @Test(arguments: [1, 1.3]) func withoutTheSwitchThePageSaysSo(scale: Double) {
        let page = Accessible.elements(Self.view(.automate, isSlow: true, scale: scale))
        #expect(page.contains { $0.label == PhoneWords.noSwitch } && page.contains { $0.label == "Not now" })
        #expect(!Accessible.elements(Self.view(.automate, scale: scale)).contains { $0.label == PhoneWords.noSwitch })
    }

    /// Whoever saw the list has iOS 27, and only needs the way back to it.
    @Test func whoeverSawTheListIsToldToPressAgain() async throws {
        let (flow, fake) = try await start(slow)
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate && flow.isSlow }
        #expect(words(flow).contains(PhoneWords.pressAgain) && !words(flow).contains(PhoneWords.noSwitch))
        fake.phoneShowsList = false
        try await wait { flow.phonePart == .find }
        flow.next()
        try await wait { flow.phonePart == .automate && flow.isSlow }
        #expect(words(flow).contains(PhoneWords.noSwitch) && !words(flow).contains(PhoneWords.pressAgain))
        flow.close()
    }

    /// Everything someone can read or press is inside the window, and nothing covers anything else.
    @Test(arguments: [1, 1.3]) func everythingFits(scale: Double) {
        for (name, view) in Self.all(scale) {
            let page = Accessible.elements(view).filter { !$0.label.isEmpty }
            #expect(!page.isEmpty)
            for (i, one) in page.enumerated() {
                #expect(one.frame.minX >= 0 && one.frame.minY >= 0 && one.frame.maxX <= SetupView.size.width && one.frame.maxY <= SetupView.size.height,
                        "\(name): \(one.label) \(one.frame)")
                for other in page[(i + 1)...] {
                    #expect(!one.frame.insetBy(dx: 1, dy: 1).intersects(other.frame.insetBy(dx: 1, dy: 1)), "\(name): \(one.label) and \(other.label)")
                }
            }
        }
    }

    /// Without its server, the iPhone isn't to blame. Whatever only counts during sleep doesn't explain it.
    @Test(arguments: [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey, nil]) func doesNotBlameTheIPhoneForYawnsConnection(trouble: PhoneTrouble?) {
        for code in [false, true] {
            let shown = Accessible.elements(Self.view(.press, isSlow: true, code: code, trouble: trouble)).map(\.label)
            #expect(shown.contains(PhoneTrouble.noServer.text) == (trouble == .noServer))
            #expect(shown.contains(PhoneWords.nothing) == (code && trouble != .noServer))
        }
    }

    // MARK: From Settings

    private func startAgain(paired: Bool = true) async throws -> (SetupFlow, FakeController, ended: () -> Int) {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .waiting, .codex: .done, .phone: .done])
        fake.phoneIsPaired = paired
        fake.delay = .zero
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake, pace: quick, phoneAgain: true)
        var ended = 0
        flow.end = { [weak flow] in ended += 1; flow?.close() }
        flow.start()
        #expect(flow.page == .phone && flow.pages.isEmpty)
        return (flow, fake, { ended })
    }

    /// The new one gets the name "Wake Mac 2", so the page would send everybody to the old one. Its tap counts too.
    @Test(arguments: [true, false]) func theOldOneHasToGoFirst(hasOld: Bool) async throws {
        let (flow, fake, _) = try await startAgain()
        fake.shortcuts = [.open(mayReplace: hasOld)]
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.addShortcut()
        try await wait { fake.phoneShortcut == .open(mayReplace: hasOld) && flow.hasOldWakeMac == hasOld }
        #expect(!words(flow).contains(PhoneWords.deleteOld), "not before the new one is there")
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        #expect(words(flow).contains(PhoneWords.deleteOld) == hasOld && said.contains { $0.contains(PhoneWords.deleteOld) } == hasOld)
        flow.close()
    }

    /// Shortcuts would open over whatever the user is doing.
    @Test func openedAgainNothingBeginsBeforeAButton() async throws {
        let (flow, fake, ended) = try await startAgain()
        try await Task.sleep(for: .milliseconds(100))
        #expect(flow.phonePart == .again && fake.ran.isEmpty && !flow.movesOn && !flow.isSlow)
        flow.addShortcut()
        try await wait { fake.steps[.phone] == .needsYou("") }
        #expect(fake.newKeys == [false] && flow.phonePart == .add)
        fake.shortcutWasAdded()
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate }
        fake.lastPhoneAutomation = Date()
        try await wait { ended() == 1 }
        #expect(fake.phoneStepsClosed == 1 && !fake.finished)
    }

    @Test(arguments: [true, false]) func openedAgainItAsksForAMissingPasswordFirst(enters: Bool) async throws {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        fake.delay = .zero
        fake.results = [.keepAwake: [enters ? .done : .needsYou("")], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake, pace: quick, phoneAgain: true)
        var ended = 0
        flow.end = { [weak flow] in ended += 1; flow?.close() }
        flow.start()
        #expect(flow.page == .password && fake.ran.isEmpty)
        flow.enterPassword()
        if enters {
            try await wait { flow.page == .phone }
            #expect(ended == 0 && fake.ran == [.keepAwake] && flow.mayMakeNewKey)
            flow.skip()
        }
        try await wait { ended == 1 }
        #expect(!fake.finished && fake.ran == [.keepAwake])
    }

    @Test func aNewKeyIsMadeOnlyWhenAsked() async throws {
        let (flow, fake, ended) = try await startAgain()
        flow.makeNewKey()
        flow.askAboutNewKey()
        flow.askAboutNewKey(false)
        #expect(fake.newKeys.isEmpty && !flow.asksAboutNewKey, "Yawn asks first")
        flow.askAboutNewKey()
        flow.makeNewKey()
        #expect(flow.newKey == .wanted && flow.asksAboutNewKey)
        flow.makeNewKey()       // a second click
        try await wait { flow.newKey == .made }
        #expect(fake.newKeys == [true] && flow.phonePart == .add)
        flow.addShortcut()
        #expect(fake.newKeys == [true, false] && flow.newKey == .made, "one is enough")
        flow.skip()
        #expect(ended() == 1 && fake.phoneStepsClosed == 1)
    }

    /// The Wake Mac with the new key was never pressed either, so the iPhone opens its automations.
    @Test func afterANewKeyTheSwitchComesAtOnceToo() async throws {
        let (flow, fake, _) = try await startAgain()
        flow.askAboutNewKey()
        flow.makeNewKey()
        try await wait { flow.newKey == .made }
        fake.shortcutWasAdded()
        fake.steps[.phone] = .done
        try await wait { flow.phonePart == .automate || flow.phonePart == .find }
        #expect(flow.phonePart == .automate)
        flow.close()
    }

    @Test func aFailedNewKeyIsTriedAgain() async throws {
        let (flow, fake, _) = try await startAgain()
        fake.results[.phone] = [.failed("No."), .needsYou("")]
        flow.askAboutNewKey()
        flow.makeNewKey()
        try await wait { flow.problem == "No." }
        #expect(flow.newKey == .wanted)
        flow.retry()
        try await wait { flow.newKey == .made }
        #expect(fake.newKeys == [true, true])
        flow.close()
    }

    @Test func withoutAKeyThereIsNoneToReplace() async throws {
        let (flow, fake, _) = try await startAgain(paired: false)
        #expect(flow.phonePart == .add, "there is nothing to ask")
        flow.askAboutNewKey()
        flow.makeNewKey()
        #expect(fake.newKeys == [false] && flow.newKey == .none)
        flow.close()
        let (setup, other) = try await start()
        setup.askAboutNewKey()
        setup.makeNewKey()
        #expect(other.newKeys.isEmpty)
        setup.close()
        #expect(other.phoneStepsClosed == 0)
    }

    /// Set YAWN_PHONE_FILM to a folder to see the page move. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_PHONE_FILM"] != nil)) func film() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_PHONE_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (flow, fake) = try await start(SetupFlow.Pace())
        let host = NSHostingView(rootView: SetupView(flow: flow) {}.environment(\.moving, true).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .seconds(1.5))
        let begin = ContinuousClock.now
        for i in 0..<130 {
            try await Task.sleep(until: begin + .milliseconds(80 * i))
            switch i {
            case 2: fake.shortcutWasAdded()
            case 35: fake.steps[.phone] = .done
            case 95: fake.lastPhoneAutomation = Date()
            default: break
            }
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "%03d.png", i)))
        }
        flow.close()
    }

    // MARK: Pictures

    static func view(_ part: SetupFlow.PhonePart, works: Bool = false, isSlow: Bool = false, code: Bool = false, sent: PhoneSending? = nil, mayReplace: Bool = false, taken: Bool = false,
                     onlyCodex: Bool = false, failed: String? = nil, trouble: PhoneTrouble? = nil, again: Bool = false, newKey: SetupFlow.NewKey = .none,
                     showsList: Bool = false, seen: Bool = true, scale: Double = 1) -> some View {
        let state: StepState = works ? .done : failed.map { .failed($0) } ?? .needsYou("")
        let fake = FakeController(steps: [.keepAwake: .done, .claude: onlyCodex ? .notNeeded : .done, .codex: .done, .phone: state], phoneLink: FakeController.link)
        fake.phoneShortcut = .open(mayReplace: mayReplace)
        fake.sawShortcut = seen
        fake.phoneIsTaken = taken
        fake.phoneIsPaired = again
        fake.phoneTrouble = trouble
        let flow = SetupFlow(controller: fake, page: .phone, phoneAgain: again)
        flow.showForPicture(movesOn: works, stars: works || part == .find || part == .automate ? [.password, .agents, .phone] : [.password, .agents],
                            part: part, isSlow: isSlow, usesCode: code, airDrop: sent, newKey: newKey, showsList: showsList)
        return SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale)
    }

    /// Every state of the page.
    static func all(_ scale: Double = 1) -> [(name: String, view: some View)] {
        [
            ("1 add", Self.view(.add, scale: scale)), ("1b add, later", Self.view(.add, isSlow: true, scale: scale)),
            ("1c add, one is there already", Self.view(.add, mayReplace: true, scale: scale)),
            ("1d add, one is there already, later", Self.view(.add, isSlow: true, mayReplace: true, scale: scale)),
            ("2 press", Self.view(.press, scale: scale)), ("2b press, later", Self.view(.press, isSlow: true, scale: scale)),
            ("2c press, no server", Self.view(.press, isSlow: true, trouble: .noServer, scale: scale)),
            ("2d I don't see it", Self.view(.send, scale: scale)), ("2e I don't see it, later", Self.view(.send, isSlow: true, scale: scale)),
            ("2f AirDrop was closed", Self.view(.press, isSlow: true, sent: .closed, scale: scale)),
            ("2f2 AirDrop isn't possible, no link", Self.view(.press, isSlow: true, sent: .notPossible, scale: scale)),
            ("2g press, only the user said it was added", Self.view(.press, seen: false, scale: scale)),
            ("2h press, only the user said it was added, later", Self.view(.press, isSlow: true, seen: false, scale: scale)),
            ("3 works", Self.view(.press, works: true, scale: scale)),
            ("4 automation", Self.view(.automate, scale: scale)), ("4b automation, later", Self.view(.automate, isSlow: true, scale: scale)),
            ("4b2 automation, later, the list was open", Self.view(.automate, isSlow: true, showsList: true, scale: scale)),
            ("4c automation, only Codex", Self.view(.automate, onlyCodex: true, scale: scale)),
            ("4d automation works", Self.view(.automate, works: true, scale: scale)),
            ("5 only if the iPhone doesn't open the automations", Self.view(.find, scale: scale)),
            ("6 backup without AirDrop", Self.view(.code, code: true, scale: scale)), ("6b backup, later", Self.view(.press, isSlow: true, code: true, scale: scale)),
            ("7 from Settings", Self.view(.again, again: true, scale: scale)),
            ("7b new key", Self.view(.again, again: true, newKey: .asking, scale: scale)),
            ("8 another Mac", Self.view(.code, code: true, taken: true, scale: scale)),
            ("9 failed", Self.view(.code, code: true, failed: "Turn on iCloud Drive in System Settings, open the Shortcuts app once, then try again.", scale: scale)),
            ("9b can't sign, no link", Self.view(.add, failed: "Check that you're signed in to your Apple Account in System Settings, then try again.", scale: scale)),
            ("9c Shortcuts doesn't open, no link", Self.view(.add, failed: "Open the Shortcuts app once, then try again.", scale: scale)),
        ]
    }

    /// Set YAWN_PHONE_SHOTS to a folder to save every state as a picture. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"] != nil)) func savePictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_PHONE_SHOTS"]!)
        for (end, scheme, scale) in [("light", ColorScheme.light, 1.0), ("dark", .dark, 1), ("large", .light, 1.3)] {
            for (name, view) in Self.all(scale) { try Shots.write(Shots.render(view, scheme), "\(name) \(end)", to: folder) }
        }
    }
}
