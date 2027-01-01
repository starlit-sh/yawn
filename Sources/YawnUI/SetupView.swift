import SwiftUI
import YawnCore

/// The setup window's content: the words and buttons on the left. `SetupScene` draws everything else.
struct SetupView: View {
    let flow: SetupFlow
    /// Shows every movement at its end, for pictures.
    var settled = false
    /// For pictures and tests: the question about an agent is there for longer than a second.
    var mayAllowAgent = false
    let onClose: () -> Void

    static let size = CGSize(width: 760, height: 500)
    static let column = 318.0
    static let counting = "Yawn counts how many Macs use it. You can turn this off in Settings."
    static let approve = "Approve Yawn in Codex so it can tell when Codex is working."

    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.textScale) private var textScale
    @Environment(\.colorScheme) private var scheme
    @Environment(\.moving) private var seen
    @State private var peek = false
    /// The pointer is on its card.
    @State private var picked: AgentKind?
    @State private var pickedWaker: WakePlatform?
    /// The `screen` whose title VoiceOver goes to. The old one is still there for a moment, and must not get it.
    @AccessibilityFocusState private var titleFocused: String?

    var body: some View {
        ZStack(alignment: .topLeading) {
            SetupScene(picture: picture, step: step, done: Set(flow.pages.indices.filter { flow.stars.contains(flow.pages[$0]) }),
                       steps: flow.pages.count, link: picture == .phone && flow.phonePart == .code && flow.problem == nil ? flow.controller.phoneLink : nil, peek: peek, picked: picked, pickedWaker: pickedWaker.flatMap { flow.canChoose($0) ? $0 : nil }, settled: settled)
            if flow.page == .finish, flow.ending == .ready {
                ready.id(screen).transition(leaving).environment(\.settled, settled)
            } else {
                ZStack(alignment: .leading) {
                    words
                        .id(screen)
                        .transition(leaving)
                        .environment(\.settled, settled)
                }
                .frame(width: Self.column, height: 452, alignment: .leading)
                .padding(.leading, 44)
                if picture == .noAgents { offers.transition(.identity) }
                if flow.page == .alwaysOn { rows.transition(.identity) }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .clipped()
        .animation(.easeIn(duration: 0.16), value: screen)
        .onAppear {
            flow.announce = VoiceOver.say
            titleFocused = screen
        }
        .onChange(of: seen, initial: true) { flow.isSeen = seen }
        .onChange(of: screen) { peek = false; picked = nil; pickedWaker = nil; titleFocused = screen }
    }

    /// Old words leave to the left. The new ones arrive line by line, see `Arriving`.
    private var leaving: AnyTransition {
        .asymmetric(insertion: .identity, removal: still ? .opacity : .offset(x: -34).combined(with: .opacity))
    }

    // MARK: - What to show

    private var found: [AgentKind] { flow.agents.compactMap(\.agent) }

    var picture: SetupPicture {
        if flow.looksAway { return .asking }
        switch flow.page {
        case .welcome: return .welcome
        case .password: return flow.movesOn ? .allowed : flow.problem == nil ? .password : .wrongPassword
        case .sleep: return .noSleep
        case .agents:
            // Only Codex needs an approval. The others are plugged in from the start, unless that didn't work.
            return found.isEmpty ? .noAgents : .agents(found.map { .init(kind: $0, isOn: $0 == .codex ? flow.isDone(.codex) : !flow.hasFailed(SetupStep($0))) })
        case .phone:
            if isAboutSwitch { return flow.phonePart == .find ? .find : flow.movesOn ? .automated : .automation }
            if flow.movesOn { return .phoneDone }
            if flow.controller.phoneIsTaken { return .phoneTaken }
            return switch flow.phonePart {
            case .add: .addShortcut
            case .press: .press
            case .send: .send
            case .code where flow.problem != nil: .phoneTaken       // without the code, the laptop's screen is empty
            case .again, .code, .find, .automate: .phone
            }
        case .alwaysOn: return .alwaysOn(flow.controller.offeredAgents.map { .init(platform: $0, state: state($0)) })
        case .finish:
            switch flow.ending {
            case .notAllowed: return .notAllowed
            // The cards of what is on this Mac, unplugged like on the page about the agents.
            case .notConnected: return flow.present.isEmpty ? .notConnected : .agents(flow.present.map { .init(kind: $0, isOn: false) })
            case .ready: return .ready(phone: flow.phone.map { $0 == .works }, startsWork: flow.remoteStart != nil)
            }
        }
    }

    /// The iPhone works, and this is only about its automation.
    private var isAboutSwitch: Bool { flow.phonePart == .find || flow.phonePart == .automate }

    private var step: Int? { flow.pages.firstIndex(of: flow.page) }

    /// Changes when the words do, so new ones arrive.
    private var screen: String {
        switch flow.page {
        case .agents: "agents \(flow.agents) \(flow.problem != nil)"
        case .phone: "phone \(flow.controller.phoneIsTaken) \(flow.problem != nil) \(flow.asksAboutNewKey) \(flow.phonePart) \(flow.movesOn && !isAboutSwitch)"
        // While Yawn looks away its old words stay.
        case .password: "password \(flow.problem != nil && !flow.movesOn)"
        case .sleep: "sleep \(flow.controller.sleepTrouble as Any)"
        case .alwaysOn: "always on \(asksOrFails ? "\(adding)" : "\(cloudWords)")"
        case .finish: "finish \(flow.ending)"
        case .welcome: "welcome"
        }
    }

    @ViewBuilder private var words: some View {
        switch flow.page {
        case .welcome: welcome
        case .password: password
        case .sleep: sleep
        case .agents: agents
        case .phone: phone
        case .alwaysOn: alwaysOn
        case .finish: if flow.ending == .notAllowed { notAllowed } else { notConnected }
        }
    }

    // MARK: - Screens

    private var who: String { (1...2).contains(flow.present.count) ? flow.present.names("or") : "an agent" }

    private var welcome: some View {
        Screen {
            title("Vibe code anywhere, anytime", 50, line: 49, tracking: -1)
            // The pillow is bigger here than on the other pages, and a fourth line would push the last one out of the window.
            text("Yawn keeps your Mac awake with the lid closed while \(who) is working.", most: 1.2, keepsNames: false)
            buttons {
                main("Set up Yawn") { flow.begin() }.onHover { peek = $0 }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if flow.controller.countsThisMac == true {
                Lines(Self.counting, 13, 600, line: 17, width: 290).fixedSize().offset(y: 92).modifier(Arriving(3))
            }
        }
    }

    @ViewBuilder private var password: some View {
        if let problem = flow.problem, !flow.movesOn {
            failure(problem)
        } else {
            Screen {
                title(flow.isUpdate ? MenuWords.update : "Let Yawn keep your Mac awake")
                let warns = flow.controller.macOSWarnsAboutYawn
                // Together, larger words would push the buttons onto the progress stars.
                text(Account.setup(isAdmin: flow.isAdmin, isUpdate: flow.isUpdate), most: warns ? 1.12 : 1.3)
                if warns { warning }
                buttons {
                    main("Enter password") { flow.enterPassword() }
                    notNow
                }
            }
        }
    }

    private var warning: some View {
        VStack(alignment: .leading, spacing: 0) {
            Lines(Account.warning, 15, 600, line: 20.4, width: Self.column, most: 1.12).padding(.top, 10)
            Link("See the helper’s code", destination: Account.helperCode)
                .buttonStyle(QuietButton(size: 15))
                .fixedSize()
                .padding(EdgeInsets(top: 2, leading: -4, bottom: -8, trailing: 0))
                .environment(\.textScale, min(textScale, 1.12))
        }
        .opacity(flow.movesOn ? 0 : 1)
        .disabled(flow.looksAway || flow.movesOn)
        .accessibilityHidden(flow.movesOn)
        .modifier(Arriving(1))
    }

    private var sleep: some View {
        let words = MenuWords.sleepIsOff(flow.controller.sleepTrouble)
        return Screen {
            title(words.title)
            text(words.text)
            buttons {
                main(MenuCard.sleepOn) { flow.turnSleepBackOn() }
                Button(MenuCard.leaveIt) { flow.leaveSleepOff() }.buttonStyle(QuietButton()).fixedSize()
            }
        }
    }

    @ViewBuilder private var agents: some View {
        if let problem = flow.problem {
            failure(problem)
        } else if flow.agents.isEmpty {
            Screen {
                title("Install an agent")
                text("Click one to get it.\nSetup continues as soon as it’s installed.")
                buttons(onlyQuiet: true) { notNow }
            }
        } else {
            Screen {
                // The cards have no names, so they are all here.
                let isMany = found.count > 2
                title("Yawn found \(isMany ? "\(found.count) agents" : found.names())")
                if isMany { text(found.names()) }
                if let request = flow.request {
                    text(isMany ? "Codex needs your approval." : Self.approve)
                    text(request)
                    buttons {
                        main(flow.controller.codexIsInTerminal ? "Open Terminal" : "Open ChatGPT") { flow.openCodex() }
                        notNow
                    }
                } else if flow.agentsAreDone {
                    text("It can now tell when \(found.count > 1 ? "they’re" : "\(found[0].name) is") working.")
                } else if flow.isSlow {
                    buttons(onlyQuiet: true) { notNow }.transition(.opacity)
                }
            }
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: flow.isSlow)
        }
    }

    @ViewBuilder private var phone: some View {
        if let problem = flow.problem {
            failure(problem)
        } else if flow.controller.phoneIsTaken {
            Screen {
                title("Use your iPhone with this Mac?")
                text(["It already wakes another Mac, or was set up with an earlier Yawn on this one. It can only wake one.",
                      WakeAgentWords.addAgain(flow.controller, too: false)].compactMap { $0 }.joined(separator: " "))
                buttons {
                    main("Use this Mac") { flow.useThisMac() }
                    notNow
                }
            }
        } else if flow.asksAboutNewKey {
            Screen {
                title("Replace Wake Mac?", width: 296)
                text([PhoneWords.newKey, WakeAgentWords.addAgain(flow.controller)].compactMap { $0 }.joined(separator: " "))
                buttons {
                    main("Replace it") { flow.makeNewKey() }
                    Button("Back") { flow.askAboutNewKey(false) }.buttonStyle(QuietButton())
                }
                .disabled(flow.newKey == .wanted)
            }
        } else {
            Screen {
                title(flow.movesOn && !isAboutSwitch ? PhoneWords.works : PhoneWords.long(flow.phonePart, flow.phoneApp),
                      width: flow.phonePart == .send ? PhoneWords.wide : 296)       // the laptop is close
                if !flow.movesOn, [.add, .code].contains(flow.phonePart) { text(PhoneWords.reason) }
                if !flow.movesOn, flow.phonePart == .press, flow.hasOldWakeMac { text(PhoneWords.deleteOld) }
                if flow.phonePart == .automate { text(PhoneWords.automation(flow.onPhone)) }
                if flow.movesOn, !isAboutSwitch, flow.tapsEachTime { text(PhoneWords.eachTime(flow.phoneApp)) }
                if let help = flow.help {
                    Lines(help, 14, 600, line: 18, width: Self.column).padding(.top, 12).transition(.opacity)
                }
                HStack(spacing: 16) {
                    if flow.phonePart == .again { main(PhoneWords.add) { flow.addShortcut() } }
                    if flow.hasNext { main("Next") { flow.next() }.transition(.opacity) }
                    if flow.canSend {
                        let (words, act) = flow.addsAgain ? (PhoneWords.addAgain, flow.addAgain) : (PhoneWords.notThere, flow.sendShortcut)
                        if sendsNow { main(words, act).transition(.opacity) } else {
                            Button(words, action: act).buttonStyle(QuietButton()).fixedSize().transition(.opacity)
                        }
                    }
                    notNow
                    if let (words, act) = wayOut {
                        Button(words, action: act).buttonStyle(QuietButton()).fixedSize().transition(.opacity)
                    }
                }
                .environment(\.textScale, min(textScale, 1.06))      // three of them have to fit
                .padding(.leading, flow.phonePart == .again || flow.hasNext || sendsNow ? 0 : -4)
                .opacity(flow.movesOn ? 0 : 1)
                .disabled(flow.movesOn)
                .accessibilityHidden(flow.movesOn)
                .frame(height: 50, alignment: .leading)
                .padding(.top, flow.phonePart == .again || flow.hasNext || flow.canSend ? 22 : 14)
                .modifier(Arriving(2))
                if flow.phonePart == .again {
                    Button("Replace Wake Mac") { flow.askAboutNewKey() }.buttonStyle(QuietButton(size: 14)).fixedSize()
                        .environment(\.textScale, min(textScale, 1.12))
                        .padding(.leading, -4).padding(.top, 14)
                        .modifier(Arriving(3))
                }
            }
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: flow.isSlow)
            .animation(still ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25), value: flow.hasNext)
        }
    }

    /// Whether the button for a missing Wake Mac is the main one. At first it is a quiet one, because iCloud may just
    /// need more time. If Yawn isn't connected to its server, it stays quiet, because another Wake Mac wouldn't help, and
    /// also after AirDrop didn't work.
    private var sendsNow: Bool { flow.canSend && flow.isSlow && flow.airDrop != .notPossible && flow.help != PhoneTrouble.noServer.text }

    /// Only once a part takes long: what to press if it doesn't work.
    private var wayOut: (String, () -> Void)? {
        guard flow.isSlow, !flow.movesOn else { return nil }
        return switch flow.phonePart {
        case .add: (PhoneWords.openAgain, flow.addShortcut)
        case .press where flow.usesCode: (PhoneWords.scanAgain, flow.showCode)
        case .press, .send, .again, .code, .find, .automate: nil
        }
    }

    // MARK: Agents in the cloud

    private var adding: AgentAdding.Page { flow.controller.agentAdding }
    /// Otherwise there is nothing to choose, and no row to click.
    private var hasChoice: Bool { flow.controller.offeredAgents.count > 1 }
    /// The same page as in Settings takes the place of the words.
    private var asksOrFails: Bool {
        switch adding {
        case .asking, .finishing, .failed: true
        case .closed, .preparing, .steps, .added, .trying, .worked: false
        }
    }

    @ViewBuilder private var alwaysOn: some View {
        if asksOrFails {
            AddAgentPage(controller: flow.controller, title: { AnyView(title($0)) },
                         paragraphs: { all in AnyView(VStack(alignment: .leading, spacing: 0) { ForEach(all, id: \.self) { text($0) } }) },
                         next: flow.waiting.isEmpty ? nil : { flow.goOnAdding() }, mayAllow: mayAllowAgent)
        } else {
            Screen {
                title(cloudWords.title)
                if let words = cloudWords.text { text(words) }
                cloudButtons
            }
        }
    }

    private var cloudWords: (title: String, text: String?) {
        let agents = flow.controller.offeredAgents
        if let agent = adding.connecting { return (WakeAgentWords.connecting(agent), nil) }
        if case .worked(let agent) = adding { return WakeAgentWords.worked(agent, flow.controller) }
        if let agent = adding.added { return (WakeAgentWords.isConnected(agent), WakeAgentWords.permission(agent)) }
        if let agent = flow.stopped { return (WakeAgentWords.stopped(agent), nil) }
        return WakeAgentWords.choose(agents, isDone: agents.allSatisfy(flow.isConnected))
    }

    /// The one that "Connect" begins with.
    private var first: WakePlatform? {
        guard adding.connecting == nil, adding.added == nil, flow.stopped == nil else { return nil }
        return hasChoice ? flow.waiting.first : flow.controller.offeredAgents.first { !flow.isConnected($0) }
    }

    private var cloudButtons: some View {
        let first = first, mayGoOn = adding.connecting == nil && flow.controller.offeredAgents.contains(where: flow.isConnected)
        return buttons(onlyQuiet: first == nil && flow.stopped == nil && !mayGoOn) {
            if let first {
                main(hasChoice ? "Connect" : "Connect \(first.agent)") { flow.connect(first) }.transition(.scale(scale: 0.5).combined(with: .opacity))
                notNow
            } else if let agent = flow.stopped {
                main("Try again") { flow.connect(agent) }
                next
            } else if case .added(let agent) = adding {
                main(WakeAgentWords.open(agent), flow.controller.tryAgent)
                next
            } else if mayGoOn { main("Next", flow.goOnAdding) } else { notNow }
        }
        // The first tick brings the button, and the last one takes it away.
        .animation(still || settled ? nil : .spring(duration: 0.3, bounce: 0.3), value: first == nil)
    }

    private var next: some View { Button("Next", action: flow.goOnAdding).buttonStyle(QuietButton()) }

    private func state(_ agent: WakePlatform) -> SetupPicture.Waker.State {
        flow.isConnected(agent) ? .on : adding.connecting == agent ? .connecting : hasChoice && flow.waiting.contains(agent) ? .chosen : .off
    }

    private func spoken(_ state: SetupPicture.Waker.State) -> String {
        let isChoosing = hasChoice && flow.current == nil && adding.connecting == nil
        return switch state {
        case .on: "connected"
        case .connecting: "connecting"
        case .chosen: isChoosing ? "selected" : "waiting"
        case .off: isChoosing ? "not selected" : "not connected"
        }
    }

    /// The rows in the picture are the checkboxes.
    private var rows: some View {
        let agents = flow.controller.offeredAgents, list = AgentRows(agents.count)
        return ForEach(Array(zip(agents, list.places)), id: \.0) { agent, y in
            row(agent, list.height)
                .accessibilityLabel("\(agent.agent), \(spoken(state(agent)))")
                .offset(x: AgentRows.middle - AgentRows.width / 2, y: y - list.height / 2)
        }
    }

    @ViewBuilder private func row(_ agent: WakePlatform, _ height: Double) -> some View {
        let place = Color.clear.frame(width: AgentRows.width, height: height)
        if hasChoice {
            Button { flow.choose(agent) } label: { place }
                .buttonStyle(CardButton(radius: 38, gap: 5))
                .disabled(!flow.canChoose(agent))
                .onHover { if $0 { pickedWaker = agent } else if pickedWaker == agent { pickedWaker = nil } }
                .onKeyPress(.space) { flow.choose(agent); return .handled }
                // Once it has its tick, Return is for "Connect", as everywhere else.
                .onKeyPress(.return) {
                    if flow.chosen.contains(agent) { return .ignored }
                    flow.choose(agent)
                    return .handled
                }
        } else { place.accessibilityElement() }
    }

    private var notAllowed: some View {
        // In another folder the password doesn't help.
        let place = flow.problem.flatMap { $0.contains("Applications folder") ? $0 : nil }
        return Screen {
            title(flow.isUpdate ? MenuWords.update : "Yawn can’t keep your Mac awake yet")
            text(place ?? (flow.isUpdate ? flow.controller.settings.enabled ? "Until then, the old one keeps your Mac awake while an agent is working."
                : "Staying awake while agents work is off."
                : "Your Mac will sleep when you close the lid, even if an agent is working."))
            buttons(onlyQuiet: place != nil) {
                if place == nil { main("Enter password") { flow.enterPassword() } }
                Button("Done", action: onClose).buttonStyle(QuietButton())
            }
        }
    }

    /// The user skipped the agents, or hasn't approved Yawn in Codex yet. Yawn may still notice that an agent works, but
    /// not always.
    private var notConnected: some View {
        let wakers = flow.controller.agentTrouble == nil ? flow.controller.wakeAgents.map(\.platform.agent) : []
        return Screen {
            title("Yawn isn’t connected to \(flow.present.isEmpty ? flow.controller.wakeAgents.isEmpty ? "an agent" : "an agent on this Mac" : flow.present.count > 2 ? "your agents" : flow.present.names("or")) yet")
            text(flow.phone == .works ? "Your iPhone can wake your Mac, but it might not stay awake for an agent."
                 : !wakers.isEmpty ? "\(wakers.listed()) can wake your Mac, but it might not stay awake for an agent."
                 : "Your Mac might sleep when you close the lid, even if an agent is working.")
            buttons {
                main("Go back") { flow.connectAgents() }
                Button("Done", action: onClose).buttonStyle(QuietButton())
            }
        }
    }

    /// `Stage` draws the picture in front of each line.
    private var ready: some View {
        let rows = LastPage.rows(phoneWakes: flow.phone.map { $0 == .works }, startsWork: flow.remoteStart != nil)
        return VStack(alignment: .leading, spacing: 0) {
            title("Yawn is ready", LastPage.title.size, line: LastPage.title.line, tracking: -1, width: 500).padding(.bottom, LastPage.title.gap)
            ForEach(Array(rows.enumerated()), id: \.element) { i, row in
                HStack(spacing: 10) {
                    Lines(words(row), LastPage.text.size, 800, line: LastPage.text.line, width: 600, most: row == .wakes || row == .phone && flow.phone == .works ? 1.12 : 1.3)
                    if row == .phone, flow.phone == .notYet || flow.phone == .unsure {
                        Button("Set up") { flow.setUpPhone() }.buttonStyle(QuietButton()).fixedSize()
                            .environment(\.textScale, min(textScale, 1.12))
                            .accessibilityLabel("Set up your iPhone")
                    }
                    if row == .phone, let start = flow.remoteStart { remote(start).environment(\.textScale, min(textScale, 1.12)) }
                }
                .frame(height: LastPage.height(row, textScale))
                .padding(.leading, LastPage.indent)
                .modifier(Arriving(at: LastPage.start(i)))
                .padding(.bottom, LastPage.gap)
            }
            main("Done", onClose).environment(\.textScale, min(textScale, 1.12))
                .padding(.top, 10)
                .modifier(Arriving(1))
        }
        .padding(EdgeInsets(top: LastPage.top, leading: LastPage.left, bottom: 0, trailing: 0))
    }

    private func remote(_ start: RemoteStart) -> some View {
        HStack(spacing: 6) {
            ForEach(start.apps, id: \.self) { agent in
                let open = "Open \(RemoteStart.app(agent))"
                Button(start.apps.count > 1 ? RemoteStart.app(agent) : open) { flow.openRemoteControl(for: agent) }.accessibilityLabel(open)
            }
            if start.needsChatGPT { Link("Get ChatGPT", destination: URL(string: "https://openai.com/codex")!) }
        }
        .buttonStyle(QuietButton())
        .fixedSize()
    }

    /// “It” is the Mac in the line above, unless that line is about something else.
    private var mac: String { flow.controller.settings.enabled ? "it" : "your Mac" }

    private func words(_ row: LastPage.Row) -> String {
        switch row {
        case .mac where !flow.controller.settings.enabled: "Staying awake while\nagents work is off"
        case .mac: "Your closed Mac stays awake while\n\(flow.connected.count > 2 ? "an agent" : flow.connected.names("or")) is working"
        case .phone:
            switch flow.phone {
            case .works: flow.remoteStart?.words ?? flow.wakes ?? ""
            case .unsure: "Your iPhone might not wake \(mac)"
            case .later where flow.controller.phoneTrouble == .vpnOrCable: "Your iPhone can’t wake \(mac)\nover a VPN or network cable"
            case .later: "Your iPhone can’t wake \(mac) right now"
            case .notYet, nil: "Your iPhone can’t wake \(mac) yet"
            }
        case .menuBar: "Yawn is in your menu bar"
        case .wakes: flow.wakes ?? ""
        }
    }

    private func failure(_ problem: String) -> some View {
        Screen {
            title(SetupFlow.failed)
            if !problem.isEmpty { text(problem) }
            let isElsewhere = problem.contains("Applications folder")       // Yawn has to be opened again from there
            buttons(onlyQuiet: isElsewhere) {
                if !isElsewhere { main("Try again") { flow.retry() } }
                notNow
            }
        }
    }

    // MARK: - Their parts

    private func title(_ words: String, _ size: Double = 34, line: Double = 36.04, tracking: Double = -0.4, width: Double = column) -> some View {
        Lines(words, size, 900, line: line, tracking: tracking, width: width, most: size > 40 ? LastPage.title.most : 1.15)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused, equals: screen)
            .modifier(Arriving(0))
    }

    private func text(_ words: String, most: Double = 1.3, keepsNames: Bool = true) -> some View {
        Lines(words, 17, 600, line: 23.1, width: Self.column, most: most, keepsNames: keepsNames)
            .padding(.top, 14)
            .modifier(Arriving(1))
    }

    /// They stay where they are when they're no longer needed, so the words above don't move. Without a main button the
    /// quiet one is in line with the words.
    private func buttons(gap: Double = 16, onlyQuiet: Bool = false, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: gap) { content() }
            .padding(EdgeInsets(top: 24, leading: onlyQuiet ? -4 : 0, bottom: 0, trailing: 0))
            .opacity(flow.movesOn ? 0 : 1)
            .environment(\.textScale, min(textScale, 1.12))      // two of them have to fit next to the picture
            .disabled(flow.looksAway || flow.movesOn)
            .accessibilityHidden(flow.movesOn)
            .modifier(Arriving(2))
    }

    private func main(_ label: String, _ action: @escaping () -> Void) -> some View {
        Button(label, action: action).buttonStyle(FatButton()).keyboardShortcut(.defaultAction).fixedSize()
    }

    static func download(_ agent: AgentKind) -> URL {
        let page = switch agent {
        case .claude: "https://claude.com/product/claude-code"
        case .codex: "https://openai.com/codex"
        case .grok: "https://grok.com/product/download#build"
        case .grokBot: "https://grok.com/product/bot"
        case .antigravity: "https://antigravity.google/download"
        case .opencode: "https://opencode.ai/download"
        }
        return URL(string: page)!
    }

    /// The dashed cards in the picture are the buttons.
    private var offers: some View {
        let cards = Cards(AgentKind.suggested.count)
        return ForEach(Array(AgentKind.suggested.enumerated()), id: \.element) { i, agent in
            Link(destination: Self.download(agent)) { Color.clear.frame(width: cards.width + 8, height: cards.width + 8) }
                .environment(\.openURL, OpenURLAction { _ in flow.gets(agent); return .systemAction })
                .buttonStyle(CardButton())
                .onHover { if $0 { picked = agent } else if picked == agent { picked = nil } }
                .help("Get \(agent.name)")
                .accessibilityLabel("Get \(agent.name)")
                .offset(x: cards.places[i].x - cards.width / 2 - 4, y: cards.places[i].y - cards.width / 2 - 4)
        }
    }

    private var notNow: some View {
        Button(flow.isPhoneAgain ? "Close" : "Not now") { flow.skip() }
            .buttonStyle(QuietButton())
            .fixedSize()
            .opacity(flow.movesOn ? 0 : 1)
            .disabled(flow.looksAway || flow.movesOn)
    }
}

private struct Screen<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment: .leading, spacing: 0) { content } }
}

enum PhoneWords {
    static let works = "Your iPhone can wake your Mac"
    /// Shortcuts opens by itself, also for somebody without an iPhone.
    static let reason = "It lets your iPhone wake your Mac."
    static let deleteOld = "Delete your old Wake Mac first."
    static func eachTime(_ app: String) -> String { "Tap Wake Mac each time before you open \(app)." }
    static func automation(_ agents: [AgentKind]) -> String {
        "Opening \(agents.map { RemoteStart.app($0) }.listed("or")) will then wake your Mac too."
    }
    static let noSwitch = "No switch? It needs iOS 27. Wake Mac works without it."
    /// The iPhone opened its list, so it has iOS 27. After another tap this page shows the way there.
    static let pressAgain = "Can’t find the switch? Tap Wake Mac again."
    static let nothing = "Nothing has arrived yet. If your iPhone asks, tap Allow. It needs this Mac’s Apple Account and iCloud Drive on."

    static let add = "Add Wake Mac", openAgain = "Open it again", addAgain = "Add it again", scanAgain = "Scan again", notThere = "I don’t see it"
    /// Without the same Apple Account, the iPhone may not open what this Mac made.
    static let needs = "Your iPhone needs this Mac’s Apple Account, and Wi-Fi and Bluetooth on."
    static let noAirDrop = "AirDrop didn’t work. Your iPhone needs this Mac’s Apple Account, and both need iCloud Sync on in Shortcuts."

    static let newKey = "Do this if someone else could have yours. The old one stops working right away. Delete it, then add the new one. Remove a lost iPhone from your Apple Account first."

    /// Without the laptop there is room for this, so the title doesn't end with "on it" in a line of its own.
    static let wide = 324.0

    static func long(_ part: SetupFlow.PhonePart, _ app: String) -> String {
        switch part {
        case .again: "Wake your Mac from your iPhone"
        case .add: "Click Add Shortcut"
        case .code: "Scan this with your iPhone and tap Add Shortcut"
        case .press: "Open Shortcuts on your iPhone, tap Wake Mac, then Allow"
        case .send: "Click your iPhone, then tap Accept and Add Shortcut on it"
        case .find: "On your iPhone, tap the arrow at the top left, then Automation"
        case .automate: "Turn on Wake Mac, then open \(app)"
        }
    }

    /// For VoiceOver, which can't see the picture.
    static func all(_ part: SetupFlow.PhonePart, _ app: String, _ agents: [AgentKind] = AgentKind.main) -> String {
        switch part {
        case .automate: "\(long(part, app)). The switch is next to Wake Mac on your iPhone. \(automation(agents))"
        case .add, .code: "\(long(part, app)). \(reason)"
        case .again, .press, .send, .find: long(part, app)
        }
    }
}

/// New words slide in from the right, one line after the other.
private struct Arriving: ViewModifier {
    /// The old words are gone after 0.16 seconds.
    private let wait: Double, motion: Animation
    init(_ place: Int) { wait = 0.27 + 0.07 * Double(place); motion = .timingCurve(0.2, 1.25, 0.4, 1, duration: 0.5) }
    /// The lines of the last page, each with its picture.
    init(at wait: Double) { self.wait = wait; motion = LastPage.spring }

    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.settled) private var settled
    @State private var here = false

    func body(content: Content) -> some View {
        content
            .offset(x: here || settled || still ? 0 : 34)
            .opacity(here || settled ? 1 : 0)
            .onAppear {
                withAnimation(still ? .easeInOut(duration: 0.2).delay(0.15) : motion.delay(wait)) { here = true }
            }
    }
}

private struct SettledKey: EnvironmentKey { static let defaultValue = false }
private extension EnvironmentValues {
    var settled: Bool { get { self[SettledKey.self] } set { self[SettledKey.self] = newValue } }
}
