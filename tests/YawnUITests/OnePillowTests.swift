import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Every way to macOS's password window. Only one pillow looks away from it, and only that one looks back.
@MainActor @Suite(.enabled(if: !NSScreen.screens.isEmpty)) struct OnePillowTests {
    private let top = Hanger()
    private let quick = SetupFlow.Pace(lookAway: .milliseconds(320), look: .zero, done: .milliseconds(1), search: .milliseconds(5))

    init() {
        top.staysHidden = true
        YawnPopUp.hanger.staysHidden = true
    }

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done(), what)
    }

    /// The screen's clock stands still for a window that isn't on it.
    private func pass(_ seconds: Double) { PopUpTests.run(top.stage, seconds) }

    private func looksAway() -> Bool { top.hangs && top.stage.content == .shut && top.stage.springs.shut.target == 1 && top.stage.springs.away.target == 1 }

    /// The one at the top looked away, and now looks back and goes.
    private func looksBackAndGoes() throws {
        #expect(top.hangs && top.isAsking)
        pass(1)
        #expect(top.stage.springs.shut.x < 0.1 && top.stage.springs.away.x < 0.1)
        pass(2)
        #expect(!top.hangs && !top.isAsking)
    }

    private func setup(_ fake: FakeController, seen: Bool) -> SetupFlow {
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.isSeen = seen
        flow.whileLookingAway = { [top, quick] in
            #expect($1 == quick.lookAway && SetupFlow.Pace().lookAway >= Motion.lookAway, "the pillow needs the time")
            await top.whileLookingAway(inWindow: $0, for: $1, worked: { $0 }, $2)
        }
        fake.delay = .zero
        return flow
    }

    enum Hanging: CaseIterable { case nothing, popUp, menu, leaving, turningBack }
    private func hang(_ what: Hanging, _ fake: FakeController) async {
        top.controller = fake
        switch what {
        case .nothing: return
        case .menu: top.openMenu()
        case .popUp, .leaving: top.openMenu(); top.stage.show(.ask(PopUpTests.claude))
        case .turningBack: await top.whileLookingAway(inWindow: false, worked: { $0 }) { true }
        }
        pass(what == .turningBack ? 0.2 : 2)
        if what == .leaving { top.stage.hide(); pass(0.1) }
        #expect(top.hangs)
    }

    // MARK: - In a window

    @Test(arguments: Hanging.allCases) func aWindowThatLooksAwayIsTheOnlyOne(before: Hanging) async throws {
        let fake = FakeController()
        await hang(before, fake)
        var asked = 0
        await top.whileLookingAway(inWindow: true, worked: { $0 }) {
            asked += 1
            #expect(!top.hangs && top.isAsking, "gone before macOS asks, and nothing new comes")
            top.openMenu()
            #expect(!top.hangs)
            return true
        }
        #expect(asked == 1 && !top.hangs && !top.isAsking, "nothing looks back at the top")
        top.openMenu()
        #expect(top.stage.isMenu)
    }

    /// It has to be gone by itself, not cut off in the middle.
    @Test(arguments: [false, true]) func whatHangsThereIsQuickEnough(isMenu: Bool) {
        let stage = PopUpStage()
        var gone = false
        stage.gone = { gone = true }
        stage.show(isMenu ? .menu(MenuCard(FakeController(), enterPassword: {}, openSetup: {}, openSettings: {})) : .ask(PopUpTests.claude))
        PopUpTests.run(stage, 2)
        stage.hide(atOnce: true)
        PopUpTests.run(stage, 0.27)
        #expect(stage.shape.frame.height < 3 && !gone)
        PopUpTests.run(stage, 0.03)
        #expect(gone && Motion.lookAway >= .milliseconds(300))
    }

    /// With something open there it turns away as fast as in a window. Otherwise it has to come down first.
    @Test(arguments: [Hanging.nothing, .menu, .popUp]) func macOSWaitsForTheOneAtTheTop(before: Hanging) async {
        await hang(before, FakeController())
        let start = ContinuousClock.now
        await top.whileLookingAway(inWindow: false, worked: { $0 }) {
            #expect(start.duration(to: .now) >= (before == .nothing ? .milliseconds(500) : Motion.lookAway))
            return true
        }
    }

    /// Setup's button, on its own page and on the last one, also after a mistake, and for a new helper.
    @Test(arguments: [true, false], [StepState.done, .needsYou(""), .failed("No.")]) func setup(seen: Bool, ends: StepState) async throws {
        let fake = FakeController(steps: [.claude: .done, .codex: .done, .phone: .notNeeded]), flow = setup(fake, seen: seen)
        fake.helperIsOutdated = ends == .done
        fake.results[.keepAwake] = [ends, .done]
        var tops: [Bool] = []
        fake.whenAsked = { [top] in
            #expect(flow.looksAway && top.isAsking)
            tops.append(looksAway())
            if seen { #expect(!top.hangs) }
        }
        flow.start()
        flow.enterPassword()
        try await wait("an answer") { !flow.looksAway }
        if !seen { try looksBackAndGoes() }
        #expect(tops == [!seen] && !top.hangs && !top.isAsking)
        if ends != .done {
            #expect(flow.page == (ends == .needsYou("") ? .finish : .password))
            flow.retry()
            try await wait("the second answer") { !flow.looksAway }
            #expect(tops == [!seen, !seen])
        }
        flow.close()
    }

    /// The helper was lost while that page was open, so its button needs the password. Otherwise nobody has to look away.
    @Test(arguments: [true, false]) func setupsPageAboutSleep(isLost: Bool) async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .notNeeded]), flow = setup(fake, seen: true)
        fake.sleepIsOffElsewhere = true
        flow.start()
        #expect(flow.page == .sleep)
        if isLost { fake.steps[.keepAwake] = .waiting }
        var asked = 0
        fake.whenAsked = { [top] in asked += 1; #expect(flow.looksAway && !top.hangs && top.isAsking) }
        flow.turnSleepBackOn()
        #expect(flow.looksAway == isLost)
        try await wait("sleep is back") { fake.sleepTurnedOn == 1 && !flow.looksAway }
        #expect(asked == (isLost ? 1 : 0) && !top.isAsking)
        flow.close()
    }

    /// Closed in the last moment, so macOS never asks. The pop-ups must not wait for ever.
    @Test func setupIsClosedBeforeMacOSAsks() async throws {
        let fake = FakeController(), flow = setup(fake, seen: true)
        flow.start()
        flow.enterPassword()
        try await wait("it begins") { top.isAsking }
        flow.close()
        try await wait("it is over") { !top.isAsking }
        #expect(!fake.ran.contains(.keepAwake) && !flow.looksAway)
    }

    /// The window was closed while macOS asked, or the menu asked. Opened now, setup waits for the same answer.
    @Test func setupIsOpenedWhileMacOSAsks() async throws {
        let fake = FakeController(steps: [.keepAwake: .working]), flow = setup(fake, seen: true)
        flow.start()
        #expect(flow.page == .password && flow.looksAway)
        try await wait("the answer") { !flow.looksAway }
        flow.close()
        let removing = FakeController(), other = setup(removing, seen: true)
        other.start()
        removing.removal = .running
        other.enterPassword()
        #expect(!other.looksAway, "Settings is asking for it")
        other.close()
    }

    /// Covered, minimized or on another desktop, a window doesn't count.
    @Test(arguments: [true, false]) func setupKnowsWhetherItIsSeen(seen: Bool) async throws {
        let flow = SetupFlow(controller: FakeController())
        flow.isSeen = !seen
        _ = Accessible.elements(SetupView(flow: flow) {}.environment(\.moving, seen))
        #expect(flow.isSeen == seen)
    }

    /// The real button in Settings, and a "no" at the password.
    @Test func removing() async throws {
        let fake = FakeController(), hanger = YawnPopUp.hanger
        fake.removalEnds = .no      // anything else would open the window
        var asked = false
        fake.whenAsked = { asked = true; #expect(hanger.isAsking && !hanger.hangs) }
        let start = ContinuousClock.now
        #expect(Accessible.press("Remove Yawn", in: SettingsView(controller: fake, asking: true).environment(\.moving, true)))
        try await wait("macOS asks") { asked }
        #expect(start.duration(to: .now) >= Motion.lookAway, "the pillow needs the time")
        try await wait("over") { !hanger.isAsking }
        #expect(!hanger.hangs)
    }

    @Test func removingWaitsForTheOtherPassword() {
        func isOn(_ button: String, _ state: StepState) -> Bool? {
            Accessible.elements(SettingsView(controller: FakeController(steps: [.keepAwake: state]), asking: true)).first { $0.label == button }?.isOn
        }
        #expect(isOn("Remove Yawn", .working) == false && isOn("Cancel", .working) == true && isOn("Remove Yawn", .done) == true)
    }

    // MARK: - At the top

    /// The menu's button, with an old helper or none. A window that is open meanwhile doesn't look away.
    @Test(arguments: [true, false], [true, false]) func enterPasswordInTheMenu(isUpdate: Bool, withSetup: Bool) async throws {
        let fake = FakeController(steps: isUpdate ? [:] : [.keepAwake: .needsYou("")])
        fake.helperIsOutdated = isUpdate
        fake.delay = .zero
        let flow = setup(fake, seen: withSetup)
        if withSetup { flow.start() }
        try await pressAtTheTop("Enter password", fake) { #expect(!flow.looksAway) }
        flow.close()
    }

    @Test func turnSleepBackOnInTheMenu() async throws {
        try await pressAtTheTop("Turn sleep back on", SleepIsOffTests.off(oldHelper: true))
    }

    /// The password was right, but sleep is still off. The menu says why, also if there was only a pop-up.
    @Test(arguments: [true, false]) func theMenuSaysWhySleepIsStillOff(fromMenu: Bool) async throws {
        let fake = SleepIsOffTests.off(oldHelper: true)
        fake.delay = .zero
        fake.sleepEnds = .failed
        top.controller = fake
        top.openMenu()
        let ask = top.ask(.yawn(.sleep))
        if !fromMenu { top.stage.show(.ask(ask)) }
        pass(2)
        if fromMenu { try #require(top.stage.card?.main).press() } else { ask.buttons[0].press() }
        try await wait("macOS asked") { fake.sleepTrouble == .failed && top.stage.springs.shut.target == 0 }
        for _ in 0..<60 { try await Task.sleep(for: .milliseconds(5)); pass(0.1) }
        #expect(top.stage.isMenu && top.stage.card?.words.text == "Yawn couldn’t turn it back on.")
    }

    private func pressAtTheTop(_ title: String, _ fake: FakeController, _ whileAsked: @escaping () -> Void = {}) async throws {
        fake.delay = .zero
        top.controller = fake
        top.openMenu()
        pass(1)
        var tops: [Bool] = []
        fake.whenAsked = { tops.append(looksAway()); whileAsked() }
        try #require(top.stage.card?.choices.first { $0.title == title }).press()
        try await wait("macOS asked") { fake.steps[.keepAwake] == .done && top.stage.springs.shut.target == 0 }
        #expect(tops == [true])
        try looksBackAndGoes()
    }

    /// Everyone else sees it in the pillow's face. After Cancel nothing has changed.
    @Test(arguments: [(StepState.done, ["Yawn can keep your Mac awake."]), (.failed("macOS didn't start Yawn's helper."), ["macOS didn’t start Yawn’s helper."]),
                      (.failed(""), ["That didn’t work"]), (.needsYou(""), [])]) func voiceOverHearsHowThePasswordEnded(ends: StepState, words: [String]) async throws {
        let fake = FakeController(steps: [.keepAwake: .needsYou("")])
        fake.results[.keepAwake] = [ends]
        fake.delay = .zero
        var said: [String] = [], asked = false
        top.say = { said.append($0) }
        top.controller = fake
        top.openMenu()
        pass(1)
        fake.whenAsked = { asked = true }
        try #require(top.stage.card?.choices.first { $0.title == "Enter password" }).press()
        try await wait("the answer") { asked && top.stage.springs.shut.target == 0 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(said == words)
        try looksBackAndGoes()
    }

    /// Pressing "Turn it on" changes the words above it, and the button is gone.
    @Test func voiceOverHearsWhatChangesInTheOpenMenu() async throws {
        let fake = FakeController(status: .init(decision: .allowSleep(.turnedOff)), steps: [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .done])
        var said: [String] = []
        top.say = { said.append($0) }
        top.controller = fake
        top.openMenu()
        top.followStatus()
        pass(1)
        #expect(said.isEmpty, "it's on the screen from the start")
        // Somebody may use this Mac meanwhile.
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        fake.status = .init(decision: .hold(.agentsWorking), workingAgents: [.claude])
        try await wait("says it") { !said.isEmpty }
        fake.opensAtLogin = false       // nothing that the menu shows
        fake.status = .init(decision: .hold(.agentsWorking), workingAgents: [.claude, .claude])
        try await Task.sleep(for: .milliseconds(30))
        #expect(said == ["Your Mac is staying awake. Claude Code is working."])
    }

    @Test(arguments: [YawnNeed.password, .sleep]) func thePopUp(need: YawnNeed) async throws {
        let fake = SleepIsOffTests.off(oldHelper: true)
        fake.delay = .zero
        top.controller = fake
        top.openMenu()
        let ask = top.ask(.yawn(need))
        top.stage.show(.ask(ask))
        pass(2)
        var tops: [Bool] = []
        fake.whenAsked = { tops.append(looksAway()) }
        ask.buttons[0].press()
        try await wait("macOS asked") { fake.steps[.keepAwake] == .done && top.stage.springs.shut.target == 0 }
        #expect(tops == [true])
        try looksBackAndGoes()
    }

    /// Setup's pillow has just arrived under the icon, and somebody presses the icon at once.
    @Test func theIconOnlyWinksWhileSetupSaysHello() {
        top.controller = FakeController()
        top.hello(on: nil)
        #expect(IconMotion.shared.isShowingWink)
        pass(0.5)
        top.openMenu()
        pass(5)
        #expect(top.stage.isMenu && !IconMotion.shared.isShowingWink)
        IconMotion.shared.isShowingWink = false     // the other tests share it
    }

    /// What Settings says counts at once for the open menu, and for the next one from the start.
    @Test func theMenuKeepsTheChosenTheme() async throws {
        let fake = FakeController()
        top.controller = fake
        top.openMenu()
        #expect(top.window != nil && top.window?.appearance == nil, "follows macOS")
        for (theme, name) in [(Theme.dark, NSAppearance.Name.darkAqua), (.light, .aqua), (.system, nil), (.dark, .darkAqua)] {
            fake.settings.theme = theme
            try await wait("\(theme)") { top.window?.appearance?.name == name }
        }
        top.stage.hide()
        pass(2)
        #expect(!top.hangs)
        top.openMenu()
        #expect(top.window?.appearance?.name == .darkAqua)
    }

    /// While macOS asks, it is turned away and goes on breathing.
    @Test func theOneAtTheTopBreathes() async throws {
        top.controller = FakeController()
        top.openMenu()
        top.stage.isCalm = false        // on a Mac with Reduce Motion it wouldn't breathe
        pass(2)
        func picture() throws -> Data {
            let stage = top.stage, view = Canvas { context, _ in stage.draw(in: context, Sky(.light)) }.frame(width: PopUpStage.size.width, height: PopUpStage.size.height)
            return try #require(ImageRenderer(content: view).cgImage?.dataProvider?.data as Data?)
        }
        var pictures: [Data] = []
        await top.whileLookingAway(inWindow: false, worked: { $0 }) {
            pass(2)
            #expect(top.stage.springs.shut.x > 0.999 && top.stage.springs.away.x > 0.999)
            for _ in 0..<2 { if let new = try? picture() { pictures.append(new) }; pass(1) }
            return true
        }
        #expect(pictures.count == 2 && pictures.first != pictures.last)
    }

    // MARK: - Both

    /// The new helper takes a moment to start, and Remove Yawn is pressed meanwhile. The one at the top makes room.
    @Test func aWindowTakesOver() async throws {
        var first: CheckedContinuation<Void, Never>?
        let work = Task { await top.whileLookingAway(inWindow: false, worked: { $0 }) { await withCheckedContinuation { first = $0 }; return true } }
        try await wait("the first") { first != nil }
        #expect(looksAway())
        await top.whileLookingAway(inWindow: true, worked: { $0 }) {
            #expect(!top.hangs)
            first?.resume()
            _ = await work.value
            #expect(!top.hangs && top.isAsking, "the first one is over, the window still looks away")
            return true
        }
        #expect(!top.hangs && !top.isAsking)
    }

    @Test func theTopStaysAwayWhileAWindowLooksAway() async throws {
        await top.whileLookingAway(inWindow: true, worked: { $0 }) {
            await top.whileLookingAway(inWindow: false, worked: { $0 }) { #expect(!top.hangs); return true }
            #expect(!top.hangs && top.isAsking)
            return true
        }
        #expect(!top.isAsking)
    }

    /// An agent asks while macOS asks for the password. That is shown afterwards.
    @Test func aPopUpWaitsUntilTheWindowIsDone() async throws {
        let place = try await Place(nil), keeper = place.keeper
        top.controller = FakeController()
        top.keeper = keeper
        await top.whileLookingAway(inWindow: true, worked: { $0 }) {
            #expect(keeper.popUp == nil, "that one was there before")
            place.session = "b"
            for _ in 0..<200 where keeper.popUp == nil { try? await Task.sleep(for: .milliseconds(5)); place.pass(1) }
            #expect(keeper.popUp != nil && !top.hangs)
            return true
        }
        #expect(top.hangs && top.stage.isOpen && !top.isAsking)
        if case .ask = top.stage.content {} else { Issue.record("it asks") }
        keeper.stop()
    }

    /// However often the pillow has looked away before.
    @Test func voiceOverHearsEachPopUpOnce() async throws {
        let place = try await Place(nil), keeper = place.keeper
        func next(_ session: String) async {
            place.session = session
            for _ in 0..<200 where keeper.popUp == nil { try? await Task.sleep(for: .milliseconds(5)); place.pass(1) }
            #expect(keeper.popUp != nil)
        }
        var said: [String] = []
        top.say = { said.append($0) }
        top.controller = FakeController()
        top.keeper = keeper
        top.followPopUp()
        for session in ["b", "c", "d"] {
            await top.whileLookingAway(inWindow: true, worked: { $0 }) { await next(session); return true }
        }
        said = []
        keeper.close()
        await next("e")
        try await wait("says it") { !said.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(said.count == 1)
        keeper.stop()
    }
}
