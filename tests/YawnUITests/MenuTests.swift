import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The open menu, hanging from the top of a piece of desktop.
@MainActor enum MenuShot {
    static func stage(_ controller: any YawnControlling, at time: Double = 2) -> PopUpStage {
        let stage = PopUpStage()
        stage.show(.menu(MenuCard(controller, enterPassword: {}, openSetup: {}, openSettings: {})))
        PopUpTests.run(stage, time, mouse: .init(x: 200, y: 180))
        return stage
    }

    static func view(_ controller: any YawnControlling) -> some View { PopUpView(stage: stage(controller)) }
}

@MainActor struct MenuTests {
    private func question(_ agent: AgentKind) -> AgentQuestion { .init(session: "\(agent)", agent: agent, asked: 1) }

    @Test func showsWhoNeedsYou() {
        var status = YawnStatus(decision: .hold(.agentsWorking), workingAgents: [.codex])
        #expect(status.face == .work)
        #expect(status.menuWords(.init()).title == "Your Mac is staying awake")
        status.questions = [question(.claude)]
        #expect(status.face == .needs)
        #expect(status.menuWords(.init()) == .init(title: "Claude Code is waiting for you", text: "Codex is working."))
        status.decision = .hold(.waitingForYou)
        status.questions = [question(.codex), question(.claude)]
        #expect(status.menuWords(.init()).title == "Claude Code and Codex are waiting for you")
        status.questions = []
        #expect(status.menuWords(.init()) == .init(title: "An agent is waiting for you", text: "Your Mac stays awake for up to 5 minutes so you can reply."))
        status.decision = .allowSleep(.agentsDone)
        #expect(status.face == .sleep)
    }

    /// Codex was closed, or a script's run is over. Yawn waits a little longer, but no agent does.
    @Test func saysNobodyWaitsWhenTheAgentIsGone() {
        var status = YawnStatus(decision: .hold(.agentEnded))
        #expect(status.face == .work)
        #expect(status.menuWords(.init()) == .init(title: "Your Mac is staying awake", text: "For up to 5 minutes after an agent stops."))
        status.questions = [question(.claude)]
        #expect(status.face == .needs && status.menuWords(.init()) == .init(title: "Claude Code is waiting for you", text: "Your Mac is staying awake."))
    }

    /// Also after Yawn stopped staying awake for it.
    @Test func winksAsLongAsAnAgentWaits() {
        let off = "Staying awake while agents work is off.", usual = "Your Mac goes to sleep when you close the lid."
        let texts: [(Decision, String)] = [
            (.allowSleep(.agentsDone), usual), (.allowSleep(.turnedOff), off), (.allowSleep(.choseSleep), usual), (.allowSleep(.yawnFailed), usual),
            (.allowSleep(.batteryFloor), "The battery is low. It’s at 18%, so your Mac goes to sleep even if an agent is working."),
            (.allowSleep(.heat), "Your Mac is too hot. It goes to sleep even if an agent is working."),
            (.hold(.agentsWorking), "Your Mac is staying awake."), (.hold(.phoneInUse), "Your Mac is staying awake."),
            (.hold(.waitingForYou), "Your Mac stays awake for up to 5 minutes so you can reply."),
        ]
        for (decision, text) in texts {
            var status = YawnStatus(decision: decision, mac: .init(onBattery: true, batteryPercent: 18), lastSleep: .batteryFloor)
            for asks in [[question(.claude)], [question(.claude), question(.codex)]] {
                status.questions = asks
                let look = controller(status).menuLook
                #expect(look.face == .needs && look.words.title == status.waiting && look.words.text == text, "\(look)")
                let card = MenuCard(controller(status), enterPassword: {}, openSetup: {}, openSettings: {})
                #expect(card.face == .needs && card.height < PopUpStage.size.height - 35, "\(decision) \(card.height)")
            }
            status.questions = []
            if case .allowSleep = decision { #expect(status.face == .sleep) }
            status.questions = [question(.claude)]
            status.problem = "Yawn couldn't save your settings."
            #expect(status.face == .problem && status.menuWords(.init()).title == "Yawn can’t save your settings")
        }
    }

    @Test func saysWhenClaudeGoesOnAndOffersToSleep() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let now = Date(timeIntervalSince1970: 1_893_492_000)      // Tuesday, 2030-01-01, 11:00
        func when(_ hours: Double, _ locale: String = "en_GB") -> String {
            YawnStatus.when(now + hours * 3600, now: now, in: calendar, locale: Locale(identifier: locale)).replacing("\u{202F}", with: " ")
        }
        #expect(when(2.5) == "at 13:30" && when(2.5, "en_US") == "at 1:30 PM")
        #expect(when(14) == "tomorrow at 1:00" && when(37) == "on Thursday at 0:00" && when(37, "de_DE") == "on Thursday at 0:00")
        #expect(when(0) == "soon" && when(-0.2) == "soon")

        // Every day and hour, with both kinds of clock, stays clear of the pillow.
        let font = NSFont.fat(MenuCard.text.size, 650), tracking = NSFont.fatTracking(MenuCard.text.size)
        for hour in 0..<168 {
            for text in ["en_US", "en_GB"].flatMap({ let when = when(Double(hour) + 0.98, $0); return ["Your Mac wakes up for Claude Code \(when).", "Claude Code continues\n\(when)."] }) {
                let lines = Lines.lines(text, font, tracking, MenuCard.room)
                #expect(lines.count == 2 && lines.allSatisfy { ($0 as NSString).size(withAttributes: [.font: font, .tracking: tracking]).width <= 215 }, "\(lines)")
            }
        }

        for (decision, title, text, button) in [
            (Decision.hold(.plannedRun), "Your Mac is staying awake", "Claude Code continues\non ", "Let it sleep"),
            (.allowSleep(.agentsDone), "No agents are working", "Your Mac wakes up for Claude Code on ", "Don’t wake it"),
        ] {
            var status = YawnStatus(decision: decision)
            status.nextRun = Date() + 5 * 86_400
            let fake = controller(status)
            func card() -> MenuCard { MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}) }
            #expect(card().words.title == title && card().words.text.hasPrefix(text) && card().main?.title == button)
            #expect(card().height < PopUpStage.size.height - 35)
            fake.status.questions = [question(.claude), question(.codex)]
            #expect(card().words.title == fake.status.waiting && card().words.text.hasPrefix(text) && card().height < PopUpStage.size.height - 35)
            card().main?.press()
            #expect(fake.skips == 1 && card().main == nil)
            fake.status.nextRun = status.nextRun
            fake.status.problem = "Yawn couldn't save your settings."
            #expect(card().main == nil)
        }
        // Why it slept early stays, and the button needs to be about something.
        for reason in [SleepReason.batteryFloor, .heat, .yawnFailed] {
            var status = YawnStatus(lastSleep: reason)
            let before = status.menuWords(.init())
            status.nextRun = Date() + 5 * 86_400
            #expect(status.menuWords(.init()).title == before.title && status.menuWords(.init()).text.hasPrefix("\(before.text) Your Mac wakes up for Claude Code on "))
            #expect(MenuCard(controller(status), enterPassword: {}, openSetup: {}, openSettings: {}).height < PopUpStage.size.height - 35)
        }
    }

    /// Someone who uses only Claude Code may never approve Yawn in Codex. Then setup stays unfinished, and the Mac still wakes up.
    @Test func aWakeCanBeCancelledWhileSetupIsUnfinished() throws {
        for (decision, button) in [(Decision.allowSleep(.agentsDone), "Don’t wake it"), (.hold(.plannedRun), "Let it sleep")] {
            var status = YawnStatus(decision: decision)
            status.nextRun = Date() + 5 * 86_400
            let fake = controller(status)
            fake.steps[.codex] = .needsYou("")
            var opened = 0
            func card() -> MenuCard { MenuCard(fake, enterPassword: {}, openSetup: { opened += 1 }, openSettings: {}) }
            #expect(fake.needsSetup && card().words.text.contains("Claude Code"))
            #expect(card().main?.title == button && card().later?.title == "Finish setup")
            card().later?.press()
            #expect(opened == 1 && fake.skips == 0)
            try #require(card().main?.title == button)
            card().main?.press()
            #expect(fake.skips == 1 && card().main?.title == "Finish setup" && card().later == nil)
        }
    }

    /// Until the usual wait after an agent is over, the button would promise more than it does.
    @Test func letItSleepIsOnlyOfferedAfterTheUsualWait() {
        var status = YawnStatus(decision: .hold(.plannedRun))
        status.nextRun = Date() + 300
        status.wait = 5
        let fake = controller(status)
        func card() -> MenuCard { MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}) }
        #expect(card().words.text.hasPrefix("Claude Code continues\n") && card().face == .work && card().main == nil)
        fake.status.wait = nil
        #expect(card().main?.title == "Let it sleep")
    }

    /// Something else turned sleep off, so the Mac neither sleeps nor needs to be woken, and that matters more.
    @Test func saysNothingAboutAWakeWhileSleepIsOff() {
        for known in [false, true] {
            for asks in [[], [question(.claude)]] {
                var status = YawnStatus()
                status.questions = asks
                let fake = controller(status)
                (fake.sleepIsOffElsewhere, fake.knowsSleepIsOff) = (true, known)
                func card() -> MenuCard { MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}) }
                let before = card()
                fake.status.nextRun = Date() + 3 * 3600
                #expect(card() == before && card().words.text.contains("awake"), "\(card().words)")
            }
        }
        // Yawn holds the Mac for the run, but it wouldn't sleep without Yawn either.
        var status = YawnStatus(decision: .hold(.plannedRun))
        status.nextRun = Date() + 300
        let fake = controller(status)
        fake.sleepIsOffElsewhere = true
        let card = MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})
        #expect(card.words.title == "Your Mac is staying awake" && card.main == nil && card.later == nil)
    }

    /// The coordinator's own sentences, so a change there that loses its title is noticed.
    @Test func everyProblemHasItsTitle() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/YawnCore/Coordinator.swift")
        let code = try String(contentsOf: source, encoding: .utf8)
        for (problem, title) in [
            ("Yawn only keeps your Mac awake while your account is the one on screen.", "Someone else is using this Mac"),
            ("Yawn can't see your agents any more. Reopen Yawn.", "Yawn can’t see your agents"),
            ("Your Mac stayed awake with the lid closed. Another app may be keeping it awake.", "Your Mac didn’t go to sleep"),
            ("Yawn couldn't let your Mac sleep. It should be able to again in about 15 seconds.", "Your Mac can’t sleep yet"),
            ("Yawn couldn't save your settings.", "Yawn can’t save your settings"),
            ("Yawn can't keep your Mac awake, so it sleeps as usual.", "Yawn can’t keep your Mac awake"),
            ("Yawn stopped keeping your Mac awake because it got too hot.", "Yawn can’t keep your Mac awake"),
            ("Yawn stopped keeping your Mac awake because the battery got too low.", "Yawn can’t keep your Mac awake"),
            ("Yawn stopped keeping your Mac awake because it can't check the battery or heat.", "Yawn can’t keep your Mac awake"),
        ] {
            #expect(code.contains(problem))
            let status = YawnStatus(decision: .hold(.agentsWorking), problem: problem)
            #expect(status.face == .problem)
            #expect(status.menuWords(.init()).title == title)
        }
    }

    /// The two rows in Settings, in the same words.
    @Test func saysHowLongTheIPhoneKeepsItAwake() {
        var status = YawnStatus(decision: .hold(.phoneInUse)), settings = YawnSettings()
        status.phoneWay = .tap
        #expect(status.menuWords(settings) == .init(title: "Your Mac is staying awake", text: "For up to 15 minutes after you tap Wake Mac on your iPhone."))
        (status.phoneWay, settings.openMinutes) = (.open, 7)
        #expect(status.menuWords(settings).text == "For up to 7 minutes after you open an agent app on your iPhone.")
        status.questions = [question(.claude)]
        #expect(status.menuWords(settings) == .init(title: "Claude Code is waiting for you", text: "Your Mac is staying awake."))
    }

    /// After a tap on Wake Mac the Mac waits longer for the answer than Settings say.
    @Test func saysTheWaitThatCounts() {
        for (wait, text) in [(Double?.none, "5 minutes"), (15, "15 minutes")] {
            var waiting = YawnStatus(decision: .hold(.waitingForYou)), ended = YawnStatus(decision: .hold(.agentEnded))
            (waiting.wait, ended.wait) = (wait, wait)
            #expect(waiting.menuWords(.init()).text == "Your Mac stays awake for up to \(text) so you can reply.")
            #expect(ended.menuWords(.init()).text == "For up to \(text) after an agent stops.")
        }
    }

    /// Old news stays true: no number that may have been changed since.
    @Test func saysWhyItSleptEarly() {
        func text(_ reason: SleepReason) -> String { YawnStatus(lastSleep: reason).menuWords(.init()).text }
        #expect(text(.batteryFloor) == "The battery got too low." && text(.heat) == "It got too hot.")
        #expect(YawnStatus(lastSleep: .agentsDone).menuWords(.init()).title == "No agents are working")
    }

    /// Whoever leaves the closed Mac behind should know before that. It replaces the words that say that nothing is going on, and comes below others.
    @Test(arguments: [(PhoneTrouble.vpnOrCable, "It’s on a VPN or network cable."), (.network, "It doesn’t work on this network."), (.helper, "Yawn’s helper isn’t running."),
                      (.macOS, "macOS doesn’t keep Yawn’s connection during sleep."), (.noServer, "Yawn isn’t connected to its server.")])
    func saysWhatKeepsTheIPhoneFromWakingIt(why: PhoneTrouble, text: String) {
        let words = MenuWords(title: "Your iPhone can’t wake this Mac", text: text)
        func look(_ status: YawnStatus = .init(), _ trouble: PhoneTrouble?, paired: Bool = true, _ edit: (FakeController) -> Void = { _ in }) -> MenuWords {
            let fake = controller(status)
            (fake.phoneIsPaired, fake.phoneTrouble) = (paired, trouble)
            edit(fake)
            return MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}).words
        }
        #expect(look(.init(), why) == words && look(.init(mac: .init(lidIsOpen: false)), why) == words && look(.init(lastSleep: .agentsDone), why) == words)
        #expect(look(.init(), why, paired: false) == look(.init(), nil) && look(.init(), nil).title == "No agents are working")
        #expect(look(.init(), .noKey) == look(.init(), nil), "the iPhone may have its key")
        var asks = YawnStatus(), soon = YawnStatus(decision: .hold(.plannedRun)), later = YawnStatus()
        asks.questions = [question(.claude)]
        (soon.nextRun, later.nextRun) = (Date() + 300, Date() + 3 * 3600)
        let works = YawnStatus(decision: .hold(.agentsWorking), workingAgents: [.claude])
        for status in [asks, soon, later, works, .init(decision: .hold(.waitingForYou)), .init(decision: .hold(.agentEnded)), .init(decision: .allowSleep(.turnedOff)),
                       .init(decision: .allowSleep(.choseSleep)), .init(lastSleep: .batteryFloor), .init(lastSleep: .heat), .init(lastSleep: .yawnFailed)] {
            var below = look(status, nil)
            below.text += "\nYour iPhone can’t wake this Mac. \(text)"
            #expect(look(status, why) == below && look(status, why, paired: false) == look(status, nil) && look(status, .noKey) == look(status, nil), "\(status)")
        }
        // More important, or it has just been woken.
        for status in [YawnStatus(decision: .hold(.phoneInUse)), .init(decision: .hold(.agentWoke)), .init(decision: .allowSleep(.batteryFloor)), .init(decision: .allowSleep(.heat)),
                       .init(decision: .hold(.agentsWorking), problem: "Yawn couldn't save your settings.")] {
            #expect(look(status, why) == look(status, nil), "\(status)")
        }
        #expect(look(works, why) { $0.sleepIsOffElsewhere = true } == look(works, nil) { $0.sleepIsOffElsewhere = true }, "then it never sleeps")
        #expect(look(.init(), why) { $0.sleepIsOffElsewhere = true }.title == "Sleep is turned off on this Mac")
        #expect(look(.init(), why) { $0.steps[.keepAwake] = .needsYou("") } == .password)
    }

    /// Somebody may only have agents in the cloud and no iPhone. With both, one sentence is enough.
    @Test func saysWhatKeepsTheAgentsFromWakingIt() {
        func look(_ status: YawnStatus = .init(), phone: PhoneTrouble? = nil, agents: PhoneTrouble?) -> MenuWords {
            let fake = controller(status)
            (fake.phoneIsPaired, fake.phoneTrouble, fake.agentTrouble) = (phone != nil, phone, agents)
            return MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}).words
        }
        #expect(look(agents: .vpnOrCable) == .init(title: "Your agents can’t wake this Mac", text: "It’s on a VPN or network cable."))
        #expect(look(phone: .network, agents: .network).title == "Your iPhone can’t wake this Mac")
        #expect(look(agents: nil).title == "No agents are working")
        let working = YawnStatus(decision: .hold(.agentsWorking), workingAgents: [.claude])
        #expect(look(working, agents: .vpnOrCable).text == look(working, agents: nil).text + "\nYour agents can’t wake this Mac. It’s on a VPN or network cable.")
    }

    /// The longest words there are, with a button. The window must have room for them.
    @Test func theLineAboutWakingHasRoom() {
        for (decision, sleep) in [(Decision.hold(.waitingForYou), SleepReason?.none), (.hold(.plannedRun), nil), (.allowSleep(.agentsDone), nil), (.allowSleep(.agentsDone), .yawnFailed),
                                  (.allowSleep(.turnedOff), nil)] {
            for asks in [[], [question(.claude), question(.codex)]] {
                var status = YawnStatus(decision: decision, lastSleep: sleep)
                (status.questions, status.nextRun, status.wait) = (asks, Date() + 5 * 86_400, decision == .hold(.waitingForYou) ? 15 : nil)
                let fake = controller(status, [.codex: .waiting])
                (fake.phoneIsPaired, fake.phoneTrouble) = (true, .macOS)
                let card = MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})
                #expect(card.words.text.hasSuffix(" macOS doesn’t keep Yawn’s connection during sleep.") && card.main != nil)
                #expect(card.height < PopUpStage.size.height - 35, "\(card.height) \(card.words)")
            }
        }
    }

    /// At a desk with an external display the lid is closed and the Mac goes on. Others have no lid.
    @Test func onlyMentionsALidThatCanBeClosed() {
        for (lidIsOpen, text) in [(true, "Your Mac goes to sleep when you close the lid."), (false, "Your Mac goes to sleep as usual.")] {
            var status = YawnStatus(mac: .init(lidIsOpen: lidIsOpen))
            #expect(status.menuWords(.init()) == .init(title: "No agents are working", text: text))
            status.questions = [question(.claude)]
            #expect(status.menuWords(.init()) == .init(title: "Claude Code is waiting for you", text: text))
        }
    }

    private func controller(_ status: YawnStatus = .init(), _ steps: [SetupStep: StepState] = [:]) -> FakeController {
        FakeController(status: status, steps: Dictionary(uniqueKeysWithValues: SetupStep.usual.map { ($0, .done) }).merging(steps) { $1 })
    }

    /// The iPhone's page may be all that is left, and another window may cover it.
    @Test func leadsBackToTheOpenSetup() async throws {
        func titles(_ fake: FakeController, setupIsOpen: Bool) -> [String] {
            MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}, setupIsOpen: setupIsOpen).choices.map(\.title)
        }
        let fake = controller(.init(), [.phone: .waiting])
        #expect(titles(fake, setupIsOpen: true) == ["Finish setup", "Settings", "Quit Yawn"])
        #expect(titles(fake, setupIsOpen: false) == ["Settings", "Quit Yawn"])
        fake.removal = .running
        #expect(titles(fake, setupIsOpen: true) == ["Settings", "Quit Yawn"])
        fake.removal = .no
        fake.results[.phone] = [.needsYou("")]
        let flow = SetupFlow(controller: fake)
        flow.start()
        #expect(flow.page == .phone && YawnWindows.isUnfinished(flow))
        flow.skip()
        #expect(flow.page == .finish && !YawnWindows.isUnfinished(flow), "only Done is left")
        flow.close()
        #expect(!YawnWindows.setupIsOpen)
    }

    @Test func offersWhatNeedsDoing() {
        func titles(_ fake: FakeController) -> [String] {
            MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}).choices.map(\.title)
        }
        #expect(titles(controller()) == ["Settings", "Quit Yawn"])
        #expect(titles(controller(.init(), [.codex: .waiting])) == ["Finish setup", "Settings", "Quit Yawn"])
        for step in [StepState.waiting, .needsYou(""), .failed("")] {
            #expect(titles(controller(.init(), [.phone: step])) == ["Settings", "Quit Yawn"], "an iPhone is extra")
            #expect(titles(controller(.init(), [.phone: step, .claude: .needsYou("")])).first == "Finish setup")
        }
        #expect(titles(controller(.init(), [.keepAwake: .failed("")])) == ["Enter password", "Finish setup", "Settings", "Quit Yawn"])
        let off = controller()
        off.settings.enabled = false
        off.status.decision = .allowSleep(.turnedOff)
        #expect(titles(off) == ["Turn it on", "Settings", "Quit Yawn"])
        MenuCard(off, enterPassword: {}, openSetup: {}, openSettings: {}).main?.press()
        #expect(off.settings.enabled)
        // Then the menu is about something else, and "it" would mean nothing.
        off.settings.enabled = false
        off.status.problem = "Yawn couldn't save your settings."
        #expect(titles(off) == ["Settings", "Quit Yawn"])
        off.status = .init(decision: .hold(.phoneInUse))
        #expect(titles(off) == ["Settings", "Quit Yawn"])
    }

    /// Return may come twice, or just as something changes. The other time must not quit Yawn.
    @Test func theKeyboardNeverMovesToAnotherButtonByItself() {
        let fake = controller(.init(decision: .allowSleep(.turnedOff)))
        fake.settings.enabled = false
        let stage = PopUpStage()
        func show(selects count: Int = 0) -> String? {
            stage.show(.menu(MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})))
            for _ in 0..<count { stage.select(1) }
            return stage.selected.flatMap { stage.card?.choices[$0].title }
        }
        #expect(show(selects: 1) == "Turn it on")
        stage.pressSelected()
        fake.status.decision = .allowSleep(.agentsDone)
        #expect(show() == nil, "that button is gone")
        #expect(show(selects: 1) == "Settings")
        fake.steps[.codex] = .waiting
        #expect(show() == "Settings", "Finish setup came before it")
        fake.steps[.codex] = .done
        #expect(show() == "Settings", "and went again")
    }

    /// After "Turn it on", Settings is where that button was.
    @Test(arguments: [false, true]) func theSecondClickHitsNothingElse(calm: Bool) {
        let fake = controller(.init(decision: .allowSleep(.turnedOff)))
        fake.settings.enabled = false
        let stage = PopUpStage()
        stage.isCalm = calm
        func show() { stage.show(.menu(MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}))) }
        show()
        #expect(stage.takesPresses)
        fake.settings.enabled = true
        fake.status.decision = .hold(.waitingForYou)
        show()
        #expect(!stage.takesPresses)
        PopUpTests.run(stage, 0.3)
        fake.status.decision = .hold(.agentsWorking)
        show()
        #expect(!stage.takesPresses, "still")
        PopUpTests.run(stage, 0.6)
        #expect(stage.takesPresses)
        fake.status.decision = .hold(.waitingForYou)
        show()
        #expect(stage.takesPresses, "only the words changed")
    }

    /// The old helper still works, so only the last sentence is about it.
    @Test func anUpdateOfTheHelperIsNoProblem() {
        for step in [StepState.waiting, .needsYou("")] {
            let fake = controller(.init(decision: .hold(.agentsWorking), workingAgents: [.claude]), [.keepAwake: step])
            fake.helperIsOutdated = true
            let card = MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})
            #expect(card.face == .work && card.words == .init(title: "Your Mac is staying awake", text: "Claude Code is working. Yawn’s helper needs an update."))
            #expect(card.choices.map(\.title) == ["Enter password", "Settings", "Quit Yawn"])
            fake.steps[.claude] = .waiting
            #expect(MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}).later?.title == "Finish setup")
            fake.settings.enabled = false
            fake.status.decision = .allowSleep(.turnedOff)
            #expect(MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {}).main?.title == "Turn it on")
            fake.status = .init(problem: "Yawn's helper isn't answering.")
            #expect(fake.menuLook.words == .password, "now it doesn't work either")
            for (problem, title) in [("Yawn only keeps your Mac awake while your account is the one on screen.", "Someone else is using this Mac"),
                                     ("Yawn stopped keeping your Mac awake because it got too hot.", "Yawn can’t keep your Mac awake")] {
                fake.status = .init(problem: problem)
                let look = fake.menuLook
                #expect(look.face == .problem && look.words.title == title && look.words.text.hasSuffix(" Yawn’s helper needs an update."), "the password doesn't change that")
            }
        }
        let failed = controller(.init(decision: .hold(.agentsWorking), workingAgents: [.claude]), [.keepAwake: .failed("macOS didn't allow it.")])
        failed.helperIsOutdated = true
        #expect(failed.menuLook.words == .init(title: "Yawn’s helper needs an update", text: "macOS didn’t allow it.") && failed.menuLook.face == .work)
    }

    /// The password may have been right.
    @Test func saysWhatWentWrongAfterThePassword() {
        func card(_ problem: String) -> MenuCard {
            MenuCard(controller(.init(), [.keepAwake: .failed(problem)]), enterPassword: {}, openSetup: {}, openSettings: {})
        }
        let refused = card(Shots.refused)
        #expect(refused.words == .init(title: "Yawn can’t keep your Mac awake", text: Shots.refused))
        #expect(refused.choices.map(\.title) == ["Try again", "Finish setup", "Settings", "Quit Yawn"] && refused.face == .problem)
        #expect(card(Shots.wrongPlace).words.text == Shots.wrongPlace)
        #expect(card(Shots.wrongPlace).choices.map(\.title) == ["Settings", "Quit Yawn"], "no button helps there")
        // The longest ones there are.
        for text in [Shots.wrongPlace, Shots.refused, "macOS didn't start Yawn's helper. Try again, or restart your Mac first.",
                     "A system folder on this Mac can be changed by other programs, so Yawn didn't touch it.",
                     "The helper inside Yawn was changed or damaged. Download Yawn again.",
                     "Normal sleep couldn't be turned back on. Restart the Mac, then try again."] {
            #expect(card(text).height < PopUpStage.size.height - 35, "\(card(text).height): \(text)")
        }
    }

    /// Nothing can be turned on or set up any more.
    @Test(arguments: [Removal.running, .left(["Something"]), .done("Something")]) func offersNothingWhileYawnIsRemoved(removal: Removal) {
        for step in [StepState.done, .waiting, .needsYou(""), .failed("No.")] {
            let fake = controller(.init(decision: .allowSleep(.turnedOff)), [.keepAwake: step, .codex: step])
            fake.removal = removal
            let card = MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})
            #expect(card.choices.map(\.title) == ["Settings", "Quit Yawn"] && card.face == .sleep)
        }
    }

    @Test func theKeyboardGoesThroughTheButtons() {
        var opened = 0, said: [String] = []
        let stage = PopUpStage()
        stage.chose = { said.append($0) }
        stage.show(.menu(MenuCard(controller(), enterPassword: {}, openSetup: {}, openSettings: { opened += 1 })))
        stage.pressSelected()
        #expect(opened == 0)
        stage.select(-1)
        #expect(stage.selected == 1)
        stage.select(1)
        #expect(stage.selected == 0)
        #expect(said == ["Quit Yawn", "Settings"], "VoiceOver hears where the keyboard is")
        stage.pressSelected()
        #expect(opened == 1)
    }

    @Test func dropsAtOnceAndLeavesQuickly() {
        let stage = MenuShot.stage(controller(), at: 0.2)
        #expect(stage.shape.frame.height > 150 && stage.springs.words.x > 0.5)
        PopUpTests.run(stage, 1.5)
        let end = stage.shape.frame
        #expect(abs(end.width - (stage.card?.width ?? 0)) < 1 && abs(end.height - (stage.card?.height ?? 0)) < 1)
        #expect(stage.takesClick(at: .init(x: end.midX, y: end.midY)) && !stage.takesClick(at: .init(x: end.midX, y: end.maxY + 20)))
        var gone = false
        stage.gone = { gone = true }
        stage.hide()
        #expect(!stage.takesClick(at: .init(x: end.midX, y: end.midY)))
        PopUpTests.run(stage, 0.3)
        #expect(stage.shape.frame.height < 5)
        PopUpTests.run(stage, 0.2)
        #expect(gone && stage.card == nil)
    }

    /// VoiceOver reads which button the keyboard is on.
    @Test func theChosenButtonIsMarked() {
        let stage = MenuShot.stage(controller(.init(), [.keepAwake: .failed("")]))
        func marked() -> [String] { Accessible.elements(PopUpView(stage: stage)).filter(\.isSelected).map(\.label) }
        #expect(marked() == [])
        for title in ["Enter password", "Finish setup", "Settings", "Quit Yawn"] {
            stage.select(1)
            #expect(marked() == [title])
        }
    }

    @Test func theIconAndTheMenuAgree() {
        for step in [StepState.failed(""), .needsYou("")] {
            let fake = controller(.init(decision: .hold(.agentsWorking), workingAgents: [.claude]), [.keepAwake: step])
            let card = MenuCard(fake, enterPassword: {}, openSetup: {}, openSettings: {})
            #expect(fake.menuLook.face == .problem && fake.menuLook.words == .password)
            #expect(card.face == .problem && card.words == .password)
        }
        #expect(controller(.init(decision: .hold(.agentsWorking), workingAgents: [.claude])).menuLook.face == .work)
    }

    /// Nearly white in light mode and black in dark mode, whether Yawn is awake or asleep. Pink in both when it needs the user.
    @Test(arguments: [ColorScheme.light, .dark]) func theMenuAndThePopUpFollowLightAndDark(_ scheme: ColorScheme) throws {
        let sky: Ink = scheme == .dark ? .black : .paper, other: Ink = scheme == .dark ? .white : .black
        func look(_ status: YawnStatus) throws -> Look { try Look(MenuShot.stage(controller(status, [.phone: .done])), scheme) }
        for status in [YawnStatus(decision: .hold(.agentsWorking), workingAgents: [.claude]), .init(), .init(decision: .allowSleep(.heat))] {
            let look = try look(status)
            #expect(look.back == sky && look.star == .pink && look.line == other && !look.hasYellow, "\(status.decision): \(look)")
        }
        let ask = PopUpStage()
        ask.show(.ask(PopUpTests.claude))
        PopUpTests.run(ask, 3)
        for look in try [look(.init(decision: .hold(.waitingForYou))), look(.init(problem: "Yawn lost its permission to hold off sleep.")), Look(ask, scheme)] {
            #expect(look.back == .pink && look.star == .white && look.line == other && !look.hasYellow, "\(look)")
        }
        let hello = PopUpStage()
        hello.show(.hello)
        PopUpTests.run(hello, 1)
        #expect(hello.isPink == false, "nothing is wrong at the end of setup")
    }

    /// As in Yawn's windows, but on pink a pink button couldn't be seen.
    @Test(arguments: [ColorScheme.light, .dark]) func theMainButtonStandsOut(_ scheme: ColorScheme) throws {
        for (status, main) in [(YawnStatus(), scheme == .dark ? Ink.pink : .black), (.init(decision: .hold(.waitingForYou)), .black)] {
            let stage = MenuShot.stage(controller(status, [.claude: .waiting])), look = try Look(stage, scheme)
            let buttons = Accessible.elements(PopUpView(stage: stage))
            for (title, fill) in [("Finish setup", main), ("Settings", .white), ("Quit Yawn", .white)] {
                let frame = try #require(buttons.first { $0.label == title }?.frame)
                #expect(look.ink(frame.minX + 9, frame.midY) == fill, "\(title): \(look.ink(frame.minX + 9, frame.midY) as Any) at \(frame)")
            }
        }
    }

    /// macOS can switch at sunset, while the menu is open.
    @Test func theOpenMenuChangesWithMacOS() throws {
        let stage = MenuShot.stage(controller()), host = NSHostingView(rootView: PopUpView(stage: stage))
        let window = NSWindow(contentRect: .init(origin: .zero, size: PopUpStage.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        func back(_ now: NSAppearance.Name) throws -> Ink? {
            window.appearance = NSAppearance(named: now)
            Shots.settle()
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return Look(rep, stage).back
        }
        #expect(try back(.aqua) == .paper)
        #expect(try back(.darkAqua) == .black)
        #expect(try back(.aqua) == .paper)
    }

    private enum Ink { case black, white, paper, pink, yellow, other }

    /// Colors in a picture of the menu or the pop-up.
    @MainActor private struct Look: @preconcurrency CustomStringConvertible {
        let picture: NSBitmapImageRep, stage: PopUpStage
        init(_ picture: NSBitmapImageRep, _ stage: PopUpStage) { (self.picture, self.stage) = (picture.converting(to: .sRGB, renderingIntent: .default) ?? picture, stage) }
        init(_ stage: PopUpStage, _ scheme: ColorScheme) throws { self.init(NSBitmapImageRep(cgImage: try Shots.render(PopUpView(stage: stage), scheme)), stage) }

        func ink(_ x: Double, _ y: Double) -> Ink? {
            let scale = Double(picture.pixelsWide) / PopUpStage.size.width
            guard let c = picture.colorAt(x: Int(x * scale), y: Int(y * scale)), c.alphaComponent > 0.99 else { return nil }
            let (r, g, b) = (c.redComponent, c.greenComponent, c.blueComponent)
            if max(r, g, b) < 0.01 { return .black }
            if min(r, g, b) > 0.99 { return .white }
            if min(r, g, b) > 0.95, max(r, g, b) < 0.98 { return .paper }
            return r > 0.9 && abs(g - 0.365) < 0.05 && abs(b - 0.56) < 0.05 ? .pink : r > 0.9 && g > 0.75 && b < 0.6 ? .yellow : .other
        }

        var description: String { "\(back as Any), star \(star as Any), line \(line as Any)" }
        private var frame: CGRect { stage.shape.frame }
        var back: Ink? { ink(frame.minX + 10, frame.midY) }
        var line: Ink? { ink(frame.minX - Line.popUp / 2, frame.midY) }
        var star: Ink? {
            let size = stage.card?.pillow ?? PopUpStage.pillow, middle = frame.height - stage.springs.seat.x + stage.shape.sag * 0.75
            return ink(stage.shape.x + (Shapes.starPlace.x / Shapes.box - 0.5) * size, middle + (Shapes.starPlace.y / Shapes.box - 0.5) * size)
        }
        var hasYellow: Bool {
            stride(from: 0, to: PopUpStage.size.height, by: 3).contains { y in stride(from: 0, to: PopUpStage.size.width, by: 3).contains { ink($0, y) == .yellow } }
        }
    }

    /// Icons can be far to the left too, on displays of any width and place. On the right there is always the clock.
    @Test(arguments: [(0.0, 1024.0), (0, 1440), (-1920, 1920), (1440, 3840)]) func staysOnEveryScreen(minX: Double, width: Double) {
        let screen = CGRect(x: minX, y: 0, width: width, height: 900)
        let menu = MenuCard(controller(.init(), [.keepAwake: .failed("")]), enterPassword: {}, openSetup: {}, openSettings: {})
        for icon in stride(from: minX + 10, through: screen.maxX - 70, by: 35) {
            for content in [PopUpStage.Content.hello, .ask(PopUpTests.claude), .ask(PopUpTests.both), .menu(menu)] {
                let stage = PopUpStage()
                stage.hang(at: icon, on: screen, besideMiddle: false)
                stage.show(content)
                PopUpTests.run(stage, 2)
                let shape = stage.shape.frame.insetBy(dx: -Line.popUp / 2, dy: 0), left = icon - stage.iconX
                #expect(left + shape.minX >= screen.minX && left + shape.maxX <= screen.maxX, "\(icon)")
                #expect(shape.minX >= 0 && shape.maxX <= PopUpStage.size.width, "the window cuts nothing off, \(icon - minX) of \(width): \(shape)")
            }
        }
    }

    /// It hangs beside macOS's password window, which is in the middle and up to 280 wide.
    @Test(arguments: [(0.0, 1024.0), (0, 1440), (-1920, 1920), (1440, 3840)]) func macOSsWindowNeverCoversTheFace(minX: Double, width: Double) {
        let screen = CGRect(x: minX, y: 0, width: width, height: 900)
        for icon in stride(from: minX + 10, through: screen.maxX - 70, by: 35) {
            let stage = PopUpStage()
            stage.hang(at: icon, on: screen, besideMiddle: true)
            stage.lookAway()
            PopUpTests.run(stage, 2)
            let left = icon - stage.iconX, shape = stage.shape
            #expect(left + shape.x - PopUpStage.pillow / 2 > screen.midX + 140 && left + shape.frame.maxX <= screen.maxX, "\(icon)")
            #expect(shape.frame.minX >= 0 && shape.frame.maxX <= PopUpStage.size.width, "the window cuts nothing off, \(icon)")
        }
    }

    @Test func staysOnTheScreen() {
        let stage = PopUpStage()
        stage.rightEdge = stage.iconX + 30
        stage.show(.menu(MenuCard(controller(), enterPassword: {}, openSetup: {}, openSettings: {})))
        PopUpTests.run(stage, 2)
        #expect(stage.shape.frame.maxX + Line.popUp < stage.rightEdge)
    }

    @Test func thePopUpTurnsIntoTheMenuAndTheMenuIntoThePasswordMoment() {
        let stage = PopUpStage()
        stage.show(.ask(PopUpTests.claude))
        PopUpTests.run(stage, 2)
        stage.show(.menu(MenuCard(controller(.init(), [.keepAwake: .failed("")]), enterPassword: {}, openSetup: {}, openSettings: {})))
        #expect(stage.isMenu && stage.ask == nil && stage.shape.frame.height > 100)
        PopUpTests.run(stage, 2)
        #expect(abs(stage.shape.frame.width - (stage.card?.width ?? 0)) < 1)
        stage.lookAway()
        PopUpTests.run(stage, 0.32)
        #expect(!stage.isMenu && abs(stage.shape.frame.height - 106) < 8 && abs(stage.shape.frame.width - 124) < 15)
    }

    /// The longest texts there are must leave the pillow and the window's edge alone.
    @Test func everythingFits() {
        for problem in [nil, "Yawn only keeps your Mac awake while your account is the one on screen.", "Something new that has no title of its own yet, and goes on for a while."] {
            var status = YawnStatus(decision: .hold(.waitingForYou), problem: problem)
            status.questions = [question(.claude), question(.codex)]
            for steps in [[:], [SetupStep.keepAwake: StepState.failed("")]] {
                let card = MenuCard(controller(status, steps), enterPassword: {}, openSetup: {}, openSettings: {})
                #expect(card.height < PopUpStage.size.height - 35)
                let outdated = controller(status, steps)
                outdated.helperIsOutdated = true
                #expect(MenuCard(outdated, enterPassword: {}, openSetup: {}, openSettings: {}).height < PopUpStage.size.height - 35)
            }
        }
    }

    @Test func iconsAreTemplatesAndAllDiffer() {
        let icons = [MenuBarArt.Face.work, .needs, .sleep, .problem].map { MenuBarArt.image($0) }
        #expect(!icons.contains { !$0.isTemplate })
        #expect(Set(icons.compactMap(\.tiffRepresentation)).count == 4)
    }
}

@MainActor struct PopUpTests {
    static let claude = PopUpStage.Ask(text: "Claude Code is waiting for your answer", buttons: [.init(title: "Open Claude") {}], width: 318)
    static let both = PopUpStage.Ask(text: "Claude Code and Codex are waiting for your answer",
                                     buttons: [.init(title: "Open Claude") {}, .init(title: "Open ChatGPT") {}], width: 416)

    static let long = PopUpStage.Ask(text: "Claude Code and Codex are waiting for your answer",
                                     buttons: [.init(title: "Open Visual Studio Code") {}, .init(title: "Open Android Studio") {}], width: 416)

    static let lost = [[AgentKind.claude], [.codex], [.claude, .codex]].map { PopUpStage.Ask(lost: $0) {} }

    @Test func aLostConnectionNamesTheAgent() {
        #expect(Self.lost.map(\.text) == [
            "Yawn is no longer connected to Claude Code", "Yawn is no longer connected to Codex",
            "Yawn is no longer connected to Claude Code and Codex",
        ])
        var pressed = 0
        let ask = PopUpStage.Ask(lost: [.codex]) { pressed += 1 }
        ask.buttons.first?.press()
        #expect(ask.buttons.map(\.title) == ["Connect again"] && pressed == 1)
    }

    static let cutOff = [SleepReason.heat, .batteryFloor].map { PopUpStage.Ask(cutOff: $0) }

    @Test func whyTheMacSleptIsSaidInTheMenusWords() {
        for (ask, reason) in zip(Self.cutOff, [SleepReason.heat, .batteryFloor]) {
            let menu = YawnStatus(lastSleep: reason).menuWords(.init())
            #expect(ask.text == "\(menu.title).\n\(menu.text)" && ask.buttons.isEmpty && ask.isHot == (menu.extra == .heat))
            #expect(Lines.lines(ask.text, .fat(16, 850), NSFont.fatTracking(16), ask.width - 136).count == 2)
        }
    }

    static let sleepOff = PopUpStage.Ask(turnSleepOn: {}, leaveIt: {})

    @Test func aPopUpAboutSleepAsksLikeTheMenu() {
        var pressed: [String] = []
        let ask = PopUpStage.Ask { pressed.append("on") } leaveIt: { pressed.append("leave") }
        ask.buttons.forEach { $0.press() }
        #expect(ask.text == "Sleep is turned off on this Mac, so it stays awake" && ask.buttons.map(\.title) == ["Turn sleep back on", "Leave it"])
        #expect(pressed == ["on", "leave"])
    }

    static func run(_ stage: PopUpStage, _ seconds: Double, mouse: CGPoint? = nil) {
        for _ in 0..<Int((seconds * 120).rounded()) { stage.tick(1 / 120, mouse: mouse) }
    }

    @Test func comesOutAndGoesBack() {
        let stage = PopUpStage()
        var gone = false
        stage.gone = { gone = true }
        stage.show(.ask(Self.claude))
        Self.run(stage, 2.5)
        #expect(abs(stage.shape.frame.width - 318) < 2 && abs(stage.shape.frame.height - 106) < 2)
        #expect(stage.shape.frame.maxX < PopUpStage.size.width)
        stage.hide()
        Self.run(stage, 0.9)
        #expect(!gone && stage.shape.frame.height < 3)
        Self.run(stage, 0.1)
        #expect(gone && stage.content == nil)
    }

    /// VoiceOver finds "Close" without a pointer, and it can be seen.
    @Test func showsHowToCloseItWhenItStays() throws {
        func picture(_ stays: Bool) throws -> Data? {
            let stage = PopUpStage()
            stage.staysOpen = stays
            stage.show(.ask(Self.claude))
            Self.run(stage, 3)
            return try Shots.render(PopUpView(stage: stage), .light).dataProvider?.data as Data?
        }
        #expect(try picture(true) != picture(false))
        let stage = PopUpStage()
        stage.staysOpen = true
        stage.show(.ask(Self.claude))
        Self.run(stage, 3)
        #expect(Accessible.elements(PopUpView(stage: stage)).contains { $0.label == "Close" })
    }

    @Test func noticesThePointer() {
        let stage = PopUpStage()
        var told: [Bool] = []
        stage.pointerMoved = { told.append($0) }
        stage.show(.ask(Self.claude))
        Self.run(stage, 1.5, mouse: .init(x: 5, y: 150))
        #expect(told == [])
        Self.run(stage, 0.1, mouse: .init(x: 400, y: 50))
        #expect(told == [true])
        Self.run(stage, 0.1, mouse: .init(x: 5, y: 150))
        #expect(told == [true, false])
    }

    @Test func comesBackWhenItIsNeededWhileLeaving() {
        let stage = PopUpStage()
        stage.show(.ask(Self.claude))
        Self.run(stage, 2)
        stage.hide()
        Self.run(stage, 0.4)
        stage.show(.ask(Self.both))
        Self.run(stage, 2.5)
        #expect(stage.isOpen && stage.ask == Self.both && abs(stage.shape.frame.width - 416) < 2)
    }

    /// Nobody should see it peek while macOS asks for the password.
    @Test func lookingAwayIsOverBeforeMacOSAsks() {
        for before in [PopUpStage.Content.ask(Self.claude), .menu(MenuCard(FakeController(), enterPassword: {}, openSetup: {}, openSettings: {}))] {
            let stage = PopUpStage()
            stage.show(before)
            Self.run(stage, 2)
            #expect(stage.springs.shut.x < 0.1 && stage.springs.away.x < 0.1)
            stage.lookAway()
            Self.run(stage, 0.3)    // a little less than Motion.lookAway
            #expect(stage.springs.shut.x > 0.97 && stage.springs.away.x > 0.97)
        }
    }

    @Test func hangsStillForThePassword() {
        let stage = PopUpStage()
        stage.lookAway()
        Self.run(stage, 0.5)
        #expect(abs(stage.shape.frame.height - 106) < 3)
        stage.settle()
        for path in PopUpStage.Springs.all { #expect(stage.springs[keyPath: path].speed == 0) }
        #expect(stage.springs.shut.x == 1 && stage.springs.away.x == 1)
    }

    /// The menu can be open when the agents finish or begin.
    @Test(arguments: 0..<20) func theEyesNeverJumpWhenTheMenuChanges(moment: Int) {
        func menu(_ decision: Decision) -> PopUpStage.Content {
            .menu(MenuCard(FakeController(status: .init(decision: decision)), enterPassword: {}, openSetup: {}, openSettings: {}))
        }
        let work = menu(.hold(.agentsWorking)), needs = menu(.hold(.waitingForYou)), sleep = menu(.allowSleep(.agentsDone))
        for (old, new) in [(work, sleep), (work, needs), (needs, work)] {
            let stage = PopUpStage()
            stage.show(old)
            for _ in 0..<(242 + moment) { stage.tick(1 / 60) }      // it blinks after 4.1 s
            var eyes = [stage.eyes]
            stage.show(new)
            for _ in 0..<30 { stage.tick(1 / 60); eyes.append(stage.eyes) }
            #expect(StageTests.isSmooth(eyes, asleep: new == sleep), "\(eyes)")
        }
    }

    /// It goes on from where it is, so nothing has changed yet at the moment it closes.
    @Test(arguments: [40, 100, 160, 230]) func closingBeginsWithThePictureBeforeIt(moment: Int) throws {
        let menu = PopUpStage.Content.menu(MenuCard(FakeController(status: .init(decision: .hold(.agentsWorking))), enterPassword: {}, openSetup: {}, openSettings: {}))
        for content in [menu, .ask(Self.claude), .hello] {
            let stage = PopUpStage()
            func picture() throws -> Data {
                let view = Canvas { context, _ in stage.draw(in: context, Sky(.light)) }.frame(width: PopUpStage.size.width, height: PopUpStage.size.height)
                return try #require(ImageRenderer(content: view).cgImage?.dataProvider?.data as Data?)
            }
            stage.show(content)
            for _ in 0..<moment { stage.tick(1 / 60) }
            let before = try picture()
            stage.hide()
            #expect(StageTests.looksSame(try picture(), before))
        }
    }

    @Test func sweatsFromTheStartUntilItIsGone() {
        let stage = PopUpStage()
        stage.show(.ask(.init(cutOff: .heat)))
        for _ in 0..<100 { #expect(stage.isHot); stage.tick(1 / 60) }
        stage.hide()
        while stage.content != nil { #expect(stage.isHot); stage.tick(1 / 60) }
        stage.show(.ask(.init(cutOff: .batteryFloor)))
        #expect(!stage.isHot)
    }

    @Test func comesToRest() {
        let menu = PopUpStage.Content.menu(MenuCard(FakeController(), enterPassword: {}, openSetup: {}, openSettings: {}))
        for content in [menu, .ask(Self.claude)] {
            let stage = PopUpStage()
            stage.show(content)
            for _ in 0..<150 { stage.tick(1 / 60) }
            let frame = stage.shape.frame
            #expect(Double(frame.height) == (content == menu ? stage.card!.height : PopUpStage.height))
            for _ in 0..<60 { stage.tick(1 / 60); #expect(stage.shape.frame == frame) }
        }
    }

    /// Nothing of it may hang under the menu bar and then vanish.
    @Test func theLastBitGoesFast() {
        for content in [PopUpStage.Content.ask(Self.claude), .hello] {
            let stage = PopUpStage()
            stage.show(content)
            for _ in 0..<120 { stage.tick(1 / 60) }
            stage.hide()
            var heights: [Double] = []
            while stage.content != nil { stage.tick(1 / 60); heights.append(stage.shape.frame.height) }
            #expect(heights.filter { $0 > 3 && $0 < 9 }.count <= 3, "\(heights)")
        }
    }

    @Test func onlyFadesWithReduceMotion() {
        let stage = PopUpStage()
        stage.isCalm = true
        stage.show(.ask(Self.claude))
        #expect(stage.opacity == 0 && stage.shape.frame.width == 318)
        Self.run(stage, 0.25)
        #expect(stage.opacity == 1)
    }

    /// SwiftUI leaves out drawing it thinks is the same as before, which tests of the stage alone don't notice.
    @Test(arguments: [true, false]) func everyFrameIsDrawn(withWords: Bool) async throws {
        let stage = PopUpStage()
        let host = NSHostingView(rootView: PopUpView(stage: stage))
        let window = NSWindow(contentRect: .init(origin: .zero, size: PopUpStage.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let folder = ProcessInfo.processInfo.environment["YAWN_FILM"].map { URL(fileURLWithPath: $0) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        stage.show(withWords ? .ask(Self.claude) : .hello)
        Self.run(stage, 0.34)
        var pillows: Set<Data> = []
        for i in 0..<30 {
            Self.run(stage, 1 / 30)
            try await Task.sleep(for: .milliseconds(33))
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            // Only the part with the pillow, because the words move on their own.
            let scale = Double(rep.pixelsWide) / PopUpStage.size.width
            let part = CGRect(x: (PopUpStage.home - 50) * scale, y: 0, width: 100 * scale, height: PopUpStage.size.height * scale)
            let pillow = try #require(rep.cgImage?.cropping(to: part))
            pillows.insert(try #require(NSBitmapImageRep(cgImage: pillow).representation(using: .png, properties: [:])))
            if let folder {
                let name = String(format: withWords ? "popup %02d.png" : "hello %02d.png", i)
                try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: name))
            }
        }
        #expect(pillows.count >= 28)
    }

    /// Set YAWN_SHOTS to a folder to see it as frames. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_SHOTS"] != nil)) func film() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_SHOTS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func save(_ stage: PopUpStage, _ name: String) throws {
            let host = NSHostingView(rootView: PopUpView(stage: stage))
            host.frame = .init(origin: .zero, size: PopUpStage.size)
            host.layoutSubtreeIfNeeded()
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(PopUpStage.size.width * 2), pixelsHigh: Int(PopUpStage.size.height * 2),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = PopUpStage.size
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "popup \(name).png"))
        }
        let password = PopUpStage.Ask(text: Account.popUp(isAdmin: false), buttons: [.init(title: "Enter password") {}], width: 424)
        for (name, ask, mouse) in [("one", Self.claude, nil), ("no admin", password, nil), ("two", Self.both, nil), ("long names", Self.long, nil), ("pointer", Self.claude, CGPoint(x: 400, y: 50)),
                                  ("lost Claude Code", Self.lost[0], nil), ("lost Codex", Self.lost[1], nil), ("lost both", Self.lost[2], nil), ("sleep is off", Self.sleepOff, nil), ("too hot", Self.cutOff[0], nil), ("battery too low", Self.cutOff[1], nil)] {
            let stage = PopUpStage()
            stage.show(.ask(ask))
            Self.run(stage, 3, mouse: mouse)
            try save(stage, name)
        }
        let stays = PopUpStage()
        stays.staysOpen = true
        stays.hang(at: 30, on: .init(x: 0, y: 0, width: 1440, height: 900), besideMiddle: false)
        stays.show(.ask(Self.both))
        Self.run(stays, 3)
        try save(stays, "far left with VoiceOver")
        for time in [0.36, 0.40, 0.44, 0.50, 0.56, 0.64, 0.76, 0.95] {
            let stage = PopUpStage()
            stage.show(.ask(Self.claude))
            Self.run(stage, time)
            try save(stage, String(format: "in %.2f", time))
        }
        for time in [0.06, 0.14, 0.22, 0.27, 0.32, 0.40, 0.50] {
            let stage = PopUpStage()
            stage.show(.ask(Self.claude))
            Self.run(stage, 2)
            stage.hide()
            Self.run(stage, time)
            try save(stage, String(format: "out %.2f", time))
        }
        let away = PopUpStage()
        away.lookAway()
        Self.run(away, 0.5)
        away.settle()
        try save(away, "password")
    }
}
