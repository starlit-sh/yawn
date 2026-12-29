import AppKit
import SwiftUI
import YawnCore

extension YawnStatus {
    var face: MenuBarArt.Face {
        if problem != nil { return .problem }
        if !questions.isEmpty { return .needs }
        return switch decision {
        case .allowSleep: .sleep
        case .hold(.waitingForYou): .needs
        case .hold: .work
        }
    }
}

/// How the icon moves while the pop-up, the menu or only the pillow comes out of it or goes back in. It stands
/// still the rest of the time.
@MainActor @Observable final class IconMotion {
    static let shared = IconMotion()
    /// How open the winking eye is.
    private(set) var left = 0.0
    /// Taller and narrower above 0.
    private(set) var stretch = 0.0
    /// The icon winks at the end of setup, although nothing needs the user.
    var isShowingWink = false

    /// Every change makes macOS draw the icon again, so tiny ones are left out.
    func set(left: Double, stretch: Double) {
        let left = left < 0.02 ? 0 : left, stretch = abs(stretch) < 0.004 ? 0 : stretch
        if left != self.left, abs(left - self.left) > 0.04 || left == 0 { self.left = left }
        if stretch != self.stretch, abs(stretch - self.stretch) > 0.01 || stretch == 0 { self.stretch = stretch }
    }
}

/// One colour, so macOS can tint it. The eyes tell the state. Open: held awake. Closed: not held awake. A wink: needs you, held awake or not. "!": a problem.
@MainActor enum MenuBarArt {
    /// The four faces Yawn has in the menu bar and in the menu.
    enum Face {
        case work, needs, sleep, problem

        /// The menu is pink then, in light and dark mode.
        var isPink: Bool { self == .needs || self == .problem }
        var eyes: (left: Double, right: Double) {
            switch self {
            case .work: (1, 1)
            case .sleep: (0, 0)
            case .needs, .problem: (0, 1)
            }
        }
    }

    /// `room` is empty space above and below, for when it stretches.
    static func image(_ face: Face, height: Double = 18, left: Double = 0, stretch: Double = 0, room: Double = 0) -> NSImage {
        let size = CGSize(width: height * 1.17, height: height + room * 2)
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: height / 400 * (1 - stretch * 0.6), y: height / 400 * (1 + stretch))
            context.translateBy(x: -260, y: -242)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            // In its own layer, so the eyes are cut out of the pillow and not out of what is behind the icon.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            draw(face, left, in: context)
            context.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func draw(_ face: Face, _ left: Double, in c: CGContext) {
        c.addPath(Shapes.pillow.cgPath)
        c.fillPath()

        c.setBlendMode(.clear)
        switch face {
        case .work: oval(172, 312, 39, 56, up: 6, in: c); oval(308, 295, 39, 56, up: 6, in: c)
        case .sleep: closed(162, 316, in: c); closed(308, 298, in: c)
        case .problem: closed(162, 316, in: c); oval(312, 299, 41, 56, in: c)
        case .needs:
            at(164, 314, in: c) {
                c.scaleBy(x: mix(1.28, 1, left), y: mix(1.2, 1, left))
                c.addPath(Shapes.eye(open: left).cgPath)
                c.setLineWidth(36)
                c.drawPath(using: .fillStroke)
            }
            oval(315, 297, 43, 59, in: c)
        }
        c.setBlendMode(.normal)

        if face == .problem {
            c.setLineWidth(58)
            c.move(to: .init(x: 404, y: 72))
            c.addLine(to: .init(x: 404, y: 130))
            c.strokePath()
            c.fillEllipse(in: .init(x: 372, y: 171, width: 64, height: 64))
        } else {
            at(400, 150, turn: 0, in: c) {
                c.scaleBy(x: 162 / Shapes.starSize, y: 162 / Shapes.starSize)
                c.addPath(Shapes.star.cgPath)
                c.fillPath()
            }
        }
    }

    private static func at(_ x: Double, _ y: Double, turn: Double = -7, in c: CGContext, _ draw: () -> Void) {
        c.saveGState()
        c.translateBy(x: x, y: y)
        c.rotate(by: turn * .pi / 180)
        draw()
        c.restoreGState()
    }

    private static func oval(_ x: Double, _ y: Double, _ width: Double, _ height: Double, up: Double = 0, turn: Double = -7, in c: CGContext) {
        at(x, y, turn: turn, in: c) { c.fillEllipse(in: .init(x: -width, y: -height - up, width: width * 2, height: height * 2)) }
    }

    private static func closed(_ x: Double, _ y: Double, in c: CGContext) {
        c.setLineWidth(42)
        c.move(to: .init(x: x - 44, y: y - 8))
        c.addCurve(to: .init(x: x + 44, y: y - 16), control1: .init(x: x - 32, y: y + 38), control2: .init(x: x + 32, y: y + 38))
        c.strokePath()
    }
}
