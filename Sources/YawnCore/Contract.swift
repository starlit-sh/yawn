import Foundation

// The types and protocols that Yawn's modules share.

public enum AgentKind: String, Codable, CaseIterable, Sendable {
    case claude, codex, grok, antigravity, opencode
    /// Works in the cloud and only runs commands on this Mac. Yawn finds those by itself, so there is nothing to connect.
    case grokBot

    /// The two that Yawn began with. Most of what watches them is only about these.
    public static let main: [AgentKind] = [.claude, .codex]
    /// Each of these has a type of its own that connects it, see `AgentConnecting`.
    public static let newer: [AgentKind] = [.grok, .antigravity, .opencode]
    /// All that can be connected, so not Grok Bot.
    public static let allCases = main + newer
    /// The agents that Yawn connects, in the order setup shows them. Without its line, an agent isn't connected and appears nowhere.
    public static let offered: [AgentKind] = [
        .claude,
        .codex,
        .grok,
        .antigravity,
        .opencode,
    ]
    /// Setup offers these if there is none yet.
    public static let suggested = offered.filter { $0 != .opencode }
    public var name: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .grok: "Grok Build"
        case .opencode: "OpenCode"
        case .grokBot: "Grok Bot"
        }
    }
}

extension [String] {
    /// "a, b and c"
    public func listed(_ last: String = "and") -> String { count < 2 ? first ?? "" : "\(dropLast().joined(separator: ", ")) \(last) \(self[count - 1])" }
}

extension [AgentKind] {
    /// "Claude Code, Codex and Grok Build"
    public func names(_ last: String = "and") -> String { map(\.name).listed(last) }
}

/// One Claude Code or Codex conversation on this Mac.
public struct AgentSession: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable { case working, waitingForUser }
    public var id: String
    public var agent: AgentKind
    public var state: State
    /// When it entered this state. For `waitingForUser` the grace period counts from here.
    public var since: Date
    /// Commands and subagents it started that are still running. More than zero counts as busy.
    public var runningCommands: Int
    /// Set while a question to the user is open.
    public var question: AgentQuestion?
    /// The agent's process or chat has ended, so nobody can answer it any more. It is only listed so that the grace
    /// period still applies.
    public var hasEnded: Bool
    /// When the agent will continue by itself, for example with `/loop` or once a usage limit resets. Only known for
    /// Claude Code. A date may already be in the past.
    public var runs: [Date]
    public init(id: String, agent: AgentKind, state: State, since: Date, runningCommands: Int = 0, question: AgentQuestion? = nil,
                hasEnded: Bool = false, runs: [Date] = []) {
        self.id = id; self.agent = agent; self.state = state; self.since = since; self.runningCommands = runningCommands
        self.question = question; self.hasEnded = hasEnded; self.runs = runs
    }
}

/// Watches Claude Code and Codex. A session that has ended stays in the list for up to an hour, marked with `hasEnded`.
/// One whose agent died in the middle of its work disappears.
public protocol AgentMonitoring: Sendable {
    /// While an agent is working, repeats the list at least once a minute, as a sign of life.
    func sessions() -> AsyncStream<[AgentSession]>
    /// Checks the agents now. Nil if the monitor can't do that or isn't running.
    func look() async -> [AgentSession]?
}

extension AgentMonitoring {
    public func look() async -> [AgentSession]? { nil }
}

extension AgentSession {
    /// The id of the one session that stands for all of an agent's processes that send no events. Whether they are
    /// working is judged by their commands and by how busy they are.
    public static func guess(_ agent: AgentKind) -> String { "\(agent.rawValue)-processes" }
    var isGuessed: Bool { id == Self.guess(agent) }
    /// It works, or a command it started still runs.
    public var isBusy: Bool { state == .working || runningCommands > 0 }
}

public enum HookStatus: Equatable, Sendable {
    case agentMissing, notInstalled, outdated, installed
    /// Codex asks the user to review and trust new hooks once.
    case needsTrust
    /// The hooks are installed, but the agent works without sending Yawn any events.
    case silent
}

/// Adds Yawn's hooks to an agent's settings without touching anything else in them.
public protocol HookInstalling: Sendable {
    func status(of agent: AgentKind) -> HookStatus
    func install(for agent: AgentKind) throws
    func uninstall(for agent: AgentKind) throws
    /// Call once at launch. Brings hooks from an older Yawn up to date, and adds none. It may run Codex for a moment,
    /// like `install` and `uninstall`, so never call these on the main thread.
    func refresh()
}

public enum BlockerStatus: Equatable, Sendable {
    case ready
    case notInstalled
    /// From an earlier Yawn. It still works, and `prepare` replaces it.
    case outdated
    case unavailable(String)
}

public enum BlockerError: Error, Equatable {
    /// The helper answers but doesn't hold the Mac awake now, because one of its safety limits is reached or
    /// because it couldn't turn normal sleep off.
    case refused
    /// The helper only holds the Mac awake for the user on screen. That is another user now, or nobody, for example at
    /// the login window.
    case notOnScreen
    /// The user didn't give the password when macOS asked for it, or macOS is asking already.
    /// That means "not now" and isn't a failure.
    case cancelled
}

/// Keeps the Mac awake with the lid closed. In the app, Yawn's root helper does that, so the comments here call it "the
/// helper". Normal sleep must come back within 30 s if Yawn dies or hangs.
public protocol SleepBlocking: Sendable {
    func status() async -> BlockerStatus
    /// Installs the helper, or replaces one that is old or doesn't answer. macOS then asks for the password. Safe to
    /// call again.
    func prepare() async throws
    /// True holds the Mac awake and false releases it. Repeat true at least every 10 s: that also tells the
    /// helper that Yawn is still there. Throws `BlockerError.refused` or `notOnScreen` if the helper won't hold,
    /// and other errors if it doesn't answer.
    func setBlocked(_ blocked: Bool) async throws
    /// Like `setBlocked(true)`, but the helper refuses from this heat on. Anything below `critical` counts as
    /// `serious`.
    func hold(until heat: Heat) async throws
    /// Puts the Mac to sleep. Only call this with the lid closed. If Yawn still holds the Mac awake, that ends first.
    func sleepNow() async throws
    /// Has macOS wake the Mac once at this time. Nil cancels that. Repeat this now and then, because the wake is also
    /// cancelled when Yawn quits or the helper stops. Fails if the time has passed or is more than 8 days away.
    func setWake(_ date: Date?) async throws
}

extension SleepBlocking {
    public func hold(until heat: Heat) async throws { try await setBlocked(true) }
    public func setWake(_ date: Date?) async throws {}
}

public enum Heat: Int, Codable, Comparable, Sendable {
    case normal, warm, serious, critical
    public static func < (a: Heat, b: Heat) -> Bool { a.rawValue < b.rawValue }
}

public struct MacState: Equatable, Sendable {
    /// Since when the lid has been closed. Nil unless the lid is known to be closed and no
    /// external display is connected.
    public var lidClosedSince: Date?
    /// The lid is open and no external display is connected, so closing the lid would normally put this Mac to sleep.
    public var lidIsOpen: Bool
    public var onBattery: Bool
    public var batteryPercent: Int
    public var heat: Heat
    /// When the screen last turned on. With the lid open, that means that someone is at the Mac: if macOS wakes the Mac
    /// for a moment in the background, the screen stays off. On the charger, a planned wake turns it on even under a
    /// closed lid. Nil if it hasn't turned on since Yawn was opened.
    public var screenOnSince: Date?
    public init(lidClosedSince: Date? = nil, lidIsOpen: Bool = true, onBattery: Bool = false, batteryPercent: Int = 100, heat: Heat = .normal,
                screenOnSince: Date? = nil) {
        self.lidClosedSince = lidClosedSince; self.lidIsOpen = lidIsOpen; self.onBattery = onBattery; self.batteryPercent = batteryPercent
        self.heat = heat; self.screenOnSince = screenOnSince
    }
}

/// How Yawn's windows and menu look. `system` follows macOS.
public enum Theme: String, Codable, CaseIterable, Sendable { case system, light, dark }

public struct YawnSettings: Codable, Equatable, Sendable {
    /// Whether agents keep the Mac awake. The iPhone can keep it awake either way.
    public var enabled = true
    public var batteryFloor = 20
    /// If true, Yawn lets the Mac sleep from `serious` heat on. Otherwise only from `critical` on.
    public var stopsAtHot = false
    /// `serious` or `critical`.
    public var heatLimit: Heat {
        get { stopsAtHot ? .serious : .critical }
        set { stopsAtHot = newValue < .critical }
    }
    public var graceMinutes = 5.0
    /// How long a tap on Wake Mac keeps the Mac awake by itself. Somebody may read or write on the iPhone the whole time, and
    /// nothing tells Yawn.
    public var tapMinutes = 15.0
    /// The same for opening Claude, ChatGPT or another agent app on the iPhone. Shorter by default, because people also open them for
    /// other things.
    public var openMinutes = 5.0
    /// Whether Yawn pops up when an agent needs an answer or Yawn itself has something to say.
    public var popsUp = true
    /// Whether the iPhone may wake this Mac. Off means that Yawn keeps no connection to the server.
    public var wakesFromPhone = true
    /// Whether Yawn sends its version once a day, so that this Mac is counted. See Telemetry.swift.
    public var countsThisMac = true
    public var theme = Theme.system
    public init() {}
}

extension YawnSettings {
    /// What `countsThisMac` was called before.
    private enum OldKeys: CodingKey { case sharesModel }

    /// Keeps every setting it can read. What is missing gets its default, and so does a number that is unreadable or
    /// out of range. A switch that is unreadable gets its cautious value.
    public init(from decoder: any Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<Value: Decodable & Comparable>(_ key: CodingKeys, _ allowed: ClosedRange<Value>, or usual: Value) -> Value {
            guard let value = try? saved.decode(Value.self, forKey: key), allowed.contains(value) else { return usual }
            return value
        }
        // If the switch is there but can't be read, off is the safe guess: the Mac then sleeps as usual.
        if saved.contains(.enabled) { enabled = (try? saved.decode(Bool.self, forKey: .enabled)) ?? false }
        // Never connect to a server against someone's wish.
        if saved.contains(.wakesFromPhone) { wakesFromPhone = (try? saved.decode(Bool.self, forKey: .wakesFromPhone)) ?? false }
        if saved.contains(.countsThisMac) { countsThisMac = (try? saved.decode(Bool.self, forKey: .countsThisMac)) ?? false }
        else if let old = try? decoder.container(keyedBy: OldKeys.self), old.contains(.sharesModel) {
            countsThisMac = (try? old.decode(Bool.self, forKey: .sharesModel)) ?? false
        }
        if saved.contains(.popsUp) { popsUp = (try? saved.decode(Bool.self, forKey: .popsUp)) ?? false }
        batteryFloor = read(.batteryFloor, 1...100, or: batteryFloor)
        if saved.contains(.stopsAtHot) { stopsAtHot = (try? saved.decode(Bool.self, forKey: .stopsAtHot)) ?? true }
        graceMinutes = read(.graceMinutes, 0...120, or: graceMinutes)
        tapMinutes = read(.tapMinutes, 0...120, or: tapMinutes)         // older versions saved `phoneMinutes`, but no user chose it
        openMinutes = read(.openMinutes, 0...120, or: openMinutes)
        theme = (try? saved.decode(Theme.self, forKey: .theme)) ?? .system
    }
}

/// How the iPhone woke this Mac: somebody tapped Wake Mac, or opened Claude, ChatGPT or another agent app.
public enum PhoneWay: String, Codable, CaseIterable, Sendable { case tap, open }

extension YawnSettings {
    public func minutes(after way: PhoneWay) -> Double { way == .tap ? tapMinutes : openMinutes }
}

public enum HoldReason: String, Codable, Sendable {
    case agentsWorking, waitingForYou, phoneInUse
    /// The same wait as `waitingForYou`, but every agent it is for has ended.
    case agentEnded
    /// Claude Code continues within minutes, for example with `/loop` or because a usage limit resets. See `Plans`.
    case plannedRun
    /// An agent in the cloud woke the Mac. See WakeAgents.swift.
    case agentWoke
}
public enum SleepReason: String, Codable, Sendable {
    case agentsDone, batteryFloor, heat
    /// Agents don't keep this Mac awake, because the user doesn't want that. Also while Yawn quits.
    case turnedOff
    /// Yawn couldn't hold the Mac awake.
    case yawnFailed
    /// The Mac slept while Yawn was holding it, usually because the user chose Sleep.
    case choseSleep
}

public enum Decision: Equatable, Sendable {
    case hold(HoldReason)
    case allowSleep(SleepReason)
}

/// A wake by an agent in the cloud.
public struct AgentWake: Equatable, Sendable {
    public let platform: WakePlatform, at: Date
    public init(platform: WakePlatform, at: Date) { self.platform = platform; self.at = at }
}

/// Everything the menu bar shows.
public struct YawnStatus: Equatable, Sendable {
    public var decision: Decision
    public var workingAgents: [AgentKind]
    public var mac: MacState
    /// Why the Mac last went to sleep, if known.
    public var lastSleep: SleepReason?
    /// The safety limit (`batteryFloor` or `heat`) that sent the Mac to sleep in the middle of an agent's work. Only
    /// set while the lid is open and until the user has read it, even if the agent has continued since.
    public var cutOff: SleepReason?
    /// A short problem the user should know about, or nil.
    public var problem: String?
    /// The agents' open questions.
    public var questions: [AgentQuestion] = []
    /// When Claude Code continues by itself. Set if the Mac is held awake for that run, or if nothing holds it awake
    /// and the helper has confirmed a wake for that run.
    public var nextRun: Date?
    /// What the iPhone did that keeps the Mac awake for longest. Only with `phoneInUse`.
    public var phoneWay: PhoneWay?
    /// Which agent woke the Mac last. Only with `agentWoke`.
    public var agentWake: AgentWake?
    /// How many minutes the Mac stays awake after an agent stops. Only set during that wait, also if `decision` is
    /// `plannedRun` because no agent needs a reply. It can be longer than the user's setting if the iPhone woke the Mac.
    public var wait: Double?
    public init(decision: Decision = .allowSleep(.agentsDone), workingAgents: [AgentKind] = [], mac: MacState = .init(),
                lastSleep: SleepReason? = nil, problem: String? = nil) {
        self.decision = decision; self.workingAgents = workingAgents; self.mac = mac
        self.lastSleep = lastSleep; self.problem = problem
    }
}

public enum SetupStep: String, Codable, CaseIterable, Sendable, Identifiable {
    case keepAwake, claude, codex, grok, antigravity, opencode, phone
    public var id: String { rawValue }

    /// The step that connects an agent has the agent's name.
    public init(_ agent: AgentKind) { self = SetupStep(rawValue: agent.rawValue)! }
    public var agent: AgentKind? { AgentKind(rawValue: rawValue) }
}

public enum StepState: Equatable, Sendable {
    case waiting, working, done
    /// Something only the user can do, in one short sentence. Empty if the screen needs no extra text.
    case needsYou(String)
    /// The step doesn't apply to this Mac and is skipped, for example because the agent isn't installed.
    case notNeeded
    case failed(String)
}

public enum Removal: Equatable, Sendable {
    case no, running
    /// Yawn was removed, and the app is in the Trash. The text is one sentence: what to do on
    /// the iPhone, or else what is true now.
    case done(String)
    /// The same, but something didn't work. What is left for the user to do or to know, one short sentence each.
    case left([String])

    /// Removing has ended, and Yawn only runs on to show its last page.
    public var isOver: Bool { self != .no && self != .running }
}

/// Which Mac the Wake Mac shortcut on the iPhone wakes, as far as this Mac can tell.
public enum ButtonOwner: Sendable {
    case thisMac, anotherMac
    /// The file with the iPhone's key isn't in iCloud Drive, or it is damaged. For example, another Mac
    /// took over the iPhone and then removed Yawn, or iCloud Drive is off on this Mac. In the second
    /// case the iPhone may still find its key.
    case missing
    case unknown
}

/// How far Wake Mac is on its way to the iPhone. Yawn makes it with the key inside, and iCloud brings it to the iPhone.
public enum PhoneShortcut: Equatable, Sendable {
    case making
    /// It is open in Shortcuts on this Mac, and the user has to click Add Shortcut. With `mayReplace`, there may be an
    /// older one already, and then Yawn may not notice that the new one was added.
    case open(mayReplace: Bool)
    case added
    /// The other way: the user scans a code, and the iPhone reads the key from iCloud Drive.
    case code
}

/// How sending Wake Mac to the iPhone with AirDrop ended.
public enum PhoneSending: Sendable {
    case sent
    /// The user closed macOS's window or left the page, or sending failed and macOS has already said why.
    case closed
    /// Nothing could be sent, for example because this Mac can't sign the shortcut or has no AirDrop.
    case notPossible
}

/// Why Yawn stays with the server it has.
public enum ServerProblem: Error, Sendable {
    case notAnAddress
    /// No server answered at that address, or what answered isn't a Yawn server.
    case noAnswer
    case offline
    /// Setup shows the iPhone page, which is about the server used now.
    case setupIsOpen
    /// Yawn couldn't save the new address or delete the old keys.
    case notSaved
    case diskFull
}

/// Why sleep is still off after the user turned it back on.
public enum SleepTrouble: Sendable {
    /// It worked, but a moment later sleep was off again, and not because of Yawn.
    case offAgain
    case failed
}

/// Why the iPhone couldn't wake this Mac if the Mac slept now.
public enum PhoneTrouble: Sendable {
    case noServer
    /// Connected, but macOS can't keep this connection alive during sleep, for example
    /// because it doesn't use IPv4 and port 443.
    case network
    /// Connected, but through a VPN or a cable that can't keep the connection alive during
    /// sleep. Usually only Wi-Fi can.
    case vpnOrCable
    /// Missing, too old or silent.
    case helper
    /// macOS refused to keep the connection alive, or it keeps none at all during sleep.
    case macOS
    /// The iPhone's key isn't in iCloud Drive, as far as this Mac can see. The iPhone may still have it.
    case noKey
}

/// What the screens may ask the app to do. The app and the previews each provide one.
@MainActor public protocol YawnControlling: AnyObject {
    var status: YawnStatus { get }
    var settings: YawnSettings { get set }
    /// Whether macOS opens Yawn at login. Always what macOS says, because people can change it in System Settings too.
    var opensAtLogin: Bool { get set }
    /// Whether Yawn installs new versions of itself. Nil if it can't, for example because
    /// this account may not change the app.
    var updatesItself: Bool? { get set }
    /// Yawn would install new versions of itself, but this account may not change the app.
    var accountCannotUpdate: Bool { get }
    /// Whether Yawn sends its version once a day, so that this Mac is counted. Nil if this copy never does.
    var countsThisMac: Bool? { get set }
    /// The agents in the cloud that may wake this Mac, and the ones that can be added.
    var wakeAgents: [WakeAgent] { get }
    var offeredAgents: [WakePlatform] { get }
    /// Why they couldn't wake this Mac if it slept now. Nil without any, otherwise like `phoneTrouble`.
    var agentTrouble: PhoneTrouble? { get }
    /// The same for the menu, like `steadyPhoneTrouble`.
    var steadyAgentTrouble: PhoneTrouble? { get }
    /// The page that adds one.
    var agentAdding: AgentAdding.Page { get }
    /// Whether Yawn has ever opened this agent's page, also before Yawn was last quit. Then Wake Mac may be there already.
    var agentWasOpened: Bool { get }
    /// Opens the place where the user connects this agent, and brings what has to be typed there. The way for its question is
    /// then open for 10 minutes.
    func addAgent(_ platform: WakePlatform)
    /// Opens that place once more.
    func openAgentPage()
    /// Where the user is on the way to connect Dots.
    var dotsGuide: DotsGuide { get }
    func turnDotsGuide(to page: Int)
    /// The user copies one of the two texts with its button.
    func copyForDots(_ field: DotsGuide.Field)
    /// Opens the chat of the agent that was just added and copies a first message for it, also once more.
    func tryAgent()
    func answerAgent(allow: Bool)
    func closeAddAgent()
    func removeAgent(_ id: WakeAgent.ID)
    /// An agent that was removed, but may be back when Yawn is opened again, because that couldn't be saved.
    var agentThatStays: WakePlatform? { get }
    /// The agents that have to be connected again, because this Mac got new keys in the last days.
    var lostAgents: [WakePlatform] { get }
    var steps: [SetupStep: StepState] { get }
    /// Yawn was updated and needs a new helper, which takes the password again. Until then
    /// the old helper does the work.
    var helperIsOutdated: Bool { get }
    /// The link behind the iPhone QR code, once there is one.
    var phoneLink: URL? { get }
    /// Whether this copy has that link. Without it, there is only the Wake Mac that Yawn makes.
    var hasPhoneCode: Bool { get }
    /// Nil until the iPhone step has run, unless Wake Mac was added earlier and only the first wake
    /// request is missing.
    var phoneShortcut: PhoneShortcut? { get }
    /// The user says that they have added the shortcut. Yawn can't always notice that itself.
    func shortcutWasAdded()
    /// Whether Yawn itself has noticed that, since it was opened. If not, the user may only have an older Wake Mac.
    var sawShortcut: Bool { get }
    /// The next run of the iPhone step opens Wake Mac in Shortcuts again, even if there seems to be one already.
    func openShortcutAgain()
    /// For when iCloud doesn't bring Wake Mac to the iPhone. Opens macOS's AirDrop window with the same shortcut and
    /// waits until that window is closed. The iPhone step goes on waiting for a wake request meanwhile.
    func sendShortcut() async -> PhoneSending
    /// The next run of the iPhone step uses the code.
    func useCodeForPhone()
    /// Whether the Wake Mac made on this Mac still has its automation when it reaches the iPhone. A macOS before 27
    /// leaves it out. This doesn't apply to the shared Wake Mac behind the QR code, which isn't made on this Mac.
    var sendsAutomation: Bool { get }
    /// Whether macOS's password window says that Apple couldn't check Yawn for malware. Since macOS 27 it says so about
    /// every app that isn't notarized, and Yawn isn't, because that needs a paid Apple membership.
    var macOSWarnsAboutYawn: Bool { get }
    /// When the iPhone's automation last woke this Mac, since Yawn was opened. The shared Wake Mac
    /// behind the QR code never says whether the user tapped it, and neither does an iPhone before iOS
    /// 27. So every wake from those counts here.
    var lastPhoneAutomation: Date? { get }
    /// The last tap on Wake Mac opened the list of automations on the iPhone. Only the first tap on a new Wake
    /// Mac does that, while setup waits for it.
    var phoneShowsList: Bool { get }
    /// The address of the user's own server. Empty if Yawn's server is used, and nil if this copy can't choose.
    var ownServer: String? { get }
    /// Moves to the server at this address, or back to Yawn's server if the address is empty. This only works if a Yawn
    /// server answers there. Afterwards the iPhone has to be set up again. Returns why it didn't work, or nil.
    func useServer(_ address: String) async -> ServerProblem?
    /// Whether an iPhone is set up: this Mac has its keys, and a wake request has arrived.
    var phoneIsPaired: Bool { get }
    /// An iPhone was set up but can't wake this Mac any more, for example because its keys are gone or only work on
    /// the Mac that this one's files came from.
    var phoneIsLost: Bool { get }
    /// Why the iPhone couldn't wake this Mac if the Mac slept now. Nil if the user turned waking off, if there are no
    /// keys, or if Wake Mac belongs to another Mac. Apart from `noKey`, a trouble only counts once it has lasted a
    /// while. Also set before the first wake request.
    var phoneTrouble: PhoneTrouble? { get }
    /// The same for the menu, but it changes more slowly and is never `noKey`. A new reason only replaces the old one
    /// after a while. Otherwise the text would change back and forth while the Mac switches networks. A missing
    /// connection to the server only counts after ten more minutes with a network.
    var steadyPhoneTrouble: PhoneTrouble? { get }
    /// Wake Mac on the iPhone belongs to another Mac, or to an earlier setup of this one. The iPhone step stops there
    /// until the user agrees to replace that. If `phoneIsPaired` is true too, it belonged to this Mac before.
    var phoneIsTaken: Bool { get }
    /// The user agreed to that. Run the iPhone step again afterwards.
    func replaceOtherMac()
    /// The next run of the iPhone step waits for a new wake request, even if one arrived before. With `newKey`, it also
    /// makes a new key, and from then on the old one doesn't work.
    func setUpPhoneAgain(newKey: Bool)
    /// For after `setUpPhoneAgain`, when the step is no longer shown.
    func closePhoneStep()
    /// The user pressed "Set up Yawn" on the first screen, which says what Yawn sends.
    func beginSetup()
    func run(_ step: SetupStep) async
    /// The user reached the end of setup, perhaps after skipping steps.
    func finishSetup()
    func openHelp(for step: SetupStep)
    /// Codex is only there as a Terminal command, without the ChatGPT app.
    var codexIsInTerminal: Bool { get }
    /// Claude Code is only there as a Terminal command, without the Claude app.
    var claudeIsInTerminal: Bool { get }
    /// Opens where the user allows the iPhone to start work in an agent's app. Yawn can't see whether that is on
    /// already.
    func openRemoteControl(for agent: AgentKind)
    /// Sleep is turned off on this Mac, and Yawn didn't do that. Looked up each time.
    var sleepIsOffElsewhere: Bool { get }
    /// The user has read that and wants to leave it like that.
    var knowsSleepIsOff: Bool { get set }
    /// Why sleep is still off after the last `turnSleepBackOn`.
    var sleepTrouble: SleepTrouble? { get }
    /// If the helper is missing, old or doesn't answer, this installs it first, which takes the password.
    func turnSleepBackOn() async
    var removal: Removal { get }
    /// Whether macOS will ask for the password when Yawn is removed.
    var removingNeedsPassword: Bool { get }
    /// Removes Yawn from this Mac and moves the app to the Trash. If the user cancels at the password, `removal` goes
    /// back to `no`. Otherwise it ends with one page to read, and after that the user can only `quit`. A second call
    /// waits for the first. Does nothing while the helper is being installed.
    func remove() async
    /// Don't keep the Mac awake or wake it for the runs that Claude Code has planned so
    /// far. Runs planned later count again.
    func skipPlannedRuns()
    /// Does nothing while Yawn is being removed, because that ends with something to read.
    func quit()
}
