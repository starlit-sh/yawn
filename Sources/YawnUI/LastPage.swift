import SwiftUI
import YawnCore

/// The last page of setup: what Yawn can do now, one line each. `SetupView` writes the lines, and `Stage` draws the small
/// picture in front of each one. This is what both have to know.
enum LastPage {
    enum Row { case mac, phone, menuBar, wakes }

    /// `phoneWakes` is nil if this Yawn has no iPhone step. If the row about the iPhone says how to start an agent
    /// (`startsWork`), a last one says how the Mac wakes up. There is no room for a fourth, so the menu bar isn't
    /// mentioned then.
    static func rows(phoneWakes: Bool?, startsWork: Bool = true) -> [Row] {
        switch phoneWakes {
        case nil: [.mac, .menuBar]
        case false?: [.mac, .phone, .menuBar]
        case true?: [.mac, .phone, startsWork ? .wakes : .menuBar]
        }
    }

    static let left = 44.0, top = 58.0, gap = 16.0, indent = 68.0
    static let title = (size: 50.0, line: 49.0, most: 1.05, gap: 22.0)
    static let text = (size: 20.0, line: 23.2)

    /// The text about the Mac has two lines. The other rows are as tall as their pictures.
    static func height(_ row: Row, _ textScale: Double) -> Double { row == .mac ? max(42, 2 * text.line * textScale) : 42 }

    /// The middle of each line, from the window's top.
    static func middles(_ rows: [Row], _ textScale: Double) -> [Double] {
        var y = top + title.line * min(textScale, title.most) + title.gap
        return rows.map { row in
            let height = height(row, textScale)
            defer { y += height + gap }
            return y + height / 2
        }
    }

    /// Larger words need more room, so the pillow makes some.
    static func pillow(_ textScale: Double) -> (x: Double, y: Double, size: Double) { textScale > 1 ? (554, 424, 405) : (548, 402, 420) }

    /// How long the old pillow needs to drop out of the window, and when each line comes after the page has begun.
    static let drop = 0.34
    static func start(_ line: Int) -> Double { 0.8 + 0.3 * Double(line) }
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.75)

    // MARK: - The small pictures

    /// All about as tall, on one middle line, and with the same line around them, much thinner than the pillow's.
    private static let edge = 4.5
    static let middle = left + 30

    static func laptop(in context: GraphicsContext, open: Double) {
        let c = context.at(0, -5), height = max(1, 34 * open)
        c.box(.init(x: -18, y: 7 - height, width: 36, height: height), radius: 4, fill: .white, edge: edge)
        c.line(base, 2 * edge)
        c.fill(base, with: .color(.white))
        c.line(Path(svg: "M-13 16H13"), 3)
    }
    /// The same without its screen, and in the middle.
    static func closedLaptop(in context: GraphicsContext) {
        let c = context.at(0, -16)
        c.line(base, 2 * edge)
        c.fill(base, with: .color(.white))
        c.line(Path(svg: "M-13 16H13"), 3)
    }
    private static let base = Path(corners: [(-18, 11.5, 2), (18, 11.5, 2), (24, 20.5, 2), (-24, 20.5, 2)])

    static func phone(in context: GraphicsContext) {
        let c = context.at(0, 0, turn: 7)
        c.box(.init(x: -12, y: -18.5, width: 24, height: 37), radius: 6.5, fill: .white, edge: edge)
        c.line(Path(svg: "M-2.5 -13H2.5"), 3)
        c.at(0, 2).drawStar(size: 15.5, fill: Brand.pink, line: 5)
    }

    /// An iPhone that can't wake the Mac. Ten dashes, so they end where they began.
    static func noPhone(in context: GraphicsContext, ink: Color) {
        let size = CGSize(width: 28, height: 41), corner = 8.0
        let around = 2 * (size.width + size.height - 4 * corner) + 2 * .pi * corner
        context.at(0, 0, turn: 7).line(Path(roundedRect: .init(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height),
                                            cornerRadius: corner, style: .circular), 4, ink, dash: [5, around / 10 - 5])
    }

    @MainActor static func menuBar(in context: GraphicsContext) {
        context.box(.init(x: -22, y: -15, width: 44, height: 30), radius: 7, fill: .white, edge: edge)
        context.draw(Image(nsImage: MenuBarArt.image(.sleep, height: 26)).renderingMode(.original), at: .init(x: 0, y: -0.5))
    }
}

/// How the iPhone can start an agent on this Mac. That takes a setting in the agent's own app. Yawn can't see whether it is on
/// already.
struct RemoteStart: Equatable {
    var words: String
    /// The apps that have the setting.
    var apps: [AgentKind] = []
    /// The iPhone doesn't reach Codex in Terminal without the ChatGPT app.
    var needsChatGPT = false

    init?(_ connected: [AgentKind], inTerminal: (AgentKind) -> Bool) {
        apps = connected.filter { !inTerminal($0) }
        if !apps.isEmpty {
            words = "To start work from your iPhone,\nturn on Remote Control in \(apps.count > 1 ? "both" : Self.app(apps[0]))"
        } else if connected.contains(.claude) {
            words = "To start work from your iPhone,\nrun claude remote-control in your project"
        } else if connected.contains(.codex) {
            words = "To start work from your iPhone,\nget the ChatGPT app for Mac"
            needsChatGPT = true
        } else { return nil }
    }

    static func app(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: "Claude"
        case .codex: "ChatGPT"
        default: agent.name
        }
    }

    /// What to look for in the settings that Yawn opened. No link leads further than to their page.
    static func setting(_ agent: AgentKind) -> Setting {
        switch agent {
        case .claude: Setting(name: "Use Remote Control from your phone and other devices", act: "Choose", choice: ["Continue and start new sessions"])
        // The button has the second name once there is a device.
        case .codex: Setting(name: "Devices that can control this Mac", act: "Click", choice: ["Set up", "Add"])
        default: Setting(name: "", act: "", choice: [])       // the newer agents, which this page never shows
        }
    }

    /// Word for word as in the app.
    struct Setting: Equatable {
        var name: String, act: String, choice: [String]
        var choices: String { choice.map { "“\($0)”" }.joined(separator: " or ") }
        /// For VoiceOver, in one piece.
        var sentence: String { "Find “\(name)”. \(act) \(choices)." }
    }
}
