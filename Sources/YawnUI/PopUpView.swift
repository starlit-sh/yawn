import AppKit
import SwiftUI
import YawnCore

// What hangs under the icon: a pop-up, the menu, or only the pillow.

// MARK: - How it moves

/// Everything that moves, in points of a window whose top is the lower edge of the menu bar.
@MainActor @Observable final class PopUpStage {
    struct Choice: Equatable {
        var title: String
        var press: () -> Void
        static func == (a: Choice, b: Choice) -> Bool { a.title == b.title }
    }

    struct Ask: Equatable {
        var text: String, buttons: [Choice], width: Double
        /// It sweats, as in the menu.
        var isHot = false

        /// Wider than `width` only for apps with a long name, up to what fits in the window.
        init(text: String, buttons: [Choice], width: Double) {
            self.text = text; self.buttons = buttons
            let font = NSFont.systemFont(ofSize: 14, weight: .heavy)
            let row = buttons.map { ($0.title as NSString).size(withAttributes: [.font: font]).width + 38 }.reduce(-8, +)
            self.width = min(max(width, row + 144), 470)
        }

        /// Everyone who is waiting. There is room for two buttons, each for another app and if possible another agent.
        init(_ askers: [PopUp.Asker], open: @escaping (PopUp.Asker) -> Void) {
            var pids: Set<pid_t> = []
            let apps = askers.filter { asker in asker.app.map { pids.insert($0.pid).inserted } ?? false }
            let shown = [apps.first, apps.first { $0.agent != apps[0].agent } ?? apps.dropFirst().first].compactMap { $0 }
            let agents = askers.map(\.agent), isMixed = Set(agents).count > 1
            self.init(text: agents.waiting(for: "your answer"),
                      // In the order the words name them.
                      buttons: AgentKind.allCases.flatMap { agent in shown.filter { $0.agent == agent } }.map { asker in
                          .init(title: "Open \(asker.app?.name ?? "")") { open(asker) }
                      }, width: isMixed ? 416 : agents.first == .claude ? 330 : 318)      // the longer name would touch the pillow
        }

        /// It worked before, so "fully set up" would sound as if the user had forgotten something.
        init(lost agents: [AgentKind], connect: @escaping () -> Void) {
            self.init(text: "Yawn is no longer connected to \(agents.names())",
                      buttons: [.init(title: "Connect again", press: connect)], width: agents == [.codex] ? 318 : 416)
        }

        /// The menu's words. There is nothing to press.
        init(cutOff reason: SleepReason) {
            self.init(text: "\(MenuWords.early).\n\(reason == .heat ? MenuWords.tooHot : MenuWords.tooLow)", buttons: [], width: 400)
            isHot = reason == .heat
        }

        init(turnSleepOn: @escaping () -> Void, leaveIt: @escaping () -> Void) {
            self.init(text: MenuWords.sleepStaysOff,
                      buttons: [.init(title: MenuCard.sleepOn, press: turnSleepOn), .init(title: MenuCard.leaveIt, press: leaveIt)], width: 396)
        }
    }

    enum Content: Equatable { case ask(Ask), menu(MenuCard), shut, hello }

    /// The icon's place in the window, how close the pillow goes to the edge of the screen, and the window with room to swing.
    nonisolated static let home = 440.0, edge = 74.0
    static let size = CGSize(width: home + 140, height: 340)
    nonisolated static let height = 106.0, pillow = 122.0, onlyPillow = 124.0, seat = 8 + 122 * 0.346, reach = 62.0

    /// Slow springs that overshoot a little, because it is soft and heavy.
    struct Springs {
        var height = Spring(0, 150, 17), width = Spring(52, 130, 18), side = Spring(0, 150, 20)
        var drop = Spring(0, 135, 14.5), size = Spring(20, 130, 17), sag = Spring(0, 120, 9), squash = Spring(0, 210, 11)
        var left = Spring(1, 260, 24), shut = Spring(0, 320, 24), away = Spring(0, 150, 17)
        var words = Spring(0, 120, 17), icon = Spring(0, 240, 11)
        /// `right`: the right eye. `home`: where the pillow hangs. `seat` and `reach`: how far it is from the lower edge
        /// and from the right side. `battery`: how far the battery is up.
        var right = Spring(1, 260, 24), home = Spring(PopUpStage.home, 300, 27)
        var seat = Spring(PopUpStage.seat, 300, 27), reach = Spring(PopUpStage.reach, 300, 27), battery = Spring(0, 300, 27)

        static var all: [WritableKeyPath<Springs, Spring>] { [
            \.height, \.width, \.side, \.drop, \.size, \.sag, \.squash, \.left, \.shut, \.away, \.words, \.icon,
            \.right, \.home, \.seat, \.reach, \.battery,
        ] }
        mutating func pull(_ paths: [WritableKeyPath<Springs, Spring>], _ stiffness: Double, _ damping: Double) {
            for path in paths { self[keyPath: path].stiffness = stiffness; self[keyPath: path].damping = damping }
        }
    }

    private(set) var springs = Springs()
    private(set) var time = 0.0
    private(set) var content: Content?
    /// What the words say. It changes while they are out of sight.
    private(set) var ask: Ask?
    private(set) var card: MenuCard?
    /// The button the keyboard is on.
    private(set) var selected: Int?
    /// Where the eyes look, up to 1 to each side.
    private var look = CGPoint(x: -0.35, y: 0.15)
    private(set) var isOpen = false
    private(set) var isUnderPointer = false
    /// Not right after the words changed, or a click meant for the old ones would open the wrong app. In the menu, the second
    /// click of someone who clicks twice would hit the button that is there now.
    private(set) var takesPresses = true
    private(set) var opacity = 1.0

    /// Where the icon, both edges and the middle of the screen are, in this window.
    @ObservationIgnored var iconX = PopUpStage.home
    @ObservationIgnored var leftEdge = -10_000.0
    @ObservationIgnored var rightEdge = 10_000.0
    @ObservationIgnored var middle = -10_000.0
    @ObservationIgnored var isCalm = false
    /// The pop-up doesn't go away by itself, so it always shows how to close it.
    var staysOpen = false
    @ObservationIgnored var pointerMoved: (Bool) -> Void = { _ in }
    @ObservationIgnored var closePressed: () -> Void = {}
    @ObservationIgnored var gone: () -> Void = {}
    /// The keyboard went to this button.
    @ObservationIgnored var chose: (String) -> Void = { _ in }
    @ObservationIgnored private var later = Later()
    @ObservationIgnored private var blink = Blink(every: 4.1)

    func after(_ seconds: Double, _ job: @escaping () -> Void) { later.after(seconds, job) }

    /// It sweats. In a pop-up it comes down like that, long before the words are there.
    var isHot: Bool { if case .ask(let ask) = content { ask.isHot } else { card?.extra == .heat } }

    var isMenu: Bool { if isOpen, case .menu = content { true } else { false } }

    /// Works out where the icon and the edges of the screen are in this window. `icon` and `screen` are
    /// in the screen's own points.
    func hang(at icon: Double, on screen: CGRect, besideMiddle: Bool) {
        // macOS's password window is in the middle, up to 280 wide, and must not cover the face.
        let middleShift = besideMiddle ? screen.midX + 205 - icon : 0
        // With the icon far to the left there must be more room on its right.
        let leftShift = Self.home - 60 - (icon - screen.minX)
        iconX = Self.home - max(0, middleShift, leftShift)
        leftEdge = iconX + screen.minX - icon
        rightEdge = iconX + screen.maxX - icon
        middle = iconX + screen.midX - icon
    }

    /// Near an edge of the screen it doesn't hang right under its icon.
    private func home(for content: Content) -> Double {
        func inside(_ width: Double, _ reach: Double) -> Double {
            let gap = Self.edge - Self.reach
            return max(min(iconX, rightEdge - reach - gap), leftEdge + gap + width - reach)
        }
        return switch content {
        case .ask(let ask): inside(ask.width, Self.reach)
        case .hello: inside(Self.onlyPillow, Self.reach)
        case .menu(let card): inside(card.width, card.reach)
        case .shut: min(max(min(iconX, rightEdge - Self.edge), middle + 205), Self.size.width - Self.edge)
        }
    }

    /// What the pop-up and the menu do differently. `now` skips the way there.
    private func aim(at content: Content, now: Bool) {
        let paths: [WritableKeyPath<Springs, Spring>] = [\.home, \.seat, \.reach, \.battery, \.left, \.right]
        var goals = [home(for: content), Self.seat, Self.reach, 0, 0, 1]
        if case .menu(let card) = content { goals = [goals[0], card.seat, card.reach, card.extra == .battery ? 1 : 0, card.face.eyes.left, card.face.eyes.right] }
        for (path, goal) in zip(paths, goals) {
            springs[keyPath: path].target = goal
            if now, path != \.left || isMenu { springs[keyPath: path].settle() }    // the pop-up starts with a wink
        }
    }

    func show(_ new: Content) {
        let isFresh = content == nil, wasOpen = isOpen
        if wasOpen, new == content { return }
        later.cancel()
        if case .menu(let card) = new { return show(card, isFresh: isFresh) }
        card = nil
        if isFresh { springs = Springs(); opacity = isCalm ? 0 : 1 }
        else if !wasOpen { let old = springs; springs = Springs(); keepPlaces(of: old) }    // it was on its way back up
        content = new
        isOpen = true
        takesPresses = isFresh
        if !isFresh { after(0.8) { [self] in takesPresses = true } }
        var width = Self.onlyPillow, next: Ask?
        if case .ask(let ask) = new { width = ask.width; next = ask }
        springs.icon.speed = -3.4
        aim(at: new, now: isFresh)

        let out = { [self] in
            springs.height.target = Self.height
            springs.drop.target = 1
            springs.side.target = 1
            springs.size.target = Self.pillow
            springs.squash.speed = -2.2
            springs.icon.speed = 4.5
        }
        let words = { [self] in ask = next; springs.words.target = next == nil ? 0 : 1 }
        if isCalm {
            out(); words()
            springs.width.target = width
            settle()
        } else if isFresh || !wasOpen {
            // The icon winks, the pillow squeezes out of it and drops, and then there is room for the words.
            after(isFresh ? 0.3 : 0, out)
            after(!isFresh ? 0.12 : next == nil ? 0.3 : 0.42) { [self] in springs.width.target = width }
            after(isFresh ? 0.52 : 0.22) { [self] in springs.sag.speed = 230; springs.squash.speed += 3.4 }
            after(isFresh ? 0.62 : 0.32, words)
        } else {
            springs.pull([\.words], 420, 40)
            springs.words.target = 0
            after(0.12) { [self] in springs.width.target = width; springs.squash.speed += 2 }
            after(0.3) { [self] in springs.pull([\.words], 120, 17); words() }
        }
    }

    /// Faster than the pop-up, because someone is waiting for it. It still drops, stretches and swings.
    private func show(_ card: MenuCard, isFresh: Bool) {
        let isNews = isMenu, was = selected.flatMap { self.card?.choices[$0] }, hadTheSame = self.card?.choices == card.choices
        if isFresh { springs = Springs(); opacity = isCalm ? 0 : 1 }
        else if !isNews { let old = springs; springs = Springs(); keepPlaces(of: old) }
        content = .menu(card)
        self.card = card
        ask = nil
        isOpen = true
        selected = was.flatMap { card.choices.firstIndex(of: $0) }      // the same button, wherever it is now
        takesPresses = !isNews || takesPresses && hadTheSame
        if !takesPresses { after(0.5) { [self] in takesPresses = true } }
        aim(at: .menu(card), now: isFresh)
        springs.pull([\.height, \.width, \.side, \.size], 300, 27)
        springs.height.target = card.height
        springs.width.target = card.width
        springs.side.target = 1
        springs.size.target = card.pillow
        springs.drop.target = 1
        springs.words.target = 1
        if isCalm { return settle() }
        if isNews { springs.squash.speed += 2; return }
        setPointer(false)
        selected = nil
        springs.pull([\.drop], 250, 19)
        springs.pull([\.words], 260, 28)
        springs.words.x = 0
        springs.squash.speed = -2.6
        springs.icon.speed = 4.5
        after(0.13) { [self] in springs.sag.speed = 210; springs.squash.speed += 4 }
    }

    func select(_ step: Int) {
        guard let count = card?.choices.count, count > 0 else { return }
        let new = selected.map { ($0 + step + count) % count } ?? (step > 0 ? 0 : count - 1)
        selected = new
        if let card { chose(card.choices[new].title) }
    }

    func pressSelected() {
        guard let card, let selected, card.choices.indices.contains(selected) else { return }
        card.choices[selected].press()
    }

    func reset() {
        content = nil; ask = nil; card = nil; selected = nil; isOpen = false
        later.cancel()
        IconMotion.shared.set(left: 0, stretch: 0)
    }

    private func keepPlaces(of old: Springs) {
        for path in Springs.all {
            springs[keyPath: path].x = old[keyPath: path].x
            springs[keyPath: path].speed = old[keyPath: path].speed
        }
    }

    /// `atOnce` is for when macOS asks for the password in a moment. That takes less than `Motion.lookAway`.
    func hide(atOnce: Bool = false) {
        guard isOpen else { return }
        let wasMenu = isMenu
        isOpen = false
        later.cancel()
        setPointer(false)
        let end = { [self] in reset(); gone() }
        if isCalm { return after(0.22, end) }
        if wasMenu || atOnce {
            // Out of the way at once, straight up.
            springs.pull([\.words], 900, 60)
            springs.words.target = 0
            springs.pull([\.height, \.width, \.side, \.drop, \.size, \.seat], atOnce ? 900 : 420, atOnce ? 60 : 38)
            springs.height.target = 0
            springs.width.target = 90
            springs.side.target = 0
            springs.size.target = 20
            springs.drop.target = -0.7
            springs.seat.target = Self.seat
            after(atOnce ? 0.1 : 0.16) { [self] in springs.icon.speed = 6 }
            return after(atOnce ? 0.28 : 0.42, end)
        }
        // It crouches, then jumps back up into the icon.
        springs.pull([\.words], 420, 40)
        springs.words.target = 0
        springs.squash.target = 0.2
        after(0.07) { [self] in springs.width.target = 132 }
        after(0.2) { [self] in
            springs.pull([\.drop, \.size, \.side], 210, 24)
            springs.squash.target = 0
            springs.squash.speed = -4
            springs.drop.speed = -3
            springs.drop.target = -0.7
            springs.size.target = 20
            springs.side.target = 0
        }
        after(0.25) { [self] in
            springs.pull([\.height], 230, 29)
            springs.width.target = 52
            springs.height.target = 0
        }
        after(0.46) { [self] in
            springs.icon.speed = 6
            springs.height.target = -14     // or the last bit hangs there as a thin line before it vanishes
        }
        after(0.95, end)
    }

    /// Quick and without bouncing, so it has turned away when macOS opens its window. Then it only breathes.
    func lookAway() {
        later.cancel()
        setPointer(false)
        if !isOpen {
            if content == nil { springs = Springs(); opacity = isCalm ? 0 : 1 }
            springs.left = Spring(0, 260, 24)
            springs.shut = Spring(1, 320, 24)
            springs.away = Spring(1)
            springs.icon.speed = 0
            springs.squash.target = 0
            springs.pull([\.height, \.width, \.side, \.drop, \.size], 300, 31)
            springs.height.target = Self.height
            springs.side.target = 1
            springs.drop.target = 1
            springs.size.target = Self.pillow
            springs.sag.speed = 90
        } else {
            springs.pull([\.width, \.words, \.away, \.height, \.size, \.home, \.seat, \.reach, \.battery, \.drop, \.side], 420, 40)
            springs.height.target = Self.height
            springs.size.target = Self.pillow
            springs.drop.target = 1
            springs.side.target = 1
            springs.pull([\.shut], 900, 56)
            springs.shut.target = 1
            springs.away.target = 1
        }
        springs.words.target = 0
        springs.width.target = Self.onlyPillow
        let left = springs.left
        aim(at: .shut, now: content == nil)
        springs.left = left     // it doesn't wink when it looks back
        content = .shut
        isOpen = true
        if isCalm { settle() }
    }

    func lookBack(happy: Bool) {
        let usual = Springs()
        for path in Springs.all { springs.pull([path], usual[keyPath: path].stiffness, usual[keyPath: path].damping) }
        springs.shut.target = 0
        springs.away.target = 0
        springs.left.target = happy ? 1 : 0
        if happy {
            springs.squash.speed = -3.4
            after(0.3) { [self] in springs.sag.speed = 120 }
        }
        if isCalm { settle() }
    }

    func settle() {
        for path in Springs.all { springs[keyPath: path].settle() }
    }

    func tick(_ passed: Double, mouse: CGPoint? = nil) {
        later.pass(passed).forEach { $0() }
        guard content != nil else { return }
        time += passed
        if isCalm {
            // Only a fade of 0.2 s.
            let target = isOpen ? 1.0 : 0
            if opacity != target { opacity = isOpen ? min(1, opacity + passed / 0.2) : max(0, opacity - passed / 0.2) }
        } else {
            let open = blink.step(passed, isAwake: card?.face == .work)
            springs.left.x *= open
            springs.right.x *= open
            inSteps(passed) { part in for path in Springs.all { springs[keyPath: path].step(part) } }
            // Without an end they swing on by almost nothing, and on a screen without Retina that moves the words up and down by a pixel.
            for path in Springs.all where springs[keyPath: path].isDone(within: max(0.0005, abs(springs[keyPath: path].target) * 0.0001)) { springs[keyPath: path].settle() }
            follow(mouse, passed)
            IconMotion.shared.set(left: card == nil ? springs.left.x : 0, stretch: springs.icon.x * 0.09)
        }
        if let mouse, isOpen, case .ask = content {
            setPointer(shape.frame.insetBy(dx: isUnderPointer ? -12 : 0, dy: 0).contains(mouse))    // the x sticks out
        }
    }

    /// The eyes follow the pointer while the menu is open.
    private func follow(_ mouse: CGPoint?, _ passed: Double) {
        var goal = CGPoint(x: -0.35, y: 0.15)
        if isMenu, let mouse {
            let x = mouse.x - shape.x, y = mouse.y - (springs.height.x - springs.seat.x), far = max(90, hypot(x, y))
            goal = .init(x: x / far, y: y / far)
        }
        let part = 1 - exp(-passed * 12)
        look = .init(x: mix(look.x, goal.x, part), y: mix(look.y, goal.y, part))
    }

    func takesClick(at point: CGPoint) -> Bool {
        guard isOpen, content != .shut, content != .hello else { return false }
        return shape.frame.insetBy(dx: -12, dy: 0).contains(point)
    }

    private func setPointer(_ inside: Bool) {
        guard inside != isUnderPointer else { return }
        isUnderPointer = inside
        pointerMoved(inside)
    }

    // MARK: Drawing

    /// How open they are.
    var eyes: (left: Double, right: Double) {
        let blink = isCalm ? 1 : blink.open
        return (clamp(springs.left.x) * blink, clamp(springs.right.x) * blink)
    }

    struct Shape { var frame: CGRect, x: Double, sag: Double }

    /// The shape behind the words, and where the pillow is in it.
    var shape: Shape {
        let height = max(0, springs.height.x), width = max(44, springs.width.x)
        let x = mix(iconX, springs.home.x, clamp(springs.side.x, 0, 1.1)), right = x + min(springs.reach.x, width / 2)
        let sag = clamp(springs.sag.x, -6, 26) * min(1, height / 90) + max(0, springs.drop.x - 1) * 46
        return .init(frame: .init(x: right - width, y: 0, width: width, height: height), x: x, sag: sag)
    }

    /// It needs the user, or something is wrong. Otherwise the menu is white or black, like Yawn's windows.
    var isPink: Bool { content != .hello && card?.face.isPink ?? true }

    func draw(in context: GraphicsContext, _ sky: Sky) {
        let shape = shape, f = shape.frame, floor = f.maxY + shape.sag
        var path = Path()
        if f.height > 3 {
            // Flat against the menu bar, with a floor that hangs lower under the pillow.
            let flare = min(11, f.height * 0.3), corner = min(30, f.height / 2, f.width / 2), start = f.minX + corner
            // Without words the pillow fills it, so the left side hangs lower too.
            let left = f.maxY + (content == .hello || content == .shut ? max(0, shape.sag) : 0)
            path.move(to: .init(x: f.minX - flare, y: 0))
            path.addQuadCurve(to: .init(x: f.minX, y: flare), control: .init(x: f.minX, y: 0))
            path.addLine(to: .init(x: f.minX, y: left - corner))
            path.addQuadCurve(to: .init(x: start, y: left), control: .init(x: f.minX, y: left))
            path.addCurve(to: .init(x: shape.x, y: floor), control1: .init(x: mix(start, shape.x, 0.45), y: left),
                          control2: .init(x: mix(start, shape.x, 0.55), y: floor))
            // The menu is wider there than the pop-up, but its corner is the same.
            path.addLine(to: .init(x: max(shape.x, f.maxX - Self.reach), y: floor))
            path.addQuadCurve(to: .init(x: f.maxX, y: f.maxY - corner + shape.sag * 0.4), control: .init(x: f.maxX, y: floor))
            path.addLine(to: .init(x: f.maxX, y: flare))
            path.addQuadCurve(to: .init(x: f.maxX + flare, y: 0), control: .init(x: f.maxX, y: 0))
            // White in dark mode, so it can be seen on a dark desktop.
            context.stroke(path, with: .color(sky.text), style: .init(lineWidth: Line.popUp * 2, lineJoin: .round))
            path.closeSubpath()
            context.fill(path, with: .color(isPink ? Brand.pink : sky.back))
        }
        let size = max(8, springs.size.x)
        guard size > 9, isOpen || f.height > 8 else { return }
        let breath = isCalm ? 0 : sin(time * 1.6)
        let y = mix(-16, f.height - springs.seat.x, springs.drop.x) + shape.sag * 0.75
        if springs.battery.x > 0.01 {
            var inside = context
            inside.clip(to: path)
            MenuCard.drawBattery(in: inside.at(shape.x, y + (1 - springs.battery.x) * 120, scale: size / 118))
        }
        let fall = clamp(springs.drop.speed * -0.05, -0.2, 0.16)
        var pillow = Pillow(x: shape.x, y: y, size: size)
        pillow.tilt = springs.side.speed * 2 - 2
        (pillow.left, pillow.right) = eyes
        pillow.star = isPink ? .white : Brand.pink
        pillow.squash = clamp(springs.squash.x * 0.8 + fall - breath * 0.012, -0.28, 0.28)
        pillow.starTurn = breath * 4 - springs.drop.speed * 5
        pillow.look = look
        pillow.shut = springs.shut.x
        pillow.away = springs.away.x
        pillow.draw(in: context)
        if isHot { MenuCard.drawHeat(in: context.at(shape.x, y, scale: size / 118)) }
    }
}

// MARK: - The view

struct PopUpView: View {
    let stage: PopUpStage
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Words and buttons on pink are as in light mode.
        let onIt = stage.isPink ? .light : scheme
        ZStack(alignment: .topLeading) {
            // The time makes every frame a new drawing. Otherwise SwiftUI may think it is the same one.
            Canvas { [time = stage.time, sky = Sky(scheme)] context, _ in
                _ = time
                stage.draw(in: context, sky)
            }
            .accessibilityHidden(true)
            if let ask = stage.ask { words(ask) }
            if let card = stage.card { menu(card, onIt) }
        }
        .frame(width: PopUpStage.size.width, height: PopUpStage.size.height, alignment: .topLeading)
        .opacity(stage.opacity)
        .environment(\.textScale, 1)        // the shape around them has a fixed size
        .environment(\.colorScheme, onIt)
        .ignoresSafeArea()
    }

    /// Comes down with the floor, and never shows outside the shape.
    private func menu(_ card: MenuCard, _ scheme: ColorScheme) -> some View {
        let shape = stage.shape
        return MenuCardView(card: card, selected: stage.selected, scheme: scheme).equatable()
            .offset(x: shape.frame.maxX - card.width, y: shape.frame.height - card.height)
            .opacity(clamp(stage.springs.words.x))
            .frame(width: PopUpStage.size.width, height: PopUpStage.size.height, alignment: .topLeading)
            .mask(alignment: .topLeading) {
                Rectangle().frame(width: shape.frame.width, height: max(0, shape.frame.height)).offset(x: shape.frame.minX)
            }
            .allowsHitTesting(stage.isMenu && stage.takesPresses)
    }

    private func words(_ ask: PopUpStage.Ask) -> some View {
        let shape = stage.shape, room = ask.width - 144, shown = stage.springs.words.x
        let hidden = stage.isOpen && shape.frame.width > room + 140 ? -60 : max(0, room + 130 - shape.frame.width)
        return VStack(alignment: .leading, spacing: 9) {
            Lines(ask.text, 16, 850, line: 19, width: room + 8).foregroundStyle(.black)     // the pillow leaves 8 more free
            if !ask.buttons.isEmpty {
                HStack(spacing: 8) {
                    ForEach(ask.buttons, id: \.title) { choice in
                        Button(choice.title, action: choice.press)
                            .buttonStyle(FatButton(height: 32, side: 15, size: 14, weight: 800, fill: .black, text: .white))
                    }
                }
            }
        }
        .frame(width: room, height: max(0, shape.frame.height), alignment: .leading)
        .overlay(alignment: .topLeading) { close.offset(x: -33, y: 34) }
        .mask { Rectangle().padding(EdgeInsets(top: 0, leading: hidden, bottom: 0, trailing: -20)) }
        .opacity(clamp(shown))
        .offset(x: shape.frame.maxX - 122 - room + (stage.isOpen ? (1 - shown) * 26 : 0))
        .allowsHitTesting(stage.isOpen && stage.takesPresses && shown > 0.5)
    }

    private var close: some View {
        let shows = stage.isUnderPointer || stage.staysOpen
        return Button { stage.closePressed() } label: {
            Path(svg: "M7.5 7.5L14.5 14.5M14.5 7.5L7.5 14.5").stroke(.white, style: .init(lineWidth: 2.4, lineCap: .round))
                .frame(width: 22, height: 22)
                .background(.black, in: Circle())
        }
        .buttonStyle(.plain)
        .scaleEffect(shows || stage.isCalm ? 1 : 0.6)
        .opacity(shows ? 1 : 0)
        .animation(stage.isCalm ? .easeOut(duration: 0.15) : .spring(duration: 0.25, bounce: 0.4), value: shows)
        .accessibilityLabel("Close")
    }
}
