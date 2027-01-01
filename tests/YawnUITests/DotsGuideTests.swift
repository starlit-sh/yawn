import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The small window that shows how to connect Dots. Nothing is shown and nothing is copied.
@MainActor struct DotsGuideTests {
    private static let address = "https://wake.example.com/mcp/0123456789abcdef0123456789abcdef"
    private static func fake(_ change: (inout DotsGuide) -> Void = { _ in }) -> FakeController {
        let fake = AlwaysOnTests.fake(.steps(.chatgpt, address: address))
        fake.dotsGuide.copies(.name, at: 0)
        change(&fake.dotsGuide)
        return fake
    }
    /// Every state of the guide.
    static var states: [(name: String, fake: FakeController)] {
        [("1 fresh", fake()), ("2 name pasted", fake { _ = $0.wasTaken(at: 9) }), ("3 both pasted", fake { _ = $0.wasTaken(at: 9); _ = $0.wasTaken(at: 10) }),
         ("4 by hand", fake { _ = $0.wasTaken(at: 0.1) }), ("5 something else copied", fake { $0.wasReplaced() })]
    }
    /// The small window as setup shows it. The one from Settings has the same view.
    private static func view(_ fake: FakeController) -> some View {
        let flow = SetupFlow(controller: fake, page: .alwaysOn)
        flow.showForPicture(sentTo: .cloud(.chatgpt))
        return SetupWindow(flow: flow) {}.fixedSize()
    }
    private func read(_ fake: FakeController) -> [String] { Accessible.elements(Self.view(fake)).map(\.label).filter { !$0.isEmpty } }

    @Test func itSaysOnlyWhatIsNextToDo() {
        let steps = WakeAgentWords.numbered(.chatgpt), said = Self.states.map { read($0.fake) }
        for (i, page) in [0, 0, 1, 0, 0].enumerated() {
            #expect(steps.indices.allSatisfy { said[i].contains(steps[$0]) == ($0 / 2 == page) }, "\(Self.states[i].name): \(said[i])")
            #expect(said[i].contains("Next") == (page == 0) && said[i].contains("Open it again") && said[i].contains("Back") && !said[i].contains { $0.contains("wake.example.com") })
        }
        #expect(said[0].contains { $0.contains("Not every plan has it.") }, "otherwise someone looks for a button that isn't there")
        #expect(said[0].contains("Name, copied") && said[0].contains("Connection, empty") && said[1].contains("Name, pasted") && said[1].contains("Connection, copied"), "\(said)")
        let fields = ["Name", "Description (optional)", "Connection"]
        for one in said.prefix(2) { #expect(one.filter { line in fields.contains { line.hasPrefix($0 + ",") } }.map { $0.prefix { $0 != "," } } == fields.map { $0[...] }, "in ChatGPT's order: \(one)") }
        #expect([0, 1, 3, 4].allSatisfy { said[$0].contains("Description (optional), stays empty") } && !said.joined().contains { $0.contains("Server URL") })
        #expect(said[3].contains("Copied Name") && said[3].contains("Copy Connection") && said[4].contains("Copy Name"), "\(said)")
    }

    @Test func theButtonsWork() {
        let fake = Self.states[4].fake
        #expect(Accessible.press("Copy Connection", in: Self.view(fake)) && fake.agentClicks == ["copy address"] && fake.dotsGuide.copied == .address)
        #expect(Accessible.press("Next", in: Self.view(fake)) && fake.dotsGuide.page == 1)
        #expect(Accessible.press("Back", in: Self.view(fake)) && fake.dotsGuide.page == 0 && fake.agentClicks.count == 1, "one page back")
        #expect(Accessible.press("Open it again", in: Self.view(fake)) && Accessible.press("Back", in: Self.view(fake)) && fake.agentClicks == ["copy address", "open", "close"])
    }

    @Test(arguments: [1, 1.15, 1.3]) func itFitsOnTheSmallestScreen(scale: Double) {
        for (name, fake) in Self.states {
            let size = NSHostingView(rootView: Self.view(fake).environment(\.textScale, scale)).fittingSize
            #expect(size.width == SmallSetup.width && size.height > 300 && size.height <= WindowTests.largestText.room.height, "\(name): \(size)")
            for one in Accessible.elements(Self.view(fake).environment(\.textScale, scale)) where !one.label.isEmpty { #expect(one.frame.minX >= 14 && one.frame.maxX <= 290, "\(name): \(one.label) \(one.frame)") }
        }
    }

    /// Duet and Grok Bot keep their small window with words.
    @Test(arguments: [WakePlatform.claude, .grok]) func theOthersStayAsTheyAre(agent: WakePlatform) {
        let fake = AlwaysOnTests.fake(.steps(agent, address: Self.address)), flow = SetupFlow(controller: fake, page: .alwaysOn)
        flow.showForPicture(sentTo: .cloud(agent))
        let said = Accessible.elements(SetupWindow(flow: flow) {}.fixedSize()).map(\.label)
        #expect(said.contains("Go on in \(agent.name)") && !said.contains("Next"))
    }

    /// Otherwise a Dot asks at night, when nobody can answer.
    @Test func afterConnectingItNamesThePermission() {
        #expect(WakeAgentWords.permission(.chatgpt).contains("Choose Always allow") && WakeAgentWords.trial(.chatgpt)[1].contains("allow all tools"))
    }

    // MARK: From Settings

    private func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done(), what)
    }

    /// At the left edge of a screen of this Mac.
    static func isAtTheLeft(_ window: NSWindow) -> Bool { NSScreen.screens.contains { window.frame.minX == $0.visibleFrame.minX + Beside.edge } }

    /// Beside the browser, above everything, and gone once the question is there.
    @Test func settingsShowsItInAWindowOfItsOwn() async throws {
        try #require(NSApplication.shared.activationPolicy() == .prohibited)
        let fake = Self.fake(), window = PlayedTests.Pretend()
        var closed = 0
        let guide = DotsGuideWindow(fake, window: window, back: {}) { closed += 1 }
        guide.mover.isCalm = { true }
        try await wait("small and above the browser") { window.contentView?.layoutSubtreeIfNeeded(); return window.isVisible && window.level == .floating && window.frame.width == DotsGuideView.width }
        #expect(Self.isAtTheLeft(window), "\(window.frame)")
        fake.agentAdding = .asking(WakeAgentViewTests.request)
        try await wait("closed") { closed == 1 && !window.isVisible }
        #expect(fake.agentClicks.isEmpty)
    }

    /// Settings is behind the browser for the others too, and during the first message.
    @Test(arguments: [(AgentAdding.Page.steps(.claude, address: "x"), "Go on in Claude"), (.steps(.grok, address: "x"), "Go on in Grok Bot"), (.trying(.claude), "Go on in Duet"), (.trying(.chatgpt), "Go on in ChatGPT")])
    func theOthersHaveASmallWindowToo(page: AgentAdding.Page, title: String) async throws {
        try #require(NSApplication.shared.activationPolicy() == .prohibited)
        let fake = AlwaysOnTests.fake(page), window = PlayedTests.Pretend()
        var closed = 0
        let guide = DotsGuideWindow(fake, window: window, back: {}) { closed += 1 }
        guide.mover.isCalm = { true }
        try await wait("small and above the browser") { window.contentView?.layoutSubtreeIfNeeded(); return window.isVisible && window.level == .floating && window.frame.width == DotsGuideView.width }
        let said = Accessible.elements(in: window).map(\.label)
        #expect(said.contains(title) && said.contains("Open it again"), "\(said)")
        if let folder = ProcessInfo.processInfo.environment["YAWN_GUIDE"], let view = window.contentView {
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try Shots.write(try #require(rep.cgImage), "Settings, beside, \(title) \(page.isGoingOn)", to: URL(fileURLWithPath: folder))
        }
        fake.agentAdding = .closed
        try await wait("closed") { closed == 1 && !window.isVisible }
        #expect(fake.agentClicks.isEmpty)
    }

    /// It has to know its size from the start. Otherwise it goes beside the browser only once the page turns, and away from where the user put it.
    @Test func itStaysWhereTheUserPutsIt() async throws {
        try #require(NSApplication.shared.activationPolicy() == .prohibited)
        let fake = Self.fake(), window = PlayedTests.Pretend(), guide = DotsGuideWindow(fake, window: window, back: {}) {}
        guide.mover.isCalm = { true }
        try await wait("beside") { window.contentView?.layoutSubtreeIfNeeded(); return window.level == .floating }
        let size = window.frame.size
        window.setFrameOrigin(.init(x: 40, y: 60))
        fake.dotsGuide.turn(to: 1)
        try await wait("the other page has another height") { window.contentView?.layoutSubtreeIfNeeded(); return window.frame.height != size.height }
        #expect(window.frame.minX == 40 && window.frame.maxY == 60 + size.height, "\(window.frame)")
        guide.host.window.close()
    }

    @Test(arguments: [WakePlatform.claude, .chatgpt, .grok]) func itsRedButtonAndBackEndIt(agent: WakePlatform) async throws {
        try #require(NSApplication.shared.activationPolicy() == .prohibited)
        let fake = agent == .chatgpt ? Self.fake() : AlwaysOnTests.fake(.steps(agent, address: "x")), window = PlayedTests.Pretend()
        var wentBack = 0
        let guide = DotsGuideWindow(fake, window: window, back: { wentBack += 1 }) {}
        Accessible.press(agent == .chatgpt ? "Back" : "Cancel", in: window)
        #expect(fake.agentClicks == ["close"] && wentBack == 1)
        guide.host.window.close()
        #expect(fake.agentClicks == ["close", "close"] && wentBack == 1)
    }

    // MARK: Pictures

    /// Set YAWN_GUIDE to a folder to save every state as a picture, and what comes before and after it. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_GUIDE"] != nil)) func savePictures() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_GUIDE"]!)
        for (scheme, scale, end) in [(ColorScheme.light, 1.0, ""), (.dark, 1, ", dark"), (.light, 1.3, ", largest text"), (.dark, 1.3, ", dark, largest text")] {
            for (name, fake) in Self.states { try Shots.write(Shots.render(Self.view(fake).environment(\.textScale, scale), scheme), name + end, to: folder) }
            try Shots.write(Shots.render(AlwaysOnTests.view(.added(.chatgpt), [.chatgpt], scale: scale), scheme), "6 connected, setup\(end)", to: folder)
            let trying = AlwaysOnTests.fake(.trying(.chatgpt), [.chatgpt]), flow = SetupFlow(controller: trying, page: .alwaysOn)
            flow.showForPicture(sentTo: .chat(.chatgpt))
            try Shots.write(Shots.render(SmallSetup(flow: flow, settled: true).environment(\.textScale, scale), scheme), "7 first message\(end)", to: folder)
            for (name, view) in WakeAgentViewTests.states where ["agent, ChatGPT", "agent, added Dots"].contains(name) {
                try Shots.write(Shots.render(view.environment(\.textScale, scale), scheme), "Settings, \(name == "agent, ChatGPT" ? "meanwhile" : "connected")\(end)", to: folder)
            }
        }
    }

    /// Also with YAWN_GUIDE. Whole screens with a drawn browser, because ChatGPT's real page can't be opened here. The form has its real width.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_GUIDE"] != nil)) func saveWhereItGoes() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_GUIDE"]!)
        let laptop = WindowTests.laptop, smallest = WindowTests.largestText
        for (name, screen, browser) in [("browser fills the screen", laptop, laptop.room), ("browser at the left edge", laptop, CGRect(x: 0, y: 72, width: 1100, height: 846)),
                                        ("browser at the right edge", laptop, CGRect(x: 370, y: 72, width: 1100, height: 846)), ("smallest screen", smallest, smallest.room)] {
            for (scheme, end) in [(ColorScheme.light, ""), (.dark, ", dark")] {
                let guide = Self.view(Self.states[1].fake).environment(\.textScale, 1), size = NSHostingView(rootView: guide).fittingSize
                let place = try #require(Beside.place(size, beside: browser, from: Beside.waiting(size, in: screen.room, onLeft: true), on: [screen], onLeft: true))
                let paper = Color(white: scheme == .dark ? 0.13 : 1), line = Color(white: scheme == .dark ? 0.4 : 0.75)
                let box = RoundedRectangle(cornerRadius: 8).strokeBorder(line)
                let form = VStack(alignment: .leading, spacing: 14) {
                    Text("Add custom MCP server").font(.system(size: 18, weight: .semibold))
                    ForEach(["Name", "Description (optional)", "Connection", "Authentication"], id: \.self) { Text($0); box.frame(height: 30) }
                    HStack { Rectangle().stroke(line).frame(width: 14, height: 14); Text("I understand and want to continue") }
                    Text("Create as a plugin").padding(8).background(line, in: Capsule()).frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.system(size: 13)).padding(22).frame(width: 520, height: min(540, browser.height - 90)).background(paper, in: .rect(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(line, lineWidth: 2))
                let page = ZStack {
                    paper
                    line.opacity(0.3).frame(width: 260).frame(maxWidth: .infinity, alignment: .leading)
                    Text("Add").padding(8).background(line, in: Capsule()).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(.top, 60).padding(.trailing, 30)
                    form.padding(.top, 50)
                    line.frame(height: 50).frame(maxHeight: .infinity, alignment: .top)
                }
                let view = ZStack(alignment: .topLeading) {
                    Color(white: scheme == .dark ? 0.3 : 0.6)
                    page.frame(width: browser.width, height: browser.height).clipShape(.rect(cornerRadius: 12)).offset(x: browser.minX, y: screen.frame.maxY - browser.maxY)
                    guide.clipShape(.rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(.gray)).offset(x: place.minX, y: screen.frame.maxY - place.maxY)
                }
                try Shots.write(Shots.render(view.frame(width: screen.frame.width, height: screen.frame.height), scheme), "Where it goes, \(name)\(end)", to: folder)
            }
        }
    }
}
