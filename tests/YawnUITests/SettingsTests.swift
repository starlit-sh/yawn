import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

@MainActor struct SettingsTests {
    /// What VoiceOver reads at a place, without the names of the places.
    static func read(_ fake: FakeController, _ place: SettingsView.Place) -> [String] { rows(Accessible.elements(SettingsView(controller: fake, place: place))) }
    /// The places are the only things that can be selected.
    static func rows(_ all: [Accessible.Element]) -> [String] {
        let said = all.map(\.label).filter { !$0.isEmpty }
        return Array(said.dropFirst((said.firstIndex(of: "Yawn") ?? -1) + 1))
    }

    /// Another Mac took over the iPhone that was set up here.
    @Test(arguments: [true, false]) func saysWhenTheIPhoneWakesAnotherMac(wasOurs: Bool) {
        let fake = FakeController()
        fake.phoneIsPaired = wasOurs
        func read() -> [String] { Self.read(fake, .phone) }
        let wakes = "Let my iPhone wake this Mac", again = "Set up iPhone again", first = "Set up iPhone"
        #expect(read().contains(wakes) == wasOurs && read().contains(wasOurs ? again : first) && !read().contains(SettingsView.taken))
        fake.phoneIsTaken = true
        #expect(read().contains(SettingsView.taken) == wasOurs, "without that it may also be an earlier Yawn on this Mac")
        #expect(!read().contains(wakes) && read().contains(first) && !read().contains(again))
        fake.settings.enabled = false
        #expect(!SettingsView(controller: fake).limitsCount)
    }

    @Test func theIPhoneSwitchShowsOnlyOncePaired() {
        let fake = FakeController()
        #expect(Self.read(fake, .phone) == ["Set up iPhone"])
        fake.phoneIsPaired = true
        #expect(Self.read(fake, .phone).first == SettingsView.wakes)
    }

    /// The names on the left.
    private static func places(_ fake: FakeController, _ open: SettingsView.Place = .agents) -> [String] {
        Accessible.elements(SettingsView(controller: fake, place: open)).map(\.label).filter { SettingsView.Place.allCases.map(\.title).contains($0) }
    }

    @Test func thereIsNoPlaceForAnIPhoneWithoutAnIPhonePart() {
        let fake = FakeController(steps: [.phone: .notNeeded])
        #expect(Self.places(fake, .phone) == ["Agents", "Battery and heat", "Yawn"])
        #expect(Self.read(fake, .phone) == Self.read(fake, .agents), "it was open, and then it's gone")
        for state in [StepState.waiting, .needsYou(""), .done] {
            fake.steps[.phone] = state
            #expect(Self.places(fake, .phone) == ["Agents", "iPhone", "Battery and heat", "Yawn"] && Self.read(fake, .phone).contains("Set up iPhone"))
        }
    }

    @Test func theUpdateSwitchIsHiddenIfYawnCannotUpdateItself() {
        let fake = FakeController(), row = "Update Yawn automatically"
        #expect(!Self.read(fake, .yawn).contains(row) && !Self.read(fake, .yawn).contains(SettingsView.cannotUpdate))
        for state in [true, false] {
            fake.updatesItself = state
            #expect(Self.read(fake, .yawn).contains(row))
        }
        fake.updatesItself = nil
        fake.accountCannotUpdate = true
        #expect(!Self.read(fake, .yawn).contains(row) && Self.read(fake, .yawn).contains(SettingsView.cannotUpdate), "says why instead")
    }

    @Test func theTelemetrySwitchIsHiddenIfNothingIsEverSent() {
        let fake = FakeController()
        #expect(!Self.read(fake, .yawn).contains(SettingsView.counting))
        for state in [true, false] {
            fake.countsThisMac = state
            #expect(Self.read(fake, .yawn).contains("Count this Mac") && Self.read(fake, .yawn).contains(SettingsView.counting))
        }
    }

    /// Everything Settings can offer, each at its place and in this order.
    @Test func everythingHasItsPlace() {
        let fake = Self.full(true)
        #expect(Self.places(fake) == ["Agents", "iPhone"] + (WakePlatform.offered.isEmpty ? [] : ["Cloud agents"]) + ["Battery and heat", "Yawn"])
        #expect(Self.read(fake, .agents) == ["Keep my Mac awake while agents work", "After an agent stops, stay awake for", "Show when an agent needs you"])
        #expect(Self.read(fake, .phone) == [SettingsView.wakes, PhoneTrouble.vpnOrCable.text, "Stay awake after", Wait.tap.spoken, Wait.open.spoken, "Set up iPhone again", "Lost your iPhone?", "Use your own server…"])
        #expect(Self.read(fake, .limits) == ["Let it sleep anyway when", "Battery drops to", "The Mac gets"])
        #expect(Self.read(fake, .yawn) == ["Open Yawn when your Mac starts", "Theme", "Update Yawn automatically", "Count this Mac", SettingsView.counting, "Remove Yawn…"])
        fake.offeredAgents = WakePlatform.allCases
        #expect(Self.read(fake, .cloud) == [WakeAgentWords.heading] + WakePlatform.allCases.map { "Connect \($0.agent)" })
    }

    /// A copy that somebody built has no updates, isn't counted, and has no iPhone at first.
    @Test func aCopyWithoutUpdatesHasLessToOffer() {
        let fake = FakeController()
        #expect(Self.places(fake) == ["Agents", "iPhone", "Battery and heat", "Yawn"])
        #expect(Self.read(fake, .phone) == ["Set up iPhone"] && Self.read(fake, .yawn) == ["Open Yawn when your Mac starts", "Theme", "Remove Yawn…"])
    }

    @Test func opensAtTheAgentsAndGoesWhereSomeoneClicks() {
        let fake = Self.full(false)
        fake.offeredAgents = WakePlatform.allCases
        let view = SettingsView(controller: fake)
        func chosen(_ presses: [String]) -> [String] { Accessible.elements(view, after: presses).filter(\.isSelected).map(\.label) }
        #expect(chosen([]) == ["Agents"])
        for place in SettingsView.Place.allCases {
            #expect(chosen([place.title]) == [place.title])
            #expect(chosen([place.title, "Agents"]) == ["Agents"])
        }
        #expect(Accessible.elements(view, after: ["Battery and heat"]).contains { $0.label == "Battery drops to" })
    }

    /// VoiceOver comes to it first, and it can't be chosen like the places below it. Only the question before Yawn is removed has no list.
    @Test(arguments: 0..<7) func settingsStandsAboveThePlaces(screen: Int) throws {
        let (room, scale) = Self.screens[screen]
        for (name, var view) in Self.states {
            view.room = room
            let scaled = view.environment(\.textScale, scale), parts = Accessible.elements(scaled).filter { !$0.label.isEmpty }
            let titles = parts.filter { $0.label == "Settings" }
            guard let agents = parts.first(where: { $0.label == "Agents" }) else {
                #expect(titles.isEmpty, "\(name)")
                continue
            }
            let title = try #require(titles.first)
            #expect(titles.count == 1 && parts.first?.label == "Settings" && title.isHeading && !title.isSelected && !agents.isHeading, "\(name)")
            #expect(title.frame.maxY < agents.frame.minY && title.frame.minX == 22 + PlaceMenu.indent * scale, "\(name): \(title.frame) above \(agents.frame)")
        }
    }

    /// As high as the title on the right, and the first place is as high as the second row.
    @Test(arguments: [1, 14.0 / 13, 1.3]) func settingsIsBesideTheTitleOfThePage(scale: Double) throws {
        func parts(_ state: String) throws -> [Accessible.Element] {
            Accessible.elements(try #require(Self.states.first { $0.name == state }).view.environment(\.textScale, scale))
        }
        let connected = try parts("agent, added").filter(\.isHeading)
        #expect(connected.count == 2 && connected.first?.label == "Settings" && connected.first?.frame.minY == connected.last?.frame.minY)
        let agents = try parts("agents"), place = try #require(agents.first { $0.label == "Agents" }), row = try #require(agents.first { $0.label == Wait.agent.spoken })
        #expect(abs(place.frame.midY - row.frame.midY) < 1, "\(place.frame) beside \(row.frame)")
    }

    @Test func thePillStandsStillWithReduceMotion() { #expect(PlaceMenu.motion(still: true) == nil && PlaceMenu.motion(still: false) != nil) }

    /// Every sentence about something that is wrong can be found from the agents, where Settings opens.
    @Test func thePlacesSayWhereSomethingIsWrong() {
        func marked(_ change: (FakeController) -> Void) -> [String] {
            let fake = Self.full(false)
            fake.wakeAgents = [WakeAgentViewTests.agent(.claude)]
            change(fake)
            return Accessible.elements(SettingsView(controller: fake)).filter { $0.value == "Has a problem" }.map(\.label)
        }
        #expect(marked { _ in } == [])
        for trouble in [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey] {
            #expect(marked { $0.phoneTrouble = trouble } == ["iPhone"] && marked { $0.agentTrouble = trouble } == ["Cloud agents"])
        }
        #expect(marked { $0.agentThatStays = .grok } == ["Cloud agents"])
        #expect(marked { $0.lostAgents = [.grok] } == ["Cloud agents"])
        #expect(marked { $0.phoneIsTaken = true } == ["iPhone"])
        #expect(marked { ($0.phoneIsPaired, $0.phoneIsLost) = (false, true) } == ["iPhone"])
        #expect(marked { ($0.phoneIsPaired, $0.phoneIsLost, $0.settings.wakesFromPhone) = (false, true, false) } == [], "given up")
        #expect(marked { ($0.phoneIsPaired, $0.phoneTrouble, $0.steps[.phone]) = (false, .noServer, .waiting) } == [], "never set up")
        #expect(marked { $0.helperIsOutdated = true } == ["Battery and heat"])
        #expect(marked { ($0.helperIsOutdated, $0.settings.heatLimit) = (true, .serious) } == [])
        #expect(marked { ($0.updatesItself, $0.accountCannotUpdate) = (nil, true) } == ["Yawn"])
        #expect(marked { ($0.phoneTrouble, $0.agentTrouble, $0.helperIsOutdated, $0.updatesItself, $0.accountCannotUpdate) = (.helper, .helper, true, nil, true) }
            == ["iPhone", "Cloud agents", "Battery and heat", "Yawn"])
    }

    /// Every state that Settings can be in.
    static var states: [(name: String, view: SettingsView)] {
        func view(_ place: SettingsView.Place, trouble: Bool = false, _ change: (FakeController) -> Void = { _ in }) -> SettingsView {
            let fake = full(trouble)
            change(fake)
            return SettingsView(controller: fake, place: place)
        }
        func server(_ typed: String?, _ problem: ServerProblem? = nil) -> SettingsView {
            SettingsView(controller: full(true), place: .phone, opensServer: true, newServer: typed, serverProblem: problem)
        }
        let mine = "https://yawn-relay.example.workers.dev"
        let troubles = [.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey].map { (trouble: PhoneTrouble) in
            ("\(trouble) with a server", view(.phone) { ($0.phoneTrouble, $0.ownServer) = (trouble, mine) })
        }
        let problems = [.notAnAddress, .noAnswer, .offline, .setupIsOpen, .notSaved, .diskFull].map { (problem: ServerProblem) in ("\(problem)", server(mine, problem)) }
        let ends = [Removal.running, .left(["Delete the Wake Mac shortcut on your iPhone."]), .done("Now delete the Wake Mac shortcut on your iPhone."),
                    .done("If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive."), .left(manyLeft)]
            .map { removal in ("\(removal)", view(.yawn) { $0.removal = removal }) }
        return [
            ("bare", SettingsView(controller: FakeController())),
            ("off", view(.agents) { $0.settings.enabled = false }),
            ("only Antigravity", view(.agents) { $0.steps[.antigravity] = .done }),
            ("a new key", SettingsView(controller: full(false), place: .phone, asksAboutNewKey: true)),
            ("a new key with agents", { let view = SettingsView(controller: full(true), place: .phone, asksAboutNewKey: true); (view.controller as! FakeController).wakeAgents = WakePlatform.allCases.map { WakeAgentViewTests.agent($0) }; return view }()),
            ("phone off", view(.phone) { $0.settings.wakesFromPhone = false }),
            ("limits off", view(.limits) { ($0.settings.enabled, $0.settings.wakesFromPhone) = (false, false) }),
            ("no iPhone", view(.phone) { ($0.phoneIsPaired, $0.steps[.phone]) = (false, .waiting) }),
            ("lost", view(.phone) { ($0.phoneIsPaired, $0.phoneIsLost, $0.ownServer) = (false, true, mine) }),
            ("taken", view(.phone) { ($0.phoneIsTaken, $0.ownServer) = (true, mine) }),
            ("no iPhone part", view(.agents) { ($0.phoneIsPaired, $0.steps[.phone]) = (false, .notNeeded) }),
            ("no automation", view(.phone, trouble: true) { $0.sendsAutomation = false }),
            ("a long address", view(.phone) { $0.ownServer = longServer }),
            ("old helper", view(.limits) { $0.helperIsOutdated = true }),
            ("cannot update", view(.yawn) { ($0.updatesItself, $0.accountCannotUpdate) = (nil, true) }),
            ("trouble elsewhere", view(.agents, trouble: true) { ($0.helperIsOutdated, $0.updatesItself, $0.accountCannotUpdate) = (true, nil, true) }),
            ("empty field", server(nil)), ("typed", server(mine)),
            ("question", SettingsView(controller: full(true), place: .yawn, asking: true)),
        ] + SettingsView.Place.allCases.map { ("\($0)", view($0)) } + troubles + problems + ends + WakeAgentViewTests.states
    }

    static let longServer = "https://a-very-long-name-for-a-server.that-someone-made.example.workers.dev/and-more"
    /// All that can go wrong during the removal.
    static let manyLeft = ["Sleep may still be turned off. If no other app does that, run this in Terminal: sudo pmset -a disablesleep 0",
                           "Yawn’s helper is still on this Mac. It does nothing without Yawn.", "Remove Yawn in System Settings, under General > Login Items.",
                           "Yawn is still in Claude Code’s settings. That does nothing once the app is gone.", "Yawn is still in Codex’s settings. That does nothing once the app is gone.",
                           "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive.",
                           "Click Done, then drag Yawn to the Trash."]

    /// The room on a MacBook's screen beside and below the menu bar and the Dock.
    static let screens: [(room: CGSize, scale: Double)] = [
        (.init(width: 1430, height: 800), 1), (.init(width: 1430, height: 800), 14.0 / 13), (.init(width: 1430, height: 800), 1.3),     // 1440 x 900
        (.init(width: 1137, height: 636), 1.3), (.init(width: 1014, height: 520), 1), (.init(width: 1014, height: 520), 1.3),           // 1147 x 745, 1024 x 640
        (.init(width: 1014, height: 460), 1.3),     // 1024 x 640 with a big Dock
    ]

    @Test(arguments: 0..<7) func theWindowKeepsItsSizeAndNothingIsCutOff(screen: Int) {
        let (room, scale) = Self.screens[screen]
        let size = CGSize(width: (125 + 676 * scale).rounded(.up), height: min((498 * scale).rounded(.up), room.height))
        #expect(size.width <= room.width)
        for (name, var view) in Self.states {
            view.room = room
            let scaled = view.environment(\.textScale, scale), fits = NSHostingView(rootView: scaled).fittingSize
            #expect(fits == size, "\(name): \(fits)")
            let parts = Accessible.elements(scaled).filter { !$0.label.isEmpty && !Self.manyLeft.contains($0.label) }
            #expect(parts.count > 1)
            for part in parts {
                #expect(part.frame.minX >= 22 && part.frame.maxX <= fits.width - 30 && part.frame.minY >= 36 && part.frame.maxY <= fits.height - 10, "\(name): \(part.label) at \(part.frame)")
            }
            for (i, part) in parts.enumerated() {
                for other in parts[(i + 1)...] {
                    let both = part.frame.intersection(other.frame)
                    #expect(both.isNull || both.height < 1 || both.width < 1, "\(name): \(part.label) over \(other.label) \(both)")
                }
            }
        }
    }

    @Test(arguments: 0..<7) func nothingHasToScroll(screen: Int) {
        let (room, scale) = Self.screens[screen]
        for (name, var view) in Self.states where !name.contains("left(") {
            view.room = room
            let host = NSHostingView(rootView: view.environment(\.textScale, scale))
            let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            Shots.settle()
            func scrolls(_ view: NSView) -> Bool { view is NSScrollView || view.subviews.contains(where: scrolls) }
            #expect(!scrolls(host), "\(name)")
        }
    }

    /// There has to be a sign that more follows. None of the screens above needs it.
    @Test func scrollsIfThereIsNoRoom() throws {
        let fake = Self.full(true), view = SettingsView(controller: fake, place: .yawn, room: .init(width: 1014, height: 300))
        try Self.checkBar(in: NSHostingView(rootView: view.environment(\.textScale, 1.3)))
    }

    static func checkBar(in host: NSView) throws {
        let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        Shots.settle()
        func find(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(find) }
        let scroll = try #require(find(host).last)
        let bar = try #require(scroll.verticalScroller), page = try #require(scroll.documentView)
        for _ in 0..<40 where page.frame.width != scroll.contentView.frame.width { RunLoop.main.run(until: .now + 0.05) }     // macOS 15 may need a moment
        #expect(!bar.isHidden && bar.knobProportion > 0.15 && bar.knobProportion < 1 && bar.frame.height > 100)
        #expect(!type(of: bar).isCompatibleWithOverlayScrollers, "one that is would fade away")
        #expect(page.frame.width == scroll.contentView.frame.width && page.frame.height > scroll.contentView.frame.height, "only up and down: \(page.frame.size) in \(scroll.contentView.frame.size)")
    }

    /// The last sentence may be the one that matters, and "Done" always stays in the window.
    @Test(arguments: [1, 1.3]) func aLongLastPageScrolls(scale: Double) throws {
        for (left, scrolls) in [(Array(Self.manyLeft.suffix(2)), false), (Self.manyLeft, true)] {
            let fake = Self.full(false), room = CGSize(width: 1270, height: 560)
            fake.removal = .left(left)
            let view = SettingsView(controller: fake, room: room).environment(\.textScale, scale), parts = Accessible.elements(view)
            let end = try #require(parts.first { $0.label == left.last })
            let done = try #require(parts.first { $0.label == "Done" })
            #expect(done.frame.maxY < room.height - 20 && (end.frame.maxY > done.frame.minY) == scrolls)
            if scrolls { try Self.checkBar(in: NSHostingView(rootView: view)) }
        }
    }

    @Test func saysWhenNoAgentCanTell() {
        func words(_ agents: AgentKind...) -> [String] {
            let steps = SetupStep.allCases.compactMap { step in step.agent.map { (step, agents.contains($0) ? StepState.done : .notNeeded) } }
            return Accessible.elements(SettingsView(controller: FakeController(steps: Dictionary(uniqueKeysWithValues: steps)))).map(\.label).filter { $0.contains("tell Yawn") }
        }
        #expect(words(.antigravity) == ["Antigravity doesn’t tell Yawn when it needs you."])
        #expect(SettingsView.cannotTell([.antigravity, .opencode]) == "Antigravity and OpenCode don’t tell Yawn when they need you.")
        #expect(words(.grok).isEmpty && words(.claude, .antigravity).isEmpty && words().isEmpty)
    }

    /// A window rounds its size up, so half a point less would leave a thin line in another color at its edge.
    @Test(arguments: [1, 14.0 / 13, 1.3]) func fillsItsWindow(scale: Double) {
        for (name, view) in Self.states {
            let window = HostWindow(title: "Test") { _ in view.environment(\.textScale, scale) }.window
            window.contentView?.layoutSubtreeIfNeeded()
            Shots.settle()
            #expect(window.contentView?.frame.size == window.frame.size, "\(name)")
        }
    }

    static func full(_ trouble: Bool) -> FakeController {
        let fake = FakeController(steps: [.phone: .done])
        (fake.phoneIsPaired, fake.updatesItself, fake.countsThisMac, fake.ownServer) = (true, true, true, "")
        fake.phoneTrouble = trouble ? .vpnOrCable : nil
        fake.offeredAgents = WakePlatform.offered
        return fake
    }

    @Test func anUnusualValueCanStillBeChosen() {
        #expect(SettingsView.offered([10, 15, 20], 12) == [10, 12, 15, 20])
        #expect(SettingsView.offered([10, 15, 20], 15) == [10, 15, 20])
    }

    @Test func offersTheMinutesFromBeforeTheUserChanges() {
        for wait in Wait.allCases {
            #expect(wait.choices.contains(YawnSettings()[keyPath: wait.setting]) && wait.choices == wait.choices.sorted() && wait.choices.last == 30)
        }
    }

    /// The iPhone's page was open, but no press has arrived.
    @Test func aSkippedIPhoneIsNotSetUp() {
        let fake = FakeController(steps: [.phone: .needsYou("")])
        fake.phoneTrouble = .noServer
        let said = Self.read(fake, .phone)
        #expect(said.contains("Set up iPhone") && !said.contains("Let my iPhone wake this Mac") && !said.contains(PhoneTrouble.noServer.text))
    }

    /// Only for an iPhone that can wake this Mac, and the second only where opening an app can do that.
    @Test func theIPhoneHasItsOwnWaits() throws {
        let fake = FakeController(steps: [.phone: .done]), tap = Wait.tap.spoken, open = Wait.open.spoken
        func row(_ name: String) -> Accessible.Element? { Accessible.elements(SettingsView(controller: fake, place: .phone)).first { $0.label == name } }
        #expect(row(tap) == nil && row(open) == nil)
        fake.phoneIsPaired = true
        #expect(row(tap)?.isOn == true && row(open)?.isOn == true)
        #expect(row(tap)?.value == "15 minutes" && row(open)?.value == "5 minutes")
        fake.settings.wakesFromPhone = false
        #expect(row(tap)?.isOn == false && row(open)?.isOn == false)
        fake.sendsAutomation = false
        #expect(row(tap) != nil && row(open) == nil)
        fake.phoneIsTaken = true
        #expect(row(tap) == nil)
    }

    /// The end would be missing, and with it what the row is for. "Keep my Mac awake while agents work" only just fits.
    @Test(arguments: [1, 1.3]) func everyRowFitsBesideItsSwitch(scale: Double) {
        func width(_ words: String) -> Double { NSHostingView(rootView: RowTitle(words).environment(\.textScale, scale)).fittingSize.width }
        let room = (430 - 150 - 10) * scale
        for words in ["Keep my Mac awake while agents work", "Show when an agent needs you", "Let my iPhone wake this Mac", "Open Yawn when your Mac starts", "Update Yawn automatically", Wait.agent.title] {
            #expect(width(words) <= room, "\(words)")
        }
        for words in [Wait.tap.title, Wait.open.title, "Battery drops to", "The Mac gets"] { #expect(width(words) <= room - 20 * scale, "\(words)") }
    }

    /// Set up on the Mac before this one. The menu asks for setup, so there has to be a way to say no.
    @Test func aLostIPhoneCanBeSetUpOrGivenUp() {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        #expect(!fake.needsSetup, "it is optional")
        fake.phoneIsLost = true
        #expect(fake.needsSetup)
        func said() -> [String] { Self.read(fake, .phone) }
        #expect(said().contains("Set up iPhone") && said().contains("Let my iPhone wake this Mac") && said().contains(SettingsView.lost))
        fake.settings.wakesFromPhone = false
        #expect(!fake.needsSetup && said().contains("Let my iPhone wake this Mac"), "the switch doesn't go away under the pointer")
        #expect(!said().contains(SettingsView.lost))
    }

    /// They hold back the iPhone too, so they stay useful without the agents.
    @Test func theLimitsCountForAnyoneWhoKeepsTheMacAwake() {
        let fake = FakeController()
        func count() -> Bool? { Accessible.elements(SettingsView(controller: fake, place: .limits)).first { $0.label == "Battery drops to" }?.isOn }
        #expect(count() == true)
        fake.settings.enabled = false
        #expect(count() == false)
        fake.phoneIsPaired = true
        #expect(count() == true)
        fake.settings.wakesFromPhone = false
        #expect(count() == false)
    }

    @Test(arguments: [PhoneTrouble.noServer, .network, .vpnOrCable, .helper, .macOS, .noKey]) func saysWhyAnIPhoneCannotWakeTheMac(trouble: PhoneTrouble) throws {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        fake.phoneTrouble = trouble
        let all = Accessible.elements(SettingsView(controller: fake, place: .phone)), row = try #require(all.firstIndex { $0.label == trouble.text })
        #expect(all[row - 1].label == "Let my iPhone wake this Mac" && (0...6).contains(all[row].frame.minY - all[row - 1].frame.maxY), "right below its switch")
        #expect(all[row].frame.height <= 2 * 17, "at most two lines")
        #expect(trouble.text.hasPrefix(trouble == .noKey ? "Your iPhone might not wake " : "Your iPhone can’t wake "))
    }

    /// With both, macOS uses the cable. Wi-Fi is on then, so "connect to Wi-Fi" alone wouldn't help.
    @Test func saysToUnplugTheCable() {
        for text in [PhoneTrouble.vpnOrCable.text, PhoneTrouble.vpnOrCable.agentText] { #expect(text.contains("unplug the cable") && text.contains("Turn off the VPN")) }
    }

    /// The window with the row changes while somebody looks at it.
    @Test func theThemeCountsAtOnce() async throws {
        let fake = FakeController(), view = SettingsView(controller: fake, place: .yawn)
        func row() -> String? { Accessible.elements(view).first { $0.label == "Theme" }?.value }
        let window = HostWindow(title: "Test") { _ in view }.window
        window.followTheme(of: fake)
        func back() throws -> Double {
            let view = try #require(window.contentView)
            view.layoutSubtreeIfNeeded()
            Shots.settle()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.colorAt(x: 4, y: rep.pixelsHigh - 4)).brightnessComponent
        }
        #expect(row() == "System" && window.appearance == nil)
        for (theme, name, light) in [(Theme.dark, "Dark", 0.0), (.light, "Light", 0.97), (.dark, "Dark", 0)] {
            fake.settings.theme = theme
            for _ in 0..<200 where window.appearance?.name != theme.appearance?.name { try await Task.sleep(for: .milliseconds(5)) }
            #expect(try abs(back() - light) < 0.02 && row() == name)
        }
        fake.settings.theme = .system
        for _ in 0..<200 where window.appearance != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(window.appearance == nil && row() == "System")
    }

    /// Both do something, and there is nothing else to choose.
    @Test func theHeatIsHotOrVeryHot() {
        let fake = FakeController()
        func row() -> [String] { Accessible.elements(SettingsView(controller: fake, place: .limits)).filter { $0.label == "The Mac gets" }.compactMap(\.value) }
        #expect(row() == ["Very hot"])
        fake.settings.heatLimit = .serious
        #expect(row() == ["Hot"])
        func says() -> Bool { Self.read(fake, .limits).contains(SettingsView.oldHelper) }
        #expect(!says())
        fake.helperIsOutdated = true
        #expect(!says(), "that is what the old one does")
        fake.settings.heatLimit = .critical
        #expect(says())
    }

    @Test func thePillowShowsWhatChanged() {
        let stage = SettingsStage(), old = YawnSettings()
        var new = old
        new.batteryFloor = 40
        stage.changed(from: old, to: new)
        #expect(stage.prop == .battery(0.4))
        new = old
        new.heatLimit = .serious
        stage.changed(from: old, to: new)
        #expect(stage.prop == .heat(drops: 2))
        new = old
        new.graceMinutes = 30
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(0.5))
        new = old
        new.tapMinutes = 10
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(10.0 / 60))
        new.openMinutes = 15
        stage.changed(from: old, to: new)
        #expect(stage.prop == .clock(0.25))
        var without = old
        without.wakesFromPhone = false
        stage.changed(from: old, to: without)
        #expect(stage.prop == nil)
        stage.changed(from: without, to: old)
        #expect(stage.prop == .phone)
        stage.mood = .sad
        #expect(stage.prop == nil)
    }

    @Test func thePillowHoldsWhatBelongsToThePlace() {
        let fake = Self.full(false)
        func holds(_ place: SettingsView.Place) -> SettingsStage.Prop? { SettingsView(controller: fake, place: place).holds }
        #expect(holds(.agents) == nil && holds(.phone) == .phone && holds(.cloud) == .cloud(WakePlatform.offered) && holds(.limits) == .battery(0.2) && holds(.yawn) == nil)
        fake.wakeAgents = [WakeAgentViewTests.agent(.grok), WakeAgentViewTests.agent(.claude)]
        #expect(holds(.cloud) == .cloud([.claude, .grok]), "only those that can wake this Mac")
        fake.phoneIsTaken = true
        #expect(holds(.phone) == nil)
        fake.phoneIsTaken = false
        fake.settings.wakesFromPhone = false
        #expect(holds(.phone) == nil)

        let stage = SettingsStage(), old = YawnSettings()
        stage.holds = .battery(0.2)
        #expect(stage.prop == .battery(0.2))
        var new = old
        new.heatLimit = .serious
        stage.changed(from: old, to: new)
        #expect(stage.prop == .heat(drops: 2))
        stage.show(nil)     // a while later
        #expect(stage.prop == .battery(0.2))
        stage.changed(from: old, to: new)
        stage.holds = .phone
        #expect(stage.prop == .phone, "what was changed belongs to the place before")
        stage.mood = .sad
        #expect(stage.prop == nil)
        stage.mood = .awake
        #expect(stage.prop == .phone)
        stage.holds = nil
        #expect(stage.prop == nil)
    }

    @Test(arguments: StageTests.moments) func neverJumpsWhenItFallsAsleepOrWakesUp(moment: Int) {
        for (old, new) in [(SettingsStage.Mood.awake, SettingsStage.Mood.off), (.awake, .sad), (.off, .awake)] {
            let stage = SettingsStage()
            stage.mood = old
            stage.settle()
            for _ in 0..<moment { stage.advance(by: 1 / 60) }
            var pillows = [stage.pillow]
            stage.mood = new
            for _ in 0..<30 { stage.advance(by: 1 / 60); pillows.append(stage.pillow) }
            #expect(StageTests.isSmooth(pillows.map { ($0.left, $0.right) }, asleep: new != .awake), "\(old) \(new)")
            #expect(abs(pillows[1].starTurn - pillows[0].starTurn) < 0.2, "it breathes on from where it was")
            #expect(zip(pillows, pillows.dropFirst()).allSatisfy { abs($1.squash - $0.squash) < 0.04 }, "\(old) \(new)")
        }
    }

    /// Nobody should see it peek while macOS asks for the password.
    @Test func lookingAwayIsOverBeforeMacOSAsks() {
        let stage = SettingsStage()
        stage.mood = .sad
        for _ in 0..<120 { stage.advance(by: 1 / 60) }
        stage.mood = .asking
        #expect(stage.looksAway < 0.1)
        for _ in 0..<18 { stage.advance(by: 1 / 60) }   // 0.3 s, a little less than Motion.lookAway
        #expect(stage.looksAway > 0.97)
    }
}

/// The pillow while Yawn is being removed.
@MainActor struct CryingTests {
    private func run(_ stage: SettingsStage, _ seconds: Double) { for _ in 0..<Int((seconds * 60).rounded()) { stage.advance(by: 1 / 60) } }

    /// At the question for so long, and then so long after the click.
    private func crying(for question: Double, then removing: Double = 0) -> SettingsStage {
        let stage = SettingsStage()
        run(stage, 1)
        stage.mood = .sad
        run(stage, question)
        if removing > 0 { stage.mood = .crying; run(stage, removing) }
        return stage
    }

    @Test func dropsOnlySingleTearsAtTheQuestion() {
        let stage = crying(for: 1)
        #expect(!stage.isInTheAir, "it doesn't start at once")
        var fell = 0.0
        for _ in 0..<600 {
            run(stage, 1 / 20)
            #expect(!stage.isStreaming)
            if stage.isInTheAir { fell += 1 / 20 }
        }
        #expect(fell > 3 && fell < 20, "it takes breaks")
    }

    @Test func streamsOnlyAfterAWhile() {
        let stage = crying(for: 2, then: 1.5)
        #expect(!stage.isStreaming)
        run(stage, 2)
        #expect(stage.isStreaming)
    }

    /// It sits beside text that somebody reads.
    @Test(arguments: [0, 6.0]) func movesOnlyALittle(removing: Double) {
        let stage = crying(for: 1, then: removing)
        var tops: [Double] = []
        for _ in 0..<600 { run(stage, 1 / 60); tops.append(CGPoint(x: 200, y: 140).applying(stage.pillow.placement).y) }
        #expect(tops.max()! - tops.min()! < 16)
        #expect(zip(tops, tops.dropFirst()).allSatisfy { abs($1 - $0) * 60 < 40 })
    }

    /// Whatever the tears are doing, none hangs in the air when macOS asks. The pillow looks away by then.
    @Test(arguments: 0..<36, [0, 0.9, 1.9, 5]) func nothingHangsInTheAirWhenMacOSAsks(moment: Int, removing: Double) {
        let stage = crying(for: Double(moment) * 0.17, then: removing)
        stage.mood = .asking
        run(stage, 0.3)     // a little less than Motion.lookAway
        #expect(!stage.isInTheAir && !stage.isDry && stage.looksAway > 0.97)
    }

    @Test func criesOnWhileMacOSAsks() {
        let stage = crying(for: 2)
        stage.mood = .asking
        run(stage, 0.4)
        var fell = false
        for _ in 0..<600 {     // somebody types slowly
            run(stage, 0.1)
            fell = fell || stage.isInTheAir
            #expect(stage.looksAway > 0.97 && !stage.isStreaming)
        }
        #expect(fell)
    }

    @Test func streamsAfterThePassword() {
        let stage = crying(for: 2)
        stage.mood = .asking
        run(stage, 0.4)
        stage.mood = .crying
        run(stage, 4)
        #expect(stage.looksAway < 0.05 && stage.isStreaming)
    }

    /// Removing goes on after the password, and the pillow doesn't look away for that part.
    @Test func looksBackOnceMacOSHasItsAnswer() {
        let before = PasswordAnswers.shared.count
        #expect(SettingsView.moodWhileRemoving(true, before) == .asking && SettingsView.moodWhileRemoving(false, before) == .crying)
        let after = AroundPassword.begin([])
        #expect(SettingsView.moodWhileRemoving(true, before) == .asking)
        after()
        #expect(SettingsView.moodWhileRemoving(true, before) == .crying && SettingsView.moodWhileRemoving(true, before + 1) == .asking)
    }

    /// Cancel at the question, or no password.
    @Test(arguments: [true, false], [SettingsStage.Mood.awake, .off]) func calmsDown(isAsked: Bool, after: SettingsStage.Mood) {
        let stage = crying(for: 4, then: isAsked ? 5 : 0)
        if isAsked { stage.mood = .asking; run(stage, 0.4) }
        stage.mood = after
        run(stage, 4)
        #expect(stage.isDry && stage.looksAway < 0.01)
        let usual = SettingsStage()
        usual.mood = after
        run(usual, 5)
        for eye in [true, false] { #expect(abs((eye ? stage.pillow.left : stage.pillow.right) - (eye ? usual.pillow.left : usual.pillow.right)) < 0.02) }
        #expect(abs(stage.pillow.cry) < 0.01)
    }

    /// Removing can fail while the streams are still narrow.
    @Test(arguments: [2.0, 2.4, 2.9, 5]) func theStreamsStayAsWideAsTheyAre(removing: Double) {
        let stage = crying(for: 4, then: removing), before = stage.streamWidth
        #expect(before > 0 && (removing > 4 || before < 0.9))
        stage.mood = .awake
        for _ in 0..<12 { run(stage, 1 / 60); #expect(stage.streamWidth == before) }
    }

    @Test func aStillPictureHasTears() {
        let stage = SettingsStage()
        stage.still = true
        stage.mood = .sad
        #expect(!stage.isDry && !stage.isStreaming && stage.pillow.cry == 1 && stage.pillow.shut == 1 && stage.looksAway == 0)
        stage.mood = .asking
        #expect(stage.isStreaming && !stage.isInTheAir && stage.looksAway == 1)
        stage.mood = .crying
        #expect(stage.isStreaming && stage.looksAway == 0)
        stage.mood = .awake
        #expect(stage.isDry && stage.pillow.cry == 0)
    }

    /// The drops jump out of the puddle, but the picture ends before the words.
    @Test(arguments: [1, 1.3]) func theQuestionStaysDry(scale: Double) {
        let ends = [Removal.left(["Delete the Wake Mac shortcut on your iPhone."]), .done("Now delete the Wake Mac shortcut on your iPhone."),
                    .done("If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive.")]
        for removal in [.no] + ends {
            let fake = FakeController()
            fake.removal = removal
            let view = SettingsView(controller: fake, asking: true).environment(\.textScale, scale)
            let picture = 44 + 246 * scale, words = Accessible.elements(view).filter { !$0.label.isEmpty }
            #expect(words.count > 2 && words.allSatisfy { $0.frame.minX > picture + 30 }, "\(words)")
        }
    }

    @Test func voiceOverHearsOnlyTheQuestion() {
        let said = Accessible.elements(SettingsView(controller: FakeController(), asking: true)).map(\.label).filter { !$0.isEmpty }
        #expect(said.count == 4 && said.first == "Remove Yawn from this Mac?" && said.suffix(2) == ["Remove Yawn", "Cancel"], "\(said)")
    }

    @Test func theLastPageSaysWhetherItWorked() {
        func page(_ removal: Removal) -> [String] {
            let fake = FakeController()
            fake.removal = removal
            return Accessible.elements(SettingsView(controller: fake, asking: true)).map(\.label).filter { !$0.isEmpty }
        }
        #expect(page(.done("One.")) == ["Yawn is removed", "One.", "Done"])
        #expect(page(.left(["One.", "Two."])) == ["Almost done", "One.", "Two.", "Done"])
    }

    /// Done, and closing the window.
    @Test(arguments: [Removal.done("One."), .left(["One."])]) func nothingButQuittingComesAfterTheLastPage(removal: Removal) {
        let fake = FakeController()
        for early in [Removal.no, .running] {
            fake.removal = early
            YawnWindows.settingsClosed(fake)
        }
        #expect(fake.quits == 0, "Yawn goes on, or still has to be removed")
        fake.removal = removal
        #expect(Accessible.press("Done", in: SettingsView(controller: fake, asking: true)) && fake.quits == 1)
        YawnWindows.settingsClosed(fake)
        #expect(fake.quits == 2)
    }
}

@MainActor struct ServerRowTests {
    private static let link = "Use your own server…", field = "Your own server", mine = "https://yawn.example.invalid"

    private func read(_ fake: FakeController, opened: Bool = true, _ typed: String? = nil, _ problem: ServerProblem? = nil) -> [String] {
        Accessible.elements(SettingsView(controller: fake, place: .phone, opensServer: opened, newServer: typed, serverProblem: problem)).map(\.label)
    }

    @Test func thereIsOnlyALinkUntilSomeoneAsks() {
        let fake = FakeController()
        #expect(!read(fake).contains(Self.link) && !read(fake).contains(Self.field), "this copy can't choose")
        fake.ownServer = ""
        #expect(read(fake, opened: false).contains(Self.link) && !read(fake, opened: false).contains(Self.field))
        #expect(!read(fake).contains(Self.link) && read(fake).contains(Self.field) && read(fake).contains("How to make one"))
        fake.steps[.phone] = .notNeeded
        #expect(!read(fake, opened: false).contains(Self.link) && !read(fake).contains(Self.field))
    }

    @Test func aServerInUseAlwaysShows() throws {
        let fake = FakeController()
        fake.ownServer = Self.mine
        let row = try #require(Accessible.elements(SettingsView(controller: fake, place: .phone)).first { $0.label == Self.field })
        #expect(row.value == Self.mine)
        #expect(read(fake, opened: false).contains(Self.field) && !read(fake, opened: false).contains(Self.link))
        #expect(!read(fake, opened: false).contains("Use it") && !read(fake, opened: false).contains("Use Yawn’s"))
        #expect(read(fake).contains("Use it") && read(fake, "").contains("Use Yawn’s"))
    }

    @Test func saysWhatHappensToTheIPhone() {
        let fake = FakeController()
        fake.ownServer = ""
        #expect(read(fake, Self.mine).contains("Use it") && !read(fake, Self.mine).contains(SettingsView.addAgain), "there is nothing on the iPhone yet")
        fake.phoneIsPaired = true
        #expect(read(fake, Self.mine).contains(SettingsView.addAgain))
    }

    @Test(arguments: [ServerProblem.notAnAddress, .noAnswer, .offline, .setupIsOpen, .notSaved, .diskFull]) func saysWhyNot(problem: ServerProblem) {
        let fake = FakeController(steps: [.phone: .done])
        fake.ownServer = ""
        fake.phoneIsPaired = true
        #expect(read(fake, Self.mine, problem).contains(problem.text))
    }

    /// The sentence goes away with the next letter, while the user looks at the field.
    ///
    /// SwiftUI sometimes gives the text inside the field the height that it had in an earlier view with another text size. The field
    /// around it stays the same, and so does its middle. So this compares the middle, and the buttons right below.
    @Test(arguments: [1, 1.3], [true, false]) func theFieldStaysInPlace(scale: Double, phone: Bool) throws {
        let fake = SettingsTests.full(false)
        fake.phoneIsPaired = phone
        func look(_ problem: ServerProblem?) throws -> (field: CGRect, buttons: [CGRect]) {
            let view = SettingsView(controller: fake, place: .phone, room: .init(width: 1430, height: 800), opensServer: true, newServer: Self.mine, serverProblem: problem)
            let all = Accessible.elements(view.environment(\.textScale, scale))
            return (try #require(all.last { $0.label == Self.field }).frame, all.filter { ["Use it", "Cancel"].contains($0.label) }.map(\.frame))
        }
        let before = try look(nil)
        #expect(before.buttons.count == 2)
        for problem in [ServerProblem.notAnAddress, .noAnswer, .offline, .setupIsOpen, .notSaved, .diskFull] {
            let now = try look(problem)
            #expect(now.buttons == before.buttons && now.field.minX == before.field.minX && now.field.width == before.field.width, "\(problem)")
            #expect(abs(now.field.midY - before.field.midY) <= 0.5, "\(problem)")     // half a point may be rounded away
        }
    }

    /// Only the server is on this page, and the way back.
    @Test func thePageForTheServerReplacesTheRows() {
        let view = SettingsView(controller: SettingsTests.full(true), place: .phone)
        func said(_ presses: String...) -> [String] { SettingsTests.rows(Accessible.elements(view, after: presses)) }
        let page = [Self.field, "How to make one", Self.field, SettingsView.addAgain, "Use it", "Cancel"], rows = said()
        #expect(said(Self.link) == page)
        #expect(said(Self.link, "Cancel") == rows && said(Self.link, "iPhone") == rows)
        #expect(said(Self.link, "Yawn").contains("Remove Yawn…") && said(Self.link, "Yawn", "iPhone") == page, "what someone typed isn't lost")
    }

    /// It may never have been sent anywhere, so the old one stays.
    @Test func cancellingForgetsWhatWasTyped() {
        let fake = SettingsTests.full(false)
        let view = SettingsView(controller: fake, place: .phone, opensServer: true, newServer: "", serverProblem: .noAnswer)
        #expect(Accessible.elements(view).contains { $0.label == ServerProblem.noAnswer.text })
        #expect(!Accessible.elements(view, after: ["Cancel", Self.link]).contains { $0.label == ServerProblem.noAnswer.text } && fake.ownServer == "")
    }
}
