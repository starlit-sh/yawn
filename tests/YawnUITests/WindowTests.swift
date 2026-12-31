import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Where setup's window goes while the user is in another app. No window is shown.
@MainActor struct WindowTests {
    typealias Screen = Beside.Screen
    static let small = CGSize(width: 300, height: 400)
    /// 13 inch as it comes, with a notch and the Dock below.
    static let laptop = Screen(frame: .init(x: 0, y: 0, width: 1470, height: 956), room: .init(x: 0, y: 72, width: 1470, height: 846))
    static let largestText = Screen(frame: .init(x: 0, y: 0, width: 1024, height: 665), room: .init(x: 0, y: 72, width: 1024, height: 555))
    static let dockAtTheSide = Screen(frame: .init(x: 0, y: 0, width: 1470, height: 956), room: .init(x: 80, y: 0, width: 1390, height: 918))
    static let big = Screen(frame: .init(x: 0, y: 0, width: 2560, height: 1440), room: .init(x: 0, y: 72, width: 2560, height: 1343))
    /// To the left of the main one, and higher.
    static let second = Screen(frame: .init(x: -1920, y: 300, width: 1920, height: 1080), room: .init(x: -1920, y: 300, width: 1920, height: 1055))
    static let all = [laptop, largestText, dockAtTheSide, big]

    private func overlap(_ a: CGRect, _ b: CGRect) -> Double { let i = a.intersection(b); return i.isNull ? 0 : i.width * i.height }

    /// Windows of every size at every place: always on the screen, and never over the other window if there is room.
    @Test func itCoversNothingIfThereIsRoom() throws {
        for screen in Self.all {
            let room = screen.room
            for width in stride(from: 300.0, through: room.width, by: 90) {
                for x in stride(from: room.minX, through: room.maxX - width, by: 70) {
                    for height in [300.0, 480, room.height] {
                        for start in [room.minX, room.maxX - 300] {
                            let window = CGRect(x: x, y: room.minY + (room.height - height) / 2, width: width, height: height)
                            let now = CGRect(origin: .init(x: start, y: 200), size: Self.small)
                            let new = try #require(Beside.place(Self.small, beside: window, from: now, on: [screen]))
                            #expect(room.contains(new) && new.size == Self.small)
                            let hasRoom = max(window.minX - room.minX, room.maxX - window.maxX) >= Self.small.width + Beside.gap
                            if hasRoom {
                                #expect(overlap(new, window) == 0)
                                #expect(abs(new.midY - window.midY) < 1 || new.minY == room.minY || new.maxY == room.maxY, "level with it")
                            } else {
                                // The middle, from the top to the bottom, is where the button is.
                                #expect(overlap(new, .init(x: window.midX - 80, y: window.minY, width: 160, height: window.height)) == 0)
                            }
                            #expect(Beside.place(Self.small, beside: window, from: new, on: [screen]) == new, "it stays there")
                        }
                    }
                }
            }
        }
    }

    @Test func itStaysOnItsSide() throws {
        let window = CGRect(x: 1000, y: 500, width: 500, height: 500)
        for (x, side) in [(100.0, 1000 - 12 - 300.0), (2000, 1512)] {
            #expect(Beside.place(Self.small, beside: window, from: .init(x: x, y: 0, width: 300, height: 400), on: [Self.big]).map { Double($0.minX) } == side)
        }
        // Only the left has room.
        let right = CGRect(x: 900, y: 300, width: 560, height: 500)
        #expect(Beside.place(Self.small, beside: right, from: .init(x: 1158, y: 0, width: 300, height: 400), on: [Self.laptop])?.maxX == 888)
    }

    @Test func itGoesToTheScreenOfTheOtherWindow() throws {
        let window = CGRect(x: -1500, y: 500, width: 500, height: 500), now = CGRect(x: 1100, y: 300, width: 300, height: 400)
        let new = try #require(Beside.place(Self.small, beside: window, from: now, on: [Self.laptop, Self.second]))
        #expect(Self.second.room.contains(new) && overlap(new, window) == 0)
        #expect(Beside.place(Self.small, beside: .init(x: 9000, y: 9000, width: 500, height: 500), from: now, on: [Self.laptop, Self.second]) == nil)
    }

    /// A full screen covers everything, and the corner at the top right is the best of four that cover the same.
    @Test func overAFullScreen() {
        let screen = Screen(frame: Self.laptop.frame, room: .init(x: 0, y: 0, width: 1470, height: 924))
        #expect(Beside.place(Self.small, beside: screen.frame, from: .init(x: 500, y: 200, width: 300, height: 400), on: [screen])
                == CGRect(x: 1158, y: 512, width: 300, height: 400))
    }

    @Test func untilTheOtherWindowIsThere() {
        for screen in Self.all { #expect(screen.room.contains(Beside.waiting(Self.small, in: screen.room))) }
    }

    /// The guide for Dots: at the left edge, wherever it was. Only if it would cover the browser there, and the right has room, it goes there.
    @Test func onTheLeft() throws {
        for screen in Self.all + [Self.second] {
            let room = screen.room, atEdge = Beside.waiting(Self.small, in: room, onLeft: true)
            #expect(room.contains(atEdge) && atEdge.minX == room.minX + Beside.edge)
            for width in stride(from: 300.0, through: room.width, by: 90) {
                for x in stride(from: room.minX, through: room.maxX - width, by: 70) {
                    let window = CGRect(x: x, y: room.minY, width: width, height: room.height)
                    for start in [room.minX, room.maxX - 300] {
                        let new = try #require(Beside.place(Self.small, beside: window, from: .init(origin: .init(x: start, y: 200), size: Self.small), on: [screen], onLeft: true))
                        let hasRoomAtRight = room.maxX - window.maxX >= Self.small.width + Beside.gap
                        #expect(new == atEdge || hasRoomAtRight && overlap(atEdge, window) > 0 && overlap(new, window) == 0 && room.contains(new))
                        #expect(overlap(new, window) == 0 || !hasRoomAtRight)
                    }
                }
            }
        }
        let onSecond = CGRect(x: -1500, y: 400, width: 1400, height: 900), now = CGRect(x: 12, y: 300, width: 300, height: 400)
        #expect(Beside.place(Self.small, beside: onSecond, from: now, on: [Self.laptop, Self.second], onLeft: true) == Beside.waiting(Self.small, in: Self.second.room, onLeft: true))
    }

    /// Only for that guide.
    @Test func theOthersGoToTheRight() {
        for (name, flow) in Self.elsewhere() { #expect(flow.sentTo?.isOnLeft == (name == "cloud-chatgpt"), "\(name)") }
    }

    /// It has to fit on the smallest screen, at the largest text too.
    @Test(arguments: [1, 1.15, 1.3]) func theSmallWindowFits(scale: Double) {
        for (_, flow) in Self.elsewhere() {
            let size = NSHostingView(rootView: SmallSetup(flow: flow, settled: true).environment(\.textScale, scale)).fittingSize
            #expect(size.width == SmallSetup.width && size.height <= Self.largestText.room.height && size.height > 150)
        }
    }

    static func elsewhere() -> [(String, SetupFlow)] {
        func flow(_ sentTo: SetupFlow.Elsewhere, _ page: SetupFlow.Page, _ steps: [SetupStep: StepState], isSlow: Bool = false, mayReplace: Bool = false, again: Bool = false) -> SetupFlow {
            let fake = FakeController(steps: steps)
            fake.agentWasOpened = again
            if mayReplace { fake.phoneShortcut = .open(mayReplace: true) }
            let flow = SetupFlow(controller: fake, page: page)
            flow.showForPicture(part: sentTo == .airDrop ? .send : .add, isSlow: isSlow, sentTo: sentTo)
            return flow
        }
        return [
            ("remote-claude", flow(.remoteControl(.claude), .finish, [:])),
            ("remote-chatgpt", flow(.remoteControl(.codex), .finish, [:], isSlow: true)),
            ("shortcuts", flow(.shortcuts, .phone, [:])),
            ("shortcuts-slow", flow(.shortcuts, .phone, [:], isSlow: true, mayReplace: true)),
            ("airdrop", flow(.airDrop, .phone, [:])),
            ("airdrop-slow", flow(.airDrop, .phone, [:], isSlow: true)),
            ("chatgpt", flow(.agent, .agents, [.codex: .needsYou("In ChatGPT’s settings, choose Hooks, then Yawn, and click “Trust all”.")])),
            ("terminal", flow(.agent, .agents, [.codex: .needsYou("Run codex in Terminal and choose “Trust all and continue”. If it counts more than 9, some aren’t from Yawn.")])),
            ("terminal-slow", flow(.agent, .agents, [.codex: .needsYou("Run codex in Terminal and choose “Trust all and continue”. If it counts more than 9, some aren’t from Yawn.")], isSlow: true)),
            ("cloud-claude-again", flow(.cloud(.claude), .alwaysOn, [:], again: true)),
            ("browser", flow(.browser(.grok), .agents, [.claude: .notNeeded, .codex: .notNeeded])),
        ] + WakePlatform.allCases.flatMap { [("cloud-\($0.rawValue)", flow(.cloud($0), .alwaysOn, [:])), ("chat-\($0.rawValue)", flow(.chat($0), .alwaysOn, [:]))] }
    }

    // MARK: - When the window is small

    /// SwiftUI must not pull it back. Never on the screen.
    @Test func theWindowTakesTheSizeItIsGiven() async throws {
        let flow = SetupFlow(controller: FakeController(), page: .phone)
        var fitted = CGSize.zero
        let host = HostWindow(title: "Test", resizes: true) { close in SetupWindow(flow: flow, fit: { fitted = $0 }, onClose: close) }
        #expect(host.window.frame.size == SetupView.size)
        flow.showForPicture(sentTo: .shortcuts)
        try await wait { host.window.contentView?.layoutSubtreeIfNeeded(); return fitted.width > 0 }
        #expect(fitted.width == SmallSetup.width && fitted.height > 300)
        #expect(host.window.frame.size == SetupView.size, "only BesideMover changes it")
        for size in [CGSize(width: fitted.width, height: fitted.height.rounded(.up)), .init(width: 500, height: 450), SetupView.size] {
            host.window.setFrame(.init(origin: .init(x: 100, y: 100), size: size), display: false)
            host.window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            #expect(host.window.frame.size == size)
            #expect(host.window.contentView?.frame.size == size)
        }
        #expect(!host.window.isVisible)
    }

    private func wait(_ until: () -> Bool) async throws {
        for _ in 0..<800 where !until() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(until())
    }
    private let quick = SetupFlow.Pace(lookAway: .milliseconds(1), look: .milliseconds(1), done: .milliseconds(1), search: .milliseconds(5), reopen: .milliseconds(20))

    @Test func smallOnlyWhileTheUserIsInShortcuts() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.delay = .milliseconds(1)
        fake.results = [.phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        #expect(flow.sentTo == nil, "there is a moment to read it first")
        try await wait { flow.sentTo == .shortcuts && flow.isSlow }
        flow.addShortcut()
        #expect(flow.sentTo == .shortcuts, "opened again, it stays where it is")
        try await wait { fake.phoneShortcut != nil }
        fake.shortcutWasAdded()
        try await wait { flow.phonePart == .press }
        #expect(flow.sentTo == nil)
        flow.close()
    }

    /// While macOS's AirDrop window is open, setup is small. It is big again however that ends.
    @Test(arguments: [PhoneSending.sent, .closed, .notPossible]) func smallWhileAirDropIsOpen(end: PhoneSending) async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.delay = .milliseconds(1)
        fake.results = [.phone: [.needsYou("")]]
        (fake.phoneShortcut, fake.shortcuts, fake.sendings) = (.added, [.added], [end])
        var pace = quick
        pace.look = .milliseconds(100)
        let flow = SetupFlow(controller: fake, pace: pace)
        var cameBack = 0
        flow.cameBack = { cameBack += 1 }
        flow.start()
        try await wait { flow.phonePart == .press }
        #expect(flow.sentTo == nil)
        flow.sendShortcut()
        #expect(flow.sentTo == .airDrop && fake.sent == 0, "out of the way before the other window is there")
        try await wait { flow.phonePart == (end == .notPossible ? .code : .press) }
        #expect(flow.sentTo == nil && cameBack == 1)
        flow.close()
    }

    @Test func itFindsTheWindowForAirDrop() {
        func window(_ number: Int, _ pid: pid_t = 1, _ width: Double = 440, level: Int = 0) -> ScreenWindow {
            .init(number: number, pid: pid, frame: .init(x: Double(number), y: 0, width: width, height: 420), level: level)
        }
        // The menu bar's icon, its menu, another app, a small one, setup itself.
        let others = [window(1, 1, 30, level: 25), window(2, level: 25), window(3, 2), window(4, 1, 100), window(5)]
        #expect(ScreenWindow.airDrop(in: others, except: [5], of: 1) == nil)
        for level in [0, 3, 8] { #expect(ScreenWindow.airDrop(in: others + [window(6, level: level)], except: [5], of: 1)?.minX == 6) }
    }

    @Test func theCodeNeedsTheBigWindow() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done, .codex: .done])
        fake.delay = .milliseconds(1)
        fake.results = [.phone: [.needsYou("")]]
        fake.shortcuts = [.code]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait { flow.phonePart == .code }
        #expect(flow.sentTo == nil)
        flow.close()
    }

    /// Whoever signs in to ChatGPT first lands somewhere else, and only the small window is left of Yawn.
    @Test func theSettingsCanBeOpenedAgain() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .notNeeded])
        fake.delay = .milliseconds(1)
        fake.results = [.codex: [.needsYou("Trust all")], .phone: [.needsYou("")]]
        var pace = quick
        pace.reopen = .milliseconds(60)
        pace.patience = .seconds(600)       // on a very busy Mac the first step alone can take longer than the usual 5 seconds
        let flow = SetupFlow(controller: fake, pace: pace)
        flow.start()
        try await wait { flow.request != nil }
        #expect(!flow.isSlow)
        flow.openCodex()
        #expect(!flow.isSlow)
        try await wait { flow.isSlow }
        #expect(words(flow).contains(PhoneWords.openAgain) && flow.sentTo == .agent)
        flow.openCodex()
        #expect(!flow.isSlow && flow.sentTo == .agent && fake.helped == [.codex, .codex])
        try await wait { flow.isSlow }
        fake.steps[.codex] = .done
        try await wait { flow.page == .phone }
        flow.close()
        #expect(!flow.isSlow)
    }

    private func words(_ flow: SetupFlow) -> [String] { Accessible.elements(SmallSetup(flow: flow, settled: true)).map(\.label) }

    @Test func approvingAndInstalling() async throws {
        let fake = FakeController(steps: [.keepAwake: .done, .claude: .done])
        fake.delay = .milliseconds(1)
        fake.results = [.codex: [.needsYou("Trust all")], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake, pace: quick)
        var cameBack = 0
        flow.cameBack = { cameBack += 1 }
        flow.start()
        try await wait { flow.request != nil }
        #expect(flow.sentTo == nil)
        flow.openCodex()
        #expect(flow.sentTo == .agent && fake.helped == [.codex])
        fake.steps[.codex] = .done
        try await wait { cameBack == 1 }
        #expect(flow.page == .phone || flow.sentTo == nil)
        flow.close()
        #expect(flow.sentTo == nil)

        let none = FakeController(steps: [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded])
        none.delay = .milliseconds(1)
        none.results = [.claude: [.notNeeded], .codex: [.notNeeded], .phone: [.needsYou("")]]
        let installing = SetupFlow(controller: none, pace: quick)
        installing.start()
        #expect(installing.page == .agents)
        installing.gets(.grok)
        try await Task.sleep(for: .milliseconds(40))
        #expect(installing.sentTo == .browser(.grok))
        none.results[.claude] = [.failed("No")]
        try await wait { installing.sentTo == nil && installing.problem == "No" }       // it tries once more by itself before it says so
        installing.close()
    }

    /// Both are black, so they would look like one thing.
    @Test(arguments: ["shortcuts-slow", "airdrop-slow"]) func theButtonStandsApartFromThePicture(name: String) throws {
        let flow = try #require(Self.elsewhere().first { $0.0 == name }?.1)
        let picture = NSBitmapImageRep(cgImage: try Shots.render(SmallSetup(flow: flow, settled: true), .light))
        func isSky(_ x: Int, _ y: Int) -> Bool { picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB).map { min($0.redComponent, $0.greenComponent, $0.blueComponent) > 0.98 } ?? false }
        for x in stride(from: 156, through: 172, by: 4) {       // beside the button's words, which are as white as the window
            let button = try #require((0..<picture.pixelsHigh - 10).reversed().first { !isSky(x, $0) }.flatMap { low in (0..<low).reversed().first { isSky(x, $0) } })
            let gap = (0..<button).reversed().prefix { isSky(x, $0) }.count + 1
            #expect(gap >= 10, "\(Double(gap) / 2) points at \(x / 2)")
        }
    }

    // MARK: - Pictures

    /// Set YAWN_WINDOWS to a folder. Draws whole screens with both windows. Shortcuts' own is only an outline: its real size isn't known.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_WINDOWS"] != nil)) func pictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_WINDOWS"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for dark in [false, true] {
            for (name, flow) in Self.elsewhere() {
                for scale in dark ? [1] : [1, 1.3] {
                    try save(SmallSetup(flow: flow, settled: true).environment(\.textScale, scale), dark, folder, "small \(name)\(scale > 1 ? " largest text" : "")")
                }
            }
        }
        let flows = Dictionary(uniqueKeysWithValues: Self.elsewhere())
        func middle(_ width: Double, _ height: Double, _ screen: Screen) -> CGRect { Beside.middle(.init(width: width, height: height), of: screen.room) }
        let scenes: [(String, Screen, String, String, CGRect)] = [
            ("1 13 inch", Self.laptop, "shortcuts", "Shortcuts", middle(560, 560, Self.laptop)),
            ("2 13 inch, big Shortcuts window", Self.laptop, "shortcuts", "Shortcuts", middle(1100, 720, Self.laptop)),
            ("3 13 inch, largest text", Self.largestText, "shortcuts", "Shortcuts", middle(560, 500, Self.largestText)),
            ("4 big screen", Self.big, "shortcuts", "Shortcuts", middle(560, 560, Self.big)),
            ("6 13 inch, AirDrop", Self.laptop, "airdrop", "AirDrop", middle(440, 420, Self.laptop)),
            ("7 13 inch, AirDrop, largest text", Self.largestText, "airdrop", "AirDrop", middle(440, 420, Self.largestText)),
            ("5 13 inch, ChatGPT", Self.laptop, "chatgpt", "ChatGPT", middle(1000, 720, Self.laptop)),
        ]
        for (name, screen, flow, app, window) in scenes {
            let small = SmallSetup(flow: flows[flow]!, settled: true).environment(\.textScale, 1), size = NSHostingView(rootView: small).fittingSize
            let place = try #require(Beside.place(size, beside: window, from: Beside.waiting(size, in: screen.room), on: [screen]))
            func top(_ r: CGRect) -> CGPoint { .init(x: r.minX, y: screen.frame.height - r.maxY) }
            let view = ZStack(alignment: .topLeading) {
                Color(white: 0.62)
                Color(white: 0.9).frame(height: screen.frame.maxY - screen.room.maxY)
                RoundedRectangle(cornerRadius: 18).fill(Color(white: 0.75)).frame(width: 620, height: 58).offset(x: screen.frame.midX - 310, y: screen.frame.height - 64)
                ZStack {
                    Color.white
                    VStack { Text(app).font(.system(size: 26, weight: .semibold)); Text("stand-in, not Apple’s real window").font(.system(size: 14)) }.foregroundStyle(.gray)
                    if app == "Shortcuts" { Text("Add Shortcut").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 40).padding(.vertical, 9)
                        .background(Color.blue, in: .rect(cornerRadius: 8)).frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 24) }
                }
                .frame(width: window.width, height: window.height).clipShape(.rect(cornerRadius: 12)).offset(x: top(window).x, y: top(window).y)
                .zIndex(app == "AirDrop" ? 1 : 0)      // it opens later, and Yawn isn't above everything then
                small.clipShape(.rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(.black.opacity(0.25)))
                    .offset(x: top(place).x, y: top(place).y)
            }
            .frame(width: screen.frame.width, height: screen.frame.height)
            try save(view, false, folder, name)
        }
    }

    private func save(_ view: some View, _ dark: Bool, _ folder: URL, _ name: String) throws {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = .init(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: "\(name)\(dark ? ", dark" : "").png"))
    }
}
