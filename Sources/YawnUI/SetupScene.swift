import SwiftUI
import YawnCore

/// What the setup window shows. `SetupView` puts the words on top.
enum SetupPicture: Hashable {
    case welcome, password
    /// macOS is asking for the password. Yawn looks away, and only breathes.
    case asking
    case allowed, wrongPassword, notAllowed
    /// Something else keeps the Mac awake, also with the lid closed.
    case noSleep
    /// The agents on this Mac, and whether each is plugged in. Codex is only plugged in once it's approved.
    case agents([Agent])
    case noAgents
    /// The laptop, with the code on it once there is a link.
    case phone, phoneDone
    /// What to click in Shortcuts on this Mac.
    case addShortcut
    /// What to tap on the iPhone.
    case press, send, find, automation, automated
    /// Wake Mac on the iPhone belongs to another Mac, or to an earlier setup of this one.
    case phoneTaken
    /// Agents in the cloud, one below the other, with Yawn on top of them.
    case alwaysOn([Waker])
    /// Yawn may keep the Mac awake, but no agent is connected.
    case notConnected
    /// The last page. `phone` is whether the iPhone can wake the Mac, or nil if this Yawn has no iPhone step.
    /// `startsWork` is whether the line about it says how to start an agent.
    case ready(phone: Bool?, startsWork: Bool = true)

    struct Agent: Hashable { var kind: AgentKind, isOn: Bool }
    struct Waker: Hashable {
        /// `chosen`: it has a tick, and waits.
        enum State { case off, chosen, connecting, on }
        var platform: WakePlatform, state: State
    }

    var isReady: Bool { if case .ready = self { true } else { false } }
    /// The iPhone has just reached the Mac.
    var isAnswer: Bool { self == .phoneDone || self == .automated }
    /// There is an iPhone in the picture, and a star can fly from it to the Mac.
    fileprivate var hasPhone: Bool { self == .phone || bigPhone != nil }
    fileprivate var bigPhone: BigPhone.Screen? {
        switch self {
        case .press: .press
        case .send: .send
        case .find: .find
        case .automation, .automated: .automation
        default: nil
        }
    }
}

/// Fills the setup window with everything that isn't words: background, characters and progress stars.
/// Any picture can follow any other at any moment.
struct SetupScene: View {
    let picture: SetupPicture
    /// The current progress star, from 0. Without one there are none.
    var step: Int?
    /// Finished steps. A new one is celebrated, and throws its star down to the others.
    var done: Set<Int> = []
    var steps = 3
    /// What the code on the laptop's screen opens.
    var link: URL?
    /// The pointer is on the welcome button, so one eye opens.
    var peek = false
    /// The pointer is on this card, which can be clicked.
    var picked: AgentKind?
    /// The same for the row of an agent in the cloud.
    var pickedWaker: WakePlatform?
    /// For pictures: everything is in its place and nothing moves.
    var settled = false

    @Environment(\.moving) private var moving
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.textScale) private var textScale
    @Environment(\.overSettings) private var over
    @State private var own = Stage()
    @State private var pointer = Pointer()

    private struct Moment: Hashable { var picture: SetupPicture, step: Int?, done: Set<Int>, link: URL? }
    private var moment: Moment { .init(picture: picture, step: step, done: done, link: link) }
    private var still: Bool { reduceMotion || settled }
    private var stage: Stage { over?.stage ?? own }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if over == nil { Sky(scheme).back }
            if still {
                // A stage of its own for each picture, so the old and the new one can fade into each other.
                let stage = fill(Stage(), at: picture, atOnce: true)
                Canvas { context, _ in stage.draw(in: context) }.id(moment).transition(.opacity)
            } else {
                // Every frame while something is on its way, fewer when it only breathes, none when hidden.
                TimelineView(.animation(minimumInterval: stage.isLively ? nil : 1 / 30, paused: !moving)) { time in
                    let _ = stage.advance(to: time.date, mouse: pointer.place)
                    // Without the time in here, SwiftUI sees nothing new and doesn't draw again.
                    Canvas { [now = time.date] context, _ in _ = now; stage.draw(in: context.at(margin, margin)) }.padding(-margin)
                }
                .tracked(by: pointer)
            }
            if picture == .phone, link != nil {
                Color.clear.frame(width: 190, height: 190).offset(x: 417, y: 198).allowsHitTesting(false)
                    .accessibilityElement().accessibilityLabel("QR code for Wake Mac").accessibilityAddTraits(.isImage)
            }
            // The cards only show signs. On the last page, the title is about them.
            if step != nil, case .agents(let agents) = picture {
                let cards = Cards(agents.count)
                ForEach(Array(agents.enumerated()), id: \.element.kind) { i, agent in
                    Color.clear.frame(width: cards.width, height: cards.width)
                        .offset(x: cards.places[i].x - cards.width / 2, y: cards.places[i].y - cards.width / 2).allowsHitTesting(false)
                        .accessibilityElement().accessibilityLabel("\(agent.kind.name), \(agent.isOn ? "connected" : "not connected yet")")
                        .accessibilityAddTraits(.isImage)
                }
            }
            if let step {
                let stars = Stage.stars(steps)
                Color.clear.frame(width: stars.width, height: stars.height).offset(x: stars.minX, y: stars.minY).allowsHitTesting(false)
                    .accessibilityElement().accessibilityLabel("Step \(step + 1) of \(steps)")
            }
        }
        .frame(width: Stage.size.width, height: Stage.size.height)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : nil, value: moment)
        // The last page comes up from below even if it is the first one.
        .onAppear {
            fill(stage, at: picture, atOnce: !picture.isReady && !stage.isComing)
            Stage.inWindow = stage
        }
        .onChange(of: scheme) { stage.dark = scheme == .dark }
        .onChange(of: peek) { stage.peek(peek) }
        .onChange(of: picked) { stage.pick(picked) }
        .onChange(of: pickedWaker) { stage.pickWaker(pickedWaker) }
        .onChange(of: moment) { old, new in
            // The iPhone's star has to reach the Mac before it wakes up.
            if new.picture.isAnswer, old.picture.hasPhone { stage.send() } else { move() }
        }
        .task(id: picture) {
            switch picture {
            case .phoneDone, .automated:
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { move() }
            default: break
            }
        }
    }

    private var margin: Double { over?.margin ?? 0 }

    private func move() {
        let new = done.subtracting(stage.progress.done).max()
        fill(stage, at: picture)
        if let new { stage.cheer(step: new) }
    }

    @discardableResult private func fill(_ stage: Stage, at picture: SetupPicture, atOnce: Bool = false) -> Stage {
        stage.dark = scheme == .dark
        stage.still = still
        stage.textScale = textScale
        if stage.link != link { stage.link = link }
        stage.progress = (done, steps, step)
        stage.show(picture, atOnce: atOnce)
        return stage
    }
}

// MARK: - The stage

/// The picture of the setup window. Everything is always here, and slides in when it's needed. Any scene can follow any
/// other at any moment, because every place is a spring.
@MainActor @Observable final class Stage {
    private enum Part: Int, CaseIterable {
        case x, y, size, tilt, left, right, squash, lookX, lookY, followX, followY, shut, away
        case laptop, laptopX, lid, code, shortcut
        case boxX, boxY, boxWidth, check
        case claudeX, claudeY, claudeCord, codexX, codexY, codexCord, grokX, grokY, grokCord
        case antigravityX, antigravityY, antigravityCord, opencodeX, opencodeY, opencodeCord, cardWidth
        case phoneY, phonePulse, bigPhone, bigScreen, phoneSwitch
        case macLine, phoneLine, lastLine, smallLid
        case row1, row2, row3, rowSize1, rowSize2, rowSize3, dots1, dots2, dots3, tick1, tick2, tick3
        /// How pink the box behind the tick is. Black: it only waits.
        case pink1, pink2, pink3
    }

    private static func parts(_ agent: AgentKind) -> (x: Part, y: Part, cord: Part) {
        switch agent {
        case .claude: (.claudeX, .claudeY, .claudeCord)
        case .codex: (.codexX, .codexY, .codexCord)
        case .grok, .grokBot: (.grokX, .grokY, .grokCord)
        case .antigravity: (.antigravityX, .antigravityY, .antigravityCord)
        case .opencode: (.opencodeX, .opencodeY, .opencodeCord)
        }
    }

    /// Where an agent's card is now, and how far its cord is plugged in.
    func card(_ agent: AgentKind) -> (place: CGPoint, cord: Double) {
        let parts = Self.parts(agent)
        return (.init(x: self[parts.x], y: self[parts.y]), self[parts.cord])
    }

    /// By their places. There are as many as `WakePlatform` has.
    private static let rowParts: [(y: Part, size: Part, dots: Part, tick: Part, pink: Part)] = [
        (.row1, .rowSize1, .dots1, .tick1, .pink1), (.row2, .rowSize2, .dots2, .tick2, .pink2), (.row3, .rowSize3, .dots3, .tick3, .pink3),
    ]

    /// Where the row of an agent in the cloud is now, how much bigger it is under the pointer, and how far the dots and the tick are there.
    func row(_ i: Int) -> (y: Double, size: Double, dots: Double, tick: Double, isPink: Bool) {
        let parts = Self.rowParts[i]
        return (self[parts.y], self[parts.size], self[parts.dots], self[parts.tick], self[parts.pink] > 0.5)
    }

    static let size = CGSize(width: 760, height: 500)

    /// Something is on its way, so it needs every frame. Breathing alone is fine with fewer.
    private(set) var isLively = true

    @ObservationIgnored private(set) var scene = SetupPicture.welcome
    /// For Reduce Motion.
    @ObservationIgnored var still = false
    @ObservationIgnored var dark = false
    @ObservationIgnored var textScale = 1.0
    /// What the code on the laptop opens. Without one the old code stays until the laptop has left.
    @ObservationIgnored var link: URL? {
        didSet {
            guard let link else { return }
            code = QRCode(link)
            change(.code) { $0.x = still ? 1 : 0; $0.speed = 0 }     // it grows in, also when it comes late
            isLively = true
        }
    }
    @ObservationIgnored private var code: QRCode?
    /// Where the mouse is, from the window's top left corner. It can be outside.
    @ObservationIgnored var pointer: CGPoint?
    /// Which steps are finished, and the current one. No stars without a current one.
    @ObservationIgnored var progress: (done: Set<Int>, steps: Int, current: Int?) = ([], 3, nil)

    /// What the last page says about the iPhone.
    @ObservationIgnored private var phoneWakes: Bool?
    @ObservationIgnored private var startsWork = true
    /// The last page with agents. Their cards and cords stay as they were there while they leave.
    @ObservationIgnored private var agents = SetupPicture.noAgents
    /// The same for the page about agents in the cloud.
    @ObservationIgnored private var wakers: [SetupPicture.Waker] = []
    @ObservationIgnored private var springs: [Spring]
    @ObservationIgnored private let usual: [Spring]
    @ObservationIgnored private var clock = Later()
    @ObservationIgnored private var last: Date?
    /// How far the breathing is. It adds up, so the pillow doesn't jump when it falls asleep and breathes more slowly.
    @ObservationIgnored private var breathing = 0.0
    @ObservationIgnored private var blink = Blink(every: 4.3, from: 1)
    /// When things last happened.
    @ObservationIgnored private var burst = -9.0
    @ObservationIgnored private var sent = -9.0
    @ObservationIgnored private var sentFrom = CGPoint.zero
    /// What the big iPhone shows, and what it showed before.
    @ObservationIgnored private var bigScreen = BigPhone.Screen.press
    @ObservationIgnored private var oldScreen = BigPhone.Screen.press
    @ObservationIgnored private var landed = -9.0
    @ObservationIgnored private var flying: (since: Double, step: Int, x: Double, y: Double, size: Double)?
    private var now: Double { clock.now }

    init() {
        usual = Part.allCases.map { part in
            switch part {
            case .left, .right, .shut: Spring(0, 320, 24)
            case .squash: Spring(0, 260, 13)
            case .lookX, .lookY, .followX, .followY: Spring(0, 120, 18)
            case .lid: Spring(0, 110, 19)
            case .code, .shortcut: Spring(0, 220, 18)
            case .bigPhone: Spring(0, 120, 17)
            case .bigScreen: Spring(0, 170, 22)
            case .phoneSwitch: Spring(0, 260, 17)
            case .check: Spring(0, 190, 15)
            case .claudeCord, .codexCord, .grokCord, .antigravityCord, .opencodeCord: Spring(0, 170, 18)
            case .macLine, .phoneLine, .lastLine: Spring(0, 230, 16)
            case .smallLid: Spring(0, 110, 12)
            case .row1, .row2, .row3: Spring(640, 150, 20)
            case .rowSize1, .rowSize2, .rowSize3: Spring(0, 300, 15)
            case .dots1, .dots2, .dots3: Spring(0, 300, 24)
            case .tick1, .tick2, .tick3: Spring(0, 300, 16)
            default: Spring(0)
            }
        }
        springs = usual
        show(.welcome, atOnce: true)
        // Below the window, or they would pass through it on their way there.
        for agent in AgentKind.allCases { change(Self.parts(agent).y) { $0.target = 700; $0.settle() } }
    }

    private subscript(_ part: Part) -> Double { springs[part.rawValue].x }
    private func target(_ part: Part) -> Double { springs[part.rawValue].target }
    private func change(_ parts: Part..., with change: (inout Spring) -> Void) { parts.forEach { change(&springs[$0.rawValue]) } }

    // MARK: - Scenes

    private static let rest: [Part: Double] = [
        .laptop: 780, .laptopX: 512, .lid: 0.25, .bigPhone: 760, .bigScreen: 1, .code: 1, .boxX: 554, .boxY: 760, .boxWidth: 288, .phoneY: 720, .smallLid: 0.9,
        .row1: 640, .row2: 640, .row3: 640,
    ]

    private static func places(_ scene: SetupPicture, _ textScale: Double) -> [Part: Double] {
        switch scene {
        case .welcome: [.x: 548, .y: 246, .size: 448]
        case .password: [.x: 554, .y: 228, .size: 288, .tilt: -2, .right: 1, .boxY: 394, .lookX: -0.4, .lookY: 1]
        // Clear of the middle of the screen, where macOS puts its window.
        case .asking: [.x: 632, .y: 249.5, .size: 226, .tilt: 4, .boxY: 394, .boxX: 632, .boxWidth: 176, .shut: 1, .away: 1]
        case .allowed: [.x: 554, .y: 228, .size: 288, .tilt: -3, .left: 1, .right: 1, .boxY: 394, .check: 1]
        case .wrongPassword: [.x: 554, .y: 228, .size: 288, .tilt: 3, .right: 1, .boxY: 394, .lookX: -0.4, .lookY: 1]
        case .notAllowed: [.x: 554, .y: 228, .size: 288, .tilt: -2, .boxY: 394]
        case .noSleep: [.x: 516, .y: 250, .size: 288, .tilt: 3, .left: 1, .right: 1, .laptop: 424, .lid: 0.15, .code: 0, .lookX: -0.5, .lookY: 0.6]
        case .agents(let agents): Self.agents(agents)
        case .noAgents, .notConnected: missing(scene == .noAgents)
        case .phone: [.x: 512, .y: 113, .size: 236, .tilt: 2, .laptop: 436, .lid: 1, .phoneY: 366, .phonePulse: 1]
        case .phoneDone: [.x: 506, .y: 268, .size: 300, .tilt: -3, .left: 1, .right: 1, .phoneY: 366, .lookX: 1, .lookY: 0.4]
        case .addShortcut: [.x: 546, .y: 113, .size: 236, .tilt: 2, .laptop: 436, .laptopX: 546, .lid: 1, .code: 0, .shortcut: 1]
        case .press, .send, .find: [.x: 440, .y: 376, .size: 190, .tilt: -4, .bigPhone: 246]
        case .automation: [.x: 440, .y: 376, .size: 190, .tilt: -4, .bigPhone: 246, .phoneSwitch: 1]
        case .automated: [.x: 440, .y: 368, .size: 190, .tilt: -2, .left: 1, .right: 1, .lookX: 1, .lookY: -0.4, .bigPhone: 246, .phoneSwitch: 1]
        case .phoneTaken: [.x: 506, .y: 268, .size: 300, .tilt: 2, .right: 1, .phoneY: 366, .lookX: 1, .lookY: 0.4]
        case .ready: ready(LastPage.pillow(textScale))
        case .alwaysOn(let agents): alwaysOn(agents)
        }
    }

    /// Yawn sleeps on the list until one of them can wake the Mac.
    private static func alwaysOn(_ agents: [SetupPicture.Waker]) -> [Part: Double] {
        let isOn = agents.contains { $0.state == .on }, open = isOn ? 1.0 : 0, list = AgentRows(agents.count)
        var places: [Part: Double] = [.x: list.pillow.x, .y: list.pillow.y, .size: list.pillow.size, .tilt: 4, .left: open, .right: open, .lookX: -0.2 * open, .lookY: 0.9 * open]
        for ((part, agent), y) in zip(zip(rowParts, agents), list.places) {
            (places[part.y], places[part.dots], places[part.tick]) = (y, agent.state == .connecting ? 1 : 0, agent.state == .on || agent.state == .chosen ? 1 : 0)
            places[part.pink] = agent.state == .on ? 1 : 0
        }
        return places
    }

    private static func ready(_ pillow: (x: Double, y: Double, size: Double)) -> [Part: Double] {
        [.x: pillow.x, .y: pillow.y, .size: pillow.size, .tilt: 2, .left: 1, .right: 1, .lookX: -0.9, .lookY: -0.8,
         .macLine: 1, .phoneLine: 1, .lastLine: 1, .smallLid: 0.55]
    }

    /// The one on the screen.
    static weak var inWindow: Stage?

    /// The pillow as it is now. It flies to the menu bar from there, still looking at the button that was pressed.
    var pillow: Pillow {
        Pillow(x: self[.x], y: self[.y], size: self[.size], tilt: self[.tilt], left: eyes.left, right: eyes.right,
               squash: self[.squash] - breath * 0.012, starTurn: breath * 4,
               look: .init(x: self[.lookX] + self[.followX], y: self[.lookY] + self[.followY]), shut: self[.shut], away: self[.away])
    }

    /// The pillow as it is once `scene` has settled.
    static func pillow(in scene: SetupPicture, textScale: Double) -> Pillow {
        let places = places(scene, textScale)
        func place(_ part: Part) -> Double { places[part] ?? 0 }
        return Pillow(x: place(.x), y: place(.y), size: place(.size), tilt: place(.tilt), left: place(.left), right: place(.right),
                      look: .init(x: place(.lookX), y: place(.lookY)))
    }

    private static func agents(_ agents: [SetupPicture.Agent]) -> [Part: Double] {
        let cards = Cards(agents.count), loose = agents.indices.filter { !agents[$0].isOn }
        var places: [Part: Double] = [.x: cards.x, .y: cards.y, .size: cards.size, .tilt: 2, .left: loose.isEmpty ? 1 : 0, .right: 1, .lookY: 0.6, .cardWidth: cards.width]
        if !loose.isEmpty {     // it looks at them
            func middle(_ place: (CGPoint) -> Double) -> Double { loose.map { place(cards.places[$0]) }.reduce(0, +) / Double(loose.count) }
            places[.lookX] = clamp((middle { $0.x } - cards.x) / 90, -1)
            if agents.count > 3 { places[.lookY] = clamp((middle { $0.y } - cards.y) / 130, -1) }
        }
        for (agent, place) in zip(agents, cards.places) {
            let part = parts(agent.kind)
            (places[part.x], places[part.y], places[part.cord]) = (place.x, place.y, agent.isOn ? 1 : 0)
        }
        return places
    }

    /// Those that setup offers to get.
    private static func missing(_ winks: Bool) -> [Part: Double] {
        agents(AgentKind.suggested.map { .init(kind: $0, isOn: false) }).merging([.right: winks ? 1 : 0, .lookX: -0.3, .lookY: 1]) { $1 }
    }

    /// The agents of a picture, in the order of their places.
    private static func kinds(_ scene: SetupPicture) -> [AgentKind] {
        if case .agents(let agents) = scene { agents.map(\.kind) } else { isAgents(scene) ? AgentKind.suggested : [] }
    }

    private static func isAgents(_ scene: SetupPicture) -> Bool { if case .agents = scene { true } else { scene == .noAgents || scene == .notConnected } }

    /// The pillow is where it was in Settings, and everything else is still to come.
    private(set) var isComing = false
    /// The pillow goes back there, and no picture follows.
    private var isLeaving = false

    func start(from pillow: Pillow) {
        place(pillow)
        for part in Self.pillowParts { change(part) { $0.settle() } }
        isComing = true
    }

    func leave(to pillow: Pillow) {
        isLeaving = true
        clock.cancel()
        // It falls out of the window before the words of Settings are there.
        for part in [Part.laptop, .phoneY, .bigPhone, .boxY] {
            change(part) { ($0.stiffness, $0.damping, $0.target) = (160, 20, Self.rest[part]!); if $0.x < 700 { $0.speed = 1500 } }
        }
        place(pillow)
        travel()
        isLively = true
    }

    private static let pillowParts = [Part.x, .y, .size, .tilt, .left, .right, .squash, .lookX, .lookY]
    private func place(_ pillow: Pillow) {
        for (part, value) in zip(Self.pillowParts, [pillow.x, pillow.y, pillow.size, pillow.tilt, pillow.left, pillow.right, pillow.squash, pillow.look.x, pillow.look.y]) {
            change(part) { $0.target = value }
        }
    }

    /// The long way between Settings and a picture, in a small arc.
    private func travel() {
        change(.x, .y, .size, .tilt) { ($0.stiffness, $0.damping) = (210, 24) }
        change(.y) { $0.speed = -420 }
        change(.squash) { $0.speed = -2 }
    }

    /// Only once the laptop is up, or it would stick out above the lid.
    private func openSheet() {
        guard scene == .addShortcut else { return }
        change(.shortcut) { $0.target = 0 }
        clock.after(0.36) { [weak self] in self?.change(.shortcut) { $0.target = 1 } }
    }

    func show(_ new: SetupPicture, atOnce: Bool = false) {
        let old = scene, comes = isComing
        guard new != old || atOnce, !isLeaving else { return }
        isComing = false
        defer { if comes, !atOnce, !still { change(.left, .right) { $0.speed = 0 }; travel(); openSheet() } }
        if let screen = new.bigPhone, screen != bigScreen {
            (oldScreen, bigScreen) = (bigScreen, screen)
            if self[.bigPhone] < 700 { change(.bigScreen) { $0.x = 0; $0.speed = 0 } }     // the new one pushes the old one out
        }
        scene = new
        if Self.isAgents(new) { agents = new }
        if case .alwaysOn(let agents) = new { wakers = agents }
        isLively = true
        clock.cancel()
        let places = Self.rest.merging(Self.places(new, textScale)) { $1 }
        for part in Part.allCases {
            change(part) {
                $0.target = places[part] ?? 0
                $0.stiffness = usual[part.rawValue].stiffness
                $0.damping = usual[part.rawValue].damping
            }
        }
        moveCards(to: places, from: old)
        moveRows(to: places)
        if atOnce || still { return settle() }
        if new == .asking {
            // This has to be over before macOS asks, so it's quick and never swings past its place.
            change(.x, .y, .size, .tilt, .boxX, .boxWidth, .away, .squash) { ($0.stiffness, $0.damping) = (500, 44) }
            return change(.shut) { ($0.stiffness, $0.damping) = (900, 56) }
        }

        if new == .automation {
            // It turns on once, a moment after it came.
            change(.phoneSwitch) { ($0.x, $0.speed, $0.target) = (0, 0, 0) }
            clock.after(1.1) { [weak self] in self?.change(.phoneSwitch) { $0.target = 1 } }
        }

        if case .alwaysOn(let before) = old, case .alwaysOn(let now) = new { return change(from: before, to: now) }

        // The iPhone may start or stop working while the page is there. Then only its picture changes.
        if new.isReady { return old.isReady ? () : comeUp() }

        // This comes up from below its own place instead of sliding across.
        if new == .phone { change(.code) { $0.x = 0; $0.speed = 0 } }     // it grows once the laptop is there, and leaves with it
        if new == .addShortcut { change(.shortcut) { $0.x = 0; $0.speed = 0 } }
        plugIn(after: Self.isAgents(old) ? 0 : 0.45)
        if self[.laptop] > 700 { change(.laptopX) { $0.settle() } }

        if old == .welcome { change(.left, .right) { $0.speed += 8 } }
        var isList = false
        if case .alwaysOn = new { isList = true }
        if isList || abs(places[.x]! - self[.x]) + abs(places[.size]! - self[.size]) > 60, old != .asking {
            // It hops there, also up from the laptop while the list comes.
            change(.y) { $0.speed = isList ? -600 : -760 }      // the list is high up, and the star stays in the window
            change(.squash) { $0.speed = -3.2 }
            clock.after(0.42) { [weak self] in self?.change(.squash) { $0.speed += 4.5 } }
        } else {
            change(.squash) { $0.speed = 2.6 }
        }
    }

    /// Cards come from the nearest edge, below or above their own place, and leave the same way. They never slide across.
    private func moveCards(to places: [Part: Double], from old: SetupPicture) {
        let shown = Self.kinds(scene), top = -130.0, bottom = 700.0
        for agent in AgentKind.allCases {
            let card = Self.parts(agent), wasHere = springs[card.y.rawValue].x > top && springs[card.y.rawValue].x < bottom
            func edge(_ y: Double) -> Double { y < 200 ? top : bottom }
            if shown.contains(agent) {
                guard !wasHere || self[card.x] == 0 else { continue }
                change(card.x) { $0.settle() }
                change(card.y) { $0.x = edge($0.target); $0.speed = 0 }
                change(card.cord) { $0.x = 0; $0.speed = 0 }
            } else {
                change(card.x) { $0.target = $0.x }
                change(card.y) { $0.target = wasHere ? edge($0.x) : bottom }
            }
        }
        if shown.isEmpty { change(.cardWidth) { $0.target = $0.x } } else if !Self.isAgents(old) { change(.cardWidth) { $0.settle() } }
    }

    /// The plugs go in one after the other, and Yawn feels each one.
    private func plugIn(after wait: Double) {
        guard case .agents(let agents) = scene else { return }
        for (i, agent) in agents.filter({ $0.isOn && card($0.kind).cord < 0.5 }).enumerated() {
            let cord = Self.parts(agent.kind).cord, time = wait + 0.17 * Double(i)
            if time > 0 { change(cord) { $0.target = 0 } }
            clock.after(time) { [weak self] in
                self?.change(cord) { $0.target = 1 }
                self?.change(.squash) { $0.speed += 1.1 }
            }
        }
    }

    /// The rows come from below and leave the same way, all of them together.
    private func moveRows(to places: [Part: Double]) {
        let way = 420.0
        for part in Self.rowParts {
            let isNew = places[part.y]! < 500, wasHere = self[part.y] < 560
            if isNew, !wasHere { change(part.y) { $0.x = $0.target + way; $0.speed = 0 }; change(part.size, part.dots, part.tick) { $0.x = 0; $0.speed = 0 }; change(part.pink) { $0.settle() } }
            // They leave as they were.
            if !isNew { change(part.y) { $0.target = wasHere ? $0.x + way : $0.x }; change(part.size, part.dots, part.tick, part.pink) { $0.target = $0.x } }
        }
    }

    /// Something happened to a row while the page is there. The one that was clicked gives way for a moment, and Yawn hops when it wakes up.
    private func change(from old: [SetupPicture.Waker], to new: [SetupPicture.Waker]) {
        for (part, (before, now)) in zip(Self.rowParts, zip(old, new)) where now.state != before.state {
            if now.state == .connecting { change(part.size) { $0.target = 0 } }
            // A tick that goes keeps its color.
            change(part.pink) { if now.state == .on || now.state == .chosen { $0.settle() } else { $0.target = $0.x } }
            guard now.state == .on else { change(part.size) { $0.speed = -26 }; continue }
            change(part.size) { $0.target = 0; $0.speed = 20 }
            change(.y) { $0.speed = -420 }
            change(.squash) { $0.speed = -2.4 }
            clock.after(0.24) { [weak self] in self?.change(.squash) { $0.speed += 3 } }
        }
    }

    /// The pillow drops out of the window and comes up from below, much bigger. Then the lines come, and it looks at each one.
    private func comeUp() {
        guard case .ready(let phone, let startsWork) = scene else { return }
        let there = springs, isFirst = now == 0
        change(.x, .size, .tilt, .lookX, .lookY) { $0.target = $0.x }
        change(.y) { ($0.stiffness, $0.damping, $0.target, $0.speed) = (30, 0, 800, -350) }
        change(.macLine, .phoneLine, .lastLine) { ($0.x, $0.speed, $0.target) = (0, 0, 0) }
        change(.smallLid) { $0.target = 0.9; $0.settle() }
        if isFirst { change(.y) { ($0.x, $0.speed) = (800, 0) } }       // nobody has seen the old one

        clock.after(LastPage.drop) { [weak self] in
            guard let self else { return }
            for part in [Part.x, .size, .tilt, .lookX, .lookY] { springs[part.rawValue] = there[part.rawValue]; change(part) { $0.settle() } }
            change(.lookX, .lookY) { ($0.x, $0.target) = (0, 0) }
            change(.y) { ($0.stiffness, $0.damping, $0.x, $0.speed, $0.target) = (120, 18, 760, 0, there[Part.y.rawValue].target) }
            clock.after(0.27) { [weak self] in self?.change(.squash) { $0.speed += 3 } }
        }
        let rows = LastPage.rows(phoneWakes: phone, startsWork: startsWork)
        for (i, row) in rows.enumerated() {
            clock.after(LastPage.start(i)) { [weak self] in self?.lookAt(row) }
        }
        clock.after(LastPage.start(0) + 0.35) { [weak self] in self?.change(.smallLid) { $0.target = there[Part.smallLid.rawValue].target } }
        clock.after(LastPage.start(rows.count - 1) + 0.55) { [weak self] in
            self?.change(.lookX) { $0.target = there[Part.lookX.rawValue].target }
            self?.change(.lookY) { $0.target = there[Part.lookY.rawValue].target }
        }
    }

    private func lookAt(_ row: LastPage.Row) {
        let (part, x, y) = switch row {
        case .mac: (Part.macLine, -0.3, -1.0)
        case .phone: (Part.phoneLine, -0.8, -0.75)
        case .menuBar, .wakes: (Part.lastLine, -1.0, -0.3)
        }
        change(part) { $0.target = 1 }
        change(.lookX) { $0.target = x }
        change(.lookY) { $0.target = y }
    }

    /// Puts everything in its final place.
    func settle() {
        for i in springs.indices { springs[i].settle() }
    }

    /// How far the eyes have turned towards the mouse.
    var follow: CGPoint { .init(x: self[.followX], y: self[.followY]) }

    /// From -1 to 1.
    var breath: Double { still ? 0 : sin(breathing) }

    /// How open they are.
    var eyes: (left: Double, right: Double) {
        let blink = still ? 1 : blink.open
        return (self[.left] * blink, self[.right] * blink)
    }

    /// Also while it blinks.
    var isAwake: Bool { self[.left] > 0.5 }

    /// How far it has turned away, from 0 to 1.
    var looksAway: Double { min(self[.shut], self[.away]) }

    /// How far the pillow and the password box still have to go, in points.
    var wayLeft: Double {
        [Part.x, .y, .size, .boxX, .boxY, .boxWidth].map { abs(self[$0] - target($0)) }.max() ?? 0
    }

    /// One of the cards without a cord gets bigger. The spring of its cord is free for that.
    func pick(_ picked: AgentKind?) {
        guard scene == .noAgents else { return }
        for agent in Self.kinds(scene) { change(Self.parts(agent).cord) { $0.target = agent == picked ? 1 : 0 } }
        isLively = true
    }

    func pickWaker(_ picked: WakePlatform?) {
        for (part, agent) in zip(Self.rowParts, wakers) { change(part.size) { $0.target = agent.platform == picked && (agent.state == .off || agent.state == .chosen) ? 1 : 0; if still { $0.settle() } } }
        isLively = true
    }

    /// Opens one eye while the pointer is over the welcome button.
    func peek(_ on: Bool) {
        guard scene == .welcome else { return }
        change(.right) { $0.target = on ? 1 : 0; if still { $0.settle() } }
        isLively = true
    }

    /// Lines burst out from behind the pillow, and its star flies down to the progress stars.
    func cheer(step: Int?) {
        guard !still else { return }
        burst = now
        isLively = true
        guard let step else { return }
        let scale = self[.size] / Shapes.box
        flying = (now, step, self[.x] + 140 * scale, self[.y] - 100 * scale, 140 * scale)
    }

    /// The iPhone's star flies to the Mac.
    func send() {
        guard !still else { return }
        sent = now
        sentFrom = scene.bigPhone.map { BigPhone.star(on: $0) } ?? .init(x: 695, y: Phone.place.y - 12)
        isLively = true
    }

    // MARK: - Time

    func advance(to date: Date, mouse: CGPoint? = nil) {
        pointer = mouse
        if let last { advance(by: min(0.05, max(0, date.timeIntervalSince(last)))) }
        last = date
    }

    func advance(by time: Double) {
        guard !still else { return }
        let x = pointer.map { clamp(($0.x - self[.x]) / 500, -1) * 0.7 } ?? 0, y = pointer.map { clamp(($0.y - self[.y]) / 400, -1) * 0.7 } ?? 0
        change(.followX) { $0.target = x }
        change(.followY) { $0.target = y }
        let awake = target(.left) > 0.5 && target(.right) > 0.5, open = blink.step(time, isAwake: awake)
        change(.left, .right) { $0.x *= open }
        breathing += time * (awake ? 1.7 : 1.25)
        inSteps(time) { step in
            let due = clock.pass(step)
            for i in springs.indices { springs[i].step(step) }
            due.forEach { $0() }
        }
        if let flying, now - flying.since >= 0.6 { landed = now; self.flying = nil }
        let calm = flying == nil && min(now - burst, now - sent, now - landed) > 0.8 && clock.isEmpty
            && springs.allSatisfy { $0.isDone(within: max(0.004, abs($0.target) * 0.001)) }
        if calm == isLively { Task { if self.isLively == calm { self.isLively = !calm } } }     // not while SwiftUI is drawing
    }

    // MARK: - Drawing

    func draw(in c: GraphicsContext) {
        let ink = dark ? Color.white : .black
        let t = still ? 0 : now, breath = breath

        let x = self[.x], y = self[.y], size = self[.size]
        let since = (now - burst) / 0.75, bursts = !still && since > 0 && since < 1
        if bursts { drawBurst(in: c, since, x, y, size, ink) }
        drawPasswordBox(in: c, t)
        drawCords(in: c, x, y, t, ink)

        var pillow = pillow
        if bursts {
            pillow.starScale = 1 + 0.22 * sin(since * .pi)
            pillow.starTurn += since * 72
        }
        pillow.draw(in: c)
        drawLaptop(in: c)       // in front of the pillow, so Yawn looks over its lid

        drawCards(in: c, ink)
        drawRows(in: c, t)

        let touch = (now - sent) / 0.7, pressed = touch > 0 && touch < 0.35 ? 1 - 0.25 * sin(touch / 0.35 * .pi) : 1
        Phone.draw(in: c, y: self[.phoneY], star: 60 * pressed * (1 + 0.05 * self[.phonePulse] * sin(t * 3.2)), turn: breath * 3)
        BigPhone(y: self[.bigPhone], screen: bigScreen, old: oldScreen, arrived: self[.bigScreen], pressed: pressed, isOn: self[.phoneSwitch]).draw(in: c)
        drawLastPage(in: c, ink)
        drawProgress(in: c, ink)
        let wave = (now - sent) / 0.42
        if !still, wave > 0, wave < 1 {
            let star = mix(54, 34, wave), along = eased(wave)
            c.at(mix(sentFrom.x, x + 20, along), mix(sentFrom.y, y + 20, along) - 70 * sin(wave * .pi))
                .drawStar(size: star, turn: wave * 220, fill: Brand.pink, line: star * 1.3 / 6, onTop: true)
        }
    }

    private func drawLaptop(in c: GraphicsContext) {
        guard self[.laptop] < 770 else { return }
        Laptop(x: self[.laptopX], y: self[.laptop], open: self[.lid]).draw(in: c, code: link == nil && scene == .phone ? nil : code, codeScale: self[.code])
        if self[.shortcut] > 0.02 { AddSheet.draw(in: c.at(self[.laptopX], self[.laptop] - 143, scale: self[.shortcut])) }
    }

    private func drawBurst(in c: GraphicsContext, _ since: Double, _ x: Double, _ y: Double, _ size: Double, _ ink: Color) {
        let near = size * (0.3 + 0.2 * since), far = size * (0.3 + 0.3 * since.squareRoot())
        for i in 0..<12 {
            let a = Double(i * 30 + 15) * .pi / 180
            var ray = Path()
            ray.move(to: .init(x: x + cos(a) * near * 1.15, y: y + 15 + sin(a) * near))
            ray.addLine(to: .init(x: x + cos(a) * far * 1.15, y: y + 15 + sin(a) * far))
            c.line(ray, 13 * (1 - since), i.isMultiple(of: 2) ? Brand.pink : ink)
        }
    }

    private static let checkMark = Path(svg: "M-30 2L-8 24L34 -24")

    private func drawPasswordBox(in c: GraphicsContext, _ t: Double) {
        let x = self[.boxX], y = self[.boxY], width = self[.boxWidth], ok = self[.check]
        guard y <= 700 else { return }
        c.box(.init(x: x - width / 2, y: y - 48, width: width, height: 96), radius: 34, fill: ok > 0.5 ? Brand.pink : .white)
        let isAway = target(.shut) > 0 || self[.shut] > 0.1 || ok > 0.1
        if !isAway, still || t.truncatingRemainder(dividingBy: 1.1) <= 0.6 {
            c.fill(Path(roundedRect: .init(x: x - width / 2 + 36, y: y - 24, width: 10, height: 48), cornerRadius: 5), with: .color(.black))
        }
        let check = clamp(ok * 1.4 - 0.4, 0, 1.2)
        if check > 0 { c.at(x, y, scale: check).line(Self.checkMark, 19) }
    }

    /// The agents on the screen, each with its place once everything stands still. They stay as they were while they leave.
    private var onCards: [(agent: AgentKind, place: CGPoint, now: CGPoint, cord: Double)] {
        let kinds = Self.kinds(agents), cards = Cards(kinds.count)
        return zip(kinds, cards.places).compactMap { agent, place in
            let (now, cord) = card(agent)
            return now.y > -120 && now.y < 620 ? (agent, place, now, cord) : nil
        }
    }

    private func drawCords(in c: GraphicsContext, _ x: Double, _ y: Double, _ t: Double, _ ink: Color) {
        guard case .agents(let all) = agents else { return }
        let cards = Cards(all.count), c = c.at(0, 0, scale: cards.cord), size = self[.size], half = self[.cardWidth] / 2
        for (i, card) in onCards.enumerated() {
            let on = card.cord, a = card.now
            /// From the card to the loose end and to the plugged one, with the curve's handles.
            let ends: (from: CGPoint, loose: CGPoint, plugged: CGPoint), bends: (loose: (CGVector, CGVector), plugged: (CGVector, CGVector))
            let side: Double = abs(card.place.x - cards.x) < 9 ? 0 : card.place.x < cards.x ? 1 : -1
            if all.count > 3 {
                // Yawn is in the middle, and every cord goes its own way.
                let down: Double = card.place.y > cards.y ? -1 : 1
                ends = (.init(x: a.x, y: a.y + down * 20),
                        side == 0 ? .init(x: a.x, y: a.y - 76) : .init(x: a.x + side * 12, y: a.y + down * (all.count == 4 ? 92 : 84)),
                        .init(x: side == 0 ? a.x : x - side * 40, y: y - down * 6))
                bends = side == 0 ? ((.init(dx: 0, dy: -30), .init(dx: 0, dy: 30)), (.init(dx: 0, dy: -30), .init(dx: 0, dy: 30)))
                    : ((.init(dx: 0, dy: down * 30), .init(dx: -side * 6, dy: -down * 20)), (.init(dx: 0, dy: down * 90), .init(dx: -side * 60, dy: 0)))
            } else {
                let from = CGPoint(x: a.x, y: a.y - half + 6), lean: Double = side < 0 ? 1 : -1
                ends = (from, .init(x: a.x + lean * 10, y: a.y - half - (all.count == 3 ? 50 : 34)), .init(x: x + (a.x - x) * 0.5, y: y + size * 0.14))
                let up = from.y - ends.loose.y, far = from.y - ends.plugged.y
                bends = ((.init(dx: 0, dy: -up * 0.5), .init(dx: -lean * 14, dy: up * 0.4)), (.init(dx: 0, dy: -far * 0.45), .init(dx: 0, dy: far * 0.45)))
            }
            func scaled(_ v: CGVector, _ w: CGVector) -> CGVector { .init(dx: mix(v.dx, w.dx, on) / cards.cord, dy: mix(v.dy, w.dy, on) / cards.cord) }
            Cord(from: .init(x: ends.from.x / cards.cord, y: ends.from.y / cards.cord),
                 to: .init(x: mix(ends.loose.x, ends.plugged.x, on) / cards.cord, y: mix(ends.loose.y, ends.plugged.y, on) / cards.cord),
                 bend: (scaled(bends.loose.0, bends.plugged.0), scaled(bends.loose.1, bends.plugged.1)))
                .draw(in: c, ink: ink, beads: on > 0.9 && !still ? t + 0.4 * Double(i) : nil)
        }
    }

    private func drawCards(in c: GraphicsContext, _ ink: Color) {
        let cards = Cards(Self.kinds(agents).count), missing = agents == .noAgents || agents == .notConnected
        for card in onCards {
            let side: Double = abs(card.place.x - cards.x) < 9 ? 0 : card.place.x < cards.x ? -1 : 1
            AgentCard(agent: card.agent, x: card.now.x, y: card.now.y, tilt: side * (cards.places.count > 3 && card.place.y < cards.y ? -4 : 4),
                      width: self[.cardWidth] * (missing ? 1 + 0.08 * card.cord : 1), missing: missing ? Sky(dark ? .dark : .light) : nil).draw(in: c)
        }
    }

    /// The agents in the cloud, each with the box for its tick. White in both modes, because the signs are made for that.
    private func drawRows(in c: GraphicsContext, _ t: Double) {
        let list = AgentRows(wakers.count), half = AgentRows.width / 2
        for (i, agent) in wakers.enumerated() {
            let row = row(i)
            guard row.y < 560 else { continue }
            let c = c.at(AgentRows.middle, row.y, scale: 1 + 0.03 * row.size), edge = AgentRows.edge
            c.box(.init(x: edge - half, y: edge - list.height / 2, width: 2 * (half - edge), height: list.height - 2 * edge), radius: 22, fill: .white, edge: edge)
            let sign = AgentLogo.sign(agent.platform), size = 23 * textScale
            AgentLogo.draw(sign, in: c.at(-111, 0), size: sign == .duet ? 45.5 : sign == .grokBot ? 42 : 43)      // so they look equally large
            c.label(agent.platform.agent, size, y: NSFont.fat(size, 850).capHeight / 2, from: -73)
            // Alone it isn't something to tick, so the box only comes with what it says.
            let there = wakers.count > 1 ? 1 : max(row.dots, row.tick)
            guard there > 0.02 else { continue }
            let box = c.at(111.5, 0, scale: there)
            box.box(.init(x: -15, y: -15, width: 30, height: 30), radius: 9, fill: .white, edge: 5.5)
            // Black reaches below the edge, or a thin line would shine through between them.
            let tick = max(0, row.tick), filled = (row.isPink ? 30 : 33) * min(1, tick)
            if filled > 0.5 { box.fill(Path(roundedRect: .init(x: -filled / 2, y: -filled / 2, width: filled, height: filled), cornerRadius: 0.3 * filled, style: .circular), with: .color(row.isPink ? Brand.pink : .black)) }
            if tick > 0.02 { box.at(-0.6, 0.2, scale: 0.26 * tick).line(Self.checkMark, 19, row.isPink ? .black : .white) }
            for dot in 0..<3 where row.dots > 0.02 {
                let pulse = still ? 1 : 1 + 0.3 * sin(t * 6 - 0.9 * Double(dot))
                box.fill(.circle(Double(dot - 1) * 9, 0, 2.6 * pulse * row.dots), with: .color(.black))
            }
        }
    }

    /// The small pictures in front of the lines. They also shrink away when the page goes.
    private func drawLastPage(in c: GraphicsContext, _ ink: Color) {
        if case .ready(let phone, let starts) = scene { (phoneWakes, startsWork) = (phone, starts) }
        let rows = LastPage.rows(phoneWakes: phoneWakes, startsWork: startsWork)
        for (row, y) in zip(rows, LastPage.middles(rows, textScale)) {
            let grown = self[row == .mac ? .macLine : row == .phone ? .phoneLine : .lastLine]
            guard grown > 0.02 else { continue }
            let c = c.at(LastPage.middle, y, scale: grown)
            switch row {
            case .mac: LastPage.laptop(in: c, open: self[.smallLid])
            case .phone: if phoneWakes == true { LastPage.phone(in: c) } else { LastPage.noPhone(in: c, ink: ink) }
            case .menuBar: LastPage.menuBar(in: c)
            case .wakes: LastPage.closedLaptop(in: c)
            }
        }
    }

    /// Where the progress stars are.
    static func stars(_ steps: Int) -> CGRect { .init(x: 43, y: 443, width: 26 + 30 * Double(steps - 1), height: 26) }

    /// One star per step. A finished step throws its star down here.
    private func drawProgress(in c: GraphicsContext, _ ink: Color) {
        if let current = progress.current {
            for i in 0..<progress.steps {
                let isCurrent = i == current, done = progress.done.contains(i) && flying?.step != i
                let size = (isCurrent ? 22.0 : 18) * (done && isCurrent ? 1 + 0.6 * clamp(1 - (now - landed) / 0.3) : 1)
                c.at(56 + Double(i) * 30, 456).drawStar(size: size, fill: done ? Brand.pink : isCurrent ? ink : nil,
                                                        line: dark && done ? 0 : size * 0.95 / 6, ink: ink, onTop: true)
            }
        }
        guard let flying else { return }
        let u = clamp((now - flying.since) / 0.6), e = eased(u), size = mix(flying.size, 18, e)
        c.at(mix(flying.x, 56 + Double(flying.step) * 30, e), mix(flying.y, 456, e) - 130 * sin(u * .pi))
            .drawStar(size: size, turn: -300 * e, fill: Brand.pink, line: size * 1.3 / 6, onTop: true)
    }
}

// MARK: - What stands on it

/// Where the cards stand, and Yawn with them. Up to three are in a row below it. With more, it is in the middle.
struct Cards {
    let places: [CGPoint]
    let width: Double
    /// How thick the cords are.
    let cord: Double
    let x: Double, y: Double, size: Double

    init(_ count: Int) {
        func at(_ places: (Double, Double)...) -> [CGPoint] { places.map { .init(x: $0.0, y: $0.1) } }
        switch count {
        case ...1: (places, width, cord, x, y, size) = (at((552, 384)), 142, 1, 552, 142, 268)
        case 2: (places, width, cord, x, y, size) = (at((462, 384), (648, 390)), 138, 1, 552, 142, 268)
        case 3: (places, width, cord, x, y, size) = (at((434, 380), (562, 400), (690, 380)), 104, 0.78, 562, 132, 246)
        case 4: (places, width, cord, x, y, size) = (at((438, 118), (438, 382), (686, 382), (686, 118)), 108, 0.72, 558, 252, 190)
        default: (places, width, cord, x, y, size) = (at((434, 104), (434, 332), (562, 414), (690, 332), (690, 104)), 102, 0.68, 558, 220, 176)
        }
    }
}

/// The list of agents in the cloud, and where Yawn lies on its first row. The fewer there are, the bigger it is.
struct AgentRows {
    static let middle = 558.0, width = 316.0, edge = 9.5
    /// The middles of the rows, from the top.
    let places: [Double]
    let height: Double
    let pillow: (x: Double, y: Double, size: Double)

    init(_ count: Int) {
        let n = Double(max(1, count)), size = count > 2 ? 206.0 : count == 2 ? 240 : 272, height = count > 2 ? 75.0 : 82, step = height + 11
        let top = 248 + (size * 0.755 - n * step + 11) / 2
        places = (0..<max(0, count)).map { top + height / 2 + step * Double($0) }
        self.height = height
        pillow = (Self.middle - 4, top + 0.5 - size * 0.3535, size)
    }
}

/// White in both modes, because most of the signs are black. The words beside it say the names.
struct AgentCard {
    var agent: AgentKind
    var x: Double, y: Double, tilt = 0.0, width: Double
    /// A dashed outline, for an agent that isn't installed.
    var missing: Sky?

    @MainActor func draw(in context: GraphicsContext) {
        let c = context.at(x, y, turn: tilt), edge = width > 120 ? 14.0 : 11.5
        func square(_ width: Double) -> CGRect { .init(x: -width / 2, y: -width / 2, width: width, height: width) }
        if let missing {
            let u = width / 138
            // In light mode the sign stands on the window itself. A white square would show between the dashes.
            c.fill(Path(roundedRect: square(width - 24 * u), cornerRadius: 26 * u), with: .color(missing.dark ? .white : missing.back))
            // Sixteen dashes around it, whatever its size.
            c.line(Path(roundedRect: square(width), cornerRadius: 36 * u, style: .circular), 7, missing.text, dash: [15.2 * u, 15.2 * u])
        } else {
            c.box(square(width), radius: width * 0.26, fill: .white, edge: edge)
        }
        AgentLogo.draw(agent, in: c, size: missing == nil ? (width - edge) * 0.76 : width * 0.62)
    }
}

/// Runs from an agent to the pillow. Beads run through it while it's plugged in.
struct Cord {
    var from: CGPoint, to: CGPoint
    /// How far the two handles of the curve are from its ends.
    var bend: (CGVector, CGVector)

    private static let prongs = Path(svg: "M14 -9H38M14 9H38")

    func draw(in context: GraphicsContext, ink: Color, beads: Double?) {
        let a = CGPoint(x: from.x + bend.0.dx, y: from.y + bend.0.dy), b = CGPoint(x: to.x + bend.1.dx, y: to.y + bend.1.dy)
        var path = Path()
        path.move(to: from)
        path.addCurve(to: to, control1: a, control2: b)
        context.line(path, 40)
        let plug = context.at(to.x, to.y, turn: atan2(to.y - b.y, to.x - b.x) * 180 / .pi, scale: 1.18)
        plug.box(.init(x: -14, y: -19, width: 30, height: 38), radius: 10, fill: .white, edge: 12)
        plug.line(Self.prongs, 10, ink)
        context.line(path, 16, .white)
        guard let beads else { return }
        for i in 0..<3 {
            let t = (beads * 0.6 + Double(i) / 3).truncatingRemainder(dividingBy: 1), u = 1 - t
            func at(_ k: KeyPath<CGPoint, CGFloat>) -> Double {
                u * u * u * from[keyPath: k] + 3 * u * u * t * a[keyPath: k] + 3 * u * t * t * b[keyPath: k] + t * t * t * to[keyPath: k]
            }
            context.fill(.circle(at(\.x), at(\.y), 5.5), with: .color(.black))
        }
    }
}

struct Phone {
    static let place = CGPoint(x: 694, y: 366)

    static func draw(in context: GraphicsContext, y: Double, star: Double, turn: Double) {
        guard y <= 680 else { return }
        let c = context.at(place.x, y, turn: 7)
        c.box(.init(x: -46, y: -88, width: 92, height: 176), radius: 24, fill: .white, edge: 13)
        c.fill(Path(roundedRect: .init(x: -15, y: -76, width: 30, height: 9), cornerRadius: 4.5), with: .color(.black))
        c.at(0, -12).drawStar(size: star, turn: turn, fill: Brand.pink, line: star / 4)
        c.label("Wake Mac", 15, y: 52)
    }
}

/// Wake Mac as Shortcuts shows it on the Mac, with the button to click. Around (0, 0) in the middle of the laptop's screen.
/// The window's dots and the pointer show that it's a picture, and not a button of Yawn.
enum AddSheet {
    private static let pointer = Path(svg: "M0 0L0 40L9.5 31.5L16 46L24 42.5L17.5 28.5L30 27.5Z")

    static func draw(in c: GraphicsContext) {
        for x in [-119.0, -102, -85] { c.fill(.circle(x, -99, 5), with: .color(.black)) }
        c.tile("Wake Mac", y: -40)
        c.pill("Add Shortcut", y: 56, width: 176, size: 19)
        let tip = c.at(73, 61)
        tip.line(pointer, 10)
        tip.fill(pointer, with: .color(.white))
    }
}

/// An iPhone as big as the window allows, with what to tap on it.
struct BigPhone {
    enum Screen: Equatable { case press, send, find, automation }
    var y: Double
    var screen: Screen, old: Screen
    /// 0 while the old screen is still there, 1 once the new one is.
    var arrived = 1.0
    /// How big the Wake Mac tile or the switch is, usually 1. It shrinks for a moment when a star leaves it.
    var pressed = 1.0
    /// The switch of the automation, from 0 to 1.
    var isOn = 1.0

    static let x = 632.0, turn = 3.0

    /// Where a star leaves this screen, as a place in the window.
    static func star(on screen: Screen) -> CGPoint {
        switch screen {
        case .press: .init(x: x + 5, y: 144)
        case .send: .init(x: x - 2, y: 286)
        case .find: .init(x: x - 5, y: 342)
        case .automation: .init(x: x + 51, y: 219)
        }
    }

    func draw(in context: GraphicsContext) {
        guard y < 720 else { return }
        let c = context.at(Self.x, y, turn: Self.turn, scale: 0.97)
        c.box(.init(x: -102, y: -190, width: 204, height: 380), radius: 40, fill: .white, edge: 13)
        if arrived < 0.995 {
            var inside = c
            inside.clip(to: Path(roundedRect: .init(x: -102, y: -190, width: 204, height: 380), cornerRadius: 40, style: .circular))
            show(old, in: inside.at(-210 * arrived, 0))
            show(screen, in: inside.at(210 * (1 - arrived), 0))
        } else { show(screen, in: c) }
        c.fill(Path(roundedRect: .init(x: -28, y: -176, width: 56, height: 15), cornerRadius: 7.5), with: .color(.black))
    }

    private func show(_ screen: Screen, in c: GraphicsContext) {
        switch screen {
        case .press:
            c.label("Shortcuts", 17, y: -128)
            c.tile("Wake Mac", y: -74, scale: pressed)
            c.badge(1, -62, -106)
            c.box(.init(x: -84, y: -14, width: 168, height: 148), radius: 24, fill: .white, edge: 5)
            c.faint(y: 16, width: 138)
            c.pill("Allow", y: 60, width: 138)
            c.faint(y: 104, width: 138)
            c.badge(2, -78, 40)
        case .send:
            c.box(.init(x: -84, y: -146, width: 168, height: 104), radius: 24, fill: .white, edge: 5)
            c.label("AirDrop", 17, y: -116)
            c.at(-39, 0).faint(y: -76, width: 62)
            c.at(34, 0).pill("Accept", y: -76, width: 84, size: 16)
            c.badge(1, 78, -96)
            c.box(.init(x: -84, y: -14, width: 168, height: 162), radius: 24, fill: .white, edge: 5)
            c.tile("Wake Mac", y: 38, scale: pressed)
            c.pill("Add Shortcut", y: 108, width: 138)
            c.badge(2, -78, 88)
        case .find:
            let back = c.at(-64, -116)
            back.box(.init(x: -17, y: -17, width: 34, height: 34), radius: 17, fill: Brand.pink, edge: 5)
            back.line(Path(svg: "M3.5 -7L-3.5 0L3.5 7"), 5, .black)
            c.at(18, 0).label("All Shortcuts", 15, y: -110)
            c.badge(1, -84, -138)
            c.box(.init(x: -84, y: -60, width: 168, height: 148), radius: 24, fill: .white, edge: 5)
            c.faint(y: -30, width: 138)
            c.pill("Automation", y: 14, width: 138)
            c.faint(y: 58, width: 138)
            c.badge(2, -78, -6)
        case .automation:
            c.label("Automation", 17, y: -128)
            c.box(.init(x: -88, y: -110, width: 176, height: 114), radius: 24, fill: .white, edge: 5)
            c.label("When any of 7", 12.5, y: -77, .black.opacity(0.6), from: -74)
            c.label("apps are opened", 12.5, y: -61, .black.opacity(0.6), from: -74)
            c.label("Wake Mac", 17, y: -25, from: -74)
            let knob = c.at(51, -31, scale: 1.2 * pressed), x = -10 + 20 * isOn
            knob.box(.init(x: -22, y: -12, width: 44, height: 24), radius: 12, fill: isOn > 0.5 ? Brand.pink : .white, edge: 5)
            knob.fill(.circle(x, 0, 12), with: .color(.black))
            knob.fill(.circle(x, 0, 8), with: .color(.white))
            // Other automations that the user may have.
            for y in [52.0, 130] {
                let c = c.at(0, y)
                c.fill(Path(roundedRect: .init(x: -84, y: -34, width: 168, height: 68), cornerRadius: 22), with: .color(.black.opacity(0.06)))
                c.fill(Path(roundedRect: .init(x: -68, y: -17, width: 74, height: 10), cornerRadius: 5), with: .color(.black.opacity(0.13)))
                c.fill(Path(roundedRect: .init(x: -68, y: 6, width: 50, height: 10), cornerRadius: 5), with: .color(.black.opacity(0.13)))
                c.fill(Path(roundedRect: .init(x: 29, y: -11, width: 42, height: 22), cornerRadius: 11), with: .color(.black.opacity(0.13)))
                c.fill(.circle(40, 0, 8), with: .color(.white))
            }
        }
    }
}

private extension GraphicsContext {
    /// A shortcut.
    func tile(_ name: String, y: Double, scale: Double = 1) {
        let c = at(0, y, scale: scale)
        c.box(.init(x: -56, y: -34, width: 112, height: 68), radius: 18, fill: Brand.pink, edge: 5)
        c.at(0, -9).drawStar(size: 32, fill: .white, line: 7)
        c.label(name, 14, y: 25)
    }

    /// A button to press.
    func pill(_ words: String, y: Double, width: Double, size: Double = 17) {
        box(.init(x: -width / 2, y: y - 17, width: width, height: 34), radius: 17, fill: Brand.pink, edge: 5)
        label(words, size, y: y + 6)
    }

    /// Something else, that isn't to be pressed.
    func faint(y: Double, width: Double) {
        fill(Path(roundedRect: .init(x: -width / 2, y: y - 17, width: width, height: 34), cornerRadius: 14), with: .color(.black.opacity(0.12)))
    }

    /// Shows which tap comes first and which second.
    func badge(_ number: Int, _ x: Double, _ y: Double) {
        let c = at(x, y)
        c.fill(.circle(0, 0, 17), with: .color(.white))
        c.fill(.circle(0, 0, 14), with: .color(.black))
        c.label("\(number)", 17, y: 6, .white)
    }
}

extension GraphicsContext {
    /// Standing on `y`, centred on x 0 or beginning at `left`.
    func label(_ text: String, _ size: Double, y: Double, _ color: Color = .black, from left: Double? = nil) {
        let text = resolve(Text(verbatim: text).font(.fat(size, 850)).tracking(NSFont.fatTracking(size)).foregroundStyle(color))
        let size = text.measure(in: .init(width: 1000, height: 100))
        draw(text, at: .init(x: left ?? 0, y: y - text.firstBaseline(in: size)), anchor: left == nil ? .top : .topLeading)
    }
}
