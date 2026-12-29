import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// Plays setup in a window that is never put on screen.
@MainActor struct MotionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["YAWN_FILM"] != nil)) func film() async throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["YAWN_FILM"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The way the user goes: cancel nothing, approve Codex, press Wake Mac.
        let fake = FakeController()
        fake.delay = .milliseconds(300)
        fake.results = [.codex: [.needsYou("Run codex in Terminal and choose “Trust all and continue”.")], .phone: [.needsYou("")]]
        let flow = SetupFlow(controller: fake)
        let host = NSHostingView(rootView: SetupView(flow: flow) {}.environment(\.moving, true).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(origin: .zero, size: SetupView.size), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        let steps: [(Int, () -> Void)] = [
            (3, { flow.start() }), (25, { flow.enterPassword() }), (65, { fake.steps[.codex] = .done }), (105, { fake.steps[.phone] = .done }),
            (150, { fake.lastPhoneAutomation = Date() }),
        ]
        for i in 0..<200 {
            try await Task.sleep(until: start + .milliseconds(80 * i))
            steps.first { $0.0 == i }?.1()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: folder.appending(path: String(format: "%03d.png", i)))
        }
        flow.close()
    }

    @Test func thePillowFliesToTheIcon() {
        let start = CGPoint(x: 100, y: 500), end = CGPoint(x: 900, y: 12)
        for scene in [SetupPicture.ready(phone: true), .notConnected] {
            let pillow = Stage.pillow(in: scene, textScale: 1)
            let first = Flight.pillow(pillow, at: 0, from: start, to: end), last = Flight.pillow(pillow, at: 1, from: start, to: end)
            #expect(abs(first.x - 100) < 0.01 && abs(first.y - 500) < 0.01 && first.size == pillow.size && first.tilt == pillow.tilt && first.left == pillow.left)
            #expect(abs(last.x - 900) < 0.01 && abs(last.y - 12) < 0.01 && last.size == 22 && last.tilt == 360 && last.left == 1 && last.look == .zero)
            #expect(first.star == Brand.pink && last.star == Brand.pink, "as on the page")
        }
    }

    /// Its eyes follow the pointer to the button that ends setup, and nothing of that may jump as the window goes.
    @Test func theFlightBeginsWithThePillowInTheWindow() {
        let stage = Stage()
        stage.show(.ready(phone: true), atOnce: true)
        for i in 0..<200 { stage.advance(to: Date(timeIntervalSince1970: Double(i) / 60), mouse: CGPoint(x: 90, y: 440)) }
        let pillow = stage.pillow, start = CGPoint(x: pillow.x, y: pillow.y), first = Flight.pillow(pillow, at: 0, from: start, to: .zero)
        #expect(pillow.look.x < -1.3 && pillow.starTurn != 0 && pillow.squash != 0)
        #expect(first.placement == pillow.placement && first.look == pillow.look && first.starTurn == pillow.starTurn && first.star == pillow.star)
        #expect(Flight.pillow(pillow, at: 1, from: start, to: .zero).starTurn == 0)
    }

    /// The window it flies in has to be big enough, also for a short way straight up. Nothing may be cut off.
    @Test(arguments: [CGPoint(x: 700, y: 1000), .init(x: 1500, y: 900), .init(x: 100, y: 700)]) func theFlightHasRoom(end: CGPoint) {
        for scene in [SetupPicture.ready(phone: true), .notConnected] {
            let pillow = Stage.pillow(in: scene, textScale: 1), start = CGPoint(x: 700, y: 400)
            let area = Flight.area(pillow.size, start, end)
            func place(_ p: CGPoint) -> CGPoint { .init(x: p.x - area.minX, y: area.maxY - p.y) }
            for i in 0...60 {
                let now = Flight.pillow(pillow, at: Double(i) / 60, from: place(start), to: place(end))
                // The outline's farthest point is 0.62 of its size away from the middle.
                #expect(CGRect(origin: .zero, size: area.size).insetBy(dx: now.size * 0.62, dy: now.size * 0.62).contains(CGPoint(x: now.x, y: now.y)))
            }
        }
    }

    /// Setup is on the second screen, and macOS says where the icon is on the first one.
    @Test(arguments: [CGRect(x: 1500, y: 0, width: 1900, height: 1000), .init(x: -1900, y: 200, width: 1900, height: 1000)])
    func thePillowStaysOnTheScreenOfItsWindow(second: CGRect) {
        let first = CGRect(x: 0, y: 0, width: 1500, height: 900), icon = CGRect(x: 1200, y: 870, width: 30, height: 30)
        let start = CGPoint(x: second.midX, y: second.midY), size = 420.0
        let x = NSScreen.middle(of: icon, on: first, seenOn: second)
        #expect(second.maxX - x == first.maxX - icon.midX, "as far from the right edge on both")
        let way = Flight.area(size, start, .init(x: x, y: second.maxY - 15)), before = Flight.area(size, start, .init(x: icon.midX, y: icon.midY))
        #expect(!way.intersects(first.insetBy(dx: size, dy: 0)) && before.intersects(first.insetBy(dx: size / 2, dy: 0)))
        #expect(NSScreen.middle(of: icon, on: first, seenOn: first) == icon.midX)
    }

    @Test func aWindowStartsStillAndHasTheRightSize() {
        let window = HostWindow(title: "Test") { close in
            SetupView(flow: SetupFlow(controller: FakeController()), onClose: close)
        }
        #expect(!window.sight.visible)
        #expect(window.window.contentLayoutRect.width == SetupView.size.width)
        #expect(window.window.contentView?.frame.size == SetupView.size)
        #expect(window.window.level == .normal)
    }
}
