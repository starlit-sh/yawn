import SwiftUI
import YawnCore

/// The pillow in Settings, below the places. It holds up something that belongs to the open place, shows what was just
/// changed, watches the pointer, and is asleep while the switch for keeping the Mac awake is off. At the question before
/// Yawn is removed it has the whole side to itself and drops a tear now and then. It cries during the removal and after it.
struct SettingsScene: View {
    let stage: SettingsStage
    let mood: SettingsStage.Mood
    let settings: YawnSettings
    let holds: SettingsStage.Prop?
    /// Where the places above it end.
    let below: Double
    /// The pillow is in the picture of the steps for the iPhone.
    var isAway = false

    @Environment(\.moving) private var moving
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme
    @Environment(\.textScale) private var u

    @State private var pointer = Pointer()

    private struct Moment: Hashable { var mood: SettingsStage.Mood, prop: SettingsStage.Prop? }

    var body: some View {
        Group {
            if still {
                Canvas { [mood, prop = stage.prop, dark = scheme == .dark, u, below] context, size in
                    let stage = SettingsStage()
                    stage.still = true
                    stage.dark = dark
                    (stage.u, stage.below) = (u, below)
                    stage.mood = mood
                    if let prop { stage.show(prop) }
                    stage.draw(in: context, size)
                }
                .id(Moment(mood: mood, prop: stage.prop))
                .transition(.opacity)
                .opacity(isAway ? 0 : 1)
            } else {
                TimelineView(.animation(minimumInterval: mood != .awake && mood != .off ? 1 / 60 : stage.isLively ? nil : stage.isPeeking ? 1 / 60 : 1 / 30, paused: !moving || isAway && !stage.isLively)) { time in
                    let _ = stage.advance(to: time.date, mouse: pointer.place)
                    // Without the time in here, SwiftUI sees nothing new and doesn't draw again.
                    Canvas { [now = time.date, isAway] context, size in _ = now; stage.draw(in: context, size, isAway: isAway) }
                }
                .overlay { GeometryReader { space in Color.clear.onChange(of: space.size, initial: true) { stage.room = space.size } } }
                .tracked(by: pointer)
            }
        }
        .animation(still ? .easeOut(duration: 0.2) : nil, value: Moment(mood: mood, prop: stage.prop))
        .accessibilityHidden(true)
        .onAppear {
            stage.still = still
            stage.dark = scheme == .dark
            (stage.u, stage.below) = (u, below)
            (stage.holds, stage.isAway) = (holds, isAway)
            stage.mood = .off
            stage.settle()
            stage.mood = mood       // it wakes up as the window opens
        }
        .onChange(of: still) { stage.still = still; stage.settle() }
        .onChange(of: [u, below]) { (stage.u, stage.below) = (u, below) }
        .onChange(of: scheme) { stage.dark = scheme == .dark }
        .onChange(of: mood) { stage.mood = mood }
        .onChange(of: holds) { stage.holds = holds }
        .onChange(of: isAway) { stage.isAway = isAway }
        .onChange(of: settings) { old, new in stage.changed(from: old, to: new) }
        .task(id: stage.shows) {
            try? await Task.sleep(for: .seconds(2.6))
            if !Task.isCancelled { stage.show(nil) }
        }
    }
}

@MainActor @Observable final class SettingsStage {
    /// `off`: agents don't keep the Mac awake, because the user doesn't want that. `sad`: the question before
    /// Yawn is removed. `asking`: macOS asks for the password for that, or will in a moment. `crying`: Yawn
    /// is being removed or is gone.
    enum Mood { case awake, off, sad, crying, asking }
    /// What it holds up.
    enum Prop: Hashable {
        /// From 0 to 1.
        case battery(Double), clock(Double)
        case heat(drops: Int)
        case phone
        /// A cloud with the agents that look out of it, one after another.
        case cloud([WakePlatform])
    }

    private enum Part: Int, CaseIterable {
        case y, tilt, left, right, squash, sunk, lookX, lookY, shut, away, cry, sobs, star, starTurn, alone
        case battery, level, clock, pie, drop1, drop2, drop3, phone, cloud, peek
    }

    /// How high the window is with the usual text size.
    static let height = 498.0

    private(set) var isLively = true
    /// Only an agent's face and the pillow's eyes move. That needs fewer pictures than everything else.
    private(set) var isPeeking = false
    private(set) var prop: Prop?
    /// Counts every time something is shown, so it stays until a while after the last change.
    private(set) var shows = 0
    /// What belongs to the open place.
    @ObservationIgnored var holds: Prop? {
        didSet {
            guard holds != oldValue else { return }
            shown = nil
            update()
        }
    }
    /// The pillow is somewhere else, so nobody holds anything.
    @ObservationIgnored var isAway = false {
        didSet {
            guard isAway != oldValue else { return }
            shown = nil
            update()
        }
    }
    /// What was just changed. It comes before what the pillow holds.
    @ObservationIgnored private var shown: Prop?
    @ObservationIgnored var still = false
    @ObservationIgnored var dark = false
    @ObservationIgnored var mood = Mood.awake { didSet { if mood != oldValue { moodChanged(from: oldValue) } } }
    /// How big the drawing is, and where the mouse is from its top left corner. It can be outside.
    @ObservationIgnored var room = CGSize.zero
    /// The text size, and where the places above the pillow end.
    @ObservationIgnored var u = 1.0
    @ObservationIgnored var below = 296.0
    @ObservationIgnored var pointer: CGPoint? { didSet { if pointer != oldValue { aim() } } }

    @ObservationIgnored private var clock = Later()
    @ObservationIgnored private var last: Date?
    /// How far the breathing is. It adds up, so the pillow doesn't jump when it falls asleep and breathes more slowly.
    @ObservationIgnored private var breathing = 0.0
    @ObservationIgnored private var blink = Blink(every: 4.3, from: 1)
    @ObservationIgnored private var tears = Tears()
    @ObservationIgnored private var peeks = Peeks()
    @ObservationIgnored private var springs = Part.allCases.map { part in
        switch part {
        case .left, .right: Spring(0, 320, 24)
        case .squash: Spring(0, 260, 13)
        case .lookX, .lookY: Spring(0, 120, 18)
        case .drop1, .drop2, .drop3, .pie, .level: Spring(0, 190, 15)
        case .star: Spring(1, 190, 15)
        case .starTurn: Spring(0, 90, 12)
        case .peek: Spring(0, 240, 23)
        default: Spring(0)
        }
    }

    private subscript(_ part: Part) -> Double { springs[part.rawValue].x }
    private func go(_ part: Part, _ target: Double, speed: Double = 0) {
        guard springs[part.rawValue].target != target || speed != 0 else { return }
        springs[part.rawValue].target = target
        springs[part.rawValue].speed += speed
        if still { springs[part.rawValue].settle() }
        if !isLively, !isGentle(part) { isLively = true }
    }
    private func isGentle(_ part: Part) -> Bool {
        if case .cloud = prop { part == .peek || part == .lookX || part == .lookY } else { false }
    }
    init() { pose(); settle() }

    func settle() { for i in springs.indices { springs[i].settle() } }

    /// How far it has turned away, from 0 to 1.
    var looksAway: Double { min(self[.shut], self[.away]) }
    /// The agent that looks out of the cloud right now.
    var peeking: WakePlatform? { peeks.isUp ? peeks.agent : nil }
    var isInTheAir: Bool { tears.isInTheAir }
    var isDry: Bool { tears.isDry }
    var isStreaming: Bool { tears.isStreaming }
    var streamWidth: Double { tears.strength }

    // MARK: - What happens

    func changed(from old: YawnSettings, to new: YawnSettings) {
        guard mood == .awake || mood == .off else { return }
        if new.batteryFloor != old.batteryFloor { show(.battery(Double(new.batteryFloor) / 100)) }
        if new.heatLimit != old.heatLimit { show(.heat(drops: new.heatLimit == .critical ? 3 : 2)) }
        for wait in Wait.allCases where new[keyPath: wait.setting] != old[keyPath: wait.setting] { show(.clock(new[keyPath: wait.setting] / 60)) }
        if new.wakesFromPhone != old.wakesFromPhone { if new.wakesFromPhone { show(.phone) } else { show(nil); nudge() } }
        if new.popsUp != old.popsUp { if new.popsUp { wink() } else { nudge() } }
    }

    /// With nil it goes back to what it holds.
    func show(_ new: Prop?) {
        shown = new
        if new != nil { shows += 1 }
        update()
    }

    private func update() {
        let new = isCrying || isAway ? nil : shown ?? holds
        guard new != prop else { return }
        prop = new
        peeks.startAgain()
        pose()
        guard new != nil else { return }
        go(.squash, 0, speed: 2.4)
        go(.starTurn, springs[Part.starTurn.rawValue].target + 72)
    }

    /// One eye shut, like the icon when an agent needs you.
    private func wink() {
        guard mood == .awake, !still else { return nudge() }
        go(.left, 0)
        go(.tilt, -8)
        go(.star, 1.25)
        clock.after(1.1) { [weak self] in self?.pose() }
    }

    func nudge() { go(.squash, 0, speed: 2.8) }

    private func hop() {
        go(.y, springs[Part.y.rawValue].target, speed: -620)
        go(.squash, 0, speed: -3)
        clock.after(0.4) { [weak self] in self?.go(.squash, 0, speed: 4) }
    }

    private static let quick = [Part.shut, .away, .tilt, .cry, .sobs]

    private func moodChanged(from old: Mood) {
        clock.cancel()
        shown = nil
        prop = isCrying || isAway ? nil : holds
        peeks.startAgain()
        if still { tears = isCrying ? .still(mood == .sad ? .drip : isWaiting ? .hold : .pour) : Tears() }
        for part in Self.quick {
            // Turned away before macOS asks for the password.
            (springs[part.rawValue].stiffness, springs[part.rawValue].damping) = mood == .asking ? (700, 50) : (150, 17)
        }
        pose()
        guard !still else { return }
        if [.sad, .crying, .asking].contains(old), !isCrying { relax() } else if old == .off, !isCrying { hop() } else if !isCrying { nudge() }
    }

    private var isCrying: Bool { mood != .awake && mood != .off }
    private var isWaiting: Bool { mood == .asking }

    /// Not removed after all. A deep breath with its eyes shut, and then it's as before.
    private func relax() {
        go(.left, 0); go(.right, 0)
        go(.squash, -0.1)
        clock.after(0.38) { [weak self] in self?.go(.squash, 0.2) }
        clock.after(0.85) { [weak self] in
            guard let self else { return }
            go(.squash, 0)
            pose()
            if mood == .awake { hop() }
        }
    }

    /// Where everything belongs right now.
    private func pose() {
        let open = mood == .awake ? 1.0 : 0
        go(.left, open); go(.right, open)
        go(.tilt, mood == .awake ? -3 : isCrying && !isWaiting ? 0 : 4)
        go(.star, mood == .off ? 0.86 : 1); go(.sunk, mood == .off ? 0.05 : 0)
        go(.shut, isCrying ? 1 : 0); go(.away, isWaiting ? 1 : 0)
        go(.alone, isCrying ? 1 : 0)
        go(.cry, isCrying ? 1 : 0); go(.sobs, !isCrying ? 0 : mood == .sad || isWaiting ? 0.5 : 1)
        var battery = 0.0, face = 0.0, drops = 0, phone = 0.0, cloud = 0.0
        switch prop {
        case .battery(let level): battery = 1; go(.level, level)
        case .clock(let part): face = 1; go(.pie, part)
        case .heat(let count): drops = count
        case .phone: phone = 1
        case .cloud(let agents):
            cloud = 1
            if still { peeks.showFirst(of: agents) }
        case nil: break
        }
        go(.battery, battery); go(.y, -30 * battery - 22 * max(face, phone) + (drops > 0 ? 24 : 0) + 37 * cloud); go(.clock, face); go(.phone, phone)
        go(.cloud, cloud); go(.peek, peeks.isUp ? 1 : 0)
        for (i, part) in [Part.drop1, .drop2, .drop3].enumerated() { go(part, i < drops ? 1 : 0) }
        aim()
    }

    /// Turns the eyes to what the pillow shows, or else to the pointer.
    private func aim() {
        let to: CGPoint = switch prop {
        case .battery: .init(x: 0, y: 1)
        case .clock: .init(x: -0.9, y: 0.9)
        case .heat: .init(x: -0.8, y: -0.8)
        case .phone: .init(x: 1, y: 0.8)
        case .cloud: peeks.isUp ? .init(x: -1.4, y: -1.3) : .zero
        case nil:
            if let pointer, !isCrying {
                .init(x: clamp((pointer.x - middle(of: room).x) / 180, -1, 1), y: clamp((pointer.y - middle(of: room).y) / 180, -1, 1))
            } else { .zero }
        }
        go(.lookX, to.x); go(.lookY, to.y)
    }

    // MARK: - Time

    func advance(to date: Date, mouse: CGPoint? = nil) {
        pointer = mouse
        if let last { advance(by: min(0.05, max(0, date.timeIntervalSince(last)))) }
        last = date
    }

    func advance(by time: Double) {
        guard !still else { return }
        let open = blink.step(time, isAwake: mood == .awake)
        for eye in [Part.left, .right] { springs[eye.rawValue].x *= open }
        breathing += time * (mood == .awake ? 1.7 : 1.1)
        if case .cloud(let agents) = prop, peeks.step(time, agents) {
            go(.peek, peeks.isUp ? 1 : 0)
            aim()
        }
        inSteps(time) { step in
            let due = clock.pass(step)
            for i in springs.indices { springs[i].step(step) }
            due.forEach { $0() }
            if isCrying || !tears.isDry { tears.step(step, isWaiting ? .hold : mood == .sad ? .drip : isCrying ? .pour : .stop, from: pillow) }
        }
        // The last bit of a face's way is slow enough for fewer pictures.
        let moving = Part.allCases.filter { !springs[$0.rawValue].isDone(within: isGentle($0) ? 0.03 : max(0.004, abs(springs[$0.rawValue].target) * 0.001)) }
        let calm = clock.isEmpty && !isCrying && tears.isDry && moving.allSatisfy(isGentle), peeking = calm && !moving.isEmpty
        if calm == isLively { Task { if self.isLively == calm { self.isLively = !calm } } }     // not while SwiftUI is drawing
        if peeking != isPeeking { Task { if self.isPeeking != peeking { self.isPeeking = peeking } } }
    }

    // MARK: - Drawing

    /// The pillow grows with the text, as far as there is room between the places and the bottom of the window.
    private static func growth(_ u: Double, height: Double, below: Double) -> Double { max(0.1, min(u, (height - below) / 202)) }
    private func growth(in size: CGSize) -> Double { Self.growth(u, height: size.height, below: below) }
    /// On a very small screen with large text there is only room for a tiny pillow.
    static func hasRoomForCloud(_ u: Double, height: Double, below: Double) -> Bool { growth(u, height: height, below: below) > 0.6 }
    /// Below the places, or in the middle once it is alone.
    /// The pillow as it is now, from the top left corner of the window.
    var pillowInWindow: Pillow { inWindow(pillow) }
    /// The same once it stands still and holds nothing.
    var home: Pillow {
        func target(_ part: Part) -> Double { springs[part.rawValue].target }
        return inWindow(Pillow(x: 2, y: 0, size: 318, tilt: target(.tilt), left: target(.left), right: target(.right), squash: target(.sunk)))
    }
    private func inWindow(_ pillow: Pillow) -> Pillow {
        let middle = middle(of: room), scale = 0.634 * growth(in: room)
        var new = pillow
        (new.x, new.y, new.size) = (middle.x + scale * pillow.x, middle.y + scale * pillow.y, scale * pillow.size)
        return new
    }

    /// It is back from the steps for the iPhone, and looks where it did on its way.
    func land(_ pillow: Pillow) {
        for (part, value) in [(Part.left, pillow.left), (.right, pillow.right), (.lookX, pillow.look.x), (.lookY, pillow.look.y)] { springs[part.rawValue].x = value }
        breathing = 0
        isLively = true
    }
    /// It comes up from below.
    func rise() {
        springs[Part.y.rawValue].x = 420
        isLively = true
    }

    private func middle(of size: CGSize) -> CGPoint { .init(x: size.width / 2, y: mix(size.height - 116 * growth(in: size), size.height / 2, self[.alone])) }

    func draw(in context: GraphicsContext, _ size: CGSize, isAway: Bool = false) {
        let middle = middle(of: size), scale = mix(0.634 * growth(in: size), 0.76 * size.height / Self.height, self[.alone])
        let c = context.at(middle.x, middle.y, scale: scale), pillow = pillow, breath = breath
        drawBattery(in: c.at(-4, 122 + 300 * (1 - self[.battery])))
        if !isAway { pillow.draw(in: c) { tears.draw(in: c, from: pillow) } }

        for (part, x, y, scale) in [(Part.drop1, -112.0, -80.0, 2.0), (.drop2, -66, -114, 1.6), (.drop3, -146, -30, 1.4)] where self[part] > 0.02 {
            Drop.draw(in: c.at(x, y + breath * 2, turn: -14, scale: scale * self[part]))
        }
        drawClock(in: c.at(-100, 108, scale: max(0, self[.clock])))
        if self[.cloud] > 0.02 {
            let c = c.at(-108 - 260 * (1 - self[.cloud]), -20 + breath * 2)
            if let agent = peeks.agent, self[.peek] > 0.02 { AgentLogo.drawFace(agent, in: c.at(Peeks.place.x, mix(8, Peeks.place.y, self[.peek])), size: Peeks.size, isDark: dark) }
            c.line(Peeks.cloud, 26)
            c.fill(Peeks.cloud, with: .color(.white))
        }
        if self[.phone] > 0.02 { Phone.draw(in: c.at(112 - Phone.place.x, 126 - 366), y: 366 + 300 * (1 - self[.phone]), star: 34, turn: breath * 10) }
    }

    private var breath: Double { still ? 0 : sin(breathing) }

    /// As it is right now.
    var pillow: Pillow {
        let sobs = self[.sobs], breath = breath * (1 - sobs), blink = still ? 1 : blink.open
        var pillow = Pillow(x: 2 - 14 * self[.phone] + 46 * self[.cloud], y: self[.y] - breath * 1.5, size: 318)
        pillow.tilt = self[.tilt] + 0.7 * sin(Double.pi * tears.time / 3.4) * sobs
        pillow.left = self[.left] * blink
        pillow.right = self[.right] * blink
        pillow.squash = self[.squash] * 0.5 - breath * 0.012 + self[.sunk] - 0.022 * Tears.sob(at: tears.time) * sobs
        pillow.starScale = self[.star]
        pillow.starTurn = self[.starTurn] + breath * 4 + 3 * Tears.sob(at: tears.time - 0.5) * sobs
        pillow.look = .init(x: self[.lookX], y: self[.lookY])
        pillow.shut = self[.shut]
        pillow.away = self[.away]
        pillow.cry = self[.cry]
        return pillow
    }

    private func drawBattery(in c: GraphicsContext) {
        guard self[.battery] > 0.02 else { return }
        c.fill(Path(roundedRect: .init(x: 134, y: -17, width: 16, height: 34), cornerRadius: 6), with: .color(dark ? .white : .black))
        c.box(.init(x: -122, y: -36, width: 240, height: 72), radius: 22, fill: .white)
        let width = 224 * clamp(self[.level])
        guard width > 1 else { return }
        var inside = c
        inside.clip(to: Path(roundedRect: .init(x: -114, y: -28, width: 224, height: 56), cornerRadius: 15))
        inside.fill(Path(.init(x: -114, y: -28, width: width, height: 56)), with: .color(Brand.pink))
        inside.fill(Path(.init(x: -114 + width, y: -28, width: 8, height: 56)), with: .color(.black))
    }

    private func drawClock(in c: GraphicsContext) {
        guard self[.clock] > 0.02 else { return }
        c.fill(.circle(0, 0, 62), with: .color(.black))
        c.fill(.circle(0, 0, 48), with: .color(.white))
        let end = Angle.degrees(360 * clamp(self[.pie]) - 90), tip = CGPoint(x: 40 * cos(end.radians), y: 40 * sin(end.radians))
        var pie = Path()
        pie.move(to: .zero)
        pie.addArc(center: .zero, radius: 48, startAngle: .degrees(-90), endAngle: end, clockwise: false)
        c.fill(pie, with: .color(Brand.pink))
        for hand in [CGPoint(x: 0, y: -34), CGPoint(x: tip.x * 0.8, y: tip.y * 0.8)] {
            c.line(Path { $0.move(to: .zero); $0.addLine(to: hand) }, 9)
        }
    }
}

/// The agents that look out of the cloud, one after another. None of them is there for most of the time.
private struct Peeks {
    /// The one that is there or was the last one, because it still goes down.
    private(set) var agent: WakePlatform?
    private(set) var isUp = false
    private var time = 0.0

    private static let every = 8.0, up = 1.2..<4.4

    mutating func startAgain() { (time, isUp) = (0, false) }
    /// For a picture that stands still.
    mutating func showFirst(of agents: [WakePlatform]) { (agent, isUp) = (agents.first, !agents.isEmpty) }

    /// Says whether one comes or goes.
    mutating func step(_ seconds: Double, _ agents: [WakePlatform]) -> Bool {
        guard !agents.isEmpty else { return false }
        time += seconds
        let now = Self.up.contains(time.truncatingRemainder(dividingBy: Self.every))
        guard now != isUp else { return false }
        isUp = now
        if now { agent = agents[Int(time / Self.every) % agents.count] }
        return true
    }

    /// Around (0, 0). The face comes up behind it, and this is its middle.
    static let size = 75.0, place = CGPoint(x: 2, y: -70)
    static let cloud = Path.circle(-42, 6, 30).union(.circle(2, -8, 36)).union(.circle(44, 9, 27))
        .union(Path(.init(x: -42, y: 6, width: 86, height: 30)))
}
