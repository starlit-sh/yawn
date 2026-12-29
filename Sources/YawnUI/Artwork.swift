import SwiftUI

// The pillow, which is Yawn's character, and other drawings. All parts of the pillow are drawn in a 512 by 512 box.
// Never give it a mouth: an open one looks like crying.

enum Shapes {
    static let box = 512.0

    static let pillow = Path(svg: """
        M47.5 291.3C45.9 318.0 53.4 332.1 64.2 355.3C73.0 374.2 72.9 380.6 69.5 400.8\
        C66.5 418.5 75.5 432.8 94.6 431.3C99.4 430.9 105.9 428.5 110.8 427.3C143.5 419.1 174.6 427.9 207.3 431.3\
        C267.7 437.7 305.3 428.5 360.8 405.9C381.0 397.7 402.9 388.2 425.0 388.1C440.3 388.0 458.7 391.7 465.1 372.6\
        C469.1 360.7 460.2 348.7 456.9 337.5C451.3 318.7 459.6 300.3 461.6 281.4C462.5 273.0 463.4 239.9 452.4 238.6\
        C444.7 237.7 434.7 245.0 426.9 246.1C403.4 249.4 392.9 228.6 373.0 232.1C356.2 235.1 344.3 242.0 327.5 231.8\
        C312.9 222.9 308.0 207.5 310.9 191.2C314.0 173.1 316.5 169.6 305.8 153.0C295.7 137.2 292.9 134.3 273.6 134.0\
        C219.3 133.3 186.8 146.5 137.7 166.0C118.0 173.8 100.9 180.0 79.3 179.3C65.6 178.8 51.2 177.9 45.0 193.4\
        C39.6 206.9 49.8 218.7 53.0 231.7C57.9 250.9 48.7 271.3 47.5 291.3Z
        """)

    /// A fat star around (0, 0), as big as it is on the pillow.
    static let star = Path(svg: """
        M-6.4 -72.9C-0.7 -80.1 10.5 -78.8 14.4 -70.6L23.1 -50.7C26.9 -42.1 34.1 -35.4 43.0 -32.1L63.2 -24.8\
        C71.8 -21.6 74.0 -10.4 67.3 -4.2L51.2 10.1C44.2 16.4 40.0 25.3 39.6 34.7L38.9 56.4\
        C38.5 65.5 28.7 70.9 20.8 66.6L2.1 55.7C-6.1 50.9 -15.9 49.7 -25.0 52.4L-45.8 58.3\
        C-54.6 60.7 -62.9 53.1 -61.1 44.1L-56.4 23.1C-54.4 13.8 -56.4 4.1 -61.8 -3.8L-73.9 -21.7\
        C-78.8 -29.3 -74.1 -39.5 -65.1 -40.6L-43.7 -43.0C-34.2 -43.8 -25.5 -48.5 -19.6 -55.9Z
        """)
    static let starSize = 141.6
    static let starPlace = CGPoint(x: 395, y: 156)

    /// Closed, an eye is a fat curve. Opening lifts the upper lid until it's a tall oval. Drawn with a line of 36 around it.
    static func eye(open: Double) -> Path {
        let o = min(max(open, 0), 1.15), half = 38 - 22 * o, low = 30 + 7 * o, high = low - 74 * o, side = half * (0.72 + 0.28 * o)
        var p = Path()
        p.move(to: .init(x: -half, y: 0))
        p.addCurve(to: .init(x: half, y: 0), control1: .init(x: -side, y: low), control2: .init(x: side, y: low))
        p.addCurve(to: .init(x: -half, y: 0), control1: .init(x: side, y: high), control2: .init(x: -side, y: high))
        p.closeSubpath()
        return p
    }

    /// From a closed eye at 0 to a ">" at 1, or a "<" with `side` -1. Only a line, 35 thick.
    static func squeezedEye(_ t: Double, side: Double) -> Path {
        func point(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> CGPoint { .init(x: side * mix(a, c, t), y: mix(b, d, t)) }
        var p = Path()
        p.move(to: point(-38, 0, -28, -31))
        p.addQuadCurve(to: point(0, 23, 28, 0), control: point(-24, 23, -1, -15))
        p.addQuadCurve(to: point(38, 0, -28, 31), control: point(24, 23, -1, 15))
        return p
    }

    /// A point on the lower line of a squeezed eye, from 0 in the middle of the face to 1 at the outside.
    static func underEye(_ t: Double, side: Double) -> CGPoint {
        .init(x: side * (28 * (1 - t) * (1 - t) - 2 * t * (1 - t) - 28 * t * t), y: 30 * t * (1 - t) + 31 * t * t)
    }
}

extension Path {
    /// A soft closed shape through all the points.
    init(around points: [CGPoint]) {
        self.init()
        let n = points.count
        move(to: points[0])
        for i in 0..<n {
            let a = points[(i + n - 1) % n], b = points[i], c = points[(i + 1) % n], d = points[(i + 2) % n]
            addCurve(to: c, control1: .init(x: b.x + (c.x - a.x) / 6, y: b.y + (c.y - a.y) / 6), control2: .init(x: c.x - (d.x - b.x) / 6, y: c.y - (d.y - b.y) / 6))
        }
        closeSubpath()
    }

    /// Reads the absolute M, L, H, V, Q, C and Z of an SVG path.
    init(svg: String) {
        self.init()
        let scanner = Scanner(string: svg)
        var command: Character = "M", at = CGPoint.zero
        while !scanner.isAtEnd {
            if let letter = scanner.scanCharacters(from: .letters)?.last { command = letter }
            func number() -> Double { scanner.scanDouble() ?? 0 }
            func point() -> CGPoint { .init(x: number(), y: number()) }
            switch command {
            case "M": at = point(); move(to: at); command = "L"
            case "L": at = point(); addLine(to: at)
            case "H": at.x = number(); addLine(to: at)
            case "V": at.y = number(); addLine(to: at)
            case "Q": let c = point(); at = point(); addQuadCurve(to: at, control: c)
            case "C": let a = point(), b = point(); at = point(); addCurve(to: at, control1: a, control2: b)
            case "Z": closeSubpath(); if scanner.isAtEnd { return }
            default: assertionFailure("Unknown letter \(command)"); return
            }
        }
    }
}

/// Yawn's character, as Yawn's windows, menu and pop-up show it. `MenuBarArt` draws the icon in the menu bar. Eyes
/// open: the Mac is held awake. Closed: it can sleep. One open: something needs the user.
struct Pillow {
    /// Middle and size of the 512 box it is drawn in.
    var x = 0.0, y = 0.0, size = 100.0
    var tilt = 0.0
    /// 0 is asleep, 1 is wide awake. Each eye has its own, so it can wink.
    var left = 0.0, right = 0.0
    /// Flatter and wider above 0. It stays on the ground.
    var squash = 0.0
    var star = Brand.pink
    var starScale = 1.0, starTurn = 0.0
    /// Where it looks, from -1 to 1.
    var look = CGPoint.zero
    /// Eyes squeezed shut and head turned to the right, both from 0 to 1. Only while someone types a password or it cries, never for sleep.
    var shut = 0.0, away = 0.0
    /// The bigger eyes it cries with, from 0 to 1. The tears themselves are `Tears`.
    var cry = 0.0

    /// Turns points in the 512 box into points on the canvas.
    var placement: CGAffineTransform {
        let scale = size / Shapes.box, ground = 433.0
        let stands = CGAffineTransform(translationX: x, y: y + size * (ground - Shapes.box / 2) / Shapes.box)
            .rotated(by: tilt * .pi / 180)
            .scaledBy(x: scale * (1 + squash * 0.7), y: scale * (1 - squash))
        return CGAffineTransform(a: 1, b: tan(-6 * away * .pi / 180), c: 0, d: 1, tx: 0, ty: 0).concatenating(stands)
            .translatedBy(x: -Shapes.box / 2, y: -ground)
    }

    /// Where the middle of an eye is in the drawing.
    func eye(isLeft: Bool) -> CGPoint {
        let apart = cry * (1 - away)
        return isLeft ? .init(x: 176 + away * 70 - 22 * apart, y: 320 + away * 2 - 8 * apart)
            : .init(x: 310 + away * 74 + 16 * apart, y: 303 + away * 6 + 8 * apart)
    }

    private var eyeScale: Double { 1 + 0.19 * cry * (1 - away) }

    /// Turns points of an eye, open or squeezed, into points in the 512 box.
    func eyePlacement(isLeft: Bool) -> CGAffineTransform {
        let place = eye(isLeft: isLeft), wide = 1 - away * (isLeft ? 0.04 : 0.34)
        return CGAffineTransform(translationX: place.x, y: place.y).rotated(by: -7 * .pi / 180)
            .scaledBy(x: eyeScale * wide, y: eyeScale)
    }

    /// `tears` draws what is in front of the pillow and behind its eyes.
    func draw(in context: GraphicsContext, tears: () -> Void = {}) {
        var c = context
        c.concatenate(placement)
        c.stroke(Shapes.pillow, with: .color(.black), style: Self.line)
        c.fill(Shapes.pillow, with: .color(.white))

        var s = c
        s.translateBy(x: Shapes.starPlace.x, y: Shapes.starPlace.y)
        s.drawStar(size: Shapes.starSize * starScale, turn: starTurn, fill: star, line: 36)

        tears()
        drawEye(in: c, isLeft: true, open: left)
        drawEye(in: c, isLeft: false, open: right)
    }

    private func drawEye(in context: GraphicsContext, isLeft: Bool, open: Double) {
        // It closes the normal way first, and then the closed line folds into a ">" or "<".
        let open = open * clamp(1 - shut * 2)
        var e = context.at(look.x * open * 9, look.y * open * 8)
        e.concatenate(eyePlacement(isLeft: isLeft))
        if shut > 0.5 { return e.line(Shapes.squeezedEye(clamp(shut * 2 - 1, 0, 1.1), side: isLeft ? 1 : -1), 35 / eyeScale) }
        let eye = Shapes.eye(open: open), shine = 11 * clamp(open * 2 - 1)
        e.fill(eye, with: .color(.black))
        e.stroke(eye, with: .color(.black), style: Self.line)
        if shine > 0 { e.fill(.circle(8 + look.x * 3, -16 + look.y * 3, shine), with: .color(.white)) }
    }

    private static let line = StrokeStyle(lineWidth: 36, lineCap: .round, lineJoin: .round)
}

extension GraphicsContext {
    /// A star around (0, 0). `line` is how thick its outline is. With `onTop`, all of the outline can be seen,
    /// otherwise only the half outside the star.
    func drawStar(size: Double, turn: Double = 0, fill: Color?, line: Double, ink: Color = .black, onTop: Bool = false) {
        guard size > 0.01 else { return }
        var c = self
        let scale = size / Shapes.starSize
        c.rotate(by: .degrees(turn))
        c.scaleBy(x: scale, y: scale)
        if onTop, let fill { c.fill(Shapes.star, with: .color(fill)) }
        c.stroke(Shapes.star, with: .color(ink), style: .init(lineWidth: line / scale, lineCap: .round, lineJoin: .round))
        if !onTop, let fill { c.fill(Shapes.star, with: .color(fill)) }
    }

    /// The same context, moved.
    func at(_ x: Double, _ y: Double, turn: Double = 0, scale: Double = 1) -> GraphicsContext {
        var c = self
        c.translateBy(x: x, y: y)
        if turn != 0 { c.rotate(by: .degrees(turn)) }
        if scale != 1 { c.scaleBy(x: scale, y: scale) }
        return c
    }

    func line(_ path: Path, _ width: Double, _ color: Color = .black, dash: [CGFloat] = []) {
        stroke(path, with: .color(color), style: .init(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
    }

    /// A rounded box with the thick black edge everything here has.
    func box(_ rect: CGRect, radius: Double, fill: Color, edge: Double = 14) {
        let r = min(radius, rect.height / 2)
        self.fill(Path(roundedRect: rect.insetBy(dx: -edge, dy: -edge), cornerRadius: r + edge, style: .circular), with: .color(.black))
        self.fill(Path(roundedRect: rect, cornerRadius: r, style: .circular), with: .color(fill))
    }
}

extension Path {
    /// A shape with straight sides and a rounding of its own at every corner (x, y, radius).
    init(corners: [(Double, Double, Double)]) {
        self.init()
        let points = corners.map { CGPoint(x: $0.0, y: $0.1) }, last = points[points.count - 1]
        move(to: .init(x: (last.x + points[0].x) / 2, y: (last.y + points[0].y) / 2))
        for i in points.indices { addArc(tangent1End: points[i], tangent2End: points[(i + 1) % points.count], radius: corners[i].2) }
        closeSubpath()
    }

    static func circle(_ x: Double, _ y: Double, _ r: Double) -> Path { Path(ellipseIn: .init(x: x - r, y: y - r, width: r * 2, height: r * 2)) }
}

/// An open laptop, seen a little from above.
struct Laptop {
    var x: Double, y: Double, scale = 1.0
    /// How far its lid is up. It can go a little past 1.
    var open = 1.0

    func draw(in context: GraphicsContext, code: QRCode? = nil, codeScale: Double = 1) {
        let c = context.at(x, y, scale: scale), hinge = -24.0, height = max(1, 238 * open)
        let lid = CGRect(x: -140, y: hinge - height, width: 280, height: height)
        c.box(lid, radius: 20, fill: .white)
        let side = 200 * clamp(codeScale, 0, 1.1)
        if let code, side > 1 {
            // It lies on the lid, so it's as flat as the lid is.
            var screen = c
            screen.clip(to: Path(roundedRect: lid, cornerRadius: min(20, height / 2), style: .circular))
            screen.translateBy(x: 0, y: hinge - height / 2)
            screen.scaleBy(x: 1, y: height / 238)
            screen.fill(code.path(in: .init(x: -side / 2, y: -side / 2, width: side, height: side)), with: .color(.black))
        }
        c.line(Self.base, 28)
        c.fill(Self.base, with: .color(.white))
        c.fill(Self.keys, with: .color(.black))
        c.line(Path { $0.move(to: .init(x: -164, y: Self.front)); $0.addLine(to: .init(x: 164, y: Self.front)) }, 7)
        c.fill(Self.notch, with: .color(.black))
    }

    private static let back = -6.0, front = 24.0
    /// The top with the keys, and the thin edge in front of it.
    private static let base = Path(corners: [(-142, back, 20), (142, back, 20), (164, front, 12), (164, front + 18, 14), (-164, front + 18, 14), (-164, front, 12)])
    private static let notch = Path(corners: [(-34, front, 0), (34, front, 0), (30, front + 11, 8), (-30, front + 11, 8)])
    /// Three rows of eleven, wider towards the front.
    private static let keys = Path { path in
        for row in 0..<3 {
            let top = 0.14 + Double(row) * 0.26, bottom = top + 0.17
            func point(_ side: Double, _ depth: Double) -> (Double, Double, Double) { (side * (mix(142, 164, depth) - 20), mix(back, front, depth), 1.5) }
            for key in 0..<11 {
                let left = (Double(key) + 0.1) / 5.5 - 1, right = (Double(key) + 0.9) / 5.5 - 1
                path.addPath(Path(corners: [point(left, top), point(right, top), point(right, bottom), point(left, bottom)]))
            }
        }
    }
}

/// Sweat, for a Mac that is too hot.
enum Drop {
    static func draw(in context: GraphicsContext, line: Double = 5) {
        context.line(shape, line * 2)
        context.fill(shape, with: .color(Brand.pink))
    }

    private static let shape = Path(svg: "M0 -11C5 -4 8 0 8 5C8 9.4 4.4 13 0 13C-4.4 13 -8 9.4 -8 5C-8 0 -5 -4 0 -11Z")
}
