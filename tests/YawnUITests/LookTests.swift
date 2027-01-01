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

    /// The windows are black, white and pink in both modes, on a background that is a little darker than white in light mode.
    @Test(arguments: [ColorScheme.light, .dark]) func theWindowsHaveNoYellow(_ scheme: ColorScheme) throws {
        let views = Shots.moments().filter { ["welcome", "both", "phonecode", "ready"].contains($0.picture) }.map { ($0.picture, $0.view) }
            + Shots.smallShots.filter { ["Agents", "iPhone trouble", "some agents", "Battery and heat", "Yawn", "removing"].map { "Settings: \($0)" }.contains($0.name) }.map { ($0.name, $0.view) }
        #expect(views.count == 10)
        for (name, view) in views {
            let picture = NSBitmapImageRep(cgImage: try Shots.render(view, scheme))
            func color(_ x: Int, _ y: Int) -> NSColor? { picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) }
            let back = try #require(color(4, 4)), sky = scheme == .dark ? 0.0 : 0.97
            #expect([back.redComponent, back.greenComponent, back.blueComponent].allSatisfy { abs($0 - sky) < 0.02 }, "\(name)")
            for y in stride(from: 0, to: picture.pixelsHigh, by: 6) {
                for x in stride(from: 0, to: picture.pixelsWide, by: 6) {
                    guard let color = color(x, y) else { continue }
                    #expect(!(color.redComponent > 0.9 && color.greenComponent > 0.75 && color.blueComponent < 0.6), "\(name) at \(x), \(y)")
                }
            }
        }
    }

    /// The real button is in the window of Shortcuts.
    @Test(arguments: [ColorScheme.light, .dark]) func theDrawnAddShortcutDoesNotLookLikeAButton(scheme: ColorScheme) throws {
        let picture = NSBitmapImageRep(cgImage: try Shots.render(SetupScene(picture: .addShortcut, settled: true).frame(width: SetupView.size.width, height: SetupView.size.height), scheme))
        let scale = Double(picture.pixelsWide) / SetupView.size.width
        /// From the middle of the laptop's screen.
        func color(_ x: Double, _ y: Double) throws -> [Double] {
            let color = try #require(picture.colorAt(x: Int((546 + x) * scale), y: Int((293 + y) * scale))?.usingColorSpace(.sRGB))
            return [color.redComponent, color.greenComponent, color.blueComponent]
        }
        let button = try color(-78, 56), pointer = try color(78, 77), dot = try color(-102, -99)
        #expect(button[0] > 0.9 && button[1] < 0.6, "the button is pink")
        #expect(pointer.allSatisfy { $0 > 0.95 } && dot.allSatisfy { $0 < 0.05 }, "a pointer is on it, in a window: \(pointer) \(dot)")
    }

    /// The background isn't quite white, so a white shape needs a line around it. Without one it looks like a mistake.
    @Test func nothingWhiteTouchesTheBackground() throws {
        let views = Shots.moments().filter { ["none", "notconnectednone", "five", "alwayson", "phoneautomation", "readyskipped"].contains($0.picture) }.map { ($0.picture, $0.view) }
            + Shots.smallShots.filter { ["Settings: Battery and heat", "Settings: some agents", "Settings: server", "Menu: can sleep"].contains($0.name) }.map { ($0.name, $0.view) }
        #expect(views.count == 10)
        var back: UInt32?           // as this Mac's screen shows it, the first picture is nothing else
        for (name, view) in [("background", AnyView(Sky(.light).back.frame(width: 20, height: 20)))] + views {
            let image = try Shots.render(view, .light), width = image.width
            let context = try #require(CGContext(data: nil, width: width, height: image.height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: .init(x: 0, y: 0, width: width, height: image.height))
            let pixels = try #require(context.data).assumingMemoryBound(to: UInt32.self)
            guard let back else { back = pixels[0]; continue }
            let white: UInt32 = 0xffff_ffff
            #expect(back != white)
            var backs = 0, touches = 0
            for y in stride(from: 0, to: image.height, by: 4) {
                for x in y * width..<(y + 1) * width - 2 {
                    if pixels[x] == back { backs += 1 }
                    if (pixels[x], pixels[x + 2]) == (white, back) || (pixels[x], pixels[x + 2]) == (back, white) { touches += 1 }
                }
            }
            #expect(backs > 1000 && touches == 0, "\(name): \(touches)")
        }
    }

    @Test func namesStayOnOneLine() {
        func lines(_ text: String, _ width: Double, _ size: Double = 34) -> [String] {
            Lines.lines(text, .fat(size, 900), NSFont.fatTracking(size) - 0.4, width, keepingNames: true)
        }
        #expect(lines("Click Add Shortcut", 296) == ["Click", "Add Shortcut"])
        #expect(lines(PhoneWords.long(.send, "Claude"), PhoneWords.wide) == ["Click your iPhone,", "then tap Accept and", "Add Shortcut on it"])
        #expect(lines("Yawn isn’t connected to Claude Code yet", 318).contains { $0.contains("Claude Code") })
        #expect(lines("Yawn found Claude Code and Codex", 318).count == 2, "but not if that needs a line more")
        #expect(lines("Add Shortcut", 120) == ["Add", "Shortcut"], "or doesn't fit")
        for text in WakePlatform.allCases.flatMap(WakeAgentWords.trial) + [WakeAgentWords.worked(.claude, FakeController()).text!] {
            let lines = Lines.lines(text, .fat(17, 600), NSFont.fatTracking(17), SetupView.column, keepingNames: true)
            #expect(lines.allSatisfy { !$0.hasSuffix("Add") && !$0.hasSuffix("Always") }, "\(lines)")
        }
        #expect(lines("Click Add Shortcut", 296).allSatisfy { !$0.contains("\u{A0}") })
    }
}

extension SetupPicture {
    /// Nil if this Mac doesn't have it.
    static func agents(claude: Bool?, codex: Bool?) -> SetupPicture {
        .agents([claude.map { Agent(kind: .claude, isOn: $0) }, codex.map { Agent(kind: .codex, isOn: $0) }].compactMap { $0 })
    }
}

extension SetupStep {
    /// The steps on a Mac with only Claude Code and Codex.
    static let usual: [SetupStep] = [.keepAwake, .claude, .codex, .phone]
}
