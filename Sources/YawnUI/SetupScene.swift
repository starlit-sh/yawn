import SwiftUI

/// What the setup window shows. `SetupView` puts the words on top.
enum SetupPicture: Hashable {
    case welcome, password
    /// macOS is asking for the password. Yawn looks away, and only breathes.
    case asking
    case allowed, wrongPassword, notAllowed
    /// Something else keeps the Mac awake, also with the lid closed.
    case noSleep
    /// Whether each agent is plugged in. Nil if this Mac doesn't have it. Codex is only plugged in once it's approved.
    case agents(claude: Bool?, codex: Bool?)
    case noAgents
    /// The laptop, with the code on it once there is a link.
    case phone, phoneDone
    /// What to click in Shortcuts on this Mac.
    case addShortcut
    /// What to tap on the iPhone.
    case press, send, find, automation, automated
    /// Wake Mac on the iPhone belongs to another Mac, or to an earlier setup of this one.
    case phoneTaken
    /// Yawn may keep the Mac awake, but no agent is connected.
    case notConnected
    /// The last page. `phone` is whether the iPhone can wake the Mac, or nil if this Yawn has no iPhone step.
    case ready(phone: Bool?)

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
    /// For pictures: everything is in its place and nothing moves.
    var settled = false

    @Environment(\.moving) private var moving
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.textScale) private var textScale
    @State private var stage = Stage()
    @State private var pointer = Pointer()

    private struct Moment: Hashable { var picture: SetupPicture, step: Int?, done: Set<Int>, link: URL? }
    private var moment: Moment { .init(picture: picture, step: step, done: done, link: link) }
    private var still: Bool { reduceMotion || settled }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Sky(scheme).back
            if still {
                // A stage of its own for each picture, so the old and the new one can fade into each other.
                let stage = fill(Stage(), at: picture, atOnce: true)
                Canvas { context, _ in stage.draw(in: context) }.id(moment).transition(.opacity)
            } else {
                // Every frame while something is on its way, fewer when it only breathes, none when hidden.
                TimelineView(.animation(minimumInterval: stage.isLively ? nil : 1 / 30, paused: !moving)) { time in
                    let _ = stage.advance(to: time.date, mouse: pointer.place)
                    // Without the time in here, SwiftUI sees nothing new and doesn't draw again.
                    Canvas { [now = time.date] context, _ in _ = now; stage.draw(in: context) }
                }
                .tracked(by: pointer)
            }
            if picture == .phone, link != nil {
                Color.clear.frame(width: 190, height: 190).offset(x: 417, y: 198).allowsHitTesting(false)
                    .accessibilityElement().accessibilityLabel("QR code for Wake Mac").accessibilityAddTraits(.isImage)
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
            fill(stage, at: picture, atOnce: !picture.isReady)
            Stage.inWindow = stage
        }
        .onChange(of: scheme) { stage.dark = scheme == .dark }
        .onChange(of: peek) { stage.peek(peek) }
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
        case claudeX, claudeY, claudeCord, codexX, codexY, codexCord
        case phoneY, phonePulse, bigPhone, bigScreen, phoneSwitch
        case macLine, phoneLine, menuBarLine, smallLid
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
    /// The last page with agents. Their cards and cords stay as they were there while they leave.
    @ObservationIgnored private var agents = SetupPicture.noAgents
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
            case .claudeCord, .codexCord: Spring(0, 170, 18)
            case .macLine, .phoneLine, .menuBarLine: Spring(0, 230, 16)
            case .smallLid: Spring(0, 110, 12)
            default: Spring(0)
            }
        }
        springs = usual
        show(.welcome, atOnce: true)
    }

    private subscript(_ part: Part) -> Double { springs[part.rawValue].x }
    private func target(_ part: Part) -> Double { springs[part.rawValue].target }
    private func change(_ parts: Part..., with change: (inout Spring) -> Void) { parts.forEach { change(&springs[$0.rawValue]) } }

    // MARK: - Scenes

    private static let rest: [Part: Double] = [
        .laptop: 780, .laptopX: 512, .lid: 0.25, .bigPhone: 760, .bigScreen: 1, .code: 1, .boxX: 554, .boxY: 760, .boxWidth: 288, .claudeX: 452, .claudeY: 700,
        .codexX: 654, .codexY: 700, .phoneY: 720, .smallLid: 0.9,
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
        case .agents(let claude, let codex): agents(claude, codex)
        case .noAgents: agents(nil, nil)
        case .phone: [.x: 512, .y: 113, .size: 236, .tilt: 2, .laptop: 436, .lid: 1, .phoneY: 366, .phonePulse: 1]
        case .phoneDone: [.x: 512, .y: 105, .size: 236, .tilt: -3, .left: 1, .right: 1, .laptop: 436, .lid: 1, .code: 0, .phoneY: 366,
                            .lookX: 0.8, .lookY: 0.8]
        case .addShortcut: [.x: 546, .y: 113, .size: 236, .tilt: 2, .laptop: 436, .laptopX: 546, .lid: 1, .code: 0, .shortcut: 1]
        case .press, .send, .find: [.x: 440, .y: 376, .size: 190, .tilt: -4, .bigPhone: 246]
        case .automation: [.x: 440, .y: 376, .size: 190, .tilt: -4, .bigPhone: 246, .phoneSwitch: 1]
        case .automated: [.x: 440, .y: 368, .size: 190, .tilt: -2, .left: 1, .right: 1, .lookX: 1, .lookY: -0.4, .bigPhone: 246, .phoneSwitch: 1]
        case .phoneTaken: [.x: 506, .y: 268, .size: 300, .tilt: 2, .right: 1, .phoneY: 366, .lookX: 1, .lookY: 0.4]
        case .notConnected: agents(nil, nil).merging([.right: 0]) { $1 }
        case .ready: ready(LastPage.pillow(textScale))
        }
    }

    private static func ready(_ pillow: (x: Double, y: Double, size: Double)) -> [Part: Double] {
        [.x: pillow.x, .y: pillow.y, .size: pillow.size, .tilt: 2, .left: 1, .right: 1, .lookX: -0.9, .lookY: -0.8,
         .macLine: 1, .phoneLine: 1, .menuBarLine: 1, .smallLid: 0.55]
    }

    /// The one on the screen.
    static weak var inWindow: Stage?

    /// The pillow as it is now. It flies to the menu bar from there, still looking at the button that was pressed.
    var pillow: Pillow {
        Pillow(x: self[.x], y: self[.y], size: self[.size], tilt: self[.tilt], left: eyes.left, right: eyes.right,
               squash: self[.squash] - breath * 0.012, star: dark ? Brand.yellow : Brand.pink, starTurn: breath * 4,
               look: .init(x: self[.lookX] + self[.followX], y: self[.lookY] + self[.followY]), shut: self[.shut], away: self[.away])
    }

    /// The pillow as it is once `scene` has settled.
    static func pillow(in scene: SetupPicture, textScale: Double, dark: Bool) -> Pillow {
        let places = places(scene, textScale)
        func place(_ part: Part) -> Double { places[part] ?? 0 }
        return Pillow(x: place(.x), y: place(.y), size: place(.size), tilt: place(.tilt), left: place(.left), right: place(.right),
                      star: dark ? Brand.yellow : Brand.pink, look: .init(x: place(.lookX), y: place(.lookY)))
    }

    private static func agents(_ claude: Bool?, _ codex: Bool?) -> [Part: Double] {
        let cords: [Part: Double] = [.x: 552, .y: 142, .size: 268, .right: 1, .claudeCord: claude == true ? 1 : 0, .codexCord: codex == true ? 1 : 0]
        let more: [Part: Double] = switch (claude, codex) {
        case (nil, nil): [.y: 158, .tilt: 2, .claudeY: 380, .codexY: 392, .lookX: -0.3, .lookY: 1]
        case (true?, nil): [.tilt: 2, .left: 1, .claudeX: 552, .claudeY: 392, .lookY: 0.6]
        case (false?, nil): [.y: 128, .size: 260, .tilt: 2, .claudeX: 558, .claudeY: 394, .lookX: -0.9, .lookY: 0.9]
        case (nil, true?): [.tilt: -2, .left: 1, .codexX: 552, .codexY: 392, .lookY: 0.6]
        case (nil, false?): [.y: 128, .size: 260, .tilt: 2, .codexX: 546, .codexY: 394, .lookX: 0.9, .lookY: 0.9]
        case (true?, true?): [.tilt: -2, .left: 1, .claudeY: 386, .codexY: 396]
        case (_?, let on?): [.tilt: 2, .claudeY: 386, .codexY: 396, .lookX: on ? -1 : 1, .lookY: 0.6]
        }
        return cords.merging(more) { $1 }
    }

    private static func isAgents(_ scene: SetupPicture) -> Bool { if case .agents = scene { true } else { scene == .noAgents || scene == .notConnected } }

    func show(_ new: SetupPicture, atOnce: Bool = false) {
        let old = scene
        guard new != old || atOnce else { return }
        if let screen = new.bigPhone, screen != bigScreen {
            (oldScreen, bigScreen) = (bigScreen, screen)
            if self[.bigPhone] < 700 { change(.bigScreen) { $0.x = 0; $0.speed = 0 } }     // the new one pushes the old one out
        }
        scene = new
        if Self.isAgents(new) { agents = new }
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

        // The iPhone may start or stop working while the page is there. Then only its picture changes.
        if new.isReady { return old.isReady ? () : comeUp() }

        // These come up from below their own place instead of sliding across.
        let agentsArrive = Self.isAgents(new) && !Self.isAgents(old)
        if new == .phone { change(.code) { $0.x = 0; $0.speed = 0 } }     // it grows once the laptop is there, and leaves with it
        if new == .addShortcut { change(.shortcut) { $0.x = 0; $0.speed = 0 } }
        if agentsArrive { change(.claudeX, .codexX) { $0.settle() } }
        if self[.laptop] > 700 { change(.laptopX) { $0.settle() } }

        if old == .welcome { change(.left, .right) { $0.speed += 8 } }
        if abs(places[.x]! - self[.x]) + abs(places[.size]! - self[.size]) > 60, old != .asking {
            // It hops there.
            change(.y) { $0.speed = -760 }
            change(.squash) { $0.speed = -3.2 }
            clock.after(0.42) { [weak self] in self?.change(.squash) { $0.speed += 4.5 } }
        } else {
            change(.squash) { $0.speed = 2.6 }
        }
    }

    /// The pillow drops out of the window and comes up from below, much bigger. Then the lines come, and it looks at each one.
    private func comeUp() {
        guard case .ready(let phone) = scene else { return }
        let there = springs, isFirst = now == 0
        change(.x, .size, .tilt, .lookX, .lookY) { $0.target = $0.x }
        change(.y) { ($0.stiffness, $0.damping, $0.target, $0.speed) = (30, 0, 800, -350) }
        change(.macLine, .phoneLine, .menuBarLine) { ($0.x, $0.speed, $0.target) = (0, 0, 0) }
        change(.smallLid) { $0.target = 0.9; $0.settle() }
        if isFirst { change(.y) { ($0.x, $0.speed) = (800, 0) } }       // nobody has seen the old one

        clock.after(LastPage.drop) { [weak self] in
            guard let self else { return }
            for part in [Part.x, .size, .tilt, .lookX, .lookY] { springs[part.rawValue] = there[part.rawValue]; change(part) { $0.settle() } }
            change(.lookX, .lookY) { ($0.x, $0.target) = (0, 0) }
            change(.y) { ($0.stiffness, $0.damping, $0.x, $0.speed, $0.target) = (120, 18, 760, 0, there[Part.y.rawValue].target) }
            clock.after(0.27) { [weak self] in self?.change(.squash) { $0.speed += 3 } }
        }
        let rows = LastPage.rows(phone: phone != nil)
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
        case .menuBar: (Part.menuBarLine, -1.0, -0.3)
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

    /// How far it has turned away, from 0 to 1.
    var looksAway: Double { min(self[.shut], self[.away]) }

    /// How far the pillow and the password box still have to go, in points.
    var wayLeft: Double {
        [Part.x, .y, .size, .boxX, .boxY, .boxWidth].map { abs(self[$0] - target($0)) }.max() ?? 0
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
        let spark = dark ? Brand.yellow : Brand.pink, ink = dark ? Color.white : .black
        let t = still ? 0 : now, breath = breath

        let x = self[.x], y = self[.y], size = self[.size]
        let since = (now - burst) / 0.75, bursts = !still && since > 0 && since < 1
        if bursts { drawBurst(in: c, since, x, y, size, spark, ink) }
        drawPasswordBox(in: c, t)
        drawCords(in: c, x, y, t, ink)

        var pillow = pillow
        if bursts {
            pillow.starScale = 1 + 0.22 * sin(since * .pi)
            pillow.starTurn += since * 72
        }
        pillow.draw(in: c)
        // The laptop is drawn over the pillow, so Yawn looks over its lid.
        if self[.laptop] < 770 {
            Laptop(x: self[.laptopX], y: self[.laptop], open: self[.lid]).draw(in: c, code: link == nil && scene == .phone ? nil : code, codeScale: self[.code])
            if self[.shortcut] > 0.02 { AddSheet.draw(in: c.at(self[.laptopX], self[.laptop] - 143, scale: self[.shortcut])) }
        }

        drawCards(in: c, t, ink)

        let touch = (now - sent) / 0.7, pressed = touch > 0 && touch < 0.35 ? 1 - 0.25 * sin(touch / 0.35 * .pi) : 1
        Phone.draw(in: c, y: self[.phoneY], star: 60 * pressed * (1 + 0.05 * self[.phonePulse] * sin(t * 3.2)), turn: breath * 3)
        BigPhone(y: self[.bigPhone], screen: bigScreen, old: oldScreen, arrived: self[.bigScreen], pressed: pressed, isOn: self[.phoneSwitch]).draw(in: c)
        drawLastPage(in: c, ink)
        drawProgress(in: c, spark, ink)
        let wave = (now - sent) / 0.42
        if !still, wave > 0, wave < 1 {
            let star = mix(54, 34, wave), along = eased(wave)
            c.at(mix(sentFrom.x, x + 20, along), mix(sentFrom.y, y + 20, along) - 70 * sin(wave * .pi))
                .drawStar(size: star, turn: wave * 220, fill: spark, line: star * 1.3 / 6, onTop: true)
        }
    }

    private func cursor(_ t: Double, _ busy: Bool) -> Bool { !busy || still || sin(t * 7) >= -0.2 }

    private func drawBurst(in c: GraphicsContext, _ since: Double, _ x: Double, _ y: Double, _ size: Double, _ spark: Color, _ ink: Color) {
        let near = size * (0.3 + 0.2 * since), far = size * (0.3 + 0.3 * since.squareRoot())
        for i in 0..<12 {
            let a = Double(i * 30 + 15) * .pi / 180
            var ray = Path()
            ray.move(to: .init(x: x + cos(a) * near * 1.15, y: y + 15 + sin(a) * near))
            ray.addLine(to: .init(x: x + cos(a) * far * 1.15, y: y + 15 + sin(a) * far))
            c.line(ray, 13 * (1 - since), i.isMultiple(of: 2) ? spark : ink)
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

    private func drawCords(in c: GraphicsContext, _ x: Double, _ y: Double, _ t: Double, _ ink: Color) {
        var alone = false
        if agents == .noAgents || agents == .notConnected { return }
        if case .agents(let claude, let codex) = agents { alone = claude == nil || codex == nil }
        func cord(_ part: Part, card: CGPoint, loose: CGPoint, plugged: CGPoint, _ bend: (CGVector, CGVector), later: Double) {
            guard card.y < 600 else { return }
            let on = self[part]
            Cord(from: .init(x: card.x, y: card.y - 40), to: .init(x: mix(loose.x, plugged.x, on), y: mix(loose.y, plugged.y, on)), bend: bend)
                .draw(in: c, ink: ink, beads: on > 0.9 && !still ? t + later : nil)
        }
        let a = CGPoint(x: self[.claudeX], y: self[.claudeY]), b = CGPoint(x: self[.codexX], y: self[.codexY]), on = self[.codexCord]
        let claude = self[.claudeCord]
        cord(.claudeCord, card: a, loose: .init(x: a.x - (alone ? 70 : 46), y: a.y - (alone ? 100 : 150)), plugged: .init(x: x - (alone ? 0 : 46), y: y + 40),
             alone ? (.init(dx: mix(34, 70, claude), dy: mix(-74, -60, claude)), .init(dx: mix(34, 40, claude), dy: mix(-34, 70, claude)))
                 : (.init(dx: -14, dy: -90), .init(dx: -4, dy: 70)), later: 0)
        cord(.codexCord, card: b, loose: .init(x: b.x + (alone ? 70 : 46), y: b.y - (alone ? 100 : 116)),
             plugged: .init(x: x + (alone ? 0 : 48), y: y + 40),
             (.init(dx: mix(-34, alone ? 70 : 14, on), dy: mix(-74, alone ? -60 : -74, on)),
              .init(dx: mix(-34, alone ? 40 : 4, on), dy: mix(-34, 70, on))), later: 0.4)
    }

    private func drawCards(in c: GraphicsContext, _ t: Double, _ ink: Color) {
        let missing = agents == .noAgents || agents == .notConnected ? ink : nil
        AgentCard(name: "Claude Code", color: Brand.pink, x: self[.claudeX], y: self[.claudeY], tilt: -5, cursor: cursor(t, true),
                  missing: missing).draw(in: c)
        AgentCard(name: "Codex", color: .white, x: self[.codexX], y: self[.codexY], tilt: 5, cursor: cursor(t + 0.3, self[.codexCord] > 0.9),
                  missing: missing).draw(in: c)
    }

    /// The small pictures in front of the lines. They also shrink away when the page goes.
    private func drawLastPage(in c: GraphicsContext, _ ink: Color) {
        if case .ready(let phone) = scene { phoneWakes = phone }
        let rows = LastPage.rows(phone: phoneWakes != nil)
        for (row, y) in zip(rows, LastPage.middles(rows, textScale)) {
            let grown = self[row == .mac ? .macLine : row == .phone ? .phoneLine : .menuBarLine]
            guard grown > 0.02 else { continue }
            let c = c.at(LastPage.middle, y, scale: grown)
            switch row {
            case .mac: LastPage.laptop(in: c, open: self[.smallLid])
            case .phone: if phoneWakes == true { LastPage.phone(in: c) } else { LastPage.noPhone(in: c, ink: ink) }
            case .menuBar: LastPage.menuBar(in: c)
            }
        }
    }

    /// Where the progress stars are.
    static func stars(_ steps: Int) -> CGRect { .init(x: 43, y: 443, width: 26 + 30 * Double(steps - 1), height: 26) }

    /// One star per step. A finished step throws its star down here.
    private func drawProgress(in c: GraphicsContext, _ spark: Color, _ ink: Color) {
        if let current = progress.current {
            for i in 0..<progress.steps {
                let isCurrent = i == current, done = progress.done.contains(i) && flying?.step != i
                let size = (isCurrent ? 22.0 : 18) * (done && isCurrent ? 1 + 0.6 * clamp(1 - (now - landed) / 0.3) : 1)
                c.at(56 + Double(i) * 30, 456).drawStar(size: size, fill: done ? spark : isCurrent ? ink : nil,
                                                        line: dark && done ? 0 : size * 0.95 / 6, ink: ink, onTop: true)
            }
        }
        guard let flying else { return }
        let u = clamp((now - flying.since) / 0.6), e = eased(u), size = mix(flying.size, 18, e)
        c.at(mix(flying.x, 56 + Double(flying.step) * 30, e), mix(flying.y, 456, e) - 130 * sin(u * .pi))
            .drawStar(size: size, turn: -300 * e, fill: spark, line: size * 1.3 / 6, onTop: true)
    }
}

// MARK: - What stands on it

struct AgentCard {
    var name: String
    var color: Color
    var x: Double, y: Double, tilt = 0.0
    var cursor = true
    /// A dashed outline, for an agent that isn't installed.
    var missing: Color?

    func draw(in context: GraphicsContext) {
        guard y <= 600 else { return }
        let c = context.at(x, y, turn: tilt)
        if let missing {
            c.line(Path(roundedRect: .init(x: -86, y: -62, width: 172, height: 124), cornerRadius: 36, style: .circular), 8, missing, dash: [17, 17])
        } else {
            c.box(.init(x: -82, y: -58, width: 164, height: 116), radius: 32, fill: color)
            c.line(Self.arrow, 15)
            if cursor { c.line(Self.bar, 15) }
        }
        c.label(name, 18, y: missing == nil ? 43 : 7, missing ?? .black)
    }

    private static let arrow = Path(svg: "M-30 -34L-8 -14L-30 6"), bar = Path(svg: "M10 8H34")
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
enum AddSheet {
    static func draw(in c: GraphicsContext) {
        c.tile("Wake Mac", y: -48)
        c.pill("Add Shortcut", y: 56, width: 176, size: 19)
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
            c.pill("Always Allow", y: 60, width: 138)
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
