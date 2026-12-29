import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Small things about how the words sit.
@MainActor struct LookTests {
    /// The cable shows which agent didn't work.
    @Test func onlyWhatFailedIsUnplugged() {
        func agents(_ claude: StepState, _ codex: StepState) -> SetupPicture {
            SetupView(flow: SetupFlow(controller: FakeController(steps: [.claude: claude, .codex: codex]), page: .agents)) {}.picture
        }
        #expect(agents(.failed("No."), .done) == .agents(claude: false, codex: true))
        #expect(agents(.done, .failed("No.")) == .agents(claude: true, codex: false))
        #expect(agents(.working, .needsYou("")) == .agents(claude: true, codex: false))
        #expect(agents(.failed("No."), .notNeeded) == .agents(claude: false, codex: nil))
        #expect(agents(.done, .done) == .agents(claude: true, codex: true) && agents(.notNeeded, .notNeeded) == .noAgents)
    }

    /// The windows are black, white and pink in both modes. Only the menu has yellow.
    @Test(arguments: [ColorScheme.light, .dark]) func theWindowsHaveNoYellow(_ scheme: ColorScheme) throws {
        let views = Shots.moments().filter { ["welcome", "both", "phonecode", "ready"].contains($0.picture) }.map { ($0.picture, $0.view) }
            + Shots.smallShots.filter { ["Settings: everything", "Settings: removing"].contains($0.name) }.map { ($0.name, $0.view) }
        #expect(views.count == 6)
        for (name, view) in views {
            let picture = NSBitmapImageRep(cgImage: try Shots.render(view, scheme))
            func color(_ x: Int, _ y: Int) -> NSColor? { picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
            let back = try #require(color(4, 4)), sky = scheme == .dark ? 0.0 : 1
            #expect([back.redComponent, back.greenComponent, back.blueComponent].allSatisfy { abs($0 - sky) < 0.01 }, "\(name)")
            for y in stride(from: 0, to: picture.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: picture.pixelsWide, by: 6) {
                    guard let color = color(x, y) else { continue }
                    #expect(!(color.redComponent > 0.9 && color.greenComponent > 0.75 && color.blueComponent < 0.6), "\(name) at \(x), \(y)")
                }
            }
        }
    }

    /// Setup is only about the other two, but it says where the betas are.
    @Test func whoOnlyHasABetaHearsWhereItIs() {
        func said(_ betas: [AgentKind] = []) -> [String] {
            let fake = FakeController(steps: [.keepAwake: .done, .claude: .notNeeded, .codex: .notNeeded])
            fake.betas = Dictionary(uniqueKeysWithValues: betas.map { ($0, .init(isOn: false)) })
            return Accessible.elements(SetupView(flow: SetupFlow(controller: fake, page: .agents), settled: true) {}).map(\.label)
        }
        #expect(said().contains("Yawn works with either one. Setup continues as soon as it’s installed."))
        #expect(said([.opencode]).contains("Yawn works with either one. For OpenCode, click “Not now”, then turn on the beta in Settings."))
        #expect(said(AgentKind.betas).contains("Yawn works with either one. For Antigravity, Grok Build or OpenCode, click “Not now”, then turn on the beta in Settings."))
    }

    @Test func namesStayOnOneLine() {
        func lines(_ text: String, _ width: Double, _ size: Double = 34) -> [String] {
            Lines.lines(text, .fat(size, 900), NSFont.fatTracking(size) - 0.4, width, keepingNames: true)
        }
        #expect(lines("Click Add Shortcut", 296) == ["Click", "Add Shortcut"])
        #expect(lines(PhoneWords.long(.send, "Claude"), PhoneWords.wide) == ["Click your iPhone,", "then tap Accept and", "Add Shortcut on it"])
        #expect(lines("Install Claude Code or Codex", 318) == ["Install Claude Code", "or Codex"])
        #expect(lines("Yawn found Claude Code and Codex", 318).count == 2, "but not if that needs a line more")
        #expect(lines("Add Shortcut", 120) == ["Add", "Shortcut"], "or doesn't fit")
        #expect(lines("Click Add Shortcut", 296).allSatisfy { !$0.contains("\u{A0}") })
    }
}
