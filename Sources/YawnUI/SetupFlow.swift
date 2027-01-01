import Foundation
import Observation
import YawnCore

/// Walks through setup. It starts everything it can by itself, waits for the app's answer, and moves on when a page is
/// done. Some things wait for a button, for example the password. Leaving a page cancels what it started.
@MainActor @Observable final class SetupFlow {
    enum Page: Hashable {
        case welcome, password
        /// Only if something other than Yawn turned sleep off.
        case sleep
        case agents, phone
        /// The agents in the cloud that may wake this Mac. Nobody needs one, so nothing says later that this page was skipped.
        case alwaysOn
        case finish
    }

    /// What the iPhone page asks for, one after the other.
    enum PhonePart: CaseIterable {
        /// Only from Settings, if the iPhone is set up already. Nothing begins before the user presses a button.
        case again
        /// On this Mac, in Shortcuts.
        case add
        /// Instead of `add`, if macOS can't make or send Wake Mac. Only with `hasPhoneCode`.
        case code
        case press
        /// If iCloud doesn't bring Wake Mac to the iPhone. The user clicks the iPhone in macOS's AirDrop window.
        case send
        /// Only if the iPhone doesn't open its list of automations by itself, or no longer shows it.
        case find
        case automate
    }

    struct Pace {
        /// Yawn closes its eyes before macOS asks for the password.
        var lookAway = Duration.seconds(0.4)
        /// Long enough to see what a page is about, even if there is nothing to do.
        var look = Duration.seconds(1)
        var done = Duration.seconds(1.6)
        /// How often to look for a newly installed agent.
        var search = Duration.seconds(3)
        /// How often to try with one that just turned up. A big app may still be on its way to the Applications folder.
        var tries = 6
        /// Connecting usually takes a moment. Codex may hang, and after this the user can go on without it.
        var patience = Duration.seconds(5)
        /// Someone who closed the window in Shortcuts, ChatGPT or Terminal can open it again after this.
        var reopen = Duration.seconds(10)
        /// If no tap on Wake Mac has arrived after this, the button for a missing Wake Mac gets bigger.
        var offer = Duration.seconds(20)
        /// It can take a minute until Wake Mac is on the iPhone.
        var listen = Duration.seconds(60)
    }

    let controller: any YawnControlling
    private(set) var page: Page
    /// The password window is about to open, or open.
    private(set) var looksAway = false
    /// This page is done, and the next one comes in a moment.
    private(set) var movesOn = false
    /// The part of the iPhone page to do now.
    private(set) var phonePart = PhonePart.add
    /// Long enough at this part that something may be wrong. Someone may also just be slow.
    private(set) var isSlow = false
    /// Wake Mac comes with the code. It reads its key from iCloud Drive, and doesn't open the automations.
    private(set) var usesCode = false
    /// How AirDrop ended in this visit, if the user needed it.
    private(set) var airDrop: PhoneSending?
    /// The user has opened Wake Mac in Shortcuts a second time.
    private var openedAgain = false
    /// The user has clicked "Add it again" at the part `press`.
    private var addedAgain = false
    /// The iPhone has an older Wake Mac beside the one that was just added. A tap on that one would count here too.
    private(set) var hasOldWakeMac = false
    /// The iPhone opened its list of automations after the tap on this page.
    @ObservationIgnored private var showsList = false
    /// Progress stars that were earned.
    private(set) var stars: Set<Page> = []
    /// `isPhoneAgain`: only the iPhone page, opened from Settings, and the password before it if that is missing.
    /// `mayMakeNewKey`: the iPhone is set up already, so the page begins with the part `again` and can make a new key.
    let isPhoneAgain: Bool, mayMakeNewKey: Bool
    /// Yawn asks first. While it makes the key, the question stays.
    enum NewKey { case none, asking, wanted, made }
    private(set) var newKey = NewKey.none
    /// The agents this is about. Another one may be left out on purpose.
    private let wanted: [SetupStep]
    /// Only the agents were asked for. What else is missing can wait, except for a helper that doesn't work at all.
    private let isConnectAgain: Bool
    var asksAboutNewKey: Bool { (newKey == .asking || newKey == .wanted) && !movesOn }
    /// Closes the window. For `isPhoneAgain`, which has no last page, and once Yawn was removed.
    @ObservationIgnored var end: () -> Void = {}
    /// The step goes on in another app, and the window stands small beside it.
    enum Elsewhere: Equatable {
        case shortcuts, agent
        /// The page where this agent can be downloaded.
        case browser(AgentKind)
        /// In the settings of an agent's app, from the last page.
        case remoteControl(AgentKind)
        /// Where this agent in the cloud gets connected.
        case cloud(WakePlatform)
        /// Its chat, for the first message.
        case chat(WakePlatform)
        /// In macOS's window for AirDrop, which belongs to Yawn itself.
        case airDrop
    }
    private(set) var sentTo: Elsewhere?
    /// The user never sent the first message, or took too long to connect in the browser. They may be in another app by now, so that
    /// one stays in front. "Open Yawn" in the browser and the menu still bring Yawn back.
    @ObservationIgnored private(set) var endedQuietly = false
    @ObservationIgnored private var wentBack = false
    /// True while a click on "Close" ends it, not after the last tap on the iPhone.
    @ObservationIgnored private(set) var endedByClick = false
    /// Told about changes that VoiceOver should read out.
    @ObservationIgnored var announce: (String) -> Void = { _ in }
    /// The window is on the screen, so its own pillow is the one that looks away from the password.
    @ObservationIgnored var isSeen = false
    /// Gives Yawn time to look away, and then lets macOS ask. `work` returns whether it went well.
    @ObservationIgnored var whileLookingAway: @MainActor (_ inWindow: Bool, _ time: Duration, _ work: @MainActor () async -> Bool) async -> Void = { _, time, work in
        try? await Task.sleep(for: time)
        _ = await work()
    }
    /// A step is over, and the user may still be in another window.
    @ObservationIgnored var cameBack: () -> Void = {}

    @ObservationIgnored private let pace: Pace
    @ObservationIgnored private var entered = ContinuousClock.now
    @ObservationIgnored private var work: [Task<Void, Never>] = []
    @ObservationIgnored private var asking: Task<Void, Never>?
    /// The agents this page has begun to connect. None while it still looks for the first one.
    @ObservationIgnored private var begun: Set<SetupStep> = []
    /// There was no agent, and the one that turns up gets a few tries before setup says that it didn't work.
    private var searches = false
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var closed = false
    /// The last problem or request that VoiceOver read out.
    @ObservationIgnored private var said: String?
    /// The user only entered the password on the last page, when the page about the agents was already over.
    @ObservationIgnored private var isLate = false
    @ObservationIgnored private var wasUpdate = false
    /// The user went back to one page from the last one, so the last page comes next again.
    @ObservationIgnored private var cameFromEnd = false
    /// What comes after the page about sleep. Nil until that page came.
    private var afterSleep: Page?
    /// The iPhone step has begun in this visit. Before that, `controller.phoneShortcut` may be from an earlier one.
    @ObservationIgnored private var phoneBegan = false
    /// `controller.lastPhoneAutomation` when the iPhone step or its part about the automation last began. If it is
    /// different later, a new wake request came that didn't say it was a tap.
    @ObservationIgnored private var automationBefore: Date?
    /// The agents in the cloud with a tick, and the one that is being connected or was the last one.
    private(set) var chosen: Set<WakePlatform> = []
    private(set) var current: WakePlatform?
    /// The user didn't allow this one or went back, while others still wait.
    private(set) var stopped: WakePlatform?
    /// The page that adds an agent in the cloud, as it was before the last change.
    @ObservationIgnored private var adding = AgentAdding.Page.closed
    /// The agents in the cloud that were connected at that time.
    @ObservationIgnored private var hadAgents: Set<WakePlatform> = []
    /// `controller` waits for a new wake request, although the iPhone step was done before.
    @ObservationIgnored private var phoneIsOpen = false

    init(controller: any YawnControlling, pace: Pace = Pace(), page: Page = .welcome, phoneAgain: Bool = false, only: [AgentKind]? = nil) {
        wanted = AgentKind.offered.filter { only?.contains($0) ?? true }.map { SetupStep($0) }
        isConnectAgain = only != nil
        isPhoneAgain = phoneAgain
        mayMakeNewKey = phoneAgain && controller.phoneIsPaired
        self.controller = controller
        self.pace = pace
        self.page = page
        watch()     // Yawn may be removed before setup begins
    }

    // MARK: - What the screens show

    static let failed = "That didn’t work", allowed = "Yawn can keep your Mac awake."
    /// For the pictures.
    @ObservationIgnored var isAdmin = Account.isAdmin

    func isDone(_ step: SetupStep) -> Bool { controller.steps[step] == .done }
    func hasFailed(_ step: SetupStep) -> Bool { if case .failed = controller.steps[step] { true } else { false } }

    /// The agents on this Mac.
    var agents: [SetupStep] { wanted.filter { controller.steps[$0] != .notNeeded } }
    var agentsAreDone: Bool { !agents.isEmpty && agents.allSatisfy(isDone) }

    /// The agents Yawn hears from. One that still has to approve Yawn isn't among them.
    var connected: [AgentKind] { AgentKind.offered.filter { isDone(SetupStep($0)) } }

    /// What the last page says. While Yawn looks away for the password, the old words stay.
    enum Ending { case notAllowed, notConnected, ready }
    var ending: Ending { looksAway || !isDone(.keepAwake) ? .notAllowed : connected.isEmpty ? .notConnected : .ready }

    /// The old helper works, and the password is only for the new one. Once it was entered, the words stay.
    var isUpdate: Bool { looksAway || isDone(.keepAwake) ? wasUpdate : controller.oldHelperWorks }

    /// `later`: the iPhone is set up but can't wake the Mac right now. `unsure`: this Mac can't find the iPhone's key
    /// in iCloud Drive.
    enum PhoneState { case works, later, unsure, notYet }
    /// Nil if this Yawn has no iPhone step.
    var phone: PhoneState? {
        if controller.steps[.phone] == .notNeeded { return nil }
        guard isDone(.phone), !controller.phoneIsTaken, controller.settings.wakesFromPhone else { return .notYet }
        return switch controller.phoneTrouble {
        case nil: .works
        case .noKey: .unsure
        case .noServer, .network, .vpnOrCable, .helper, .macOS: .later
        }
    }

    /// Which agents the iPhone can start, or nil while it can't wake the Mac.
    var remoteStart: RemoteStart? {
        guard phone == .works else { return nil }
        return RemoteStart(connected.filter(AgentKind.main.contains), inTerminal: { [controller] in $0 == .claude ? controller.claudeIsInTerminal : controller.codexIsInTerminal })
    }

    /// The iPhone's automation woke this Mac in this visit. Before that, nobody knows whether the iPhone has it. The Wake
    /// Mac that comes with the code never says whether it was a tap, so with that one nobody ever knows.
    private(set) var appWakes = false

    /// What wakes the Mac, or nil while the iPhone can't. Only an app of an agent that is connected is named.
    var wakes: String? {
        guard phone == .works else { return nil }
        let main = connected.filter(AgentKind.main.contains), apps = (main.isEmpty ? connected : main).prefix(2).map(RemoteStart.app)
        return "Your Mac wakes up when you \(appWakes && !apps.isEmpty ? "open\n\(apps.listed("or"))" : "tap\nWake Mac") on your iPhone"
    }

    /// The pages with a progress star.
    var pages: [Page] {
        if isPhoneAgain { return [] }
        var all: [Page] = controller.steps[.phone] == .notNeeded ? [.password, .sleep, .agents] : [.password, .sleep, .agents, .phone]
        if isMissing(.alwaysOn) || stars.contains(.alwaysOn) { all.append(.alwaysOn) }
        return all.filter { $0 == page || !canWait($0) && ($0 != .sleep || isMissing(.sleep) || afterSleep != nil) }
    }

    /// What went wrong on this page.
    var problem: String? {
        if page == .agents, searches { return nil }
        let steps: [SetupStep] = switch page {
        case .password, .finish: [.keepAwake]
        case .agents: agents
        case .phone: [.phone]
        case .welcome, .sleep, .alwaysOn: []
        }
        for step in steps { if case .failed(let text) = controller.steps[step] { return text.curly } }
        return nil
    }

    /// What could help, once a part takes long. If Yawn isn't connected to its server, it isn't the iPhone's fault that
    /// no tap arrived. The other troubles only matter during sleep.
    var help: String? {
        guard isSlow, !movesOn else { return nil }
        return switch phonePart {
        case .press: controller.phoneTrouble == .noServer ? PhoneTrouble.noServer.text : usesCode ? PhoneWords.nothing
            : airDrop == .notPossible ? PhoneWords.noAirDrop : airDrop != nil ? PhoneWords.needs : nil
        case .send: PhoneWords.needs
        case .automate where showsList: PhoneWords.pressAgain
        case .find, .automate: PhoneWords.noSwitch
        case .again, .add, .code: nil
        }
    }

    /// Wake Mac may not be on the iPhone. The button is there from the start, because nobody can know how long iCloud takes.
    var canSend: Bool { phonePart == .press && !usesCode }

    /// Only the user said that it was added. There may just be an older one, so the button adds it again first and sends it after that.
    var addsAgain: Bool { canSend && !controller.sawShortcut && !addedAgain && airDrop == nil }

    /// The agents that are on this Mac. Nobody needs to hear about the others.
    var present: [AgentKind] { AgentKind.offered.filter { controller.steps[SetupStep($0)] != .notNeeded } }

    /// Whose apps to open on the iPhone. That is about the newer agents only if the user has nothing else.
    var onPhone: [AgentKind] {
        let first = present.filter(AgentKind.main.contains)
        return !first.isEmpty ? first : present.isEmpty ? AgentKind.main : present
    }

    /// The app to open on the iPhone. Someone who only has Codex uses it in ChatGPT.
    var phoneApp: String { RemoteStart.app(onPhone[0]) }

    /// Yawn may not notice that the shortcut was added, or can't know that a part is done.
    var hasNext: Bool {
        switch phonePart {
        case .add: if case .open(let mayReplace) = controller.phoneShortcut { mayReplace || openedAgain } else { false }
        case .code, .find: true
        case .send: isSlow      // macOS says when it's sent, but maybe not on every Mac
        case .again, .press, .automate: false
        }
    }

    /// What only the user can do on this page.
    var request: String? {
        let step: SetupStep? = switch page {
        case .agents: agents.first { if case .needsYou = controller.steps[$0] { true } else { false } }
        case .phone: .phone
        case .welcome, .password, .sleep, .alwaysOn, .finish: nil
        }
        if let step, case .needsYou(let text) = controller.steps[step] { return text }
        return nil
    }

    /// Whether this visit is at the page for these agents, or still comes to it.
    func connects(_ agents: [AgentKind]) -> Bool { !isPhoneAgain && ![.phone, .alwaysOn].contains(page) && agents.allSatisfy(wanted.compactMap(\.agent).contains) }

    // MARK: - What the buttons do

    /// The button on the first screen.
    func begin() {
        controller.beginSetup()
        start()
    }

    /// Goes to the first page that isn't done, or to `page`.
    func start(at page: Page? = nil) {
        if closed { closed = false; watch() }
        if isPhoneAgain { return go(to: isDone(.keepAwake) ? .phone : .password) }
        for page in [Page.password, .agents, .phone] where !isMissing(page) { stars.insert(page) }
        if let page { go(to: page) } else { goOn(to: next(after: .welcome)) }
        // macOS still asks, from before this window was closed or from the menu.
        if self.page == .password, controller.steps[.keepAwake] == .working { enterPassword() }
    }

    func enterPassword() {
        guard asking == nil, !movesOn, controller.removal == .no else { return }
        if page == .finish { isLate = true }
        wasUpdate = isUpdate
        looksAway = true
        asking = Task { [controller] in
            await lookAway { await controller.run(.keepAwake) }
            guard !Task.isCancelled else { return }
            asking = nil
            looksAway = false
            switch controller.steps[.keepAwake] {
            case .done:
                page = .password
                update()
            case .failed:
                page = .password
                said = nil      // it may end the same way
                update()
            default:            // the user pressed Cancel
                skip()
            }
        }
    }

    private func lookAway(_ work: () async -> Void) async {
        await whileLookingAway(isSeen, pace.lookAway) { [controller] in
            guard !Task.isCancelled else { return false }
            await work()
            return controller.steps[.keepAwake] == .done
        }
    }

    func turnSleepBackOn() {
        guard page == .sleep, asking == nil else { return }
        said = nil      // it may end the same way
        looksAway = !isDone(.keepAwake)     // the helper was lost meanwhile, and a new one needs the password
        asking = Task { [controller, looksAway] in
            if looksAway { await lookAway { await controller.turnSleepBackOn() } } else { await controller.turnSleepBackOn() }
            guard !Task.isCancelled else { return }
            asking = nil
            self.looksAway = false
            update()
        }
    }

    func leaveSleepOff() {
        guard page == .sleep, asking == nil else { return }
        controller.knowsSleepIsOff = true
        leave()
    }

    /// Runs what failed on this page again.
    func retry() {
        if page == .password || page == .finish { return enterPassword() }
        if page == .phone, phonePart == .add { show(.add) }     // "Open it again" comes later here too
        run()
        said = nil      // it may end the same way
    }

    func useThisMac() {
        controller.replaceOtherMac()
        guard phonePart == .again else { return run() }     // from Settings nothing has begun yet
        if controller.hasPhoneCode { showCode() } else { addShortcut() }
    }

    func next() {
        guard page == .phone, !movesOn, hasNext else { return }
        switch phonePart {
        case .add: controller.shortcutWasAdded()
        case .code: show(.press)
        case .send: sent(.sent)
        case .find: show(.automate)
        case .again, .press, .automate: break
        }
    }

    /// Makes the shortcut and opens it in Shortcuts, also if the user closed that window.
    func addShortcut() {
        guard page == .phone, !movesOn else { return }
        usesCode = false
        if phonePart == .add { openedAgain = true }
        show(.add)
        run()
    }

    /// With the same key, so one that was added after all still works.
    func addAgain() {
        guard page == .phone, addsAgain, !movesOn else { return }
        addedAgain = true
        addShortcut()
        controller.openShortcutAgain()
    }

    /// The backup if iCloud is slow or off: the same Wake Mac with AirDrop. A second one on the iPhone does no harm.
    func sendShortcut() {
        guard page == .phone, phonePart == .press, !usesCode, !movesOn else { return }
        show(.send)
        sentTo = .airDrop
        sending = Task { [weak self, pace, controller] in
            // This window gets out of the way first, and there is a moment to read it.
            try? await Task.sleep(for: pace.look)
            guard !Task.isCancelled else { return }
            let end = await controller.sendShortcut()
            guard !Task.isCancelled, let self, phonePart == .send, !movesOn else { return }
            cameBack()
            if end == .notPossible, controller.hasPhoneCode { showCode() } else { sent(end) }
        }
    }

    private func sent(_ end: PhoneSending) {
        airDrop = end
        show(.press)
    }

    /// The backup without AirDrop, also to show the code again.
    func showCode() {
        guard page == .phone, !movesOn else { return }
        usesCode = true
        show(.code)
        run()
    }

    private func show(_ part: PhonePart, after news: String? = nil) {
        listening?.cancel()
        if part != .send { sending?.cancel() }
        phonePart = part
        if part != .add, part != .send { sentTo = nil }
        // The iPhone may not have been there, or this Mac can't send anything. So say at once what is needed.
        isSlow = part == .press && (airDrop == .closed || airDrop == .notPossible)
        // VoiceOver goes to the new title by itself, and would read it twice.
        let words = [news, PhoneWords.all(part, phoneApp, onPhone), part == .press && hasOldWakeMac ? PhoneWords.deleteOld : nil, help].compactMap { $0 }.joined(separator: ". ")
        if words != PhoneWords.long(part, phoneApp) { announce(words) }
        guard !isSlow else { return }
        listening = Task { [weak self, pace, usesCode, airDrop] in
            try? await Task.sleep(for: part == .add ? pace.reopen : part == .press && !usesCode && airDrop == nil ? pace.offer : pace.listen)
            guard let self, !Task.isCancelled, page == .phone, !movesOn, problem == nil else { return }
            isSlow = true
            if let help { announce(help) }
        }
    }

    func askAboutNewKey(_ asks: Bool = true) {
        guard mayMakeNewKey, newKey == (asks ? .none : .asking), !movesOn else { return }
        newKey = asks ? .asking : .none
    }

    /// Shuts out whoever has a copy of the old one.
    func makeNewKey() {
        guard newKey == .asking, !movesOn else { return }
        newKey = .wanted
        run()
    }

    func skip() {
        endedByClick = true
        leave()
        endedByClick = false
    }

    /// The button that opens ChatGPT or Terminal.
    func openCodex() {
        go(elsewhere: .agent)
        controller.openHelp(for: .codex)
    }

    /// A click on a row of the page about agents in the cloud. Nothing opens yet.
    func choose(_ agent: WakePlatform) {
        guard canChoose(agent) else { return }
        if chosen.remove(agent) == nil { chosen.insert(agent) }
    }

    func canChoose(_ agent: WakePlatform) -> Bool {
        page == .alwaysOn && controller.offeredAgents.count > 1 && !controller.agentAdding.isGoingOn && agent != current && !isConnected(agent)
    }

    /// The ones with a tick that still have to be connected, in the order of the list.
    var waiting: [WakePlatform] { controller.offeredAgents.filter { chosen.contains($0) && $0 != current && !isConnected($0) } }

    /// "Connect". The others follow with `goOnAdding`.
    func connect(_ agent: WakePlatform) {
        guard page == .alwaysOn, !controller.agentAdding.isGoingOn, !isConnected(agent) else { return }
        chosen.insert(agent)
        (current, stopped) = (agent, nil)
        controller.addAgent(agent)
    }

    /// Leaves this one as it is, connected or not. The next one follows, or the next page.
    func goOnAdding() {
        if let first = waiting.first {
            if let current { chosen.remove(current) }
            connect(first)
        } else { skip() }
    }

    /// "Back" in the small window. macOS may not know yet that this click was in Yawn.
    func stopAdding() {
        wentBack = true
        controller.closeAddAgent()
    }

    /// The page may say that one was added a moment before it is on the list.
    func isConnected(_ agent: WakePlatform) -> Bool { controller.wakeAgents.contains { $0.platform == agent } || controller.agentAdding.added == agent }

    /// The buttons on the last page that open the settings of an agent's app.
    func openRemoteControl(for agent: AgentKind) {
        guard page == .finish else { return }
        go(elsewhere: .remoteControl(agent))
        controller.openRemoteControl(for: agent)
    }

    private func go(elsewhere place: Elsewhere) {
        sentTo = place
        isSlow = false
        listening?.cancel()
        // After a while, the small window offers to open that place again. The user may have closed it, or had to sign
        // in there first and never saw the settings.
        listening = Task { [weak self, pace] in
            try? await Task.sleep(for: pace.reopen)
            guard let self, !Task.isCancelled, sentTo == place else { return }
            isSlow = true
        }
    }

    /// Yawn can't see whether the user turned it on, so they say when they are done.
    func comeBack() {
        guard case .remoteControl = sentTo else { return }
        listening?.cancel()
        (sentTo, isSlow) = (nil, false)
    }

    /// Before the browser opens with the page of an agent.
    func gets(_ agent: AgentKind) { sentTo = .browser(agent) }

    /// The buttons on the last page. Both come back to it.
    func connectAgents() { goBack(to: .agents) }

    func setUpPhone() {
        guard page == .finish else { return }
        if isDone(.phone) {
            phoneIsOpen = true
            controller.setUpPhoneAgain(newKey: false)
        }
        goBack(to: .phone)
    }

    private func goBack(to page: Page) {
        guard self.page == .finish else { return }
        cameFromEnd = true
        go(to: page)
    }

    /// Also for the window's red button. If the helper and an agent are set up by then, setup counts as finished.
    func close() {
        closed = true
        if !isPhoneAgain, page != .finish, ending == .ready { controller.finishSetup() }
        stop()
        closePhone()
    }

    private func closePhone() {
        if isPhoneAgain || phoneIsOpen { controller.closePhoneStep() }
        phoneIsOpen = false
    }

    // MARK: - Moving on

    /// Waking from the iPhone and turning sleep back on need the helper, so those pages only come after the password.
    private func isNeeded(_ page: Page) -> Bool { isMissing(page) && (![.phone, .sleep, .alwaysOn].contains(page) || isDone(.keepAwake)) && !canWait(page) }

    private func canWait(_ page: Page) -> Bool {
        isConnectAgain && isMissing(page) && ([.phone, .sleep, .alwaysOn].contains(page) || page == .password && controller.oldHelperWorks)
    }

    private func isMissing(_ page: Page) -> Bool {
        switch page {
        case .password: !isDone(.keepAwake) && controller.steps[.keepAwake] != .notNeeded
        case .sleep: controller.sleepIsOffElsewhere && !controller.knowsSleepIsOff
        case .agents: !agentsAreDone
        case .phone: !isDone(.phone) && controller.steps[.phone] != .notNeeded
        case .alwaysOn: !controller.offeredAgents.isEmpty && controller.wakeAgents.isEmpty
        case .welcome, .finish: true
        }
    }

    private func next(after page: Page) -> Page {
        let order: [Page] = [.welcome, .password, .agents, .phone, .alwaysOn, .finish]
        return order.drop { $0 != page }.dropFirst().first(where: isNeeded) ?? .finish
    }

    private func leave() {
        if page == .finish { return stop() }
        if isPhoneAgain {
            if page == .password, isDone(.keepAwake) { return go(to: .phone) }
            stop()
            return end()
        }
        if cameFromEnd {
            cameFromEnd = false
            closePhone()
            return goOn(to: .finish)
        }
        if page == .sleep { return go(to: afterSleep ?? next(after: .password)) }
        goOn(to: next(after: isLate && page == .password ? .agents : page))
    }

    /// If sleep is turned off, the page about that comes before `page`. Another app may turn sleep off again a little
    /// later, and then the page about it comes once more.
    private func goOn(to page: Page) {
        guard isNeeded(.sleep) else { return go(to: page) }
        afterSleep = page
        stars.remove(.sleep)
        go(to: .sleep)
    }

    private func go(to page: Page) {
        stop()
        self.page = page
        entered = .now
        (adding, hadAgents) = (.closed, [])
        if page == .finish { controller.finishSetup() }
        if page == .phone {
            (usesCode, phoneBegan, openedAgain, addedAgain, hasOldWakeMac, showsList, airDrop) = (false, false, false, false, false, false, nil)
            // Added in an earlier visit, only the first tap is missing.
            if mayMakeNewKey { phonePart = .again } else { show(controller.phoneShortcut == .added && !isDone(.phone) ? .press : .add) }
        }
        run()
    }

    private func stop() {
        if page == .alwaysOn { controller.closeAddAgent() }
        work.forEach { $0.cancel() }
        work = []
        asking?.cancel()
        asking = nil
        listening?.cancel()
        sending?.cancel()
        sentTo = nil
        (endedQuietly, wentBack) = (false, false)
        (chosen, current, stopped) = ([], nil, nil)
        isSlow = false
        looksAway = false
        movesOn = false
    }

    private func run() {
        guard !movesOn else { return }
        work.forEach { $0.cancel() }
        work = []
        begun = []
        searches = false
        if page != .phone { sentTo = nil }
        switch page {
        case .agents:
            if agents.isEmpty { return search() }
            connect()
            waitForAgents()
        case .phone:
            if phonePart == .again, newKey != .wanted { return }
            if isPhoneAgain { controller.setUpPhoneAgain(newKey: newKey == .wanted) }
            if usesCode { controller.useCodeForPhone() }
            phoneBegan = false
            automationBefore = controller.lastPhoneAutomation
            // Shortcuts comes by itself, so there is a moment to read this first.
            let wait = phonePart == .add && sentTo == nil && problem == nil ? pace.look : .zero
            work.append(Task { [weak self, controller] in
                if wait > .zero { try? await Task.sleep(for: wait) }
                guard !Task.isCancelled else { return }
                self?.phoneBegan = true
                if self?.phonePart == .add { self?.sentTo = .shortcuts }
                await controller.run(.phone)
            })
        case .welcome, .password, .sleep, .alwaysOn, .finish: break
        }
        update()
    }

    private func connect() {
        for step in agents where !isDone(step) && begun.insert(step).inserted {
            work.append(Task { [controller] in await controller.run(step) })
        }
    }

    private func waitForAgents() {
        isSlow = false
        listening?.cancel()
        listening = Task { [weak self, pace] in
            try? await Task.sleep(for: pace.patience)
            guard let self, !Task.isCancelled, page == .agents, !movesOn else { return }
            isSlow = true
        }
    }

    /// Setup continues by itself once an agent is installed.
    private func search() {
        searches = true
        work.append(Task { [weak self, pace, controller, wanted] in
            var tries = 0
            while !Task.isCancelled, tries < pace.tries, self?.wanted.contains(where: { self?.isLeft($0) == true }) == true {
                self?.waitForAgents()
                for step in wanted where self?.isLeft(step) == true { await controller.run(step) }
                if self?.agents.isEmpty == false { tries += 1 }
                try? await Task.sleep(for: pace.search)
            }
            guard !Task.isCancelled, let self else { return }
            if !wanted.contains(where: isLeft) { return run() }
            searches = false
            update()
        })
    }

    private func isLeft(_ step: SetupStep) -> Bool { if case .failed = controller.steps[step] { true } else { agents.isEmpty } }

    private func watch() {
        withObservationTracking {
            _ = (controller.steps, controller.sleepIsOffElsewhere, controller.phoneShortcut, controller.lastPhoneAutomation, controller.phoneShowsList, controller.removal, controller.agentAdding, controller.wakeAgents)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                self.watch()
                self.update()
            }
        }
    }

    private func update() {
        if controller.removal.isOver { return end() }     // Yawn was removed from Settings, and has its last page there
        guard !movesOn, asking == nil else { return }
        if page == .agents, !begun.isEmpty { connect() }       // one may turn up while another waits for its approval
        if page == .agents, searches, request != nil {      // an agent is installed now and needs approval, and the user may still be in the browser
            searches = false
            sentTo = nil
            cameBack()
        }
        if page == .phone, mayMakeNewKey, phoneBegan, case .open(mayReplace: true) = controller.phoneShortcut { hasOldWakeMac = true }
        switch page {
        case .password where isDone(.keepAwake): finish(Self.allowed)
        case .sleep where !controller.sleepIsOffElsewhere:
            stars.insert(.sleep)
            leave()
        case .alwaysOn: followAdding()
        case .agents where agentsAreDone: finish("Connected.", after: pace.look)
        case .phone where controller.steps[.phone] == .notNeeded: leave()
        case .phone where phonePart == .find || phonePart == .automate:
            if controller.lastPhoneAutomation != automationBefore {     // another tap only counts if Wake Mac came with the code
                appWakes = !usesCode
                finish(PhoneWords.works)
            }
            else if showsList, !controller.phoneShowsList { showsList = false; show(.find) }       // there is a pop-up now instead of the list
        case .phone where isDone(.phone) && phonePart != .again && controller.phoneShowsList && !saidNothing: showSwitch()
        case .phone where isDone(.phone) && (phonePart != .again || newKey == .wanted): finish(works)
        case .phone where newKey == .wanted && phoneBegan && request != nil:
            newKey = .made
            show(.add)
            if isOpenInShortcuts { sentTo = .shortcuts }
            update()
        case .phone where phonePart == .add && phoneBegan && controller.phoneShortcut == .added:
            cameBack()
            show(.press)
        case .phone where phonePart == .press && phoneBegan && !usesCode && isOpenInShortcuts:      // it was added once, but is gone
            sentTo = .shortcuts
            show(.add)
        case .phone where phonePart == .add && phoneBegan && controller.phoneShortcut == .code:
            usesCode = true
            show(.code)
        default:
            let trouble = page == .sleep ? controller.sleepTrouble.map { MenuWords.sleepIsOff($0).text } : nil
            let news = trouble ?? problem.map { $0.isEmpty ? Self.failed : $0 } ?? (page == .agents ? request.map { "\(SetupView.approve) \($0)" } : nil)
            if problem != nil { sentTo = nil }
            if let news, news != said { announce(news) }
            said = news
        }
    }

    /// The window is small beside the browser while the user is there, and comes back with the question and at the end.
    private func followAdding() {
        let have = Set(controller.wakeAgents.map(\.platform)), gone = hadAgents.subtracting(have)
        hadAgents = have
        // Removed in Settings. Then this page can't go on about it.
        if let added = controller.agentAdding.added, gone.contains(added) { controller.closeAddAgent() }
        chosen.subtract(gone)
        let before = adding
        adding = controller.agentAdding
        if !have.isEmpty { stars.insert(.alwaysOn) } else if !gone.isEmpty { stars.remove(.alwaysOn) }
        guard adding != before else { return }
        if let agent = adding.connecting { (current, stopped) = (agent, nil) }      // Settings can connect one too
        if adding == .closed, let agent = current {
            // The question about what comes next is only for one that isn't connected. Otherwise the list is there again.
            if isConnected(agent) || gone.contains(agent) { chosen.remove(agent) } else if !waiting.isEmpty { stopped = agent }
            if stopped == nil { current = nil }
        }
        endedQuietly = switch (before, adding) {
        case (.trying, .closed): !wentBack
        case (.steps, .failed(.notFinished, _)): true
        default: false
        }
        wentBack = false
        sentTo = switch adding {
        case .steps(let agent, _): .cloud(agent)
        case .trying(let agent): .chat(agent)
        default: nil
        }
        if adding.isEnd(of: before) { cameBack() }
    }

    private var isOpenInShortcuts: Bool { if case .open = controller.phoneShortcut { true } else { false } }

    /// The first wake request on this page didn't say that it was a tap. The Wake Mac that comes with the code never
    /// says so. With the one that Yawn makes, the iPhone is older than iOS 27 and has no such automation, or the
    /// automation is on already.
    private var saidNothing: Bool { controller.lastPhoneAutomation != automationBefore }

    /// The star is the answer to the tap, and what to do on the iPhone comes at the same moment.
    private func showSwitch() {
        stars.insert(.phone)
        cameBack()
        automationBefore = controller.lastPhoneAutomation
        showsList = true
        show(.automate, after: PhoneWords.works)
    }

    /// This Mac's macOS can't make a Wake Mac with its automation. The one that comes with the code has it.
    var tapsEachTime: Bool { !controller.sendsAutomation && !usesCode }
    private var works: String { tapsEachTime ? "\(PhoneWords.works). \(PhoneWords.eachTime(phoneApp))" : PhoneWords.works }

    private func finish(_ words: String, after least: Duration = .zero) {
        movesOn = true
        sending?.cancel()
        sentTo = nil
        if page != .password { cameBack() }     // after macOS's window that already happened, see `AroundPassword`
        announce(words)
        let page = page, isLast = page != .phone || phonePart == .find || phonePart == .automate || !usesCode && (saidNothing || !controller.sendsAutomation)
        if least == .zero { stars.insert(page) }
        work.append(Task { [weak self, pace, entered] in
            try? await Task.sleep(until: entered + least)
            guard !Task.isCancelled else { return }
            self?.stars.insert(page)
            // The iPhone's star takes a moment to reach the Mac, and there is a sentence to read.
            try? await Task.sleep(for: page == .phone ? pace.done * (self?.tapsEachTime == true ? 2.5 : 1.6) : pace.done)
            guard !Task.isCancelled, let self else { return }
            if isLast { return leave() }
            movesOn = false
            automationBefore = controller.lastPhoneAutomation
            show(.find)
        })
    }

    #if DEBUG
    /// Shows a moment without running anything.
    func showForPicture(looksAway: Bool = false, movesOn: Bool = false, stars: Set<Page> = [], part: PhonePart = .add, isSlow: Bool = false,
                        usesCode: Bool = false, airDrop: PhoneSending? = nil, newKey: NewKey = .none, sentTo: Elsewhere? = nil, showsList: Bool = false,
                        chosen: Set<WakePlatform> = [], current: WakePlatform? = nil, stopped: WakePlatform? = nil) {
        (self.chosen, self.current, self.stopped) = (chosen, current, stopped)
        self.showsList = showsList
        self.sentTo = sentTo
        self.airDrop = airDrop
        self.newKey = newKey
        phonePart = part
        self.isSlow = isSlow
        self.usesCode = usesCode
        self.looksAway = looksAway
        self.movesOn = movesOn
        self.stars = stars
    }
    #endif
}
