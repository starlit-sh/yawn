import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// "Set up" beside the iPhone: the window of Settings shows the steps, and is Settings again at the end.
@MainActor struct PhoneStepsTests {
    @MainActor final class Room {
        let fake: FakeController, steps = PhoneSteps(), window = PlayedTests.Pretend(), host: HostWindow
        var clicksElsewhere = false

        init(_ change: (FakeController) -> Void = { _ in }, scale: Double = 1, scheme: ColorScheme = .light, still: Bool = false) {
            fake = SettingsTests.full(false)
            fake.steps = [.keepAwake: .done, .claude: .done, .codex: .done, .phone: .done]
            (fake.delay, fake.results[.phone], fake.shortcuts) = (.milliseconds(1), [.needsYou("")], [.open(mayReplace: false)])
            change(fake)
            host = HostWindow(title: "Test", resizes: true, window: window) { [fake, steps] _ in
                SettingsView(controller: fake, phoneSteps: steps, place: .phone).environment(\.textScale, scale).environment(\._accessibilityReduceMotion, still).environment(\.colorScheme, scheme)
            }
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            steps.host = host
            (steps.pace.look, steps.pace.done) = (.milliseconds(60), .milliseconds(20))
            host.onClose = { [steps] in steps.close() }
            (host.front.pressed, host.front.holdsKey, host.front.isActive) = ({ [weak self] _ in self?.clicksElsewhere == true }, { false }, { false })
            host.show()
        }

        func press(_ label: String, settles: Bool = true) { Accessible.press(label, in: window, settles: settles) }
        var said: [String] { Accessible.elements(in: window).filter { !$0.label.isEmpty }.map(\.label) }

        func picture() throws -> NSBitmapImageRep {
            let all = try #require(window.contentView?.superview)
            all.layoutSubtreeIfNeeded()
            let rep = try #require(all.bitmapImageRepForCachingDisplay(in: all.bounds))
            all.cacheDisplay(in: all.bounds, to: rep)
            return rep
        }
    }

    private func wait(_ what: Comment, _ room: Room, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() {
            room.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(done(), what)
    }
    private static let first = PhoneWords.long(.add, "")

    /// Nothing opens beside Settings, and no page comes before the first step.
    @Test func theStepsTakeThePlaceOfSettings() async throws {
        let room = Room()
        room.steps.pace.look = .seconds(60)
        let before = room.window.frame, came = room.window.came
        #expect(room.said.contains(SettingsView.wakes))
        room.press("Set up iPhone again")
        #expect(room.said.contains(Self.first) && room.said.contains("Back") && !room.said.contains(SettingsView.wakes) && !room.said.contains("Agents"))
        #expect(room.window.frame == before && room.window.came == came)
        room.press("Back")
        try await wait("Settings again", room) { room.steps.flow == nil }
        Shots.settle()
        #expect(room.said.contains(SettingsView.wakes) && !room.said.contains(Self.first) && room.window.frame == before && room.window.isVisible)
        #expect(Accessible.elements(in: room.window).filter(\.isSelected).map(\.label) == ["iPhone"] && room.fake.phoneStepsClosed == 1)
        room.press("Set up iPhone again")
        #expect(room.said.contains(Self.first), "and once more")
        room.window.close()
        #expect(room.steps.flow == nil && room.fake.phoneStepsClosed == 2)
    }

    /// It was somewhere else than in the middle.
    @Test(arguments: [1, 1.3], [false, true]) func besideShortcutsAndBackToItsPlace(scale: Double, goesBack: Bool) async throws {
        let room = Room(scale: scale), home = room.window.frame.offsetBy(dx: -31, dy: 12)
        room.steps.isCalm = { true }
        room.window.setFrame(home, display: false)
        room.press("Set up iPhone again")
        try await wait("small", room) { room.window.frame.width == SmallSetup.width && room.window.level == .floating && room.window.collectionBehavior.contains(.canJoinAllSpaces) }
        if goesBack { room.press("Back") } else {
            room.fake.shortcutWasAdded()
            try await wait("the next step", room) { room.steps.flow?.phonePart == .press && room.window.frame.width > 700 }
            #expect(room.window.frame.size == PhoneSteps.size(from: home.size) && abs(room.window.frame.midX - home.midX) <= 1 && abs(room.window.frame.midY - home.midY) <= 1)
            room.press("Back")
        }
        try await wait("Settings again", room) { room.steps.flow == nil && room.window.level == .normal }
        #expect(abs(room.window.frame.minX - home.minX) <= 1 && abs(room.window.frame.minY - home.minY) <= 1 && room.window.frame.size == home.size, "\(room.window.frame) was \(home)")
        #expect(!room.window.collectionBehavior.contains(.canJoinAllSpaces) && room.said.contains(SettingsView.wakes))
        room.window.close()
    }

    /// The last thing was a tap on the iPhone, so Yawn isn't the active app. Settings is in front all the same, unless somebody went to another app.
    @Test(arguments: [false, true]) func settingsIsInFrontAtTheEnd(clicksElsewhere: Bool) async throws {
        let room = Room()
        room.steps.pace.done = .seconds(2)
        room.press("Set up iPhone again")
        try await wait("Shortcuts", room) { room.fake.steps[.phone] == .needsYou("") && room.steps.flow?.sentTo == .shortcuts }
        room.fake.shortcutWasAdded()
        room.fake.steps[.phone] = .done
        try await wait("the switch", room) { room.steps.flow?.phonePart == .automate }
        room.fake.lastPhoneAutomation = Date()
        try await wait("works", room) { room.steps.flow?.movesOn == true && room.window.level == .normal }
        let came = room.window.came
        room.clicksElsewhere = clicksElsewhere
        try await wait("the end", room) { !room.steps.isOpen }
        #expect(room.window.isVisible && (room.window.came > came) != clicksElsewhere)
        room.window.close()
    }

    /// macOS may still say that the last click was in Shortcuts. And nothing of the steps stays behind.
    @Test func backAlwaysShowsSettings() async throws {
        let room = Room()
        room.steps.isCalm = { true }
        room.press("Set up iPhone again")
        try await wait("small", room) { room.window.frame.width == SmallSetup.width }
        weak let flow = room.steps.flow
        let came = room.window.came
        room.clicksElsewhere = true
        room.press("Back")
        #expect(room.window.came > came)
        try await wait("all gone", room) { flow == nil }
        room.window.close()
    }

    @Test func theRedButtonCancels() async throws {
        let room = Room()
        room.steps.isCalm = { true }
        room.press("Set up iPhone again")
        try await wait("small", room) { room.window.frame.width == SmallSetup.width }
        room.window.close()
        #expect(room.steps.flow == nil && room.fake.phoneStepsClosed == 1 && !room.fake.finished)
        let frame = room.window.frame
        try await Task.sleep(for: .milliseconds(400))
        #expect(room.window.frame == frame && !room.window.isVisible, "nothing looks for Shortcuts any more")
    }

    /// Trying another server can take a while, and the iPhone comes after that.
    @Test func nothingBeginsOnceTheWindowIsClosed() async throws {
        let room = Room()
        room.window.close()
        room.steps.open(room.fake, from: SettingsStage(), size: room.window.frame.size)
        try await Task.sleep(for: .milliseconds(200))
        #expect(room.steps.flow == nil && room.fake.ran.isEmpty && room.fake.newKeys.isEmpty)
    }

    @Test func thePasswordComesFirst() async throws {
        let room = Room { $0.steps[.keepAwake] = .waiting }
        room.press("Set up iPhone again")
        #expect(room.said.contains("Enter password") && room.said.contains("Back") && room.fake.ran.isEmpty)
        room.press("Back")
        try await wait("Settings again", room) { room.steps.flow == nil }
        room.window.close()
    }

    /// Nothing may begin before the button, because the other Mac would lose the iPhone.
    @Test func anotherMacKeepsTheIPhoneUntilTheButton() async throws {
        let room = Room { $0.phoneIsTaken = true }
        room.press("Set up iPhone")
        try await Task.sleep(for: .milliseconds(150))
        #expect(room.said.contains("Use this Mac") && room.said.contains("Back") && room.fake.ran.isEmpty && room.fake.newKeys.isEmpty && room.window.frame.width > 700)
        room.window.close()
    }

    @Test(arguments: SetupFlow.PhonePart.allCases + [nil]) func everyStepLeadsBack(part: SetupFlow.PhonePart?) async throws {
        let room = Room { $0.phoneLink = FakeController.link; if part == nil { $0.results[.phone] = [.failed("No.")] } }
        room.steps.isCalm = { true }
        let before = room.window.frame
        room.press("Set up iPhone again")
        try await wait("it has begun", room) { room.fake.ran == [.phone] && room.fake.steps[.phone] != .working }
        let flow = try #require(room.steps.flow)
        if part == .press { room.fake.shortcutWasAdded() } else if let part { flow.showForPicture(part: part, usesCode: part == .code, sentTo: part == .send ? .airDrop : part == .add ? .shortcuts : nil) } else { try await wait("failed", room) { flow.problem != nil && flow.sentTo == nil } }
        for _ in 0..<20 { room.window.contentView?.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(room.said.contains(part.map { PhoneWords.long($0, flow.phoneApp) } ?? SetupFlow.failed), "\(room.said)")
        room.press("Back")
        try await wait("Settings again", room) { room.steps.flow == nil && room.window.frame == before }
        #expect(room.said.contains(SettingsView.wakes) && !room.said.contains("Back") && room.fake.phoneStepsClosed == 1)
        room.window.close()
    }

    /// The link says when this is for, and the question who is gone afterwards.
    @Test(arguments: [[], [WakePlatform.grok], WakePlatform.allCases]) func aNewKeySaysWhoItDisconnects(agents: [WakePlatform]) async throws {
        let room = Room { $0.wakeAgents = agents.reversed().map { WakeAgentViewTests.agent($0) } }
        #expect(!room.said.contains { $0.contains("Replace") })
        room.press("Lost your iPhone?")
        #expect(room.said.contains("Replace Wake Mac?") && room.said.contains(PhoneWords.newKey))
        #expect(room.said.filter { $0.contains("disconnects") } == (agents.isEmpty ? [] : agents.count == 1 ? ["This also disconnects Grok Bot."] : ["This also disconnects Duet, Dots and Grok Bot."]))
        room.press("Cancel")
        #expect(room.said.contains(SettingsView.wakes) && room.fake.newKeys.isEmpty)
        room.press("Lost your iPhone?")
        room.press("Replace it")
        #expect(room.said.contains(Self.first))
        try await wait("a new key", room) { room.fake.newKeys == [true] && room.steps.flow?.newKey == .made }
        room.window.close()
    }

    /// Whoever has to shut somebody out follows SECURITY.md. "Set up again" keeps the key.
    @Test func theSecurityPageNamesTheButtonsForANewKey() async throws {
        let page = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../SECURITY.md")
        let way = try #require(String(contentsOf: page, encoding: .utf8).split(separator: "\n").first { $0.hasPrefix("If someone else might have it") })
        let buttons = way.split(separator: "\"", omittingEmptySubsequences: false).enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        #expect(buttons.count == 2)
        let room = Room()
        for button in buttons {
            #expect(room.said.contains(button), "\(button)")
            room.press(button)
        }
        try await wait("a new key", room) { room.fake.newKeys == [true] }
        room.window.close()
    }

    @Test(arguments: [false, true]) func onlyAnIPhoneThatIsSetUpCanBeLost(isLost: Bool) {
        let room = Room { ($0.phoneIsPaired, $0.phoneIsLost, $0.steps[.phone]) = (false, isLost, .waiting) }
        #expect(room.said.contains("Set up iPhone") && !room.said.contains("Lost your iPhone?"))
        room.window.close()
    }

    /// It never jumps: the steps begin with it where Settings had it, and end with it where Settings has it.
    @Test func thePillowGoesThereAndBack() {
        let settings = SettingsStage(), stage = Stage(), corner = PhoneSteps.corner(in: .init(width: 801, height: 498))
        (settings.room, settings.holds) = (.init(width: 290, height: 498), .phone)
        for _ in 0..<300 { settings.advance(by: 1 / 60) }
        func isNear(_ a: Pillow, _ b: Pillow) -> Bool { abs(a.x - b.x - corner.x) < 1.5 && abs(a.y - b.y - corner.y) < 2.5 && abs(a.size - b.size) < 1 && abs(a.tilt - b.tilt) < 1 }
        var from = settings.pillowInWindow
        (from.x, from.y) = (from.x - corner.x, from.y - corner.y)
        stage.start(from: from)
        #expect(isNear(settings.pillowInWindow, stage.pillow))
        stage.show(.addShortcut)
        #expect(isNear(settings.pillowInWindow, stage.pillow), "it is still there")
        settings.isAway = true
        var last = stage.pillow, most = 0.0
        func go(_ seconds: Double) {
            for _ in 0..<Int(seconds * 60) {
                stage.advance(by: 1 / 60)
                settings.advance(by: 1 / 60)
                most = max(most, hypot(stage.pillow.x - last.x, stage.pillow.y - last.y))
                last = stage.pillow
            }
        }
        go(2)
        #expect(abs(stage.pillow.x - 546) < 1)
        var home = settings.home
        (home.x, home.y) = (home.x - corner.x, home.y - corner.y)
        stage.leave(to: home)
        stage.show(.phoneDone)      // the picture may change once more at the end
        go(0.55)
        #expect(isNear(settings.pillowInWindow, stage.pillow), "\(settings.pillowInWindow) after \(stage.pillow)")
        #expect(most < 65, "\(most) in one picture")
    }

    /// Set YAWN_STEPS_FILM to a folder to see the way there and back. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_STEPS_FILM"] != nil)) func film() async throws {
        let all = ProcessInfo.processInfo.environment, folder = URL(fileURLWithPath: all["YAWN_STEPS_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let room = Room({ $0.delay = .seconds(60) }, scale: all["YAWN_SCALE"].flatMap(Double.init) ?? 1, scheme: all["YAWN_DARK"] == nil ? .light : .dark, still: all["YAWN_STILL"] != nil)
        if all["YAWN_STILL"] != nil { room.steps.isCalm = { true } }
        room.steps.pace.look = all["YAWN_SMALL"] == nil ? .seconds(60) : .seconds(1.4)
        try await Task.sleep(for: .seconds(2))
        room.host.sight.visible = true
        let begin = ContinuousClock.now
        for i in 0..<170 {
            try await Task.sleep(until: begin + .milliseconds(33 * i))
            if i == 24 { room.press("Set up iPhone again", settles: false) }
            if i == 98 { room.press("Back", settles: false) }
            let now = ContinuousClock.now - begin
            try room.picture().representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "%03d-%05d.png", i, Int(now / .milliseconds(1)))))
        }
        room.window.close()
    }
}
