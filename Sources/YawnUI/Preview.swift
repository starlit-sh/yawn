#if DEBUG
import SwiftUI
import YawnCore

/// A pretend app for previews and tests. It touches nothing on the Mac.
@MainActor @Observable final class FakeController: YawnControlling {
    var status: YawnStatus
    var settings = YawnSettings()
    var opensAtLogin = true
    var updatesItself: Bool?
    var accountCannotUpdate = false
    var countsThisMac: Bool?
    var wakeAgents: [WakeAgent] = []
    var offeredAgents: [WakePlatform] = []
    var agentTrouble: PhoneTrouble?
    var steadyAgentTrouble: PhoneTrouble? { agentTrouble }
    var agentAdding = AgentAdding.Page.closed
    var agentWasOpened = false
    var dotsGuide = DotsGuide()
    var agentThatStays: WakePlatform?
    var lostAgents: [WakePlatform] = []
    /// What the buttons about agents did, one after another.
    private(set) var agentClicks: [String] = []
    func addAgent(_ platform: WakePlatform) { agentClicks.append("add \(platform.rawValue)") }
    func openAgentPage() { agentClicks.append("open") }
    func turnDotsGuide(to page: Int) { dotsGuide.turn(to: page) }
    func copyForDots(_ field: DotsGuide.Field) { agentClicks.append("copy \(field)"); dotsGuide.copies(field, at: 0) }
    func tryAgent() { agentClicks.append("try") }
    func answerAgent(allow: Bool) { agentClicks.append(allow ? "allow" : "refuse") }
    func closeAddAgent() { agentClicks.append("close") }
    func removeAgent(_ id: WakeAgent.ID) { agentClicks.append("remove \(id)") }
    var steps: [SetupStep: StepState]
    var helperIsOutdated = false
    var phoneLink: URL?
    var hasPhoneCode = true
    var phoneShortcut: PhoneShortcut?
    /// What each run of the iPhone step sets `phoneShortcut` to, one after another. The last one repeats.
    var shortcuts: [PhoneShortcut] = [.open(mayReplace: false)]
    var lastPhoneAutomation: Date?
    var phoneShowsList = true
    var sendsAutomation = true
    var macOSWarnsAboutYawn = false
    /// Its iPhone opens Claude again and again once the iPhone step is done, as someone does who turned the automation on.
    var opensClaude = false
    private(set) var usedCode = 0
    func shortcutWasAdded() { phoneShortcut = .added }
    var sawShortcut = true
    private(set) var openedAgain = 0
    func openShortcutAgain() { openedAgain += 1; phoneShortcut = .making }
    /// How each `sendShortcut` ends. With none left, macOS's window stays open until the user leaves the page.
    var sendings: [PhoneSending] = []
    private(set) var sent = 0
    private(set) var sendingsEnded = 0
    func sendShortcut() async -> PhoneSending {
        sent += 1
        if !sendings.isEmpty { return sendings.removeFirst() }
        try? await Task.sleep(for: .seconds(3600))
        sendingsEnded += 1
        return .closed
    }
    func useCodeForPhone() { usedCode += 1; shortcuts = [.code] }
    var ownServer: String?
    /// What the next address leads to.
    var serverProblem: ServerProblem?
    func useServer(_ address: String) async -> ServerProblem? {
        if serverProblem == nil { ownServer = address; phoneIsPaired = false }
        return serverProblem
    }
    var phoneIsPaired = false
    var phoneTrouble: PhoneTrouble?
    var steadyPhoneTrouble: PhoneTrouble? { phoneTrouble }
    var phoneIsTaken = false
    var phoneIsLost = false
    var codexIsInTerminal = false
    var claudeIsInTerminal = false
    private(set) var openedRemoteControl: [AgentKind] = []
    func openRemoteControl(for agent: AgentKind) { openedRemoteControl.append(agent) }
    var sleepIsOffElsewhere = false
    var knowsSleepIsOff = false { didSet { sleepTrouble = nil } }
    var sleepTrouble: SleepTrouble?
    private(set) var sleepTurnedOn = 0
    /// Why sleep stays off after `turnSleepBackOn`. Nil if that works.
    var sleepEnds: SleepTrouble?
    func turnSleepBackOn() async {
        if steps[.keepAwake] != .done { await run(.keepAwake) }
        sleepTurnedOn += 1
        sleepTrouble = sleepEnds
        if sleepEnds == nil { sleepIsOffElsewhere = false }
    }
    /// What each `run` ends with, one after another. The last one repeats.
    var results: [SetupStep: [StepState]] = [:]
    var delay = Duration.seconds(1)
    private(set) var ran: [SetupStep] = []
    private(set) var helped: [SetupStep] = []
    private(set) var begun = false
    private(set) var finished = false

    static let link = URL(string: "https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef")!

    init(status: YawnStatus = .init(), steps: [SetupStep: StepState] = [:], phoneLink: URL? = nil) {
        self.status = status
        // Only Claude Code and Codex are on this Mac, unless `steps` has more.
        self.steps = Dictionary(uniqueKeysWithValues: SetupStep.allCases.map { step in (step, AgentKind.newer.contains { $0 == step.agent } ? .notNeeded : .waiting) }).merging(steps) { $1 }
        self.phoneLink = phoneLink
    }

    func run(_ step: SetupStep) async {
        ran.append(step)
        let isMissing = steps[step] == .notNeeded
        if step == .keepAwake { whenAsked() }
        steps[step] = .working
        if delay > .zero { try? await Task.sleep(for: delay) }
        guard !Task.isCancelled else { return }
        var queue = results[step] ?? [isMissing ? .notNeeded : .done]
        steps[step] = queue[0]
        if queue.count > 1 { queue.removeFirst(); results[step] = queue }
        if step == .phone {
            phoneLink = Self.link
            phoneShortcut = shortcuts[0]
            if shortcuts.count > 1 { shortcuts.removeFirst() }
            if opensClaude, steps[.phone] == .done {
                Task { [weak self] in
                    while self != nil {
                        self?.lastPhoneAutomation = Date()
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
        }
    }

    func openHelp(for step: SetupStep) { helped.append(step) }
    var removal = Removal.no
    var removingNeedsPassword = true
    var removalEnds = Removal.done("Now delete the Wake Mac shortcut on your iPhone.")
    /// Called where macOS would ask for the password.
    var whenAsked: () -> Void = {}
    func remove() async { whenAsked(); removal = removalEnds }
    func beginSetup() { begun = true }
    func finishSetup() { finished = true }
    func replaceOtherMac() { phoneIsTaken = false }
    private(set) var newKeys: [Bool] = []
    func setUpPhoneAgain(newKey: Bool) { newKeys.append(newKey); steps[.phone] = .waiting }
    private(set) var phoneStepsClosed = 0
    func closePhoneStep() { phoneStepsClosed += 1 }
    private(set) var skips = 0
    func skipPlannedRuns() { skips += 1; status.nextRun = nil }
    private(set) var quits = 0
    func quit() { quits += 1 }
}

#Preview("Setup") {
    let fake = FakeController()
    fake.results = [.phone: [.needsYou("")]]
    return SetupView(flow: SetupFlow(controller: fake)) {}.environment(\.moving, true)
}

#Preview("Settings") { SettingsView(controller: FakeController()) }
#endif
