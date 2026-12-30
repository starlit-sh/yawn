import AppKit
import CoreImage
import SwiftUI
import Testing
import Vision
import YawnCore
@testable import YawnUI

@MainActor struct SetupFlowTests {
    let quick = SetupFlow.Pace(lookAway: .milliseconds(1), look: .milliseconds(1), done: .milliseconds(1), search: .milliseconds(5))

    func fake(done: [SetupStep] = []) -> FakeController {
        let fake = FakeController(steps: Dictionary(uniqueKeysWithValues: done.map { ($0, .done) }))
        fake.delay = .milliseconds(1)
        fake.opensClaude = true
        return fake
    }

    func wait(_ what: Comment, until done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done(), what)
    }

    @Test func asksForThePasswordOnlyAfterTheButton() async throws {
        let fake = fake(), flow = SetupFlow(controller: fake, pace: quick)
        var cameBack = 0
        flow.cameBack = { cameBack += 1 }
        flow.start()
        #expect(flow.page == .password)
        try await Task.sleep(for: .milliseconds(30))
        #expect(fake.ran.isEmpty)
        flow.enterPassword()
        flow.enterPassword()        // a double click must not open two windows
        #expect(flow.looksAway && fake.ran.isEmpty, "it looks away first")
        try await wait("finishes") { flow.page == .finish }
        #expect(fake.ran.count == 4 && Set(fake.ran) == Set(SetupStep.usual))
        #expect(cameBack == 3, "once after every step in another app, and after the automation. After the password it happens where macOS is asked")
        #expect(flow.stars == [.password, .agents, .phone])
        #expect(fake.finished)
    }

    /// The pillow's line begins 349 from the left, and the window is 500 high.
    @Test(arguments: [1, 1.1, 1.2, 1.3]) func theFirstScreenHasRoomForLargeText(scale: Double) {
        let elements = Accessible.elements(Shots.setup(.welcome, counts: true, scale: scale)).filter { !$0.label.isEmpty }
        #expect(elements.count == 4)
        for element in elements { #expect(element.frame.maxX < 335 && element.frame.maxY < 490, "\(element.label)") }
    }

    /// The helper and the agents write plain apostrophes. The menu and Settings already change them.
    @Test func whatWentWrongLooksLikeTheOtherWords() {
        for (step, page) in [(SetupStep.keepAwake, SetupFlow.Page.password), (.claude, .agents), (.phone, .phone)] {
            let flow = SetupFlow(controller: FakeController(steps: [step: .failed("Yawn's helper isn't answering.")]), page: page)
            #expect(flow.problem == "Yawn’s helper isn’t answering.")
        }
    }

    /// Nothing may be sent before someone read that and pressed the button.
    @Test func theFirstScreenSaysWhatIsSent() throws {
        let fake = fake(), flow = SetupFlow(controller: fake, pace: quick)
        func says() -> Bool { Accessible.elements(SetupView(flow: flow, settled: true) {}).contains { $0.label == SetupView.counting } }
        #expect(!says(), "nothing is ever sent")
        fake.countsThisMac = false
        #expect(!says(), "it was switched off")
        fake.countsThisMac = true
        #expect(says())
        #expect(!fake.begun)
        flow.begin()
        #expect(fake.begun && flow.page == .password)
        #expect(!says())
        // Coming back later skips the first screen.
        let later = self.fake(), again = SetupFlow(controller: later, pace: quick)
        again.start()
        #expect(!later.begun)
    }

    /// "Connect again" names its agents. Another one may have been removed on purpose.
    @Test func connectingOneAgainLeavesTheOtherAlone() async throws {
        let fake = fake(done: [.keepAwake, .phone])
        let flow = SetupFlow(controller: fake, pace: quick, only: [.claude])
        flow.start()
        #expect(flow.page == .agents && flow.agents == [.claude])
        try await wait("finishes") { flow.page == .finish }
        #expect(fake.ran == [.claude] && flow.connected == [.claude])
        flow.close()
        // The last page still names every agent Yawn hears from.
        let both = SetupFlow(controller: self.fake(done: [.keepAwake, .phone, .codex]), pace: quick, only: [.claude])
        both.start()
        try await wait("finishes") { both.page == .finish }
        #expect(both.connected == [.claude, .codex])
        both.close()
    }

    /// The iPhone may have been skipped on purpose, and an old helper works until it is replaced. Both stay offered at the end.
    @Test(arguments: [false, true]) func connectingAgainIsOnlyAboutTheAgents(oldHelper: Bool) async throws {
        let fake = fake(done: oldHelper ? [] : [.keepAwake])
        fake.helperIsOutdated = oldHelper
        let flow = SetupFlow(controller: fake, pace: quick, only: [.claude])
        var pages: [SetupFlow.Page] = []
        flow.start()
        #expect(flow.pages == (oldHelper ? [.agents] : [.password, .agents]), "no star for what doesn't come")
        try await wait("finishes") { if pages.last != flow.page { pages.append(flow.page) }; return flow.page == .finish }
        #expect(pages == [.agents, .finish] && fake.ran == [.claude])
        #expect(flow.ending == (oldHelper ? .notAllowed : .ready) && flow.isUpdate == oldHelper && flow.phone == .notYet)
        if oldHelper {
            flow.enterPassword()
            try await wait("the password") { flow.page == .finish && flow.ending == .ready }
        }
        #expect(!fake.ran.contains(.phone))
        flow.setUpPhone()
        #expect(flow.page == .phone && flow.pages.contains(.phone))
        try await wait("the iPhone") { flow.page == .finish && flow.phone == .works }
        flow.close()
    }

    /// Without a helper that works, being connected is of no use.
    @Test func connectingAgainWithoutAHelperAsksForThePassword() async throws {
        let fake = fake(), flow = SetupFlow(controller: fake, pace: quick, only: [.claude])
        flow.start()
        #expect(flow.page == .password)
        flow.enterPassword()
        try await wait("finishes") { flow.page == .finish }
        #expect(fake.ran == [.keepAwake, .claude] && flow.ending == .ready)
        flow.close()
    }

    /// Setup itself notices the failure too.
    @Test func saysOnceThatThePasswordDidNotWork() async throws {
        let fake = fake()
        fake.results[.keepAwake] = [.failed("No.")]
        let flow = SetupFlow(controller: fake, pace: quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.start()
        for times in 1...2 {
            flow.enterPassword()
            try await wait("fails") { flow.looksAway }
            try await wait("ends") { !flow.looksAway }
            try await Task.sleep(for: .milliseconds(30))
            #expect(said == Array(repeating: "No.", count: times) && flow.page == .password)
        }
        flow.close()
    }

    @Test func cancellingGoesOnAndTheEndOffersItAgain() async throws {
        let fake = fake()
        fake.results[.keepAwake] = [.needsYou("Later."), .needsYou("Later."), .failed("No."), .done]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        flow.enterPassword()
        try await wait("goes on") { flow.page == .finish }
        #expect(!flow.isDone(.keepAwake) && !flow.looksAway)
        #expect(!fake.ran.contains(.phone) && !flow.stars.contains(.phone), "without the password an iPhone can't wake this Mac")
        flow.enterPassword()
        try await wait("cancelled once more") { !flow.looksAway }
        #expect(flow.page == .finish)
        flow.enterPassword()
        try await wait("shows the error") { flow.problem == "No." && flow.page == .password }
        flow.retry()
        try await wait("ends well") { flow.page == .finish && flow.isDone(.keepAwake) }
        #expect(fake.ran.filter { $0 == .phone }.count == 1 && flow.stars.contains(.phone), "the iPhone comes after the late password")
    }

    /// The other one is installed or used for the first time while Codex waits for its approval.
    @Test func anAgentThatTurnsUpMeanwhileIsConnectedToo() async throws {
        let fake = fake(done: [.keepAwake, .phone])
        fake.steps[.claude] = .notNeeded
        fake.results[.codex] = [.needsYou("Approve it.")]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("asks") { flow.request != nil }
        fake.steps[.claude] = .waiting
        try await wait("connects it") { flow.isDone(.claude) }
        #expect(flow.page == .agents && flow.request == "Approve it." && fake.ran == [.codex, .claude])
        fake.steps[.codex] = .done
        try await wait("finishes") { flow.page == .finish }
        #expect(flow.connected == [.claude, .codex] && fake.ran == [.codex, .claude], "each only once")
        flow.close()
    }

    @Test(arguments: [true, false]) func anOldHelperIsOnlySaidToWorkIfItDoes(enabled: Bool) {
        let fake = fake(done: [.claude, .codex, .phone])
        (fake.helperIsOutdated, fake.settings.enabled) = (true, enabled)
        let flow = SetupFlow(controller: fake, pace: quick, page: .finish)
        let words = Accessible.elements(SetupView(flow: flow, settled: true) {}).map(\.label)
        #expect(words.contains(MenuWords.update))
        #expect(words.contains { $0.contains("the old one keeps your Mac awake") } == enabled)
    }

    @Test func withoutThePasswordTheIPhoneStaysToDo() async throws {
        let fake = fake(done: [.claude, .codex])
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        #expect(flow.page == .password && flow.stars == [.agents], "the iPhone is still to do")
        flow.skip()
        #expect(flow.page == .finish && fake.ran.isEmpty)
    }

    @Test func waitsForCodexToBeApproved() async throws {
        let fake = fake(done: [.keepAwake])
        fake.results[.codex] = [.needsYou("Allow Yawn.")]
        let flow = SetupFlow(controller: fake, pace: quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.start()
        try await wait("asks") { flow.request == "Allow Yawn." && flow.isDone(.claude) }
        fake.steps[.phone] = .waiting       // news that changes nothing here
        try await Task.sleep(for: .milliseconds(20))
        #expect(said == ["\(SetupView.approve) Allow Yawn."], "VoiceOver hears it once")
        #expect(flow.page == .agents && !flow.movesOn)
        fake.steps[.codex] = .done
        try await wait("finishes") { flow.page == .finish }
        #expect(!fake.ran.contains(.keepAwake))
    }

    /// Codex may hang when Yawn runs it, and then this page has nothing else to press.
    @Test func anAgentThatHangsCanWait() async throws {
        let fake = fake()
        fake.steps.merge([.keepAwake: .done, .claude: .done, .codex: .waiting, .phone: .notNeeded]) { $1 }
        fake.delay = .seconds(3600)
        var pace = quick
        pace.patience = .milliseconds(30)
        let flow = SetupFlow(controller: fake, pace: pace)
        func offers() -> Bool { Accessible.elements(SetupView(flow: flow, settled: true) {}).contains { $0.label == "Not now" } }
        #expect(!offers())
        flow.start()
        try await wait("tries") { fake.steps[.codex] == .working }
        try await wait("offers a way out") { offers() }
        flow.skip()
        #expect(flow.page == .finish && !flow.isSlow)
        #expect(fake.needsSetup, "nobody has asked the user about Codex yet")
        flow.close()
    }

    @Test func goesOnOnceAnAgentIsInstalled() async throws {
        let fake = fake()
        fake.steps.merge([.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded, .phone: .notNeeded]) { $1 }
        fake.results = [.claude: [.notNeeded, .notNeeded, .done], .codex: [.notNeeded]]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        #expect(flow.page == .agents && flow.agents.isEmpty)
        try await wait("finishes") { flow.page == .finish }
        #expect(flow.pages == [.password, .agents], "no star for the hidden iPhone step")
    }

    /// It turned up while it was still being copied, so the first tries fail. Nobody has to press "Try again" for that.
    @Test(arguments: [true, false]) func aNewAgentGetsAFewTries(works: Bool) async throws {
        let fake = fake()
        fake.steps.merge([.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded, .phone: .notNeeded]) { $1 }
        fake.results = [.claude: [.notNeeded, .failed("No."), .failed("No.")] + (works ? [.done] : []), .codex: [.notNeeded]]
        let flow = SetupFlow(controller: fake, pace: quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.start()
        if works {
            try await wait("finishes") { flow.page == .finish }
            #expect(!said.contains("No."))
        } else {
            try await wait("says it in the end") { flow.problem == "No." && said.contains("No.") }
            #expect(fake.ran.count { $0 == .claude } == 1 + quick.tries && said == ["No."])
            flow.close()
        }
    }

    @Test func comesBackIfTheNewAgentNeedsApproval() async throws {
        let fake = fake()
        fake.steps.merge([.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded, .phone: .notNeeded]) { $1 }
        fake.results = [.claude: [.notNeeded], .codex: [.notNeeded, .needsYou("Allow Yawn.")]]
        let flow = SetupFlow(controller: fake, pace: quick)
        var cameBack = 0
        flow.cameBack = { cameBack += 1 }
        flow.start()
        flow.gets(.codex)
        try await wait("comes back") { cameBack == 1 && flow.request == "Allow Yawn." }
        #expect(flow.page == .agents && flow.sentTo == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(cameBack == 1, "only once")
        fake.results[.codex] = [.done]      // for a try that is still on its way
        fake.steps[.codex] = .done
        try await wait("finishes") { flow.page == .finish }
    }

    @Test func triesAFailedAgentAgain() async throws {
        let fake = fake(done: [.keepAwake])
        fake.results[.claude] = [.failed("No."), .failed("No."), .done]
        let flow = SetupFlow(controller: fake, pace: quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.start()
        try await wait("shows the error") { flow.problem == "No." && said == ["No."] }
        flow.retry()
        try await wait("says it again") { said == ["No.", "No."] && flow.problem == "No." }
        flow.retry()
        try await wait("finishes") { flow.page == .finish }
    }

    /// So fast that nobody sees it working in between.
    @Test func saysAFailureAgainThatComesAtOnce() async throws {
        let fake = fake(done: [.keepAwake, .codex])
        fake.results[.claude] = [.failed("No.")]
        fake.delay = .zero
        let flow = SetupFlow(controller: fake, pace: quick)
        var said: [String] = []
        flow.announce = { said.append($0) }
        flow.start()
        try await wait("says it") { said == ["No."] }
        flow.retry()
        try await wait("says it again") { said == ["No.", "No."] }
    }

    @Test func skipsAndComesBack() async throws {
        let fake = fake(done: [.keepAwake])
        fake.results[.phone] = [.needsYou("Scan."), .done]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("reaches the iPhone") { flow.page == .phone && fake.steps[.phone] == .needsYou("Scan.") }
        flow.skip()
        #expect(flow.page == .finish && !fake.needsSetup, "it is optional")
        let second = SetupFlow(controller: fake, pace: quick)
        second.start()
        #expect(second.page == .phone && second.stars == [.password, .agents])
        try await wait("finishes") { second.page == .finish }
    }

    @Test func takesTheButtonOverFromAnotherMac() async throws {
        let fake = fake(done: [.keepAwake, .claude, .codex])
        fake.phoneIsTaken = true
        fake.results[.phone] = [.needsYou("Taken."), .done]
        let flow = SetupFlow(controller: fake, pace: quick)
        flow.start()
        try await wait("asks") { fake.steps[.phone] == .needsYou("Taken.") }
        flow.useThisMac()
        #expect(!fake.phoneIsTaken)
        try await wait("finishes") { flow.page == .finish }
    }

    @Test func stopsWhenTheWindowCloses() async throws {
        let fake = fake(done: [.keepAwake]), flow = SetupFlow(controller: fake, pace: quick)
        fake.delay = .milliseconds(40)
        flow.start()
        try await Task.sleep(for: .milliseconds(10))
        flow.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!fake.ran.contains(.phone) && flow.page == .agents)
    }
}

@MainActor struct ArtTests {
    /// At the size it has on a Retina display, on an ordinary one, and as a small picture from further away.
    @Test(arguments: [ColorScheme.light, .dark], [1.0, 0.5, 0.35]) func theCodeOnTheScreenScans(_ scheme: ColorScheme, _ scale: Double) throws {
        let image = CIImage(cgImage: try Shots.render(Shots.setup(.phone, part: .code), scheme)).transformed(by: .init(scaleX: scale, y: scale))
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
        #expect(detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString } == [FakeController.link.absoluteString])
        let request = VNDetectBarcodesRequest()
        try VNImageRequestHandler(ciImage: image).perform([request])
        #expect(request.results?.map(\.payloadStringValue) == [FakeController.link.absoluteString])
    }

    @Test func theCodeHasAName() throws {
        let code = try #require(Accessible.elements(Shots.setup(.phone, part: .code)).first { $0.label == "QR code for Wake Mac" })
        let image = CIImage(cgImage: try Shots.render(Shots.setup(.phone, part: .code), .light))
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
        let seen = try #require(detector.features(in: image).first).bounds
        // Pictures count from the bottom, in pixels.
        let scale = image.extent.width / SetupView.size.width
        let place = CGRect(x: seen.minX / scale, y: (image.extent.height - seen.maxY) / scale, width: seen.width / scale, height: seen.height / scale)
        #expect(code.frame.insetBy(dx: -4, dy: -4).contains(place) && code.frame.width < place.width * 1.4, "\(code.frame) \(place)")
        #expect(!Accessible.elements(Shots.setup(.password)).contains { $0.label.contains("QR") })
    }

    /// The progress stars are only drawn, so VoiceOver gets them in words.
    @Test func theStarsHaveANameToo() throws {
        func steps(_ view: some View) -> [Accessible.Element] { Accessible.elements(view).filter { $0.label.hasPrefix("Step ") } }
        let fake = FakeController(steps: [.keepAwake: .done])
        #expect(steps(SetupView(flow: SetupFlow(controller: fake, page: .password), settled: true) {}).map(\.label) == ["Step 1 of 3"])
        let second = steps(SetupView(flow: SetupFlow(controller: fake, page: .agents), settled: true) {})
        #expect(second.map(\.label) == ["Step 2 of 3"] && second.first?.frame == Stage.stars(3))
        #expect(steps(Shots.setup(.welcome)).isEmpty && steps(Shots.setup(.finish)).isEmpty)
        #expect(steps(SetupView(flow: SetupFlow(controller: fake, phoneAgain: true), settled: true) {}).isEmpty)
    }

    /// Trying again can't work before Yawn is in the right place. Without a reason there is only the title.
    @Test func aFailureOnlyOffersWhatHelps() throws {
        func labels(_ picture: String) throws -> [String] {
            Accessible.elements(try #require(Shots.moments().first { $0.picture == picture }).view).map(\.label).filter { !$0.isEmpty }
        }
        #expect(try labels("wrong").contains("Try again") && labels("wrongsomehow").contains("Try again"))
        let place = try labels("wrongplace")
        #expect(place.contains(Shots.wrongPlace) && place.contains("Not now") && !place.contains("Try again"))
        #expect(try labels("noadmin").contains(Account.setup(isAdmin: false)) && labels("password").contains(Account.setup(isAdmin: true)))
    }

    /// Since macOS 27, the password window says that Apple couldn't check Yawn. Nobody should read that there first.
    @Test(arguments: [1, 1.15, 1.3], [true, false]) func saysWhatThePasswordWindowWillSay(scale: Double, isAdmin: Bool) {
        func elements(_ warns: Bool) -> [Accessible.Element] {
            Accessible.elements(Shots.setup(.password, isAdmin: isAdmin, macOSWarns: warns, scale: scale)).filter { !$0.label.isEmpty && !$0.label.hasPrefix("Step") }
        }
        #expect(elements(false).map(\.label) == ["Let Yawn keep your Mac awake", Account.setup(isAdmin: isAdmin), "Enter password", "Not now"])
        let page = elements(true)
        #expect(page.map(\.label) == ["Let Yawn keep your Mac awake", Account.setup(isAdmin: isAdmin), Account.warning, "See the helper’s code", "Enter password", "Not now"])
        for (above, below) in zip(page, page.dropFirst().dropLast()) { #expect(above.frame.maxY <= below.frame.minY + 1, "\(below.label)") }
        for element in page { #expect(element.frame.minY > 26 && element.frame.maxX < 372 && element.frame.maxY < 440, "\(element.label)") }
    }

    /// The link on the password page leads to the helper's folder, so it has to stay there.
    @Test func theLinkLeadsToTheHelper() {
        let folder = Account.helperCode.path.split(separator: "main/").last.map(String.init) ?? ""
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: here.appending(path: "\(folder)/HelperServer.swift").path))
    }

    /// The cards in the picture are the buttons.
    @Test(arguments: [1.0, 1.3]) func withoutAnAgentItOffersFour(scale: Double) throws {
        let page = Accessible.elements(Shots.setup(.agents, [.claude: .notNeeded, .codex: .notNeeded], scale: scale)).map(\.label)
        #expect(["Install an agent", "Get Claude Code", "Get Codex", "Get Grok Build", "Get Antigravity", "Not now"].allSatisfy(page.contains) && !page.contains("Get OpenCode"))
        #expect(!Accessible.elements(Shots.setup(.agents, [.claude: .notNeeded, .codex: .notNeeded, .grok: .done], scale: scale)).contains { $0.label.hasPrefix("Get ") })
        #expect(AgentKind.allCases.allSatisfy { SetupView.download($0).scheme == "https" } && Set(AgentKind.allCases.map(SetupView.download)).count == AgentKind.allCases.count)
    }

    @Test func theCardUnderThePointerGrows() {
        let stage = Stage()
        stage.show(.noAgents, atOnce: true)
        func settled() -> [Double] { for _ in 0..<130 { stage.advance(by: 1 / 60) }; return AgentKind.suggested.map { (stage.card($0).cord * 100).rounded() / 100 } }
        stage.pick(.grok); #expect(settled() == [0, 0, 1, 0])
        stage.pick(.codex); #expect(settled() == [0, 1, 0, 0])
        stage.show(.agents([.init(kind: .codex, isOn: false)])); #expect(settled()[1] == 0, "its cord isn't plugged in")
        stage.pick(.codex); #expect(settled()[1] == 0, "nothing to click there")
    }

    /// The first page names what is on this Mac.
    @Test func theFirstPageNamesTheAgents() throws {
        func text(_ steps: [SetupStep: StepState]) -> String? {
            Accessible.elements(Shots.setup(.welcome, steps)).map(\.label).first { $0.hasPrefix("Yawn keeps") }
        }
        func says(_ who: String) -> String { "Yawn keeps your Mac awake with the lid closed while \(who) is working." }
        #expect(text([:]) == says("Claude Code or Codex") && text([.grok: .waiting]) == says("an agent"))
        #expect(text([.claude: .notNeeded, .codex: .notNeeded]) == says("an agent") && text([.claude: .notNeeded, .codex: .notNeeded, .antigravity: .waiting]) == says("Antigravity"))
    }

    /// Reads the text in the pictures, so a button that is there but can't be seen counts as missing.
    @Test(arguments: [
        ("welcome", ["Set up Yawn"]), ("password", ["Enter password", "Not now"]), ("wrong", ["Try again", "Not now"]),
        ("both", ["Open ChatGPT", "Not now"]), ("codex", ["Open Terminal", "Not now"]), ("none", ["Install an agent", "Not now"]),
        ("phone", ["Not now"]), ("taken", ["Use this Mac", "Not now"]), ("ready", ["Done"]), ("readyskipped", ["Set up", "Done"]), ("notconnected", ["Go back", "Done"]), ("noperm", ["Enter password", "Done"]),
        ("alwayson", ["Not now"]), ("alwaysonadded", ["Next"]), ("alwaysonasks", ["Allow"]), ("alwaysonfailed", ["Try again"]),
    ] as [(String, [String])]) func everyScreenHasItsButtons(picture: String, buttons: [String]) throws {
        let moment = try #require(Shots.moments().first { $0.picture == picture })
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        // The accurate way sometimes never came back while other programs used it too, and some virtual Macs don't have it.
        request.recognitionLevel = .fast
        let image = CIImage(cgImage: try Shots.render(moment.view, .light)).transformed(by: .init(scaleX: 2, y: 2))
        try VNImageRequestHandler(ciImage: image).perform([request])
        let words = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
        // Older versions of macOS read "Set up" as "Setup".
        for button in buttons { #expect(words.replacing(" ", with: "").contains(button.replacing(" ", with: "")), "\(words)") }
    }

    /// Set YAWN_SHOTS to a folder to save every screen as a picture. No window is shown.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_SHOTS"] != nil)) func savePictures() throws {
        try Shots.save(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_SHOTS"]!))
    }
}
