import AppKit
import SwiftUI
import Testing
import YawnCore
@testable import YawnUI

/// The cloud beside the pillow in Settings, and the agents that look out of it.
@MainActor struct SettingsCloudTests {
    private func run(_ stage: SettingsStage, _ seconds: Double) { for _ in 0..<Int((seconds * 60).rounded()) { stage.advance(by: 1 / 60) } }

    @Test func theAgentsTakeTurnsInTheCloud() async {
        let stage = SettingsStage(), agents: [WakePlatform] = [.claude, .chatgpt, .grok]
        stage.holds = .cloud(agents)
        run(stage, 1)
        #expect(stage.peeking == nil, "first the cloud comes")
        var seen: [WakePlatform?] = [], away = 0.0
        for _ in 0..<(60 * 31) {
            stage.advance(by: 1 / 60)
            if seen.last != stage.peeking { seen.append(stage.peeking) }
            if stage.peeking == nil { away += 1 / 60 }
            for _ in 0..<3 { await Task.yield() }
            #expect(!stage.isLively || stage.pillow.look == .zero, "a face needs fewer pictures than what comes with a new place")
        }
        #expect(seen == [nil, .claude, nil, .chatgpt, nil, .grok, nil, .claude, nil] && away > 16)
        stage.holds = .cloud([.grok])
        #expect(stage.peeking == nil)
        run(stage, 2)
        #expect(stage.peeking == .grok)
        stage.mood = .sad
        #expect(stage.prop == nil && stage.peeking == nil)
        stage.mood = .off
        run(stage, 2)
        #expect(stage.peeking == .grok && stage.pillow.left < 0.01, "the pillow sleeps on")
        stage.holds = .phone
        run(stage, 20)
        #expect(stage.peeking == nil)
        stage.still = true
        stage.holds = .cloud(agents)
        #expect(stage.peeking == .claude, "a picture that stands still has somebody in it")
    }

    /// The agents look out below the places and not over them, and nothing touches the edge of the window.
    @Test(arguments: 0..<7, [true, false]) func theCloudHasRoomOrIsNotThere(screen: Int, isDark: Bool) throws {
        let (room, scale) = SettingsTests.screens[screen]
        let height = min((498 * scale).rounded(.up), room.height), below = 50 + 246 * scale, hasRoom = SettingsStage.hasRoomForCloud(scale, height: height, below: below)
        #expect(hasRoom == (screen != 6))
        guard hasRoom else { return }
        let stage = SettingsStage(), size = CGSize(width: 44 + 246 * scale, height: height)
        (stage.u, stage.below, stage.room, stage.dark) = (scale, below, size, isDark)
        stage.holds = .cloud(WakePlatform.offered)
        run(stage, 1)
        for _ in 0..<40 {
            run(stage, 0.5)
            let ground = isDark ? Color.black : .white
            let picture = try #require(ImageRenderer(content: Canvas { c, size in stage.draw(in: c, size) }.frame(width: size.width, height: size.height).background(ground)).cgImage)
            let ink = Self.ink(in: picture, isDark: isDark)
            #expect(ink.minX >= 14 && ink.maxX <= size.width - 14 && ink.minY >= below - 2 && ink.maxY <= height - 6, "\(ink) below \(below) in \(size)")
        }
    }

    /// The box around everything that isn't the ground.
    private static func ink(in picture: CGImage, isDark: Bool) -> CGRect {
        let w = picture.width, h = picture.height
        var pixels = [UInt8](repeating: 0, count: w * h)
        CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            .draw(picture, in: .init(x: 0, y: 0, width: w, height: h))
        let there = pixels.indices.filter { isDark ? pixels[$0] > 60 : pixels[$0] < 195 }
        guard let first = there.first, let last = there.last else { return .null }
        let left = there.map { $0 % w }.min()!, right = there.map { $0 % w }.max()!
        return CGRect(x: left, y: first / w, width: right - left + 1, height: last / w - first / w + 1)
    }

    /// The large drawing of Grok Bot is the same as the small picture beside its name.
    @Test func grokBotLooksTheSameInTheCloud() throws {
        func pixels(_ draw: (CGContext) -> Void) -> [UInt8] {
            var all = [UInt8](repeating: 0, count: 36 * 36)
            let c = CGContext(data: &all, width: 36, height: 36, bitsPerComponent: 8, bytesPerRow: 36, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            c.setFillColor(gray: 1, alpha: 1)
            c.fill(.init(x: 0, y: 0, width: 36, height: 36))
            draw(c)
            return all
        }
        let small = try #require(WakeAgentSign.grokBot.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let drawn = try #require(ImageRenderer(content: Canvas { c, _ in AgentLogo.drawFace(.grok, in: c.at(18, 18), size: 32.6 / 0.96, isDark: false) }.frame(width: 36, height: 36)).cgImage)
        let one = pixels { $0.draw(small, in: .init(x: 0, y: 0, width: 36, height: 36)) }, other = pixels { $0.draw(drawn, in: .init(x: 0, y: 0, width: 36, height: 36)) }
        let apart = zip(one, other).map { abs(Int($0) - Int($1)) }
        #expect(apart.max()! < 70 && apart.reduce(0, +) < 36 * 36 * 3, "\(apart.max()!) \(apart.reduce(0, +))")
    }
}
