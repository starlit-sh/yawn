import SwiftUI
import YawnCore

/// Everything at once, in groups. The page for the user's own server and the question before removing Yawn take their place.
struct SettingsView: View {
    let controller: any YawnControlling

    static let counting = "Once a day, Yawn sends its version, so we know how many people use it."
    /// The helper stops at 10% and at the chosen heat whatever the charger does.
    static let limits = "The battery limit counts when unplugged. At 10%, or as soon as it gets this hot, your Mac may sleep even on the charger."

    /// Only true for a helper before version 6. A test says when this can go.
    static let oldHelper = "\(MenuWords.update). Until then, your Mac sleeps when it gets hot."

    static let wakes = "Let my iPhone wake this Mac"
    static let taken = "Your iPhone already wakes another Mac."
    static let cannotUpdate = "Yawn can’t update itself from this account."

    /// The question before removing Yawn is open. From then on `controller.removal` says how far it is.
    @State var asking = false
    /// From the click on, so the pillow has looked away before macOS asks for the password.
    @State private var isRemoving = false
    /// Looked up once, when the question opens. Otherwise the sentence about the password would
    /// vanish during the removal.
    @State private var needsPassword = true
    /// `PasswordAnswers.count` when the removal began.
    @State private var answersBefore = 0
    /// The largest the window can be.
    var room = NSScreen.main?.visibleFrame.insetBy(dx: 5, dy: 5).size ?? .init(width: 1430, height: 800)
    /// For pictures and tests: the question about an agent is there for longer than a second.
    var mayAllowAgent = false
    /// The user asked for the field.
    @State var opensServer = false
    /// What is in the field, if that isn't the server in use.
    @State var newServer: String?
    @State var serverProblem: ServerProblem?
    @State private var triesServer = false
    @State private var stage = SettingsStage()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.textScale) var u
    @Environment(\.moving) private var seen
    @AccessibilityFocusState private var titleFocused: Bool

    private var column: Double { 436 * u }
    /// The space beside the columns, from 0 to 1. On a small screen there is less.
    private var space: Double { min(1, (room.width - 2 * column) / 172) }
    /// Large text on a small screen has room for only one column.
    private var isWide: Bool { space > 0.45 }
    private var side: Double { isWide ? 54 * space : 54 }
    private var gap: Double { isWide ? 64 * space : 0 }

    private var on: Bool { controller.settings.enabled }
    /// The limits also count while a wake request from the iPhone or an agent in the cloud keeps the Mac awake.
    var limitsCount: Bool { on || phoneIsOurs && controller.settings.wakesFromPhone || !controller.wakeAgents.isEmpty }
    private var phoneIsOurs: Bool { controller.phoneIsPaired && !controller.phoneIsTaken }

    var body: some View {
        // The settings stay in place, so the window keeps its size. An opacity of 0 hides them from VoiceOver too.
        settings
            .opacity(page == .settings ? 1 : 0)
            .offset(x: page == .settings || still ? 0 : -34)
            .disabled(page != .settings)
            .overlay(alignment: isWide ? .leading : .topLeading) {
                // Beside the big pillow. Without room for that, the title is beside the small one, and the rest below it.
                Group {
                    if page == .server, let server = controller.ownServer { serverPage(server) } else if page == .agent { agentPage } else if page != .settings { question }
                }
                .frame(width: column, alignment: .leading)
                .padding(EdgeInsets(top: isWide ? 40 : header - 72 * u, leading: side, bottom: isWide ? 40 : 14, trailing: 0))
                .transition(comesIn)
            }
            .overlay(alignment: .topLeading) {
                heading("Settings", 40).padding(EdgeInsets(top: 100, leading: side, bottom: 0, trailing: 0)).opacity(page == .settings ? 1 : 0)
                    .accessibilitySortPriority(5)
            }
            .background(alignment: .trailing) {
                SettingsScene(stage: stage, mood: mood, settings: controller.settings, isBig: isWide && page != .settings).frame(width: column + side)
            }
            .background(Sky(scheme).back)
            .foregroundStyle(Sky(scheme).text)
            .animation(still ? .easeOut(duration: 0.2) : .spring(response: 0.4, dampingFraction: 0.8), value: page)
    }

    private var comesIn: AnyTransition { still ? .opacity : .offset(x: 34).combined(with: .opacity) }

    private enum Page: Equatable { case settings, server, agent, question, removing, over(String, [String]) }
    private var page: Page {
        switch controller.removal {
        case .no: isRemoving ? .removing : controller.agentAdding != .closed ? .agent : asking ? .question : opensServer && offersServer ? .server : .settings
        case .running: .removing
        case .done(let sentence): .over("Yawn is removed", [sentence])
        case .left(let left): .over("Almost done", left)
        }
    }

    private var mood: SettingsStage.Mood {
        switch page {
        case .settings, .server, .agent: on ? .awake : .off
        case .question: .sad
        case .removing: Self.moodWhileRemoving(needsPassword, answersBefore)
        case .over: .crying
        }
    }

    /// If the password is needed, the pillow looks away until macOS has its answer. If macOS never asks, it does so
    /// until the removal has ended.
    static func moodWhileRemoving(_ needsPassword: Bool, _ answersBefore: Int) -> SettingsStage.Mood {
        needsPassword && PasswordAnswers.shared.count == answersBefore ? .asking : .crying
    }

    // MARK: - Settings

    /// With the usual space, with less of it, or as much as there is room for.
    private var settings: some View {
        Room(tallest: room.height) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(width: 1, height: header)
                ViewThatFits(in: .vertical) {
                    groups(51, 6)
                    groups(30, 4)
                    groups(20, 3)
                    groups(14, 2)
                    ScrollView { groups(20, 3, bar: SteadyBar.width).background(SteadyBar()) }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
    /// Above the groups are the title and the pillow. They never scroll.
    private var header: Double { SettingsStage.header + 5 + 10 * (u - 1) }

    private func groups(_ between: Double, _ spacing: Double, bar: Double = 0) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if isWide {
                // Two groups beside each other begin at the same height, also when one above them has gotten longer.
                Grid(alignment: .topLeading, horizontalSpacing: gap, verticalSpacing: between) {
                    // VoiceOver would read from left to right, and so from one group to the other and back.
                    GridRow {
                        agentRows(spacing).accessibilitySortPriority(4)
                        if hasPhone { phoneRows(spacing).accessibilitySortPriority(3) } else { yawnRows(spacing).accessibilitySortPriority(1) }
                    }
                    GridRow {
                        limitRows(spacing).accessibilitySortPriority(2)
                        if hasPhone { yawnRows(spacing).accessibilitySortPriority(1) }
                    }
                    if hasWakeAgents { GridRow { wakeAgentRows(spacing, 3, 2 * column + gap).accessibilitySortPriority(0.5).gridCellColumns(2) } }
                }
            } else {
                VStack(alignment: .leading, spacing: between) { agentRows(spacing); if hasPhone { phoneRows(spacing) }; limitRows(spacing); yawnRows(spacing); if hasWakeAgents { wakeAgentRows(spacing, 1, column) } }
            }
            links.padding(.top, between * 0.5)
        }
        .padding(EdgeInsets(top: 0, leading: side, bottom: 0, trailing: side - bar))
    }

    private func agentRows(_ spacing: Double) -> some View {
        group("Agents", spacing) {
            switched("Keep my Mac awake while agents work", bind(\.enabled))
            wait(.agent).modifier(Off(!on))
            with(Self.cannotTell(AgentKind.offered.filter { controller.steps[SetupStep($0)] == .done })) { switched("Show when an agent needs you", bind(\.popsUp)) }
        }
    }

    /// Only if that goes for all of them. The switch is also about what Yawn itself has to say, so it stays.
    static func cannotTell(_ agents: [AgentKind]) -> String? {
        guard !agents.isEmpty, agents.allSatisfy([.antigravity, .opencode].contains) else { return nil }
        return agents.count > 1 ? "\(agents.names()) don’t tell Yawn when they need you." : "\(agents[0].name) doesn’t tell Yawn when it needs you."
    }

    /// False in a copy without an iPhone part.
    private var hasPhone: Bool { controller.steps[.phone] != .notNeeded }

    private func phoneRows(_ spacing: Double) -> some View {
        group("iPhone", spacing) {
            // If the iPhone can't wake this Mac any more, the user can give it up here. Otherwise the menu would
            // never stop asking to finish setup.
            with(phoneIsOurs ? controller.phoneTrouble?.text : controller.phoneIsPaired ? Self.taken : nil) {
                if phoneIsOurs || controller.phoneIsLost {
                    switched(Self.wakes, bind(\.wakesFromPhone))
                } else {
                    HStack(spacing: 10) {
                        RowTitle(Self.wakes).frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
                        PillButton(words: "Set up", action: setUpPhone).accessibilityLabel("Set up iPhone")
                    }
                }
            }
            if phoneIsOurs {
                Group {
                    wait(.tap)
                    if controller.sendsAutomation { wait(.open) }
                }
                .modifier(Off(!controller.settings.wakesFromPhone))
            }
        } beside: {
            if phoneIsOurs || controller.phoneIsLost {
                Button(phoneIsOurs ? "Set up again" : "Set up", action: setUpPhone).accessibilityLabel(phoneIsOurs ? "Set up iPhone again" : "Set up iPhone")
            }
        }
    }

    private func limitRows(_ spacing: Double) -> some View {
        group("Let it sleep anyway when", spacing) {
            choice("Battery drops to", \.batteryFloor, [10, 15, 20, 30, 40, 50]) { "\($0)%" }
            with(controller.helperIsOutdated && controller.settings.heatLimit == .critical ? Self.oldHelper : nil, Self.limits) {
                choice("The Mac gets", \.heatLimit, [.serious, .critical]) { $0 == .critical ? "Very hot" : "Hot" }
            }
        }
        .modifier(Off(!limitsCount))
    }

    private func yawnRows(_ spacing: Double) -> some View {
        group("Yawn", spacing) {
            switched("Open Yawn when your Mac starts", Binding { controller.opensAtLogin } set: { controller.opensAtLogin = $0 })
            Choice(title: "Theme", value: bind(\.theme), values: Theme.allCases, name: \.name, goesRound: true)
            if let updates = controller.updatesItself {
                switched("Update Yawn automatically", Binding { updates } set: { controller.updatesItself = $0 })
            } else if controller.accountCannotUpdate {
                sentence(Self.cannotUpdate)
            }
            if let counts = controller.countsThisMac {
                with(Self.counting) { switched("Count this Mac", Binding { counts } set: { controller.countsThisMac = $0 }) }
            }
        }
    }

    private var links: some View {
        HStack(spacing: gap) {
            if let server = controller.ownServer, offersServer {
                Button(server.isEmpty ? "Use your own server…" : "\(Self.ownServer): \(server)") { opensServer = true }
                    .truncationMode(.middle)
                    .accessibilityLabel(server.isEmpty ? "Use your own server…" : Self.ownServer).accessibilityValue(server)
                    .frame(maxWidth: column, alignment: .leading)
            }
            Spacer(minLength: 0)
            Button("Remove Yawn…") { needsPassword = controller.removingNeedsPassword; asking = true }.fixedSize()
        }
        // Each has 4 around it for the line that shows the keyboard.
        .buttonStyle(QuietButton(size: 14)).frame(width: (isWide ? 2 * column + gap : column) + 8, alignment: .leading).padding(.horizontal, -4).padding(.bottom, 11)
    }

    private func setUpPhone() { YawnWindows.showSetup(controller, phoneAgain: true) }

    // MARK: - The server

    /// Nearly nobody needs it, so there is only a link. It opens a page of its own, so the window keeps its size.
    private var offersServer: Bool { controller.ownServer != nil && hasPhone }

    private func serverPage(_ server: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                asked(Self.ownServer)
                if let words = serverProblem?.text ?? keysAreLost { paragraphs([words]) }
            }
            // Room for two lines, so the field doesn't move when a sentence comes or goes.
            .frame(minHeight: isWide ? 82 * u + 14 : 0, alignment: .bottomLeading)
            LineField(label: Self.ownServer, prompt: "https://", text: Binding { newServer ?? server } set: {
                guard !triesServer, $0 != newServer ?? server else { return }
                (newServer, serverProblem) = ($0 == server ? nil : $0, nil)
            }, submit: useServer)
            .onExitCommand(perform: closeServer)        // the field keeps Escape from the button
            .padding(.top, 24)
            HStack(spacing: 16) {
                Button(triesServer ? "Trying…" : newServer?.isEmpty == true ? "Use Yawn’s" : "Use it", action: useServer)
                    .buttonStyle(FatButton())
                    .modifier(Off(newServer == nil))
                    .disabled(triesServer)
                Button("Cancel", action: closeServer).keyboardShortcut(.cancelAction).disabled(triesServer).opacity(triesServer ? 0 : 1)
                Spacer(minLength: 0)
                Link("How to make one", destination: Self.howTo).padding(.trailing, -4)
            }
            .buttonStyle(QuietButton())
            .padding(.top, 24)
        }
    }

    /// What has to be added again after a move.
    private var keysAreLost: String? {
        let lost = [phoneIsOurs ? Self.addAgain : nil, WakeAgentWords.addAgain(controller, too: phoneIsOurs)].compactMap { $0 }
        return lost.isEmpty ? nil : lost.joined(separator: " ")
    }

    private func closeServer() {
        guard !triesServer else { return }
        (opensServer, newServer, serverProblem) = (false, nil, nil)
    }

    static let ownServer = "Your own server"
    /// The part of the README about it.
    static let howTo = URL(string: "https://github.com/starlit-sh/yawn#your-own-server")!
    static let addAgain = "You’ll have to add Wake Mac to your iPhone again."

    private func useServer() {
        guard let address = newServer, !triesServer else { return }
        triesServer = true
        serverProblem = nil
        Task {
            let before = controller.ownServer
            serverProblem = await controller.useServer(address)
            triesServer = false
            if let serverProblem { return VoiceOver.say(serverProblem.text) }
            (newServer, opensServer) = (nil, false)
            if controller.ownServer != before { YawnWindows.showSetup(controller, phoneAgain: true) }
        }
    }

    // MARK: - Parts of a group

    private struct Off: ViewModifier {
        let off: Bool
        init(_ off: Bool) { self.off = off }
        func body(content: Content) -> some View { content.disabled(off).compositingGroup().opacity(off ? 0.35 : 1).animation(.easeOut(duration: 0.2), value: off) }
    }

    private func heading(_ words: String, _ size: Double) -> some View {
        Text(words).font(.fat(size * u)).tracking(NSFont.fatTracking(size) - 0.3).lineLimit(1).accessibilityAddTraits(.isHeader)
    }

    func group(_ title: String, _ spacing: Double, width: Double? = nil, @ViewBuilder _ rows: () -> some View, @ViewBuilder beside: () -> some View = { EmptyView() }) -> some View {
        VStack(alignment: .leading, spacing: 8 * u) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                heading(title, 22).frame(maxWidth: .infinity, alignment: .leading)
                beside().buttonStyle(QuietButton(size: 14)).padding(.vertical, -8).padding(.trailing, -4)
            }
            VStack(alignment: .leading, spacing: spacing * u, content: rows)
        }
        .frame(width: width ?? column, alignment: .leading)
        .focusSection()
    }

    func sentence(_ words: String, width: Double? = nil) -> some View { Lines(words, 13, 600, line: 17, width: width ?? column) }

    /// A row with sentences about it right below.
    func with(_ words: String?..., width: Double? = nil, @ViewBuilder row: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2 * u) {
            row()
            ForEach(words.compactMap { $0 }, id: \.self) { sentence($0, width: width).padding(.bottom, 4 * u) }
        }
    }

    private func bind<Value>(_ path: WritableKeyPath<YawnSettings, Value>) -> Binding<Value> {
        Binding { controller.settings[keyPath: path] } set: { controller.settings[keyPath: path] = $0 }
    }

    private func switched(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { RowTitle(title) }.toggleStyle(StarSwitch())
    }

    private func choice<Value: Hashable & Comparable>(_ title: String, _ path: WritableKeyPath<YawnSettings, Value>,
                                                      _ values: [Value], _ name: @escaping (Value) -> String) -> some View {
        Choice(title: title, value: bind(path), values: Self.offered(values, controller.settings[keyPath: path]), name: name)
    }

    private func wait(_ wait: Wait) -> some View { choice(wait.title, wait.setting, wait.choices, minutes) }

    /// A value set some other way still has its place between the others.
    static func offered<Value: Hashable & Comparable>(_ values: [Value], _ current: Value) -> [Value] {
        Set(values).union([current]).sorted()
    }

    // MARK: - Adding an agent in the cloud

    private var agentPage: some View {
        AddAgentPage(controller: controller, title: { AnyView(asked($0)) }, paragraphs: { AnyView(paragraphs($0)) }, mayAllow: mayAllowAgent)
            .onAppear { titleFocused = true }
            .onChange(of: controller.agentAdding) {
                titleFocused = false
                Task { titleFocused = true }
            }
    }

    // MARK: - Removing

    private var question: some View {
        VStack(alignment: .leading, spacing: 0) {
            if case .over(let title, let sentences) = page {
                asked(title)
                sentencesThatFit(sentences.map(\.curly))
                Button("Done", action: controller.quit).buttonStyle(FatButton()).keyboardShortcut(.defaultAction).padding(.top, 24)
            } else {
                asked("Remove Yawn from this Mac?")
                paragraphs(["Your Mac goes to sleep as usual again. Yawn’s settings are deleted, "
                    + "it’s taken out of your agents’ settings, and the app moves to the Trash."
                    + (needsPassword ? Account.isAdmin ? " macOS asks for your password." : " An administrator has to enter their password." : "")])
                HStack(spacing: 16) {
                    Button(page == .removing ? "Removing…" : "Remove Yawn", action: remove)
                        .buttonStyle(FatButton(fill: Brand.pink, text: .black))
                        .disabled(controller.steps[.keepAwake] == .working)       // one password at a time
                    Button("Cancel") { asking = false }.buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
                        .opacity(page == .removing ? 0 : 1)
                }
                .disabled(page == .removing)
                .padding(.top, 24)
            }
        }
        .onAppear { titleFocused = true }
        .onChange(of: page) {       // another title, so VoiceOver has to be sent there again
            titleFocused = false
            Task { titleFocused = true }
        }
    }

    /// The small pillow is to the right of it, so a title there has two lines rather than a long one.
    private func asked(_ title: String) -> some View {
        Lines(title, 34, 900, line: 36, tracking: -0.4, width: isWide ? 400 * u : column - 194).accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
            .frame(minHeight: isWide ? 0 : 72 * u, alignment: .bottomLeading)
    }

    private func paragraphs(_ texts: [String]) -> some View {
        VStack(alignment: .leading, spacing: 14) { ForEach(texts, id: \.self) { Lines($0, 17, 600, line: 23, width: 400 * u) } }.padding(.top, 14)
    }

    /// Nearly always one or two. If a lot went wrong they scroll, and "Done" stays in the window.
    private func sentencesThatFit(_ texts: [String]) -> some View {
        ViewThatFits(in: .vertical) {
            paragraphs(texts)
            ScrollView { paragraphs(texts).frame(maxWidth: .infinity, alignment: .leading).background(SteadyBar()) }
        }
    }

    private func remove() {
        isRemoving = true
        answersBefore = PasswordAnswers.shared.count
        Task {
            await YawnPopUp.whileLookingAway(inWindow: seen, worked: { $0 }) { await controller.remove(); return controller.removal != .no }
            (asking, isRemoving) = (false, false)
            // The window may have been closed meanwhile.
            if controller.removal.isOver, !YawnWindows.settingsAreOpen { YawnWindows.showSettings(controller) }
        }
    }
}
