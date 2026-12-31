import AppKit
import SwiftUI
import YawnCore

/// What the menu says and offers. It hangs in the pop-up's shape, see `PopUpStage`.
struct MenuCard: Equatable {
    typealias Choice = PopUpStage.Choice

    var face: MenuBarArt.Face
    var words: MenuWords
    /// The one thing to do, if there is one, and something beside it that can wait.
    var main: Choice?, later: Choice?
    var others: [Choice]
    /// Worked out once, because measuring text takes a while.
    private(set) var height = 0.0

    var extra: MenuWords.Extra? { words.extra }
    /// In the order the keyboard goes through them.
    var choices: [Choice] { [main, later].compactMap { $0 } + others }

    @MainActor init(_ controller: any YawnControlling, enterPassword: @escaping () -> Void, openSetup: @escaping () -> Void, openSettings: @escaping () -> Void,
                    turnSleepOn: @escaping () -> Void = {},
                    setupIsOpen: Bool = false) {
        let isLeaving = controller.removal != .no       // then there is nothing left to set up
        let setup = (controller.needsSetup || setupIsOpen) && !isLeaving ? Choice(title: "Finish setup", press: openSetup) : nil
        (face, words) = controller.menuLook
        if controller.asksAboutSleep {
            main = .init(title: Self.sleepOn, press: turnSleepOn)
            later = .init(title: Self.leaveIt) { controller.knowsSleepIsOff = true }
        } else if controller.needsPassword {
            let problem = controller.passwordProblem
            // If Yawn isn't in the Applications folder, the password wouldn't help.
            if problem?.contains("Applications folder") != true {
                main = .init(title: problem == nil ? "Enter password" : "Try again", press: enterPassword)
                later = setup
            }
        } else if !isLeaving, controller.status.decision == .allowSleep(.turnedOff), controller.status.problem == nil {
            main = .init(title: "Turn it on") { controller.settings.enabled = true }
            later = setup
        } else if !isLeaving, controller.status.nextRun != nil, controller.status.problem == nil,
                  // Otherwise neither button would be true. If something else turned sleep off, the Mac stays awake
                  // anyway. In the minutes after an agent stops, it stays awake without the run too.
                  !controller.sleepIsOffElsewhere, controller.status.wait == nil {
            main = .init(title: controller.status.decision == .hold(.plannedRun) ? "Let it sleep" : "Don’t wake it", press: controller.skipPlannedRuns)
            later = setup       // not `main`: some users never finish setup, and they need the button that cancels the wake
        } else {
            main = setup
        }
        // Usually the user has chosen to leave sleep off, so this is only a quiet offer. Beside something else to
        // do there is no room for it.
        if controller.sleepIsOffNow, main == nil { later = .init(title: Self.sleepOn, press: turnSleepOn) }
        others = [.init(title: "Settings", press: openSettings), .init(title: "Quit Yawn", press: controller.quit)]
        height = measured
    }

    static let sleepOn = "Turn sleep back on", leaveIt = "Leave it"

    // MARK: Sizes

    /// Wider when a second thing to do needs the room.
    var width: Double { main == nil || later == nil ? 464 : 492 }
    /// Bigger when there is more height, and smaller with a battery under it.
    var pillow: Double { extra == .battery ? 168 : min(216, 200 + (height - 204) * 0.27) }
    /// From the middle of the pillow to the right side.
    var reach: Double { extra == .battery ? 96 : pillow * 0.46 + 14 }
    /// From the middle of the pillow to the lower edge. This way the pillow is in the middle of the height, together
    /// with the battery if there is one.
    var seat: Double { height / 2 + (extra == .battery ? 13 : 0) }
    static let room = 238.0, side = 26.0, top = 24.0, bottom = 24.0
    static let title = (size: 24.0, line: 26.0), text = (size: 14.5, line: 19.0)
    static let gap = 6.0, button = 36.0, quiet = 20.0, aboveButtons = 14.0
    /// Between two buttons, to the side and below. The black line around them and the keyboard's ring have to fit.
    static let between = 12.0

    @MainActor private var measured: Double {
        func count(_ text: String, _ size: Double, _ weight: Int) -> Double {
            Double(Lines.lines(text, .fat(size, weight), NSFont.fatTracking(size), Self.room).count)
        }
        let words = count(words.title, Self.title.size, 900) * Self.title.line + Self.gap + count(words.text, Self.text.size, 650) * Self.text.line
        let height = Self.top + words + Self.aboveButtons + (main == nil && later == nil ? 0 : (main == nil ? Self.quiet : Self.button) + Self.between)
            + Self.button + Self.bottom
        return max(204, height)
    }

    // MARK: Drawing

    // Both around the middle of a pillow that is 118 wide.
    @MainActor static func drawHeat(in context: GraphicsContext) {
        Drop.draw(in: context.at(-42, -19))        // over the corner, or a thin strip of it shows beside the drop
        Drop.draw(in: context.at(-22, -30, scale: 0.72))
    }

    /// Under the pillow.
    @MainActor static func drawBattery(in context: GraphicsContext) {
        let c = context.at(-64, -57)
        func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ corner: Double, _ color: Color) {
            c.fill(Path(roundedRect: .init(x: x, y: y, width: width, height: height), cornerRadius: corner), with: .color(color))
        }
        // Its line, like the pillow's. On black it can't be seen.
        box(85, 91, 30, 26, 11, .black)
        box(1, 81, 100, 46, 16, .black)
        box(90, 96, 20, 16, 6, .white)
        box(6, 86, 90, 36, 11, .white)
        box(13, 93, 76, 22, 6, .black)
        box(16, 96, 16, 16, 4, Brand.pink)
    }
}

struct MenuCardView: View, @preconcurrency Equatable {
    let card: MenuCard
    let selected: Int?
    /// What it stands on: dark is black, light is white or pink.
    let scheme: ColorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Lines(card.words.title, MenuCard.title.size, 900, line: MenuCard.title.line, width: MenuCard.room)
                .accessibilityAddTraits(.isHeader)
            Lines(card.words.text, MenuCard.text.size, 650, line: MenuCard.text.line, width: MenuCard.room, keepsNames: false)     // clear of the pillow
                .padding(.top, MenuCard.gap)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: MenuCard.between) {
                if card.main != nil || card.later != nil {
                    HStack(spacing: MenuCard.between - 4) {     // the quiet one brings 4 itself
                        if let main = card.main { button(main, isMain: true) }
                        if let later = card.later { quiet(later) }
                    }
                    .frame(height: card.main == nil ? MenuCard.quiet : MenuCard.button)
                }
                HStack(spacing: MenuCard.between) { ForEach(card.others, id: \.title) { button($0) } }
            }
        }
        .foregroundStyle(Sky(scheme).text)
        .padding(EdgeInsets(top: MenuCard.top, leading: MenuCard.side, bottom: MenuCard.bottom, trailing: 0))
        .frame(width: card.width, height: card.height, alignment: .topLeading)
        .environment(\.colorScheme, scheme)
    }

    private func isSelected(_ choice: MenuCard.Choice) -> Bool { selected.map { card.choices[$0] == choice } ?? false }

    private func button(_ choice: MenuCard.Choice, isMain: Bool = false) -> some View {
        let sky = Sky(scheme)
        return Button(choice.title, action: choice.press)
            .buttonStyle(MenuButton(selected: isSelected(choice), fill: isMain ? sky.button : .white, text: isMain ? sky.buttonText : .black))
            .accessibilityAddTraits(isSelected(choice) ? .isSelected : [])
    }

    private func quiet(_ choice: MenuCard.Choice) -> some View {
        Button(choice.title, action: choice.press).buttonStyle(QuietButton(size: 14)).fixedSize()
            .overlay { if isSelected(choice) { Capsule(style: .circular).stroke(.foreground, lineWidth: 2.5).padding(-3) } }
            .accessibilityAddTraits(isSelected(choice) ? .isSelected : [])
            .padding(.leading, card.main == nil ? -4 : 0)       // in line with the words
    }
}

extension YawnControlling {
    /// Yawn works without an iPhone, and Settings offers it. But someone who had one counts on it. An update of the helper isn't setup.
    var needsSetup: Bool {
        phoneIsLost && settings.wakesFromPhone
            || steps.contains { $0 != .phone && !($0 == .keepAwake && oldHelperWorks) && $1 != .done && $1 != .notNeeded }
    }

    /// Whether the menu asks for the password, because the helper is missing, doesn't answer or needs an update. The
    /// first two only count if there is a problem, or if the last try to install the helper failed or was cancelled.
    var needsPassword: Bool {
        guard removal == .no else { return false }
        if oldHelperWorks, status.decision == .allowSleep(.turnedOff) { return false }     // turning it on comes first
        return switch steps[.keepAwake] {
        case .needsYou, .failed: true
        case .waiting: status.problem != nil || oldHelperWorks
        case .working, .done, .notNeeded, nil: false
        }
    }

    /// The old helper still works, and only the update is missing. Other problems don't change that if they aren't
    /// about the helper, because the password wouldn't solve them.
    var oldHelperWorks: Bool {
        guard helperIsOutdated, let problem = status.problem else { return helperIsOutdated }
        return ["your account is the one on screen", "because it got too hot", "because the battery got too low", "can't see your agents",
                "Another app may be keeping it awake", "couldn't save your settings"].contains { problem.contains($0) }
    }

    /// What went wrong after the password was entered, or before macOS could ask for it.
    var passwordProblem: String? {
        if case .failed(let text) = steps[.keepAwake], !text.isEmpty { text } else { nil }
    }

    /// The status in words. If the iPhone or the agents in the cloud can't wake this Mac, that is said too, because away from
    /// the Mac it would be too late to find out. It replaces the words for when nothing is going on, and comes below others. A
    /// problem or a limit matters more, so it isn't said with them, and not while the Mac is awake because of a wake.
    private var usualWords: MenuWords {
        var words = status.menuWords(settings)
        guard let cant = wordsWithoutWaking, status.problem == nil, !sleepIsOffElsewhere else { return words }
        switch status.decision {
        case .hold(.phoneInUse), .hold(.agentWoke), .allowSleep(.batteryFloor), .allowSleep(.heat): return words
        default: break
        }
        if words == YawnStatus(mac: status.mac).menuWords(settings) { return cant }
        words.text += "\n\(cant.title). \(cant.text)"
        return words
    }

    private var wordsWithoutWaking: MenuWords? {
        if phoneIsPaired, let why = steadyPhoneTrouble?.short { return .init(title: "Your iPhone can’t wake this Mac", text: why) }
        return steadyAgentTrouble?.short.map { .init(title: "Your agents can’t wake this Mac", text: $0) }
    }

    /// For the menu and for its icon, so they never disagree.
    var menuLook: (face: MenuBarArt.Face, words: MenuWords) {
        if asksAboutSleep { return (status.face, .sleepIsOff(sleepTrouble)) }
        guard needsPassword else { return (status.face, wordsWhileSleepIsOff ?? usualWords) }
        guard oldHelperWorks else { return (.problem, passwordProblem.map { .init(title: MenuWords.password.title, text: $0.curly) } ?? .password) }
        if let passwordProblem { return (status.face, .init(title: MenuWords.update, text: passwordProblem.curly)) }
        var words = wordsWhileSleepIsOff ?? status.menuWords(settings)
        words.text += " \(MenuWords.update)."
        return (status.face, words)
    }
}

// MARK: - Words

struct MenuWords: Equatable {
    /// Something small in the drawing.
    enum Extra { case battery, heat }
    var title: String, text: String
    var extra: Extra?

    static let password = MenuWords(title: "Yawn can’t keep your Mac awake", text: Account.menu())
    static let update = "Yawn’s helper needs an update"
    static let early = "Your Mac went to sleep early", tooHot = "It got too hot.", tooLow = "The battery got too low."
}

extension YawnStatus {
    func menuWords(_ settings: YawnSettings) -> MenuWords {
        if let problem { return Self.words(for: problem) }
        guard case .allowSleep(let reason) = decision, !questions.isEmpty else { return words(settings) }
        // The title and the wink are about the question, and the rest about the Mac.
        var words = words(settings)
        switch reason {
        case .batteryFloor, .heat: words.text = "\(words.title). \(words.text)"
        case .turnedOff: break
        case .agentsDone, .yawnFailed, .choseSleep: words = .init(title: "", text: usual)
        }
        words.title = waiting
        return words
    }

    /// At a desk the lid may be closed already, and some Macs have none.
    private var usual: String { wakes ?? (mac.lidIsOpen ? "Your Mac goes to sleep when you close the lid." : "Your Mac goes to sleep as usual.") }
    private var wakes: String? { nextRun.map { "Your Mac wakes up for Claude Code \(Self.when($0))." } }

    /// "at 14:20", in the way this Mac shows the time.
    static func when(_ date: Date, now: Date = Date(), in calendar: Calendar = .current, locale: Locale = .current) -> String {
        guard date > now else { return "soon" }
        let time = "at \(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)))"
        switch calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day {
        case 0: return time
        case 1: return "tomorrow \(time)"
        default:
            let day = Date.FormatStyle(locale: Locale(identifier: "en"), calendar: calendar, timeZone: calendar.timeZone).weekday(.wide)
            return "on \(date.formatted(day)) \(time)"
        }
    }

    /// The minutes count from when the iPhone was used, not from when the user looks at the menu.
    private func phone(_ settings: YawnSettings) -> String {
        let way = phoneWay ?? .tap
        return "\(minutes(settings.minutes(after: way))) after you \(way == .tap ? "tap Wake Mac" : "open an agent app")"
    }

    private func words(_ settings: YawnSettings) -> MenuWords {
        let early = MenuWords.early, awake = "Your Mac is staying awake"
        switch decision {
        case .hold(.agentsWorking):
            if questions.isEmpty { return .init(title: awake, text: workingAgents.working) }
            // An agent that also works in another chat would be named twice, as if it did both at once.
            let others = workingAgents.filter { agent in !questions.contains { $0.agent == agent } }
            return .init(title: waiting, text: others.isEmpty ? "\(awake)." : others.working)
        case .hold(.waitingForYou):
            return .init(title: waiting, text: "Your Mac stays awake for up to \(minutes(wait ?? settings.graceMinutes)) so you can reply.")
        case .hold(.agentEnded):
            return questions.isEmpty ? .init(title: awake, text: "For up to \(minutes(wait ?? settings.graceMinutes)) after an agent stops.") : .init(title: waiting, text: "\(awake).")
        case .hold(.phoneInUse):
            return questions.isEmpty ? .init(title: awake, text: "For up to \(phone(settings)) on your iPhone.") : .init(title: waiting, text: "\(awake).")
        case .hold(.agentWoke):
            guard let wake = agentWake, questions.isEmpty else { return .init(title: questions.isEmpty ? awake : waiting, text: "\(awake).") }
            return .init(title: awake, text: "\(wake.platform.name) woke it \(WakeAgentWords.time(wake.at)).")
        case .hold(.plannedRun):
            // In one line it would touch the pillow.
            return .init(title: questions.isEmpty ? awake : waiting, text: "Claude Code continues\n\(nextRun.map { Self.when($0) } ?? "soon").")
        case .allowSleep(.turnedOff): return .init(title: "Your Mac goes to sleep as usual", text: "Staying awake while agents work is off.")
        case .allowSleep(.batteryFloor):
            return .init(title: "The battery is low", text: "It’s at \(mac.batteryPercent)%, so your Mac goes to sleep even if an agent is working.",
                         extra: .battery)
        case .allowSleep(.heat):
            return .init(title: "Your Mac is too hot", text: "It goes to sleep even if an agent is working.", extra: .heat)
        case .allowSleep(.yawnFailed): return .init(title: early, text: Self.failed)
        case .allowSleep(.choseSleep): return .init(title: "Your Mac was put to sleep", text: "An agent was still working.")
        case .allowSleep(.agentsDone): break
        }
        func why(_ text: String) -> String { [text, wakes].compactMap { $0 }.joined(separator: " ") }
        switch lastSleep {
        case .batteryFloor:
            return .init(title: early, text: why(MenuWords.tooLow), extra: .battery)
        case .heat: return .init(title: early, text: why(MenuWords.tooHot), extra: .heat)
        case .yawnFailed: return .init(title: early, text: why(Self.failed))
        case .agentsDone, .turnedOff, .choseSleep, nil:
            return .init(title: "No agents are working", text: usual)
        }
    }

    private static let failed = "Yawn couldn’t keep it awake."

    /// An agent that simply stopped isn't named, because the status doesn't say which one it was.
    var waiting: String { questions.isEmpty ? "An agent is waiting for you" : questions.map(\.agent).waiting(for: "you") }

    /// The coordinator's problems are whole sentences. The ones with a title of their own are found by their words.
    private static func words(for problem: String) -> MenuWords {
        let cant = MenuWords.password.title
        let known: [(part: String, title: String, text: String)] = [
            ("your account is the one on screen", "Someone else is using this Mac", "Yawn can keep it awake again when you’re back in your account."),
            ("can't see your agents", "Yawn can’t see your agents", "Quit Yawn and open it again."),
            ("Another app may be keeping it awake", "Your Mac didn’t go to sleep", "Another app may be keeping it awake."),
            ("couldn't let your Mac sleep", "Your Mac can’t sleep yet", "It should be able to again in about 15 seconds."),
            ("couldn't save your settings", "Yawn can’t save your settings", "They may be gone when you open Yawn again."),
            ("so it sleeps as usual", cant, "Your Mac goes to sleep as usual."),
            ("because it got too hot", cant, "Your Mac got too hot."),
            ("because the battery got too low", cant, "The battery got too low."),
            ("can't check the battery or heat", cant, "It can’t check the battery or heat."),
        ]
        guard let match = known.first(where: { problem.contains($0.part) }) else { return .init(title: cant, text: problem.curly) }
        return .init(title: match.title, text: match.text)
    }
}

extension [AgentKind] {
    /// The list has one entry for each question. "Claude Code and Codex are waiting for you", or "Claude Code
    /// is waiting for 2 answers".
    func waiting(for usual: String) -> String {
        let names = AgentKind.allCases.filter(contains)
        return "\(names.names()) \(names.count > 1 ? "are" : "is") waiting for \(count > names.count ? "\(count) answers" : usual)"
    }
}

extension String {
    /// The other parts of Yawn write plain apostrophes.
    var curly: String { replacingOccurrences(of: "'", with: "’") }
}
