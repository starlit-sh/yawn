import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Draws every screen into pictures, in memory.
@MainActor enum Shots {
    struct Shot { var name: String; var view: AnyView }

    /// A moment of setup. `picture` is the name that the tests use for it.
    struct Moment { var picture: String, view: AnyView }

    static func setup(_ page: SetupFlow.Page, _ steps: [SetupStep: StepState] = [:], looksAway: Bool = false, movesOn: Bool = false,
                      taken: Bool = false, inTerminal: Bool = false, claudeInTerminal: Bool = false, isAdmin: Bool = true, counts: Bool? = nil, macOSWarns: Bool = false,
                      trouble: PhoneTrouble? = nil, isOff: Bool = false, sleepTrouble: SleepTrouble? = nil, part: SetupFlow.PhonePart = .add, scale: Double = 1) -> AnyView {
        let order: [SetupFlow.Page] = [.password, .sleep, .agents, .phone]
        var all: [SetupStep: StepState] = [:]
        let before = Set(order.prefix { $0 != page })
        if page != .welcome, page != .finish {
            if before.contains(.password) { all[.keepAwake] = .done }
            if before.contains(.agents) { all[.claude] = .done; all[.codex] = .done }
        }
        let fake = FakeController(steps: all.merging(steps) { $1 }, phoneLink: FakeController.link)
        fake.phoneIsTaken = taken
        fake.codexIsInTerminal = inTerminal
        fake.claudeIsInTerminal = claudeInTerminal
        fake.countsThisMac = counts
        fake.macOSWarnsAboutYawn = macOSWarns
        fake.phoneTrouble = trouble
        fake.settings.enabled = !isOff
        fake.sleepIsOffElsewhere = page == .sleep
        fake.sleepTrouble = sleepTrouble
        let flow = SetupFlow(controller: fake, page: page)
        flow.isAdmin = isAdmin
        flow.showForPicture(looksAway: looksAway, movesOn: movesOn, stars: movesOn ? before.union([page]) : before, part: part, usesCode: part == .code)
        return AnyView(SetupView(flow: flow, settled: true) {}.environment(\.textScale, scale))
    }

    static func moments(scale: Double = 1) -> [Moment] {
        let codex = StepState.needsYou("In ChatGPT’s settings, choose Hooks, then Yawn, and click “Trust all”.")
        let terminal = StepState.needsYou("Run codex in Terminal and choose “Trust all and continue”. If it counts more than 9, some aren’t from Yawn.")
        let everything: [SetupStep: StepState] = [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .done]
        return [
            Moment(picture: "welcome", view: setup(.welcome, scale: scale)),
            Moment(picture: "welcomecounted", view: setup(.welcome, counts: true, scale: scale)),
            Moment(picture: "password", view: setup(.password, scale: scale)),
            Moment(picture: "typing", view: setup(.password, looksAway: true, scale: scale)),
            Moment(picture: "allowed", view: setup(.password, [.keepAwake: .done], movesOn: true, scale: scale)),
            Moment(picture: "wrong", view: setup(.password, [.keepAwake: .failed(refused)], scale: scale)),
            Moment(picture: "wrongplace", view: setup(.password, [.keepAwake: .failed(wrongPlace)], scale: scale)),
            Moment(picture: "wrongsomehow", view: setup(.password, [.keepAwake: .failed("")], scale: scale)),
            Moment(picture: "noadmin", view: setup(.password, isAdmin: false, scale: scale)),
            Moment(picture: "password27", view: setup(.password, macOSWarns: true, scale: scale)),
            Moment(picture: "noadmin27", view: setup(.password, isAdmin: false, macOSWarns: true, scale: scale)),
            Moment(picture: "nosleep", view: setup(.sleep, scale: scale)),
            Moment(picture: "nosleepagain", view: setup(.sleep, sleepTrouble: .offAgain, scale: scale)),
            Moment(picture: "nosleepfailed", view: setup(.sleep, sleepTrouble: .failed, scale: scale)),
            Moment(picture: "both", view: setup(.agents, [.claude: .done, .codex: codex], scale: scale)),
            Moment(picture: "bothdone", view: setup(.agents, [.claude: .done, .codex: .done], movesOn: true, scale: scale)),
            Moment(picture: "claude", view: setup(.agents, [.claude: .done, .codex: .notNeeded], scale: scale)),
            Moment(picture: "codex", view: setup(.agents, [.claude: .notNeeded, .codex: terminal], inTerminal: true, scale: scale)),
            Moment(picture: "none", view: setup(.agents, [.claude: .notNeeded, .codex: .notNeeded], scale: scale)),
            Moment(picture: "three", view: setup(.agents, [.claude: .done, .codex: codex, .grok: .done], scale: scale)),
            Moment(picture: "four", view: setup(.agents, [.claude: .done, .codex: codex, .grok: .done, .antigravity: .done], scale: scale)),
            Moment(picture: "five", view: setup(.agents, [.claude: .done, .codex: terminal, .grok: .done, .antigravity: .done, .opencode: .done], inTerminal: true, scale: scale)),
            Moment(picture: "fourdone", view: setup(.agents, [.claude: .done, .codex: .done, .grok: .done, .antigravity: .done], movesOn: true, scale: scale)),
            Moment(picture: "fivedone", view: setup(.agents, [.claude: .done, .codex: .done, .grok: .done, .antigravity: .done, .opencode: .done], movesOn: true, scale: scale)),
            Moment(picture: "antigravityonly", view: setup(.agents, [.claude: .notNeeded, .codex: .notNeeded, .antigravity: .done], scale: scale)),
            Moment(picture: "grokonly", view: setup(.agents, [.claude: .notNeeded, .codex: .notNeeded, .grok: .done], scale: scale)),
            Moment(picture: "phone", view: setup(.phone, scale: scale)),
            Moment(picture: "phonepress", view: setup(.phone, part: .press, scale: scale)),
            Moment(picture: "phonecode", view: setup(.phone, part: .code, scale: scale)),
            Moment(picture: "phoned", view: setup(.phone, [.phone: .done], movesOn: true, part: .press, scale: scale)),
            Moment(picture: "phoneautomation", view: setup(.phone, [.phone: .done], part: .automate, scale: scale)),
            Moment(picture: "phoneautomationgrok", view: setup(.phone, [.claude: .notNeeded, .codex: .notNeeded, .grok: .done, .antigravity: .done, .opencode: .done, .phone: .done], part: .automate, scale: scale)),
            Moment(picture: "taken", view: setup(.phone, [.phone: .needsYou("")], taken: true, part: .code, scale: scale)),
            Moment(picture: "ready", view: setup(.finish, everything, scale: scale)),
            Moment(picture: "readyfour", view: setup(.finish, everything.merging([.grok: .done, .antigravity: .done]) { $1 }, scale: scale)),
            Moment(picture: "readyskipped", view: setup(.finish, everything.merging([.phone: .waiting]) { $1 }, scale: scale)),
            Moment(picture: "readynophone", view: setup(.finish, everything.merging([.phone: .notNeeded]) { $1 }, scale: scale)),
            Moment(picture: "readyclaude", view: setup(.finish, everything.merging([.codex: terminal]) { $1 }, scale: scale)),
            Moment(picture: "readycodex", view: setup(.finish, everything.merging([.claude: .notNeeded]) { $1 }, scale: scale)),
            Moment(picture: "readyclaudeterminal", view: setup(.finish, everything.merging([.codex: .notNeeded]) { $1 }, claudeInTerminal: true, scale: scale)),
            Moment(picture: "readycodexterminal", view: setup(.finish, everything.merging([.claude: .notNeeded]) { $1 }, inTerminal: true, scale: scale)),
            Moment(picture: "readylater", view: setup(.finish, everything, trouble: .network, scale: scale)),
            Moment(picture: "readyoff", view: setup(.finish, everything, isOff: true, scale: scale)),
            Moment(picture: "notconnected", view: setup(.finish, [.keepAwake: .done, .phone: .notNeeded], scale: scale)),
            Moment(picture: "notconnectedfour", view: setup(.finish, [.keepAwake: .done, .grok: .waiting, .antigravity: .waiting, .phone: .notNeeded], scale: scale)),
            Moment(picture: "notconnectednone", view: setup(.finish, [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded, .phone: .notNeeded], scale: scale)),
            Moment(picture: "notconnectedphone", view: setup(.finish, [.keepAwake: .done, .phone: .done], scale: scale)),
            Moment(picture: "noperm", view: setup(.finish, scale: scale)),
        ] + AlwaysOnTests.moments(scale: scale)
    }

    static let refused = "macOS didn’t start Yawn’s helper. If Yawn is turned off in System Settings, under General > Login Items, turn it on there, then try again."
    static let wrongPlace = "Quit Yawn, move it to the Applications folder and open it there."

    static func menu(_ status: YawnStatus, setUp: Bool = true) -> AnyView {
        let fake = FakeController(status: status, steps: setUp ? Dictionary(uniqueKeysWithValues: SetupStep.usual.map { ($0, .done) }) : [:])
        return AnyView(MenuShot.view(fake))
    }

    static func menuWithoutWake(_ status: YawnStatus, _ why: PhoneTrouble) -> AnyView {
        let fake = FakeController(status: status, steps: Dictionary(uniqueKeysWithValues: SetupStep.usual.map { ($0, .done) }))
        (fake.phoneIsPaired, fake.phoneTrouble) = (true, why)
        return AnyView(MenuShot.view(fake))
    }

    static var settingsWithPhone: AnyView {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        return AnyView(SettingsView(controller: fake))
    }

    static var settingsWithTrouble: AnyView {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        fake.phoneTrouble = .helper
        return AnyView(SettingsView(controller: fake))
    }

    /// Every row there can be.
    static var settingsWithAll: AnyView {
        let fake = FakeController(steps: [.phone: .done])
        fake.phoneIsPaired = true
        fake.updatesItself = true
        fake.countsThisMac = true
        fake.ownServer = ""
        return AnyView(SettingsView(controller: fake))
    }

    static func leaving(_ removal: Removal) -> AnyView {
        let fake = FakeController()
        fake.removal = removal
        return AnyView(SettingsView(controller: fake))
    }

    private static func planned(_ decision: Decision, in seconds: Double) -> YawnStatus {
        var status = YawnStatus(decision: decision)
        status.nextRun = Date() + seconds
        return status
    }

    static var smallShots: [Shot] {
        [
            Shot(name: "Menu: working", view: menu(.init(decision: .hold(.agentsWorking), workingAgents: [.claude, .codex]))),
            Shot(name: "Menu: OpenCode is working", view: menu(.init(decision: .hold(.agentsWorking), workingAgents: [.opencode]))),
            Shot(name: "Menu: waiting for you", view: menu(.init(decision: .hold(.waitingForYou)))),
            Shot(name: "Menu: planned soon", view: menu(planned(.hold(.plannedRun), in: 300))),
            Shot(name: "Menu: planned later", view: menu(planned(.allowSleep(.agentsDone), in: 3 * 3600))),
            Shot(name: "Menu: planned in days", view: menu(planned(.allowSleep(.agentsDone), in: 3 * 86_400))),
            Shot(name: "Menu: can sleep", view: menu(.init(lastSleep: .batteryFloor))),
            Shot(name: "Menu: no server", view: menuWithoutWake(.init(), .noServer)),
            Shot(name: "Menu: working, VPN", view: menuWithoutWake(.init(decision: .hold(.agentsWorking), workingAgents: [.claude]), .vpnOrCable)),
            Shot(name: "Menu: waiting for you, no server", view: menuWithoutWake(.init(decision: .hold(.waitingForYou)), .noServer)),
            Shot(name: "Menu: problem", view: menu(.init(decision: .hold(.agentsWorking), workingAgents: [.claude],
                                                       problem: "Yawn lost its permission to hold off sleep."), setUp: false)),
            Shot(name: "Menu: stopped", view: menu(.init(decision: .allowSleep(.yawnFailed), workingAgents: [.claude],
                                                       problem: "Yawn stopped keeping your Mac awake because it can't check the battery or heat."))),
            Shot(name: "Menu: too hot", view: menu(.init(decision: .allowSleep(.heat)))),
            Shot(name: "Menu: low battery", view: menu(.init(decision: .allowSleep(.batteryFloor)))),
            Shot(name: "Menu: sleep is off", view: AnyView(MenuShot.view(SleepIsOffTests.off()))),
            Shot(name: "Menu: sleep is off again", view: AnyView(MenuShot.view(SleepIsOffTests.off(trouble: .offAgain)))),
            Shot(name: "Menu: sleep is off, failed", view: AnyView(MenuShot.view(SleepIsOffTests.off(trouble: .failed)))),
            Shot(name: "Menu: sleep is off, known", view: AnyView(MenuShot.view(SleepIsOffTests.off(known: true)))),
            Shot(name: "Menu: sleep is off, known, low battery", view: AnyView(MenuShot.view(SleepIsOffTests.off(.init(decision: .allowSleep(.batteryFloor), mac: .init(onBattery: true, batteryPercent: 9)), known: true)))),
            Shot(name: "Menu: turned off", view: { let fake = SleepIsOffTests.off(.init(decision: .allowSleep(.turnedOff)), [.codex: .waiting]); fake.sleepIsOffElsewhere = false; return AnyView(MenuShot.view(fake)) }()),
            Shot(name: "Menu: keyboard", view: { let stage = MenuShot.stage(SleepIsOffTests.off()); stage.select(-1); stage.select(-1); stage.select(-1); return AnyView(PopUpView(stage: stage)) }()),
            Shot(name: "Icons", view: AnyView(HStack(spacing: 12) {
                ForEach([MenuBarArt.Face.work, .needs, .sleep, .problem], id: \.self) { Image(nsImage: MenuBarArt.image($0)) }
            }.padding(8))),
            Shot(name: "Settings", view: AnyView(SettingsView(controller: FakeController()))),
            Shot(name: "Settings: iPhone", view: settingsWithPhone),
            Shot(name: "Settings: iPhone trouble", view: settingsWithTrouble),
            Shot(name: "Settings: everything", view: settingsWithAll),
            Shot(name: "Settings: server", view: AnyView(SettingsView(controller: SettingsTests.full(false), opensServer: true))),
            Shot(name: "Settings: removing", view: AnyView(SettingsView(controller: FakeController(), asking: true))),
            Shot(name: "Settings: removed", view: leaving(.done("Your Mac goes to sleep as usual again."))),
            Shot(name: "Settings: removed, iPhone", view: leaving(.done("Now delete the Wake Mac shortcut on your iPhone."))),
            Shot(name: "Menu: an agent woke it", view: menu(WakeAgentViewTests.woke)),
        ] + WakeAgentViewTests.states.map { Shot(name: "Settings: \($0.name)", view: AnyView($0.view)) } + [
            Shot(name: "Settings: something left", view: leaving(.left(["Delete the Wake Mac shortcut on your iPhone.", "Click Done, then drag Yawn to the Trash."]))),
        ]
    }

    /// Lets SwiftUI do all that it still has to do. A set time would be too long on most Macs, and may be too short on a busy one.
    static func settle() {
        for _ in 0..<5 { for _ in 0..<1000 where CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {} }
    }

    /// Uses a real window that is never put on screen, because ImageRenderer leaves out system controls and some text.
    static func render(_ view: some View, _ scheme: ColorScheme) throws -> CGImage {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, scheme).environment(\.controlActiveState, .key))
        let window = KeyWindow(contentRect: .init(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        settle()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    /// Pretends to be in front, so controls get their normal colors.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        /// Sharp pictures, also on a Mac without a Retina display.
        override var backingScaleFactor: CGFloat { 2 }
    }

    static func write(_ image: CGImage, _ name: String, to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: folder.appending(path: name + ".png"))
    }

    static func save(to folder: URL) throws {
        for scheme in [ColorScheme.light, .dark] {
            let end = scheme == .dark ? "-dark" : ""
            for moment in moments() { try write(render(moment.view, scheme), moment.picture + end, to: folder) }
            for shot in smallShots { try write(render(shot.view, scheme), shot.name.replacing(":", with: "") + end, to: folder) }
        }
        try write(render(SettingsView(controller: FakeController()).environment(\.textScale, 1.3), .light), "Settings-large", to: folder)
        try write(render(settingsWithPhone.environment(\.textScale, 1.3), .light), "Settings iPhone-large", to: folder)
        try write(render(settingsWithAll.environment(\.textScale, 1.3), .light), "Settings everything-large", to: folder)
        for moment in moments(scale: 1.3) { try write(render(moment.view, .light), moment.picture + "-large", to: folder) }
    }
}
