import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Setup's real window and what moves it, played from step to step. Its window only says that it is on the screen.
@MainActor struct PlayedTests {
    @MainActor final class Pretend: NSWindow {
        private var isShown = false, isSmallInDock = false
        /// How often it came to the front.
        private(set) var came = 0
        convenience init() { self.init(contentRect: .zero, styleMask: HostWindow.style, backing: .buffered, defer: true) }
        override var isVisible: Bool { isShown && !isSmallInDock }
        override var isMiniaturized: Bool { isSmallInDock }
        override func miniaturize(_ sender: Any?) { isSmallInDock = true }
        override func deminiaturize(_ sender: Any?) {
            isSmallInDock = false
            NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: self)
        }
        override func orderFrontRegardless() { isShown = true; came += 1 }
        override func makeKeyAndOrderFront(_ sender: Any?) { orderFrontRegardless() }
        override func order(_ place: NSWindow.OrderingMode, relativeTo other: Int) { isBehind = place == .below; isShown = true }
        private(set) var isBehind = false
        override func makeKey() {}
        override func close() { super.close(); isShown = false }
    }

    /// The same as `YawnWindows.showSetup` does.
    @MainActor private final class Play {
        let fake: FakeController, flow: SetupFlow, window = Pretend(), host: HostWindow
        var mover: BesideMover?

        init(_ fake: FakeController, _ pace: SetupFlow.Pace, phoneAgain: Bool = false) {
            self.fake = fake
            fake.delay = .milliseconds(1)
            flow = SetupFlow(controller: fake, pace: pace, phoneAgain: phoneAgain)
            var fit: (CGSize) -> Void = { _ in }
            host = HostWindow(title: "Test", resizes: true, window: window) { [flow] close in SetupWindow(flow: flow, fit: { fit($0) }, onClose: close) }
            mover = BesideMover(host, flow)
            mover?.isCalm = { true }
            fit = { [weak self] in self?.mover?.fit($0) }
            window.collectionBehavior = Self.usual
            // Otherwise a click of whoever sits at this Mac counts as one of the test.
            (host.front.pressed, host.front.holdsKey) = ({ _ in false }, { false })
            flow.cameBack = { [host] in host.show() }
            flow.end = { [window] in window.close() }
            host.onClose = { [weak self] in self?.mover?.stop(); self?.mover = nil; self?.flow.close() }
            host.show()
        }

        static let usual: NSWindow.CollectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        var isBig: Bool { window.frame.size == SetupView.size && host.front.level == .normal && window.collectionBehavior == Self.usual }
        /// And the pretend step has begun, or it would write over what a test says next.
        var isSmall: Bool { fake.steps[.phone] != .working && window.frame.width == SmallSetup.width && window.level == .floating && window.collectionBehavior.contains(.canJoinAllSpaces) }
    }

    init() throws {
        // A program without an app around it can't come to the front, so the user notices nothing.
        try #require(NSApplication.shared.activationPolicy() == .prohibited)
    }

    private let quick = SetupFlow.Pace(lookAway: .milliseconds(1), look: .milliseconds(30), done: .milliseconds(20), search: .milliseconds(5), reopen: .seconds(60))

    private func wait(_ what: Comment, _ play: Play? = nil, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() {
            play?.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(done(), what)
    }

    /// Its level is only high for a moment.
    private func settles(_ play: Play) async throws { try await wait("back on the usual level", play) { play.window.level == .normal } }

    private func atThePhone(_ shortcut: PhoneShortcut = .open(mayReplace: false)) -> FakeController {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.results[.phone] = [.needsYou("")]
        fake.shortcuts = [shortcut]
        return fake
    }

    @Test func fromShortcutsToTheSwitch() async throws {
        let play = Play(atThePhone(), quick)
        play.flow.start()
        #expect(play.isBig)
        try await wait("small", play) { play.isSmall }
        play.fake.shortcutWasAdded()
        try await wait("big again", play) { play.isBig && play.flow.phonePart == .press }
        try await settles(play)
        let came = play.window.came
        play.fake.steps[.phone] = .done
        try await wait("the switch", play) { play.flow.phonePart == .automate }
        #expect(play.flow.stars.contains(.phone) && play.isBig && play.window.came > came)
        try await settles(play)
        play.fake.lastPhoneAutomation = Date()
        try await wait("the end", play) { play.flow.page == .finish }
        try await settles(play)
        #expect(play.isBig)
        play.window.close()
    }

    /// Yawn can't always see that the shortcut was added. Then the star, the next words and the way back come at once.
    @Test func pressedWhileTheWindowIsStillSmall() async throws {
        let play = Play(atThePhone(.open(mayReplace: true)), quick)
        play.flow.start()
        try await wait("small", play) { play.isSmall }
        play.fake.steps[.phone] = .done
        try await wait("the switch", play) { play.flow.phonePart == .automate && play.isBig }
        #expect(play.flow.stars.contains(.phone) && !play.flow.movesOn)
        try await settles(play)
        #expect(play.isBig && play.flow.phonePart == .automate, "one press never counts twice")
        play.window.close()
    }

    @Test func notNowAndTheRedButton() async throws {
        let play = Play(atThePhone(), quick)
        play.flow.start()
        try await wait("small", play) { play.isSmall }
        play.flow.skip()
        try await wait("big again", play) { play.isBig && play.flow.page == .finish }
        try await settles(play)
        play.window.close()

        let closed = Play(atThePhone(), quick)
        closed.flow.start()
        try await wait("small", closed) { closed.isSmall }
        weak let mover = closed.mover
        closed.window.close()
        try await wait("nothing looks for the other app any more") { mover == nil }
        let came = closed.window.came
        try await Task.sleep(for: .milliseconds(400))
        #expect(!closed.window.isVisible && closed.window.came == came && closed.flow.sentTo == nil)
    }

    /// It is in front of everything, so someone may put it into the Dock while the browser downloads.
    @Test func minimizedWhileItIsSmall() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded])
        fake.results = [.claude: [.notNeeded], .codex: [.notNeeded], .phone: [.needsYou("")]]
        let play = Play(fake, quick)
        play.flow.start()
        play.flow.gets(.codex)
        try await wait("small", play) { play.isSmall }
        play.window.miniaturize(nil)
        fake.results[.claude] = [.needsYou("")]
        try await wait("found it", play) { play.flow.sentTo == nil }
        try await wait("big again", play) { play.isBig && play.window.isVisible }
        play.window.close()
    }

    /// The first message was never sent, and after ten minutes nobody waits for it any more. The user has long been typing
    /// somewhere else, so Yawn must not take the front and the keyboard.
    @Test(arguments: [false, true]) func theFirstMessageThatWasNeverSentTakesNothingAway(isInYawn: Bool) async throws {
        let fake = AlwaysOnTests.fake(.added(.claude), [.claude]), play = Play(fake, quick)
        play.host.front.isActive = { isInYawn }
        play.host.front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .zero)] }
        play.flow.start(at: .alwaysOn)
        try await settles(play)
        fake.agentAdding = .trying(.claude)
        try await wait("small", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        let came = play.window.came
        fake.agentAdding = .closed
        try await wait("big again", play) { play.isBig }
        try await settles(play)
        #expect((play.window.came > came) == isInYawn && play.window.isBehind != isInYawn)
        // On the last page it comes back as always.
        play.flow.skip()
        #expect(play.flow.page == .finish)
        play.flow.openRemoteControl(for: .claude)
        try await wait("small again", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        let then = play.window.came
        play.flow.comeBack()
        try await wait("the last page", play) { play.isBig && play.window.came > then }
        play.window.close()
    }

    /// Ten minutes weren't enough in the browser. The user may be typing there, or be in another app by now.
    @Test(arguments: [false, true]) func aSignInThatTookTooLongTakesNothingAway(isInYawn: Bool) async throws {
        let fake = AlwaysOnTests.fake(), play = Play(fake, quick)
        play.host.front.isActive = { isInYawn }
        play.host.front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .zero)] }
        play.flow.start(at: .alwaysOn)
        try await settles(play)
        fake.agentAdding = .steps(.chatgpt, address: "https://wake.example.com/mcp")
        try await wait("small", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        let came = play.window.came
        fake.agentAdding = .failed(.notFinished, .chatgpt)
        try await wait("big again", play) { play.isBig }
        try await settles(play)
        #expect((play.window.came > came) == isInYawn && play.window.isBehind != isInYawn)
        play.window.close()
    }

    /// The guide for Dots is at the left edge, where it doesn't cover ChatGPT's form. The others stay at the right one.
    @Test(arguments: WakePlatform.allCases) func whereItWaitsForTheBrowser(agent: WakePlatform) async throws {
        let fake = AlwaysOnTests.fake(), play = Play(fake, quick)
        play.flow.start(at: .alwaysOn)
        try await settles(play)
        fake.agentAdding = .steps(agent, address: "https://wake.example.com/mcp")
        try await wait("small", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        #expect(DotsGuideTests.isAtTheLeft(play.window) == (agent == .chatgpt), "\(play.window.frame)")
        play.window.close()
    }

    /// Yawn may not be the active app yet when the button does its work.
    @Test func backFromTheFirstMessageStaysInFront() async throws {
        let fake = AlwaysOnTests.fake(.added(.claude), [.claude]), play = Play(fake, quick)
        play.host.front.isActive = { false }
        play.host.front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .zero)] }
        play.flow.start(at: .alwaysOn)
        try await settles(play)
        fake.agentAdding = .trying(.claude)
        try await wait("small", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        let came = play.window.came
        play.flow.stopAdding()
        fake.agentAdding = .closed
        try await wait("big again", play) { play.isBig }
        #expect(play.window.came > came && !play.window.isBehind)
        play.window.close()
    }

    /// Whoever put it into the Dock finds it there.
    @Test func theFirstMessageThatWasNeverSentLeavesTheDockAlone() async throws {
        let fake = AlwaysOnTests.fake(.added(.claude), [.claude]), play = Play(fake, quick)
        play.host.front.isActive = { false }
        play.host.front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .zero)] }
        play.flow.start(at: .alwaysOn)
        try await settles(play)
        fake.agentAdding = .trying(.claude)
        try await wait("small", play) { play.window.level == .floating && play.window.frame.width == SmallSetup.width }
        play.window.miniaturize(nil)
        fake.agentAdding = .closed
        try await wait("big again", play) { play.isBig }
        #expect(play.window.isMiniaturized && !play.window.isBehind)
        play.window.close()
    }

    /// Put into the Dock right before setup opens Shortcuts. Whoever takes it out again needs the small one.
    @Test func minimizedBeforeItGetsSmall() async throws {
        let play = Play(atThePhone(), quick)
        play.window.miniaturize(nil)
        play.flow.start()
        try await wait("Shortcuts is open", play) { play.flow.sentTo == .shortcuts && play.fake.steps[.phone] == .needsYou("") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!play.window.isVisible, "the user put it there")
        play.window.deminiaturize(nil)
        try await wait("small", play) { play.isSmall }
        play.fake.shortcutWasAdded()
        try await wait("big again", play) { play.isBig && play.flow.phonePart == .press }
        play.window.close()
    }

    enum Way: CaseIterable { case sent, closed, noAirDrop, next, press, notNow, redButton }

    /// macOS's AirDrop window belongs to Yawn. However that ends, setup is big again, and nothing goes on behind it.
    @Test(arguments: Way.allCases, [false, true]) func everyWayOutOfAirDrop(way: Way, isInDock: Bool) async throws {
        let fake = atThePhone(.added)
        fake.phoneShortcut = .added
        fake.sendings = way == .sent ? [.sent] : way == .closed ? [.closed] : way == .noAirDrop ? [.notPossible] : []
        if way == .noAirDrop { fake.shortcuts = [.added, .code] }
        var pace = quick
        (pace.look, pace.offer, pace.listen) = (.milliseconds(300), .milliseconds(60), .milliseconds(60))
        let play = Play(fake, pace)
        play.flow.start()
        try await wait("the press", play) { play.flow.phonePart == .press && fake.steps[.phone] == .needsYou("") }
        try await settles(play)
        play.flow.sendShortcut()
        try await wait("small", play) { play.window.frame.width == SmallSetup.width && play.window.collectionBehavior.contains(.canJoinAllSpaces) }
        #expect(play.window.level == .normal, "macOS's window opens later and has to stay on top")
        if fake.sendings.isEmpty { try await wait("AirDrop is open", play) { fake.sent == 1 && play.flow.hasNext } }
        if isInDock { play.window.miniaturize(nil) }
        switch way {
        case .sent, .closed, .noAirDrop: break
        case .next: play.flow.next()
        case .press: fake.steps[.phone] = .done
        case .notNow: play.flow.skip()
        case .redButton: play.window.close()
        }
        if way == .redButton {
            try await wait("over") { fake.sendingsEnded == 1 && play.mover == nil }
        } else {
            try await wait("big again", play) { play.isBig && play.window.isVisible && play.flow.sentTo == nil }
            try await settles(play)
            #expect(play.isBig && fake.sendingsEnded == ([.sent, .closed, .noAirDrop].contains(way) ? 0 : 1))
        }
        #expect(play.flow.phonePart == (way == .noAirDrop ? .code : way == .press ? .automate : [.notNow, .redButton].contains(way) ? .send : .press))
        if way == .notNow || way == .redButton {
            var said: [String] = []
            play.flow.announce = { said.append($0) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(said.isEmpty && !play.flow.isSlow, "its clocks have stopped")
        }
        play.window.close()
    }

    @Test func smallAfterANewKeyToo() async throws {
        let fake = atThePhone()
        fake.steps[.phone] = .done
        fake.phoneIsPaired = true
        let play = Play(fake, quick, phoneAgain: true)
        play.flow.start()
        play.flow.askAboutNewKey()
        play.flow.makeNewKey()
        try await wait("Shortcuts opened", play) { play.flow.newKey == .made && play.flow.phonePart == .add }
        try await wait("small", play) { play.isSmall }
        fake.shortcutWasAdded()
        try await wait("big again", play) { play.isBig && play.flow.phonePart == .press }
        play.window.close()
    }

    /// From the menu bar, while setup is still open.
    @Test(arguments: [false, true], [Removal.left(["Something"]), .done("Something")]) func yawnIsRemovedMeanwhile(isSmall: Bool, end: Removal) async throws {
        let play = Play(atThePhone(), quick)
        if isSmall {
            play.flow.start()
            try await wait("small", play) { play.isSmall }
        } else {
            play.flow.start(at: .finish)
        }
        play.fake.removal = .running
        try await Task.sleep(for: .milliseconds(50))
        #expect(play.window.isVisible, "the user may still say no")
        play.fake.removal = .no
        try await Task.sleep(for: .milliseconds(50))
        #expect(play.window.isVisible)
        play.fake.removal = end
        try await wait("setup is gone", play) { !play.window.isVisible }
    }

    /// Someone reads the first page and decides against it. Nothing of setup may stay beside the last page.
    @Test func yawnIsRemovedBeforeSetupBegan() async throws {
        let play = Play(FakeController(steps: [:]), quick)
        #expect(play.flow.page == .welcome && play.window.isVisible)
        play.fake.removal = .running
        try await Task.sleep(for: .milliseconds(50))
        #expect(play.window.isVisible, "the user may still say no")
        play.fake.removal = .done("Something")
        try await wait("setup is gone", play) { !play.window.isVisible }
    }

    // MARK: - The password

    /// macOS asks a moment after a window came to the front, or while the small one is in front of everything. None of Yawn's
    /// windows may be on a higher level than others then. In a process of its own, because meanwhile no window comes to the
    /// front, also not those of other tests.
    @Test(arguments: [false, true]) func nothingLiesOnMacOSsWindow(isSmall: Bool) async {
        await #expect(processExitsWith: .exitCode(7)) { [isSmall] in
            try await PlayedTests().nothingLiesOnIt(isSmall)
            exit(7)
        }
    }

    private func nothingLiesOnIt(_ isSmall: Bool) async throws {
        let play = Play(atThePhone(), quick)
        if isSmall {
            play.flow.start()
            try await wait("small", play) { play.isSmall }
        }
        #expect(play.window.level == .floating)
        let after = AroundPassword.begin([play.host])
        #expect(play.window.level == .normal)
        try await Task.sleep(for: .milliseconds(150))
        #expect(play.window.level == .normal, "nothing puts it back meanwhile")
        after()
        #expect(play.window.level == (isSmall ? .floating : .normal))
        play.window.close()
    }

    /// Settings or the menu asks for the password, and the user goes on in setup, which sends them to another app. The window
    /// gets small at once, but only goes above other apps when macOS's window is gone.
    @Test func gettingSmallWaitsForThePassword() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try await PlayedTests().getsSmallMeanwhile()
            exit(7)
        }
    }

    private func getsSmallMeanwhile() async throws {
        let play = Play(atThePhone(), quick)
        let after = AroundPassword.begin([play.host]), came = play.window.came
        play.flow.start()
        try await wait("small", play) { play.window.frame.width == SmallSetup.width && play.fake.steps[.phone] == .needsYou("") }
        #expect(play.window.level == .normal && play.window.came == came, "it could lie on macOS's window")
        after()
        #expect(play.isSmall)
        play.fake.steps[.phone] = .done
        try await wait("big again", play) { play.isBig }
        play.window.close()
    }

    // MARK: - From Settings

    /// Codex was skipped, "Yawn is ready" is still open, and the menu's button leads back to Codex. A last page with something
    /// left to do stays.
    @Test func theLastPageMakesRoomForFinishSetup() async throws {
        let play = Play(FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .needsYou("Trust all"), .phone: .notNeeded]), quick)
        play.flow.start(at: .finish)
        let card = MenuCard(play.fake, enterPassword: {}, openSetup: {}, openSettings: {})
        #expect(play.flow.ending == .ready && card.main?.title == "Finish setup")
        #expect(YawnWindows.isInTheWay(play.flow, phoneAgain: false))
        play.fake.steps[.claude] = .waiting
        #expect(play.flow.ending == .notConnected && !YawnWindows.isInTheWay(play.flow, phoneAgain: false))
        #expect(YawnWindows.isInTheWay(play.flow, phoneAgain: true), "Set up beside the iPhone, in Settings")
        play.window.close()
    }

    /// Claude Code was reset while the iPhone's page is still open somewhere. That page never comes to the agents, so "Connect again" would
    /// only bring it to the front.
    @Test func theIPhonesPageMakesRoomForConnectAgain() async throws {
        for fromSettings in [true, false] {
            let fake = atThePhone(), flow = SetupFlow(controller: fake, pace: quick, phoneAgain: fromSettings)
            flow.start()
            #expect(flow.page == .phone && YawnWindows.isInTheWay(flow, phoneAgain: false, only: [.claude]))
            #expect(!YawnWindows.isInTheWay(flow, phoneAgain: false), "the menu leads back to it")
            flow.close()
        }
        // This one is about the agents already, but maybe not about all of them.
        let flow = SetupFlow(controller: FakeController(steps: [.keepAwake: .done, .codex: .needsYou("Trust all")]), pace: quick, only: [.codex])
        flow.start()
        #expect(flow.page == .agents && !YawnWindows.isInTheWay(flow, phoneAgain: false, only: [.codex]))
        #expect(YawnWindows.isInTheWay(flow, phoneAgain: false, only: [.claude]))
        flow.close()
    }

    /// "Yawn is ready" is still open, and in Settings the user clicks "Set up" beside the iPhone. A page that isn't done stays.
    @Test func theLastPageMakesRoomForTheIPhone() async throws {
        let play = Play(FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done]), quick)
        play.flow.start(at: .finish)
        #expect(play.flow.ending == .ready)
        #expect(YawnWindows.isInTheWay(play.flow, phoneAgain: true))
        play.window.close()
        #expect(play.fake.finished && play.fake.phoneStepsClosed == 0)
        let other = Play(atThePhone(), quick)
        other.flow.start()
        #expect(other.flow.page == .phone && !YawnWindows.isInTheWay(other.flow, phoneAgain: true) && !YawnWindows.isInTheWay(nil, phoneAgain: true))
        other.window.close()
    }

    /// Shortcuts lies on Settings after the steps for the iPhone. Yawn isn't the active app, because the last thing was a tap on the iPhone.
    @Test(arguments: [(false, false), (true, false), (true, true)]) func settingsIsInFrontAfterTheSteps(clicks: Bool, closes: Bool) {
        let window = Pretend(), below = Pretend(), steps = HostWindow(title: "Test", window: window) { _ in EmptyView() }, settings = HostWindow(title: "Test", window: below) { _ in EmptyView() }
        var clicked = false, flow: SetupFlow? = SetupFlow(controller: FakeController(steps: [.keepAwake: .done]), phoneAgain: true)
        for front in [steps.front, settings.front] { (front.isActive, front.holdsKey, front.pressed) = ({ false }, { false }, { _ in clicked }) }
        flow.map { YawnWindows.leadBack($0, from: steps) { settings } }
        flow?.start()
        settings.show()
        steps.show()
        let came = below.came
        clicked = clicks
        if closes { flow?.skip() } else { flow?.end() }
        #expect(!window.isVisible && below.came == came + (clicks && !closes ? 0 : 1))
        weak let left = flow
        flow?.close()
        flow = nil
        #expect(left == nil)
        below.close()
    }

    /// Whatever happens while it is open.
    @Test func settingsNeverChangesItsSize() async throws {
        let fake = SettingsTests.full(false)
        let host = HostWindow(title: "Test") { _ in SettingsView(controller: fake, place: .phone) }
        let before = host.window.frame
        #expect(before.width > 700 && before.height > 400)
        for change in [{ fake.phoneTrouble = .vpnOrCable }, { fake.ownServer = "https://example.com" }, { fake.agentAdding = .steps(.chatgpt, address: "x") }, { fake.agentAdding = .closed },
                       { fake.phoneIsTaken = true }, { fake.steps[.phone] = .notNeeded }, { fake.removal = .running }, { fake.removal = .left(SettingsTests.manyLeft) }] {
            change()
            for _ in 0..<5 { host.window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(host.window.frame == before)
        }
        #expect(!host.window.isVisible)
    }

    // MARK: - Going somewhere else

    /// Yawn came to the front, and the user goes right back to the other app. Yawn only hears of that a little after the click,
    /// and later on a busy Mac. The time is pretended, so a busy Mac can't change what happens here.
    @Test(arguments: [false, true], [0.12, 0.7]) func aClickElsewhereIsRespected(isElsewhere: Bool, heardAfter: Double) async throws {
        let window = Pretend(), front = InFront(window), clicked = 0.25
        var time = 0.0
        front.now = { time }
        front.pause = { time += $0; await Task.yield() }
        front.pressed = { _ in time >= clicked }
        front.isActive = { !isElsewhere || time < clicked + heardAfter }
        front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .init(x: 0, y: 0, width: 900, height: 700))] }
        front.bring()
        try await wait("settled") { window.level == .normal }
        #expect(window.isBehind == isElsewhere && window.came == (isElsewhere ? 1 : 2))
    }

    /// ⌘, in Yawn's menu: Command goes up a moment after Settings has opened, and macOS may take longer to make Yawn the active
    /// app. Settings would lie behind the other app then. A click there still counts.
    @Test(arguments: [(false, false), (true, false), (false, true)]) func lettingGoOfCommandIsNoGoingElsewhere(clicks: Bool, staysDown: Bool) async throws {
        let window = Pretend(), front = InFront(window), up = staysDown ? 9.0 : 0.15, clicked = clicks ? 0.55 : 9
        var time = 0.0
        front.now = { time }
        front.pause = { time += $0; await Task.yield() }
        front.holdsKey = { time < up }
        front.pressed = { since in [up, clicked].contains { $0 > since && $0 <= time } }
        front.isActive = { false }
        front.screen = { [ScreenWindow(number: 7, pid: 1, frame: .init(x: 0, y: 0, width: 900, height: 700))] }
        front.bring()
        try await wait("settled") { window.level == .normal }
        #expect(window.isBehind == clicks && window.came == (clicks ? 1 : 2))
    }
}
