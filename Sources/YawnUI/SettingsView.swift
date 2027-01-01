import SwiftUI
import YawnCore

/// The places on the left, with the pillow below them, and on the right the settings of the open place.
struct SettingsView: View {
    enum Place: CaseIterable {
        case agents, phone, cloud, limits, yawn

        var title: String {
            switch self {
            case .agents: "Agents"
            case .phone: "iPhone"
            case .cloud: "Cloud agents"
            case .limits: "Battery and heat"
            case .yawn: "Yawn"
            }
        }
    }

    let controller: any YawnControlling
    var phoneSteps = PhoneSteps()

    static let counting = "Once a day, Yawn sends its version, so we know how many people use it."
    /// Only true for a helper before version 6. A test says when this can go.
    static let oldHelper = "\(MenuWords.update). Until then, your Mac sleeps when it gets hot."

    static let wakes = "Let my iPhone wake this Mac"
    static let taken = "Your iPhone already wakes another Mac."
    /// Set up before, and then its key was lost. Also after moving to another server.
    static let lost = "Your iPhone can’t wake this Mac anymore. Click “Set up”."
    static let cannotUpdate = "Yawn can’t update itself from this account."

    @State var place = Place.agents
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
    /// The question before Wake Mac gets a new key is open.
    @State var asksAboutNewKey = false
    /// The page for the user's own server is open.
    @State var opensServer = false
    /// What is in the field, if that isn't the server in use.
    @State var newServer: String?
    @State var serverProblem: ServerProblem?
    @State private var triesServer = false
    @State private var stage = SettingsStage()
    @FocusState private var menuFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.textScale) var u
    @Environment(\.moving) private var seen
    @AccessibilityFocusState private var titleFocused: Bool

    var column: Double { 430 * u }
    private var top: Double { 50 + 3 * u }
    /// The words of a title stand on the same line as those of the first row.
    private var titleTop: Double { 50 - 5.5 * u }
    /// The first place is as high as the second row.
    private var placesTop: Double { 50 + 46 * u }
    /// Where the places end.
    private var pillowTop: Double { placesTop + PlaceMenu.row * u * Double(places.count) }
    /// Always the same, whatever is in it, so the window never changes its size. In whole points like a window's, or a thin line of
    /// the window behind it would show at the edge.
    private var height: Double { min((SettingsStage.height * u).rounded(.up), room.height.rounded(.down)) }
    private var width: Double { (44 + PlaceMenu.width * u + 81 + column).rounded(.up) }

    private var on: Bool { controller.settings.enabled }
    /// The limits also count while a wake request from the iPhone or an agent in the cloud keeps the Mac awake.
    var limitsCount: Bool { on || phoneIsOurs && controller.settings.wakesFromPhone || !controller.wakeAgents.isEmpty }
    private var phoneIsOurs: Bool { controller.phoneIsPaired && !controller.phoneIsTaken }

    private var places: [Place] {
        Place.allCases.filter { $0 == .phone ? hasPhone : $0 == .cloud ? hasWakeAgents : true }
    }
    /// False in a copy without an iPhone part.
    private var hasPhone: Bool { controller.steps[.phone] != .notNeeded }

    /// Whether one of the sentences there says that something is wrong. Settings opens at the agents, so nobody would see it.
    func hasTrouble(_ place: Place) -> Bool {
        switch place {
        case .agents: false
        case .phone: phoneIsOurs ? controller.phoneTrouble != nil : controller.phoneIsPaired || controller.phoneIsLost && controller.settings.wakesFromPhone
        case .cloud: controller.agentTrouble != nil || controller.agentThatStays != nil || !controller.lostAgents.isEmpty
        case .limits: limitsCount && helperIsTooOld
        case .yawn: controller.updatesItself == nil && controller.accountCannotUpdate
        }
    }
    private var open: Place { places.contains(place) ? place : .agents }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                title("Settings")
                    .padding(.leading, PlaceMenu.indent * u)
                    .frame(height: placesTop - titleTop, alignment: .top)
                PlaceMenu(places: places, chosen: open, troubled: Set(places.filter(hasTrouble)), focus: $menuFocused, choose: go)
            }
            .padding(EdgeInsets(top: titleTop, leading: 22, bottom: 0, trailing: 22))
            .frame(height: height, alignment: .top)
            .opacity(isAsking ? 0 : 1)
            .disabled(isAsking)
            .background { SettingsScene(stage: stage, mood: mood, settings: controller.settings, holds: holds, below: pillowTop, isAway: phoneSteps.flow != nil) }
            // An opacity of 0 hides something from VoiceOver too. `accessibilityHidden(false)` would bring back what is hidden inside.
            ZStack(alignment: .topLeading) {
                settings
                    .opacity(page == .settings ? 1 : 0)
                    .offset(x: page == .settings || still ? 0 : -34)
                    .disabled(page != .settings)
                if page == .server, let server = controller.ownServer {
                    serverPage(server).transition(comesIn)
                } else if page == .agent {
                    agentPage.transition(comesIn)
                } else if page == .newKey {
                    newKeyPage.transition(comesIn)
                } else if ![.settings, .phone].contains(page) {
                    question.transition(comesIn)
                }
            }
            .frame(width: column, height: height, alignment: .topLeading)
            .padding(EdgeInsets(top: 0, leading: 43, bottom: 0, trailing: 38))
        }
        .frame(width: width, alignment: .leading)
        .background(Sky(scheme).back)
        .foregroundStyle(Sky(scheme).text)
        .animation(still ? .easeOut(duration: 0.2) : page == .phone ? .easeOut(duration: 0.18) : .spring(response: 0.4, dampingFraction: 0.8).delay(phoneSteps.isLeaving ? 0.16 : 0), value: page)
        .overlay { steps }
        .onAppear { menuFocused = true }
        // Also when a browser brings the question.
        .onChange(of: controller.agentAdding, initial: true) { if controller.agentAdding != .closed { place = .cloud } }
        // What had the keyboard is gone.
        .onChange(of: page == .settings) { if page == .settings { menuFocused = true } }
    }

    private var comesIn: AnyTransition { still ? .opacity : .offset(x: 34).combined(with: .opacity) }

    /// The iPhone's steps lie over Settings, which has made room for them.
    private var steps: some View {
        ZStack {
            if let flow = phoneSteps.flow {
                SetupWindow(flow: flow, fit: phoneSteps.fit, onClose: {})
                    .environment(\.overSettings, .init(stage: phoneSteps.stage, isLeaving: phoneSteps.isLeaving, margin: max(0, PhoneSteps.corner(in: size).x)))
                    .allowsHitTesting(!phoneSteps.isLeaving)
                    // The pillow comes from Settings and goes back there. Only the small window has no way for it.
                    .transition(still || flow.sentTo != nil ? .opacity : .identity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: phoneSteps.flow == nil)
    }
    private var size: CGSize { .init(width: width, height: height) }

    private enum Page: Equatable { case settings, server, agent, newKey, phone, question, removing, over(String, [String]) }
    private var page: Page {
        if phoneSteps.isOpen { return .phone }
        return switch controller.removal {
        case .no: isRemoving ? .removing : open == .cloud && controller.agentAdding != .closed ? .agent : asking ? .question : open != .phone ? .settings : asksAboutNewKey && phoneIsOurs ? .newKey : opensServer && offersServer ? .server : .settings
        case .running: .removing
        case .done(let sentence): .over("Yawn is removed", [sentence])
        case .left(let left): .over("Almost done", left)
        }
    }

    private var isAsking: Bool { ![.settings, .server, .agent, .newKey].contains(page) }

    private func go(_ new: Place) {
        // The open place leads back from the page for the server.
        if new == open { closeServer() }
        asksAboutNewKey = false
        place = new
    }

    private var mood: SettingsStage.Mood {
        switch page {
        case .settings, .server, .agent, .newKey, .phone: on ? .awake : .off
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

    /// Not an iPhone that wakes nothing.
    var holds: SettingsStage.Prop? {
        switch open {
        case .phone: controller.settings.wakesFromPhone && !controller.phoneIsTaken ? .phone : nil
        case .limits: .battery(Double(controller.settings.batteryFloor) / 100)
        case .cloud: SettingsStage.hasRoomForCloud(u, height: height, below: pillowTop) ? .cloud(peeking) : nil
        case .agents, .yawn: nil
        }
    }

    /// The connected agents, or else all that can be.
    private var peeking: [WakePlatform] {
        let connected = Set(controller.wakeAgents.map(\.platform))
        return WakePlatform.allCases.filter((connected.isEmpty ? Set(controller.offeredAgents) : connected).contains)
    }

    // MARK: - Settings

    private var settings: some View {
        // Only a very small screen needs the bar. It is beside the rows.
        ViewThatFits(in: .vertical) {
            rows.padding(.bottom, 16)
            ScrollView { rows.padding(.bottom, 16).padding(.trailing, SteadyBar.width).background(SteadyBar()) }
        }
        .frame(width: column + SteadyBar.width, height: height - top - (open == .phone || open == .yawn ? 18 + 24 * u : 0), alignment: .topLeading)
        .padding(.top, top)
        .frame(height: height, alignment: .top)
        .overlay(alignment: .bottomLeading) { atTheBottom { links } }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 12 * u) {
            switch open {
            case .agents: agentRows
            case .phone: phoneRows
            case .cloud: cloudRows
            case .limits: limitRows
            case .yawn: yawnRows
            }
        }
        .frame(width: column, alignment: .leading)
    }

    @ViewBuilder private var agentRows: some View {
        switched("Keep my Mac awake while agents work", bind(\.enabled))
        wait(.agent).modifier(Off(!on))
        with(Self.cannotTell(AgentKind.offered.filter { controller.steps[SetupStep($0)] == .done })) { switched("Show when an agent needs you", bind(\.popsUp)) }
    }

    /// Only if that goes for all of them. The switch is also about what Yawn itself has to say, so it stays.
    static func cannotTell(_ agents: [AgentKind]) -> String? {
        guard !agents.isEmpty, agents.allSatisfy([.antigravity, .opencode].contains) else { return nil }
        return agents.count > 1 ? "\(agents.names()) don’t tell Yawn when they need you." : "\(agents[0].name) doesn’t tell Yawn when it needs you."
    }

    @ViewBuilder private var phoneRows: some View {
        // If the iPhone can't wake this Mac any more, the user can give it up here. Otherwise the menu would
        // never stop asking to finish setup.
        with(phoneIsOurs ? controller.phoneTrouble?.text : controller.phoneIsPaired ? Self.taken : hasTrouble(.phone) ? Self.lost : nil) {
            if phoneIsOurs || controller.phoneIsLost {
                switched(Self.wakes, bind(\.wakesFromPhone))
            } else {
                HStack(spacing: 10) {
                    RowTitle(Self.wakes).frame(maxWidth: .infinity, alignment: .leading).accessibilityHidden(true)
                    PillButton(words: "Set up") { setUpPhone() }.accessibilityLabel("Set up iPhone")
                }
            }
        }
        if phoneIsOurs {
            Group {
                heading("Stay awake after")
                Group {
                    wait(.tap)
                    if controller.sendsAutomation { wait(.open) }
                }
                .padding(.leading, inset)
            }
            .modifier(Off(!controller.settings.wakesFromPhone))
        }
        if offersServer, let server = controller.ownServer, !server.isEmpty {
            HStack(spacing: 24 * u) {
                RowTitle(Self.ownServer).fixedSize().accessibilityHidden(true)
                TextButton(words: server) { opensServer = true }.accessibilityLabel(Self.ownServer).accessibilityValue(server)
            }
        }
    }

    @ViewBuilder private var limitRows: some View {
        Group {
            heading("Let it sleep anyway when").padding(.top, 5 * u)
            Group {
                choice("Battery drops to", \.batteryFloor, [10, 15, 20, 30, 40, 50]) { "\($0)%" }
                with(helperIsTooOld ? Self.oldHelper : nil, width: column - inset) {
                    choice("The Mac gets", \.heatLimit, [.serious, .critical]) { $0 == .critical ? "Very hot" : "Hot" }
                }
            }
            .padding(.leading, inset)
        }
        .modifier(Off(!limitsCount))
    }
    /// For what the user chose. It stops at "Hot".
    private var helperIsTooOld: Bool { controller.helperIsOutdated && controller.settings.heatLimit == .critical }

    @ViewBuilder private var yawnRows: some View {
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

    @ViewBuilder private var links: some View {
        switch open {
        case .phone:
            if phoneIsOurs || controller.phoneIsLost {
                Button(phoneIsOurs ? "Set up again" : "Set up") { setUpPhone() }.accessibilityLabel(phoneIsOurs ? "Set up iPhone again" : "Set up iPhone")
            }
            if phoneIsOurs { Button("Lost your iPhone?") { asksAboutNewKey = true } }
            if offersServer, controller.ownServer?.isEmpty == true { Button("Use your own server…") { opensServer = true } }
        case .yawn: Button("Remove Yawn…") { needsPassword = controller.removingNeedsPassword; asking = true }
        case .agents, .cloud, .limits: EmptyView()
        }
    }

    private func atTheBottom(@ViewBuilder _ links: () -> some View) -> some View {
        // A link has 4 around it for the line that shows the keyboard.
        HStack(spacing: 16, content: links).buttonStyle(QuietButton(size: 14)).padding(EdgeInsets(top: 0, leading: -4, bottom: 18, trailing: 0))
    }

    private func setUpPhone(newKey: Bool = false) {
        guard !YawnWindows.goesOnInSetup(newKey: newKey) else { return }
        asksAboutNewKey = false
        phoneSteps.open(controller, newKey: newKey, from: stage, size: size)
    }

    private var newKeyPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            asked("Replace Wake Mac?")
            paragraphs([PhoneWords.newKey, WakeAgentWords.disconnects(controller)].compactMap { $0 })
            HStack(spacing: 16) {
                Button("Replace it") { setUpPhone(newKey: true) }.buttonStyle(FatButton(fill: Brand.pink, text: .black))
                Button("Cancel") { asksAboutNewKey = false }.buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
            }
            .padding(.top, 24)
        }
        .padding(.top, titleTop)
        .frame(width: column, height: height, alignment: .topLeading)
        .onAppear { titleFocused = true }
    }

    // MARK: - The server

    /// Nearly nobody needs it, so there is only a link until they have one. It has a page of its own, because the window has
    /// no room for the field below everything else about the iPhone.
    private var offersServer: Bool { controller.ownServer != nil && hasPhone }

    private func serverPage(_ server: String) -> some View {
        VStack(alignment: .leading, spacing: 12 * u) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(Self.ownServer).font(.fat(22 * u)).tracking(NSFont.fatTracking(22) - 0.3).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Link("How to make one", destination: Self.howTo).buttonStyle(QuietButton(size: 14)).padding(.trailing, -4)
            }
            .frame(height: 34 * u)
            LineField(label: Self.ownServer, prompt: "https://", text: Binding { newServer ?? server } set: {
                guard !triesServer, $0 != newServer ?? server else { return }
                (newServer, serverProblem) = ($0 == server ? nil : $0, nil)
            }, submit: useServer)
            .onExitCommand(perform: closeServer)        // the field keeps Escape from the button
            HStack(alignment: .top, spacing: 10) {
                Lines(serverProblem?.text ?? keysAreLost ?? "", 13, 600, line: 17, width: column - 160 * u)
                    .frame(maxWidth: .infinity, minHeight: 34 * u, alignment: .leading)
                PillButton(words: triesServer ? "Trying…" : newServer?.isEmpty == true ? "Use Yawn’s" : "Use it", action: useServer)
                    .modifier(Off(newServer == nil))
                    .disabled(triesServer)
            }
            .padding(.top, 5)       // room for the line around the field
        }
        .frame(width: column)
        .padding(.top, top)
        .frame(height: height, alignment: .top)
        .overlay(alignment: .bottomLeading) {
            atTheBottom { Button("Cancel", action: closeServer).keyboardShortcut(.cancelAction).disabled(triesServer).opacity(triesServer ? 0 : 1) }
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
            if controller.ownServer != before { setUpPhone() }
        }
    }

    // MARK: - Parts of a row

    private struct Off: ViewModifier {
        let off: Bool
        init(_ off: Bool) { self.off = off }
        func body(content: Content) -> some View { content.disabled(off).compositingGroup().opacity(off ? 0.35 : 1).animation(.easeOut(duration: 0.2), value: off) }
    }

    var inset: Double { 20 * u }

    /// The beginning of a sentence that goes on in the rows below it.
    func heading(_ words: String) -> some View { RowTitle(words).frame(height: 24 * u).accessibilityAddTraits(.isHeader) }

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

    private func choice<Value: Hashable & Comparable>(_ title: String, spoken: String? = nil, _ path: WritableKeyPath<YawnSettings, Value>,
                                                      _ values: [Value], _ name: @escaping (Value) -> String) -> some View {
        Choice(title: title, spoken: spoken, value: bind(path), values: Self.offered(values, controller.settings[keyPath: path]), name: name)
    }

    private func wait(_ wait: Wait) -> some View { choice(wait.title, spoken: wait.spoken, wait.setting, wait.choices, minutes) }

    /// A value set some other way still has its place between the others.
    static func offered<Value: Hashable & Comparable>(_ values: [Value], _ current: Value) -> [Value] {
        Set(values).union([current]).sorted()
    }

    // MARK: - Adding an agent in the cloud

    private var agentPage: some View {
        AddAgentPage(controller: controller, title: { AnyView(asked($0)) }, paragraphs: { AnyView(sentencesThatFit($0)) }, mayAllow: mayAllowAgent)
            // The title stays beside "Settings", however long the text below it is.
            .padding(EdgeInsets(top: titleTop, leading: 0, bottom: 18, trailing: 0))
            .frame(width: column, height: height, alignment: .topLeading)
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
        .padding(.vertical, 40)
        .frame(width: column, height: height, alignment: .leading)
        .onAppear { titleFocused = true }
        .onChange(of: page) {       // another title, so VoiceOver has to be sent there again
            titleFocused = false
            Task { titleFocused = true }
        }
    }

    private func asked(_ title: String) -> some View {
        self.title(title).accessibilityFocused($titleFocused)
    }

    private func title(_ words: String) -> some View {
        Lines(words, 34, 900, line: 36, tracking: -0.4, width: 400 * u).accessibilityAddTraits(.isHeader)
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
