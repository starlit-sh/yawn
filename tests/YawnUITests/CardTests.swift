import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The agents' cards in setup, from one to all five.
@MainActor struct CardTests {
    private static let codex = StepState.needsYou("In ChatGPT’s settings, choose Hooks, then Yawn, and click “Trust all”.")
    private static func all(_ agents: [AgentKind], on: Bool = true) -> SetupPicture { .agents(agents.map { .init(kind: $0, isOn: on) }) }
    private static func some(_ count: Int) -> [AgentKind] { Array(AgentKind.withBetas.prefix(count)) }

    private func flow(_ steps: [SetupStep: StepState], _ page: SetupFlow.Page = .agents) -> SetupFlow {
        SetupFlow(controller: FakeController(steps: [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded].merging(steps) { $1 }), page: page)
    }
    private func read(_ flow: SetupFlow) -> [String] { Accessible.elements(SetupView(flow: flow, settled: true) {}).map(\.label).filter { !$0.isEmpty } }

    @Test func theCardsHaveNoNamesButVoiceOverSaysThem() {
        let words = read(flow([.claude: .done, .codex: Self.codex, .grok: .done, .antigravity: .failed("No.")]))
        for card in ["Claude Code, connected", "Codex, not connected yet", "Grok Build, connected", "Antigravity, not connected yet"] { #expect(words.contains(card), "\(words)") }
        #expect(!words.contains { $0.contains("OpenCode") || $0.lowercased().contains("beta") })
    }

    @Test func twoAreInTheTitleAndMoreBelowIt() {
        let two = read(flow([.claude: .done, .grok: .done])), four = read(flow([.claude: .done, .codex: Self.codex, .grok: .done, .antigravity: .done]))
        #expect(two.contains("Yawn found Claude Code and Grok Build") && two.contains("It can now tell when they’re working."))
        #expect(four.contains("Yawn found 4 agents") && four.contains("Claude Code, Codex, Grok Build and Antigravity") && four.contains("Codex needs your approval."))
        #expect(read(flow([.antigravity: .done])).contains("Yawn found Antigravity") && read(flow([.antigravity: .done])).contains("It can now tell when Antigravity is working."))
    }

    @Test func theLastPageCountsThemAll() {
        func words(_ steps: [SetupStep: StepState]) -> String { read(flow(steps.merging([.phone: .notNeeded]) { $1 }, .finish)).joined(separator: "|") }
        #expect(words([.claude: .done, .grok: .done]).contains("while Claude Code or Grok Build is working"))
        #expect(words([.claude: .done, .grok: .done, .antigravity: .done]).contains("while an agent is working"))
        #expect(words([.grok: .waiting]).contains("Yawn isn’t connected to Grok Build yet") && words([.claude: .waiting, .codex: .waiting, .grok: .waiting]).contains("Yawn isn’t connected to your agents yet"))
    }

    /// Whole in the window, clear of the words, and not on each other.
    @Test(arguments: 1...5) func everyCardHasRoom(count: Int) {
        let cards = Cards(count)
        #expect(cards.places.count == count)
        let squares = cards.places.map { CGRect(x: $0.x - cards.width / 2, y: $0.y - cards.width / 2, width: cards.width, height: cards.width).insetBy(dx: -8, dy: -8) }
        for (i, square) in squares.enumerated() {
            #expect(CGRect(x: 366, y: 0, width: 394, height: 500).contains(square), "\(square)")
            #expect(!squares.dropFirst(i + 1).contains { $0.intersects(square) })
        }
    }

    /// One after the other, soft, and never at a steady speed.
    @Test(arguments: 2...5) func thePlugsGoInOneAfterTheOther(count: Int) {
        let stage = Stage(), agents = Self.some(count)
        stage.show(Self.all(agents, on: false), atOnce: true)
        stage.show(Self.all(agents))
        var frames: [[Double]] = [agents.map { stage.card($0).cord }]
        for _ in 0..<240 { stage.advance(by: 1 / 60); frames.append(agents.map { stage.card($0).cord }) }
        let arrivals = (0..<count).map { cord in frames.firstIndex { $0[cord] > 0.5 } ?? .max }
        #expect(zip(arrivals, arrivals.dropFirst()).allSatisfy { $1 - $0 >= 6 && $1 - $0 <= 20 }, "\(arrivals)")
        #expect(frames.last!.allSatisfy { abs($0 - 1) < 0.01 })
        for cord in 0..<count {
            let steps = zip(frames, frames.dropFirst()).map { $1[cord] - $0[cord] }, most = steps.max()!
            #expect(most < 0.2 && steps.count { $0 > most * 0.9 } < 8, "it speeds up and slows down")
        }
    }

    @Test func theyComeAndLeaveByTheNearestEdge() {
        let stage = Stage()
        stage.show(.allowed, atOnce: true)
        stage.show(Self.all(Self.some(5)))
        #expect(AgentKind.withBetas.allSatisfy { !(0...500).contains(stage.card($0).place.y) }, "all wait outside the window")
        for _ in 0..<300 { stage.advance(by: 1 / 60) }
        let cards = Cards(5)
        #expect(abs(stage.card(.claude).place.x - cards.places[0].x) < 1 && abs(stage.card(.opencode).place.y - cards.places[4].y) < 1)
        let x = stage.card(.claude).place.x
        stage.show(.addShortcut)
        for _ in 0..<300 { stage.advance(by: 1 / 60) }
        #expect(stage.card(.claude).place.x == x && stage.card(.claude).place.y < -100 && stage.card(.grok).place.y > 600, "each leaves by the nearest edge")
    }

    @Test func withoutMovementEverythingIsThereAtOnce() {
        let stage = Stage()
        stage.still = true
        stage.show(.allowed, atOnce: true)
        stage.show(Self.all(Self.some(4)))
        #expect(Self.some(4).allSatisfy { stage.card($0).cord == 1 } && stage.card(.antigravity).place.y == Cards(4).places[3].y)
    }

    /// Every sign can be read and drawn, also the picture that make-app.sh copies.
    @Test(arguments: AgentKind.withBetas) func everyAgentHasItsSign(agent: AgentKind) throws {
        let view = Canvas { context, _ in AgentLogo.draw(agent, in: context.at(60, 60), size: 90) }.frame(width: 120, height: 120).background(.white)
        let image = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: view).cgImage))
        let inked = (0..<120).flatMap { x in (0..<120).map { (x, $0) } }.filter { x, y in
            let color = image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
            return color.redComponent + color.greenComponent + color.blueComponent < 2.8
        }
        #expect(inked.count > 1200)
        let width = Double(inked.map(\.0).max()! - inked.map(\.0).min()! + 1), height = Double(inked.map(\.1).max()! - inked.map(\.1).min()! + 1)
        #expect((78...96).contains(max(width, height)), "all look equally large")
    }

    @Test func settingsHasNoRowForThem() {
        let few = FakeController(), many = FakeController(steps: Dictionary(uniqueKeysWithValues: AgentKind.withBetas.map { (SetupStep($0), .done) }))
        func words(_ fake: FakeController) -> [String] { Accessible.elements(SettingsView(controller: fake)).map(\.label) }
        #expect(words(few) == words(many) && !words(many).contains { $0.contains("Grok") || $0.lowercased().contains("beta") })
    }
}
