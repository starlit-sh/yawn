import Foundation
import Observation

/// The time, and a way to wait. Tests use a fake one.
public protocol TimeKeeping: Sendable {
    /// What the clock shows. It can be set to another time at any moment, so durations are
    /// measured with `steady` where possible.
    var now: Date { get }
    /// Seconds that keep counting during sleep and don't change when the clock is set, as in the helper. Because time
    /// asleep counts, a wait may end early, but never late.
    var steady: Double { get }
    /// Seconds this Mac has spent asleep since it started up. Growing means it really slept.
    var timeAsleep: Double { get }
    func sleep(_ seconds: Double) async throws
}

public struct SystemClock: TimeKeeping {
    public init() {}
    public var now: Date { Date() }
    public var steady: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
    /// The first clock keeps counting during sleep, the second doesn't.
    public var timeAsleep: Double { steady - Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }
    /// The continuous clock also counts time spent asleep, so an overdue wait ends as soon as the Mac wakes.
    public func sleep(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds), tolerance: .seconds(0.5), clock: .continuous)
    }
}

/// Ties the app together: listens to the agents, the iPhone and the Mac, asks `decide`, and acts on the answer.
///
/// It runs on the main actor on purpose. If the app hangs, the renewals stop too, and the helper restores normal sleep.
@MainActor @Observable public final class Coordinator {
    public private(set) var status = YawnStatus()
    /// Runs after every change of `status`.
    @ObservationIgnored public var statusChanged: () -> Void = {}

    /// Whether a genuine wake request from the iPhone has ever arrived, or since the last `forgetPhone`.
    public var heardFromPhone: Bool { saved.heardFromPhone }

    /// Call this when the iPhone gets new keys or this Mac moves to another server. Then
    /// only a new wake request counts.
    public func forgetPhone() { saved.heardFromPhone = false }

    /// Call this when this Mac's keys for the iPhone were deleted. Yawn then has no connection to its server, and that
    /// no longer means that the internet is gone, so agents keep the whole wait.
    public func deletedPhoneKeys() {
        madePhoneKeys = false
        keysAreForAgents = false
        (wasOnline, offlineSince) = (false, nil)
    }

    /// When the last wake request arrived since Yawn was opened, whether the user tapped Wake Mac or opened an app.
    public private(set) var lastPress: Date?
    /// When the last wake request arrived that doesn't say that the user tapped Wake Mac.
    /// Usually the iPhone's automation sent it.
    public private(set) var lastAutomation: Date?

    /// Call this when a new Wake Mac was made. The next tap that arrives while setup waits for one counts as its first,
    /// and makes the iPhone open its list of automations.
    public func madeWakeMac() { saved.awaitsFirstPress = true }
    /// Whether setup is waiting for a tap now. Outside setup, the iPhone doesn't open that list.
    @ObservationIgnored public var setupWaitsForPress: () -> Bool = { true }
    @ObservationIgnored private var firstPress: Date?
    /// Call this when the iPhone may have another Wake Mac from now on, which perhaps
    /// doesn't say when the user taps it.
    public func addedWakeMac() { saved.saysTaps = false }
    /// Whether opening an agent app on the iPhone can wake this Mac. A Wake Mac made
    /// on a macOS before 27 can't do that.
    @ObservationIgnored public var appsWakeIt = true
    /// Whether the last tap was the first one on a new Wake Mac.
    public private(set) var lastWasFirst = false

    /// Whether setup made new keys for the iPhone that nothing uses yet. If the user leaves setup before Wake Mac is
    /// added or a wake request arrives, Yawn can delete them again.
    public var madePhoneKeys: Bool {
        get { saved.madePhoneKeys }
        set { saved.madePhoneKeys = newValue }
    }

    /// This Mac's keys were only made because an agent in the cloud needs them. So there is no iPhone, and setup must not
    /// believe that one already has Wake Mac.
    public var keysAreForAgents: Bool {
        get { saved.keysAreForAgents ?? false }
        set { if newValue != keysAreForAgents { saved.keysAreForAgents = newValue } }
    }

    /// Notes that Yawn sends the user to this agent's place, and returns whether that is the first time.
    public func opens(_ agent: WakePlatform) -> Bool {
        guard saved.openedAgents?.contains(agent) != true else { return false }
        saved.openedAgents = (saved.openedAgents ?? []).union([agent])
        return true
    }

    /// The agents in the cloud that ended with this Mac's old keys and weren't connected again. Whoever hasn't done that after
    /// a week doesn't want them back.
    public var lostAgents: [WakePlatform] {
        WakePlatform.allCases.filter { saved.lostAgents?[$0].map { abs(clock.now.timeIntervalSince($0)) < 7 * 86_400 } == true }
    }

    /// Call this when agents are gone because this Mac got new keys.
    public func newKeysEnded(_ agents: [WakePlatform]) {
        saved.lostAgents = (saved.lostAgents ?? [:]).merging(agents.map { ($0, clock.now) }) { $1 }
    }

    /// Call this with the agents that are connected.
    public func areConnected(_ agents: [WakePlatform]) {
        guard let lost = saved.lostAgents?.filter({ !agents.contains($0.key) }) else { return }
        saved.lostAgents = lost.isEmpty ? nil : lost
    }

    /// Whether the connection to the server is needed for agents in the cloud, even if the iPhone may not wake this Mac.
    @ObservationIgnored public var hasWakeAgents = false { didSet { if hasWakeAgents != oldValue { switchPhone(); act() } } }

    /// Call this with the saved agents after Yawn was opened. A wake from just before still counts.
    public func remember(_ agents: [WakeAgent]) {
        guard !agents.isEmpty else { return }
        for agent in agents {
            guard let last = agent.wakes.max(), last <= clock.now, agentWakes[agent.id] == nil else { continue }
            let heard = clock.steady - clock.now.timeIntervalSince(last)
            agentWakes[agent.id] = (agent.platform, last, heard, min(max(heard, lastMinutes(of: agent) ?? heard), clock.steady + AgentLimits.minutes * 60))
        }
        act()
    }

    /// Call this after an agent was removed. If it woke the Mac, that no longer counts.
    public func forgetAgentWake(_ id: WakeAgent.ID) {
        removedAgents.insert(id)
        guard agentWakes.removeValue(forKey: id) != nil else { return }
        act()
    }

    /// Whether opening at login was already turned on once, or changed by the user. After that it is the user's
    /// choice, so Yawn leaves it alone on this Mac.
    public var loginItemWasSet: Bool {
        get { saved.loginItemWasSet }
        set { saved.loginItemWasSet = newValue }
    }

    /// An identifier of the Mac on which Yawn last saw that it opens at login. Nil if that was switched off since.
    public var loginItemMac: String? {
        get { saved.loginItemMac }
        set { saved.loginItemMac = newValue }
    }

    /// Whether the user has pressed the button on setup's first screen while it said what Yawn sends. Before that, Yawn
    /// doesn't send its daily count.
    public var setupWasBegun: Bool {
        get { saved.setupWasBegun }
        set { saved.setupWasBegun = newValue }
    }

    /// Whether the user has read that something other than Yawn turned sleep off.
    public var knowsSleepIsOff: Bool {
        get { saved.knowsSleepIsOff }
        set { saved.knowsSleepIsOff = newValue }
    }

    /// The day this Mac was last counted, in days since 1970 in UTC. Only nil if it surely never was.
    public var lastCounted: Int? {
        get { saved.lastCounted }
        set { saved.lastCounted = newValue }
    }

    /// Whether the last change reached the disk.
    public var isSaved: Bool { problems[.saving] == nil }

    /// Whether the user reached the end of setup, perhaps after skipping steps.
    public var setupWasFinished: Bool {
        get { saved.setupWasFinished }
        set { saved.setupWasFinished = newValue }
    }

    /// The setup steps that have worked at some time, by name. If one of them stops working, the user wants to know.
    /// `Controller` also notes here which of these problems the user has already heard of.
    public var stepsThatWorked: Set<String> {
        get { saved.stepsThatWorked }
        set { saved.stepsThatWorked = newValue }
    }

    public var settings: YawnSettings {
        get { saved.settings }
        set {
            let old = saved.settings
            saved.settings = newValue
            if old.wakesFromPhone != newValue.wakesFromPhone { switchPhone() }
            recheck()
        }
    }

    /// Whether the installed helper is an old one. Before version 6, the helper always refuses from
    /// `serious` heat on, whatever the user chose.
    public var helperStopsAtHot = false { didSet { if helperStopsAtHot != oldValue { recheck() } } }
    private var limits: YawnSettings {
        var limits = settings
        if helperStopsAtHot { limits.stopsAtHot = true }
        // If the iPhone woke the closed Mac, the user may read the answer there too, and nothing tells Yawn. So after
        // an agent stops, the Mac then stays awake at least as long as after that use of the iPhone.
        if let used = phoneSeen.values.max(), clock.steady - used < Self.longestAway {
            limits.graceMinutes = saved.wokenBy.reduce(limits.graceMinutes) { max($0, settings.minutes(after: $1)) }
        }
        return limits
    }

    // Everything it listens to and controls.
    @ObservationIgnored private let agents: any AgentMonitoring
    @ObservationIgnored private let phone: any PhoneLinking
    @ObservationIgnored private let sensors: any MacSensing
    @ObservationIgnored private let blocker: any SleepBlocking
    @ObservationIgnored private let clock: any TimeKeeping
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let log: @Sendable (String) -> Void

    // What it knows. Times are `clock.steady`, except where a comment says otherwise, where they come from outside, or
    // where they are compared with such a date.
    private var saved: Saved { didSet { if saved != oldValue { save() } } }
    @ObservationIgnored private var sessions: [AgentSession] = []
    @ObservationIgnored private var agentsHeard = 0.0       // when the last news of them came, in `awake` time
    @ObservationIgnored private var clockThen = 0.0         // the value of `clockIs` that the dates in `sessions` belong to
    @ObservationIgnored private var mac: MacState?          // nil until the first reading, or if readings stop
    @ObservationIgnored private var phoneSeen: [PhoneWay: Double] = [:]
    /// The last wake by each agent in the cloud: when, and in `steady` time when that was and when its 15 minutes begin.
    @ObservationIgnored private var agentWakes: [WakeAgent.ID: (platform: WakePlatform, at: Date, heard: Double, steady: Double)] = [:]
    /// The last wake by each agent that the low battery refused.
    @ObservationIgnored private var refusedWakes: [WakeAgent.ID: Date] = [:]
    /// News of a wake by one of these may still be on its way.
    @ObservationIgnored private var removedAgents: Set<WakeAgent.ID> = []
    /// Whether `phone` was last told to start.
    @ObservationIgnored private var isLinked = false
    @ObservationIgnored private var wasOnline = false       // true once Yawn was connected to its server, so never without an iPhone or an agent that may wake this Mac
    @ObservationIgnored private var offlineSince: Double?
    @ObservationIgnored private var problems: [Part: String] = [:]

    // What it is doing.
    @ObservationIgnored private var held = false            // the helper may be holding the Mac awake
    @ObservationIgnored private var midHold = false         // if the Mac sleeps now, that is in the middle of a hold
    /// When Yawn last began to hold a Mac that nobody was using, in `awake` time. macOS may already have been falling
    /// asleep then. Nil if somebody was using the Mac.
    @ObservationIgnored private var heldAlone: Double?
    /// When Yawn last began to hold the Mac, in `awake` time.
    @ObservationIgnored private var heldSince = -Double.infinity
    /// The last check before the Mac slept in the middle of a hold. That sleep ends the hold: a Mac that was put to
    /// sleep must not stay awake in a bag because an agent never finished. Yawn holds it again once the lid is opened,
    /// the screen turns on or the iPhone is used, or for new work after the old work has ended.
    @ObservationIgnored private var sleptAnyway: Double?
    /// When Yawn or the closing lid last asked macOS to sleep, and how long the Mac had slept until then. Nil again once
    /// a hold works.
    @ObservationIgnored private var askedToSleep: (at: Double, asleep: Double)?
    /// Before this, the Mac may still fall asleep although it is held awake.
    @ObservationIgnored private var sureAt = -Double.infinity
    @ObservationIgnored private var lastCheck = -Double.infinity
    /// The last check before the Mac last slept, if it did since Yawn was opened.
    @ObservationIgnored private var lastSlept: Double?
    /// The same sleep as dates: the last check before it and the first one after it.
    @ObservationIgnored private var lastNap: (from: Date, until: Date)?
    @ObservationIgnored private var screenOn: Double?       // when it last turned on
    @ObservationIgnored private var asleepAtLastCheck = 0.0
    @ObservationIgnored private var lidWasOpen = false      // at the last check
    @ObservationIgnored private var releasedAt: Double?
    @ObservationIgnored private var releaseConfirmed = true
    @ObservationIgnored private var failingSince: Double?   // since when holding has failed
    @ObservationIgnored private var releaseFailures = 0
    /// Holding doesn't work, so the Mac may sleep. Yawn tries again once a minute, and at once when something
    /// changes, for example the lid, the charger or the settings, or when the iPhone is used. If the Mac did sleep,
    /// only such a change makes Yawn try again.
    @ObservationIgnored private var gaveUp = false
    /// Since when the helper has refused to hold (`BlockerError.refused`). Nil if it has given another answer since.
    @ObservationIgnored private var refusedSince: Double?
    @ObservationIgnored private var refusedFor: SleepReason?        // the safety limit behind that, or nil if Yawn can't tell
    @ObservationIgnored private var lastTry = -Double.infinity
    @ObservationIgnored private var asleepAtLastTry = 0.0
    @ObservationIgnored private var tryAgain = false
    /// How often in a row the helper has answered after a problem, while nothing needed it. One answer may be luck.
    @ObservationIgnored private var goodAnswers = 0
    @ObservationIgnored private var nextLook = -Double.infinity
    /// The safety limit that let the closed Mac sleep. It counts until the lid is opened or the iPhone is used, and the
    /// battery limit at most until the charger is connected. Without this, a Mac that cooled down, or gained 1% while
    /// asleep, would be held again by itself and stop again, over and over.
    @ObservationIgnored private var stopped: SleepReason?
    @ObservationIgnored private var quitting = false
    /// The runs that Claude Code has planned, without the ones the user skipped. Empty if
    /// agents don't keep the Mac awake.
    @ObservationIgnored private var plans = Plans()
    @ObservationIgnored private lazy var timedWake = TimedWakeKeeper(blocker: blocker, clock: clock)
    @ObservationIgnored private var mayAskForSleep = true

    /// The latest task that starts or stops the connection to the server. Each one waits for the one before.
    @ObservationIgnored private var phoneSwitch: Task<Void, Never>?
    @ObservationIgnored private var listeners: [Task<Void, Never>] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var changed = false
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    /// The wait before a release, while Yawn tests the connection to the server and looks at the agents once more.
    @ObservationIgnored private var phoneCheck: Task<Void, Never>?
    /// Set while Yawn sends the Mac to sleep: how long the Mac had slept until then, and what was noted about the sleep
    /// before. If the Mac doesn't sleep after all, that is put back.
    @ObservationIgnored private var leaving: (asleep: Double, lastSleep: SleepReason?, cutOff: Saved.CutOff?)?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    /// Seconds between two renewals of a hold. `SleepBlocking` needs one at least every 10 s.
    private static let renewal = 8.0
    /// If the helper doesn't answer for this many seconds during a hold, Yawn gives up. macOS starts a crashed helper
    /// again sooner than that, so a shorter gap is no reason to let the Mac sleep.
    private static let longestOutage = 30.0
    private static let retry = 60.0
    /// Seconds until the second look at a helper that answered again. Longer than macOS
    /// needs to restart one that keeps crashing.
    private static let secondLook = 10.0
    /// How many seconds Yawn's own values for battery and heat may be behind what the helper reads.
    private static let newsIsLate = 90.0
    /// At this battery percentage or less, the helper refuses to hold.
    private static let empty = 10
    /// If the agent monitor sends nothing for this many seconds awake, its last news counts no more. Otherwise a stuck
    /// "working" would keep a closed Mac awake for good.
    private static let longestSilence = 600.0
    private static let blind = "Yawn can't see your agents any more. Reopen Yawn."
    /// macOS may take up to 30 s to fall asleep, because it waits for slow apps.
    private static let timeToFallAsleep = 40.0
    /// If macOS was already falling asleep when a hold began, the hold may be too late to stop that. After this many
    /// seconds, the Mac usually is asleep if it was too late.
    private static let timeToBeSure = 5.0
    /// If the server can't be reached for this many seconds, a closed Mac on battery stops waiting for the user, who
    /// can't get through from the iPhone anyway.
    private static let longestOffline = 300.0
    /// This many seconds after the iPhone was last used, the longer wait in `limits` ends, because by then
    /// nobody is likely to read there. Otherwise an agent that starts again by itself every few minutes
    /// would keep the closed Mac awake for good.
    private static let longestAway = 3 * 3600.0
    /// Seconds for testing the connection before a release. A dead one is found after 4 s and usually
    /// repaired within the next second. It can't be longer, because the last renewal may be 8 s ago
    /// and the helper ends a hold after 15 s.
    private static let timeToCheckPhone = 5.0
    /// Even if the user chose 0 minutes, Yawn holds a closed Mac for this many seconds after an agent stops, unless a
    /// safety limit is reached. The agent may continue by itself, for example because of a Stop hook of the user's own,
    /// and Yawn only sees that at the agent's next step. The menu doesn't mention this short wait.
    private static let timeToGoOn = 30.0

    public init(agents: any AgentMonitoring, phone: any PhoneLinking, sensors: any MacSensing, blocker: any SleepBlocking,
                clock: any TimeKeeping = SystemClock(), file: URL = Coordinator.defaultFile, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.agents = agents; self.phone = phone; self.sensors = sensors; self.blocker = blocker
        self.clock = clock; self.file = file; self.log = log
        // A file that is there but can't be read counts as damaged.
        let data = try? Data(contentsOf: file)
        var saved = data == nil && !FileManager.default.fileExists(atPath: file.path) ? Saved() : Saved(data ?? Data())
        // The Mac slept or restarted while Yawn wasn't running, so what is noted about the sleep before is out of date.
        if abs(clock.timeAsleep - saved.asleep) > 1 { saved.lastSleep = nil; saved.cutOff = nil; saved.wokenBy = [] }
        self.saved = saved
        status.lastSleep = saved.lastSleep
    }

    /// Call once.
    public func start() async {
        log("opened")
        noted.at = clock.steady; noted.asleep = clock.timeAsleep
        listeners = [
            Task { [agents] in
                for await new in agents.sessions() { agentsChanged(to: new) }
                lost(.agents, Self.blind)
            },
            Task { [sensors] in
                for await new in sensors.states() { macChanged(to: new) }
                lost(.sensors, "Yawn can't read the lid and battery any more. Reopen Yawn.")
            },
            Task { [phone] in
                for await event in phone.events() { heard(event) }
            },
        ]
        if settings.wakesFromPhone {
            // If Yawn was restarted right after the iPhone was used, that use still counts, because the user may be
            // about to connect. A time in the future means that the clock was turned back, so it is ignored.
            phoneSeen = [PhoneWay.tap: saved.pressed, .open: saved.opened].compactMapValues { $0 }.filter { $1 <= clock.now }
                .mapValues { clock.steady - clock.now.timeIntervalSince($0) }
        }
        switchPhone()
        await phoneSwitch?.value
    }

    /// Follows the setting. Off forgets what the iPhone asked for, and closes the connection unless an agent needs it.
    private func switchPhone() {
        guard !listeners.isEmpty, !quitting else { return }
        let isOn = settings.wakesFromPhone || hasWakeAgents
        if !settings.wakesFromPhone { phoneSeen = [:]; saved.pressed = nil; saved.opened = nil; saved.wokenBy = [] }
        guard isOn != isLinked else { return }
        isLinked = isOn
        if !isOn { wasOnline = false; offlineSince = nil }
        let answer: @Sendable (PhoneEvent) async -> PhoneReply = { [weak self] event in
            await self?.reply(to: event) ?? PhoneReply(battery: 0, charging: false, agents: [], lastSleep: nil)
        }
        phoneSwitch = Task { [phone, before = phoneSwitch] in
            await before?.value
            if isOn { await phone.start(answer: answer) } else { await phone.stop() }
        }
    }

    /// Checks everything again, for example after the helper was approved. `blockerWorks` means that the helper was
    /// just installed and has answered. That ends an earlier problem, unless something needs the Mac awake now:
    /// then only a hold proves that it works.
    public func recheck(blockerWorks: Bool = false) {
        gaveUp = false
        if blockerWorks { refusedSince = nil }      // an earlier helper refused, not this one
        if blockerWorks, holdProblemMayBeOver { problems[.hold] = nil }
        act()
    }

    /// Ignores all runs that are planned now. Runs planned later count again.
    public func skipPlannedRuns() {
        saved.skipped = Set(sessions.flatMap { chat in chat.runs.map { Saved.SkippedRun(chat: chat.id, date: $0) } })
        act()
    }

    /// Call this after the user turned normal sleep back on, which something else had turned off.
    public func sleepIsBack() {
        problems[.sleep] = nil
        refresh()
    }

    /// Call this before quitting and wait for it. It ends the hold and returns false if the helper never confirmed
    /// that. The helper's own 15 s limit then restores normal sleep. If the lid is closed, this also asks for sleep
    /// after the hold, but not with `macIsShuttingDown`.
    @discardableResult public func stop(macIsShuttingDown: Bool = false) async -> Bool {
        quitting = true
        log(macIsShuttingDown ? "quits, macOS wanted that" : "quits")
        mayAskForSleep = !macIsShuttingDown
        listeners.forEach { $0.cancel() }
        timer?.cancel()
        sleeper?.cancel()
        releaseFailures = 0
        if !releaseConfirmed { held = true }    // an earlier release may have failed, so try again
        phoneCheck?.cancel()
        act()
        await worker?.value
        await sleeper?.value
        await phoneSwitch?.value
        await phone.stop()
        return releaseConfirmed
    }

    // MARK: - Something changed

    private func agentsChanged(to new: [AgentSession]) {
        agentsHeard = awake
        // With planned runs, this goes on even if nothing changed: their time comes closer, and
        // the helper has to hear of the wake again.
        guard new != sessions || problems[.agents] != nil || !plans.isEmpty else { return }
        sessions = new; problems[.agents] = nil
        clockThen = clockIs
        act()
    }

    private func macChanged(to new: MacState) {
        let old = mac
        if new.screenOnSince != old?.screenOnSince { screenOn = new.screenOnSince.map { clock.steady - clock.now.timeIntervalSince($0) } }
        mac = new
        // Somebody is back at the Mac, or a safety limit is over. If the Mac can't stay awake the next time, the iPhone
        // has to hear that again, even if nobody used it meanwhile.
        if new.lidClosedSince == nil, old == nil || old?.lidClosedSince != nil { saved.saidNoStay = false }
        if let old, isAtLimit(old), !isAtLimit(new) { saved.saidNoStay = false }
        if new.lidClosedSince == nil {
            saved.wokenBy = []
            stopSleeper()
            if old?.lidClosedSince != nil { sleptAnyway = nil }
        }
        if (old?.lidClosedSince == nil) != (new.lidClosedSince == nil) || old?.onBattery != new.onBattery
            || old?.screenOnSince != new.screenOnSince { gaveUp = false }
        // Somebody sent a prompt and closed the lid right after. The hold may have come too late to stop that sleep, and
        // nobody chose it. This news may also arrive after the next wake, so it takes back what `noticeSleep` noted.
        if let old, old.lidClosedSince == nil, new.lidClosedSince != nil, awake - heldSince < Self.timeToBeSure {
            heldAlone = heldAlone ?? heldSince + Self.timeToBeSure - Self.timeToFallAsleep     // only for that long
            sleptAnyway = nil
        }
        // The helper can hold the Mac again, and it is no longer true that the battery is too low.
        if let old, old.batteryPercent <= Self.empty, new.batteryPercent > Self.empty { gaveUp = false; problems[.hold] = nil }
        if let old, old.lidClosedSince == nil, new.lidClosedSince != nil, !held {
            // macOS puts the Mac to sleep by itself when the lid closes. If the lid closed just before
            // the hold ended, Yawn has to ask for it.
            askedToSleep = (clock.steady, clock.timeAsleep)
            if case .allowSleep(let reason) = refresh() {
                sleeps(because: reason, at: clock.now)
                if let releasedAt, clock.steady - releasedAt < 5 { fallAsleep() }
            }
        }
        act()
    }

    /// Whether a safety limit would stop the iPhone from keeping the Mac awake.
    private func isAtLimit(_ mac: MacState) -> Bool {
        let now = clock.now
        return [.allowSleep(.batteryFloor), .allowSleep(.heat)].contains(decide(sessions: [], phoneSeen: [.tap: now], mac: mac, settings: limits, now: now))
    }

    private func heard(_ event: PhoneEvent) {
        // Otherwise it is the last news of a connection that is closing.
        guard settings.wakesFromPhone || hasWakeAgents else { return }
        switch event {
        case .wake(let date, let byHand):
            guard settings.wakesFromPhone else { return }
            if byHand { saved.saysTaps = true }
            phoneUsed(at: date, by: byHand || !saved.saysTaps || !appsWakeIt ? .tap : .open)
            if !byHand { lastAutomation = date; return }
            if saved.awaitsFirstPress, setupWaitsForPress() { saved.awaitsFirstPress = false; firstPress = date }
            lastWasFirst = date == firstPress       // the same tap may come twice, see `phoneUsed`
        case .agentWake(let date, let agent): if !removedAgents.contains(agent.id) { agentUsed(agent, at: date) }
        case .connected(let online): connectionChanged(online)
        }
    }

    /// When the 15 minutes of an agent's last wake begin, in the clock's `steady`. Later than the wake if the time before wasn't over.
    private func lastMinutes(of agent: WakeAgent) -> Double? {
        agent.end.map { clock.steady + $0.timeIntervalSince(clock.now) - AgentLimits.minutes * 60 }
    }

    /// An agent in the cloud woke the Mac. Nothing about the iPhone changes here: setup must not take an agent for it, and it
    /// must not miss a notice because of one. The same wake may come twice, as with the iPhone, or be repeated by the agent.
    private func agentUsed(_ agent: WakeAgent, at date: Date) {
        guard refusedWakes[agent.id] != date else { return }
        noticeSleep()
        let steady = clock.steady - max(0, clock.now.timeIntervalSince(date)), last = agentWakes[agent.id]
        if last?.at != date, steady > last?.heard ?? -.infinity {
            // Never more than 15 minutes after the end of the time before, even if the clock was set meanwhile.
            let latest = last.map { $0.steady + AgentLimits.minutes * 60 } ?? clock.steady + AgentLimits.minutes * 60
            agentWakes[agent.id] = (agent.platform, date, steady, max(steady, min(lastMinutes(of: agent) ?? steady, latest)))
            // After a release, a new wake may start a new hold, even if a safety limit caused the release.
            sleptAnyway = nil
            if !held { stopped = nil; gaveUp = false }
        } else if last?.at == date, !held {
            stopped = nil       // the news that the limit is over may have come after the first event
        }
        sleepIfRefused()
        act()
    }

    /// The same wake request may come twice: as an event, and with the question for an answer. Not every Wake Mac says
    /// whether the user tapped it, see `PhoneEvent`. Until one has said so, every request counts as a tap. Otherwise
    /// the Mac might not stay awake long enough after a real tap.
    private func phoneUsed(at date: Date, by way: PhoneWay) {
        // `date` is when the request reached this Mac. It is only in the future if the clock was turned back since.
        let age = max(0, clock.now.timeIntervalSince(date)), seen = clock.steady - age
        phoneSeen[way] = max(seen, phoneSeen[way] ?? seen)
        saved.heardFromPhone = true
        if way == .tap { saved.pressed = min(date, clock.now) } else { saved.opened = min(date, clock.now) }
        lastPress = date
        noticeSleep()
        // After a release, using the iPhone may start a new hold, even if a safety limit caused the release.
        if age < settings.minutes(after: way) * 60 {
            if mac == nil || mac?.lidClosedSince != nil { saved.wokenBy.insert(way) }
            sleptAnyway = nil
            if !held { stopped = nil; gaveUp = false }
        }
        sleepIfRefused()
        act()
    }

    /// For right after a wake request.
    private func sleepIfRefused() {
        guard !held, mac?.lidClosedSince != nil, case .allowSleep(let reason) = refresh() else { return }
        // The Mac was asleep, so the reason noted for that sleep stays, if the reason now is only `agentsDone`.
        let why = whySleep(reason, at: clock.now)
        if why != .agentsDone { saved.lastSleep = why }
        // The request woke the Mac, but Yawn doesn't hold it, for example because of a safety limit. macOS should
        // fall asleep again by itself after the answer went out. If it doesn't, Yawn asks for sleep.
        if sleeper == nil, reason != .turnedOff { fallAsleep(after: Self.timeToFallAsleep) }
    }

    /// The lid is open or an external display is connected, and the screen has turned on since the Mac last slept. If
    /// the Mac hasn't slept since Yawn was opened, the screen doesn't matter.
    private var isInUse: Bool { mac != nil && mac?.lidClosedSince == nil && lastSlept.map { (screenOn ?? -.infinity) > $0 } ?? true }

    private func connectionChanged(_ online: Bool) {
        if online { wasOnline = true; offlineSince = nil }
        else if wasOnline { offlineSince = offlineSince ?? clock.steady }
        act()
    }

    private func lost(_ part: Part, _ problem: String) {
        guard !quitting else { return }
        if part == .agents { sessions = [] } else { mac = nil }
        problems[part] = problem
        act()
    }

    private func reply(to event: PhoneEvent) async -> PhoneReply {
        // Right after a wake, news of the battery may still be on its way, so Yawn reads it now. This comes before the
        // wake request is handled, because a safety limit that is already over would refuse it.
        if !quitting, let new = await sensors.look(), new != mac, !quitting { macChanged(to: new) }
        if !quitting { heard(event) }
        while let worker { await worker.value }     // so it never promises a hold that then fails
        if clock.steady < sureAt, mac?.lidClosedSince != nil {
            let before = clock.timeAsleep, wokenBy = saved.wokenBy
            try? await clock.sleep(sureAt - clock.steady)
            // The Mac did fall asleep, but nobody chose that during the hold. If it is awake again
            // in time, the wake request still counts.
            if clock.timeAsleep - before >= 1 {
                noticeSleep(); sleptAnyway = nil
                if mac?.lidClosedSince != nil { saved.wokenBy = wokenBy }
                act()
            }
            while let worker { await worker.value }
        }
        let decision = refresh()
        // An older Wake Mac has no words for the newer agents, so it only hears of one if nothing else works. It then says nothing about
        // agents, rather than that none is working.
        // No Wake Mac has a word for Grok Bot. It knows each sentence by the names in the order of the alphabet.
        let named = status.workingAgents.filter(AgentKind.main.contains), newer = status.workingAgents.filter(AgentKind.newer.contains)
        var reply = PhoneReply(battery: status.mac.batteryPercent, charging: !status.mac.onBattery,
                               agents: (!named.isEmpty ? named : !newer.isEmpty ? newer : status.workingAgents).sorted { $0.rawValue < $1.rawValue }, lastSleep: saved.lastSleep)
        // A wake request may wake an open Mac for only a few seconds. If somebody is using
        // the Mac, it stays awake by itself.
        reply.awake = isInUse || (decision.isHold && held && failingSince == nil)
        if case .agentWake(let date, let agent) = event {
            // It won't count, so it must not hold the Mac later either, for example once the charger is in.
            if !reply.awake, decision == .allowSleep(.batteryFloor), agentWakes[agent.id]?.at == date {
                agentWakes[agent.id] = nil; refusedWakes[agent.id] = date; reply.refused = true
            }
            return reply     // the rest is about what the iPhone was told
        }
        if case .wake(let date, byHand: true) = event, date == firstPress { reply.first = true }
        if reply.awake { saved.saidNoStay = false } else if saved.saidNoStay { reply.again = true } else { saved.saidNoStay = true }
        return reply
    }

    // MARK: - Deciding

    private func noticeSleep() {
        if clock.timeAsleep - asleepAtLastCheck > 1 {
            problems[.sleep] = nil
            if lastCheck > -.infinity {     // not at the first look after opening
                lastSlept = lastCheck; saved.wokenBy = []
                lastNap = (clock.now + (lastCheck - clock.steady), clock.now)
            }
            if midHold {
                // At one of the helper's own safety limits, the helper had already ended
                // the hold, so nobody chose that sleep.
                if let limit = whyHoldingFailed() { sleeps(because: limit, at: clock.now + lastCheck - clock.steady, asleep: asleepAtLastCheck) }
                // If the hold may have come too late to stop this sleep, nobody chose the sleep, and the hold goes on.
                else if heldAlone.map({ awake - $0 >= Self.timeToFallAsleep }) ?? true { sleptAnyway = lastCheck }
                midHold = false
            }
            // With the lid open, nothing else notes this sleep. The menu would still show
            // the reason for the sleep before.
            else if lidWasOpen, !held, case .allowSleep(let reason) = status.decision {
                sleeps(because: reason, at: clock.now + lastCheck - clock.steady, asleep: asleepAtLastCheck)
            }
        }
        lidWasOpen = mac != nil && mac?.lidClosedSince == nil
        asleepAtLastCheck = clock.timeAsleep
        if abs(asleepAtLastCheck - saved.asleep) > 1 { saved.asleep = asleepAtLastCheck }
        lastCheck = clock.steady
    }

    /// Works out what should happen now and updates `status`. Doesn't hold, release or wake the Mac.
    @discardableResult private func refresh() -> Decision {
        defer { note() }
        let now = clock.now, steady = clock.steady
        func date(_ time: Double) -> Date { now.addingTimeInterval(time - steady) }
        var decision = Decision.allowSleep(quitting ? .turnedOff : .agentsDone)
        var nobodyHasToReply = false
        plans = Plans()
        if let mac, !quitting {
            noticeSleep()
            if !sessions.isEmpty, awake - agentsHeard >= Self.longestSilence { sessions = []; problems[.agents] = Self.blind }
            // If the clock was set, the dates move with it. Otherwise a wait would end early or start again.
            let moved = clockIs - clockThen
            if abs(moved) > 1 { for i in sessions.indices { sessions[i].since += moved }; clockThen += moved }
            // If the Mac slept through the time of a run, Claude Code can only continue after the wake. So Yawn waits for
            // the run from then on. Otherwise it would send the Mac back to sleep at that moment.
            func sinceTheWake(_ run: Date) -> Date { lastNap.map { $0.from < run && run < $0.until ? $0.until : run } ?? run }
            func isSkipped(_ run: Date, of chat: AgentSession) -> Bool { [chat.id, nil].contains { saved.skipped.contains(Saved.SkippedRun(chat: $0, date: run)) } }
            func planned(_ sessions: [AgentSession]) -> Plans { Plans(sessions.flatMap { chat in chat.runs.filter { !isSkipped($0, of: chat) } }.map(sinceTheWake)) }
            plans = settings.enabled ? planned(sessions) : Plans()
            if let slept = sleptAnyway, let screenOn, screenOn > slept { sleptAnyway = nil }
            if mac.lidClosedSince == nil { stopped = nil }
            if !mac.onBattery, stopped == .batteryFloor { stopped = nil }
            if let told = saved.cutOffTold, isOver(told, for: mac) { saved.cutOffTold = nil }

            decision = decide(sessions: sessions, phoneSeen: phoneSeen.mapValues(date), agentWoke: lastAgentWake.map { min(date($0.steady), now) }, mac: mac, settings: limits, runIsNear: plans.needMac(at: now), now: now)

            if [.hold(.phoneInUse), .hold(.agentWoke), .hold(.waitingForYou), .hold(.agentEnded)].contains(decision), mac.lidClosedSince != nil, mac.onBattery,
               let offlineSince, steady - max(offlineSince, waitingSince(now)) >= Self.longestOffline {
                // Only the wait for the user ends early, not the one for a planned run.
                decision = plans.needMac(at: now) ? .hold(.plannedRun) : .allowSleep(settings.enabled ? .agentsDone : .turnedOff)
            }

            if mac.lidClosedSince != nil {
                switch decision {
                case .allowSleep(let reason) where [.batteryFloor, .heat].contains(reason): stopped = reason
                case .hold: if let stopped { decision = .allowSleep(stopped) }
                case .allowSleep: break
                }
            }
            if decision == .allowSleep(.agentsDone) { sleptAnyway = nil }
            if decision.isHold {
                if sleptAnyway != nil { decision = .allowSleep(.choseSleep) }
                else if gaveUp { decision = .allowSleep(.yawnFailed) }
                else { midHold = true }
            }
            // An agent that soon continues by itself needs no reply. If no other agent waits for one, the menu shows when it
            // continues. The Mac stays awake just as long either way.
            if decision == .hold(.waitingForYou), plans.needMac(at: now) {
                let others = sessions.filter { !$0.hasEnded && ($0.question != nil || !planned([$0]).needMac(at: now)) }
                nobodyHasToReply = !decide(sessions: others, phoneSeen: nil, mac: MacState(), settings: limits, now: now).isHold
            }
        }
        let shown = nobodyHasToReply ? .hold(.plannedRun) : decision
        let working = (AgentKind.allCases + [.grokBot]).filter { kind in
            sessions.contains { $0.agent == kind && $0.isBusy }
        }
        var new = YawnStatus(decision: shown, workingAgents: working, mac: mac ?? status.mac, lastSleep: saved.lastSleep,
                             problem: Part.allCases.lazy.compactMap { self.problems[$0] }.first)
        new.questions = sessions.compactMap(\.question)
        // While the lid is closed, the user may be on the iPhone, and the work may even be
        // done before anyone is back at the Mac.
        if let cut = saved.cutOff, mac != nil, mac?.lidClosedSince == nil, clock.timeAsleep - cut.asleep > 1 { new.cutOff = cut.reason }
        if decision == .hold(.phoneInUse) {
            new.phoneWay = phoneSeen.max { $0.value + settings.minutes(after: $0.key) * 60 < $1.value + settings.minutes(after: $1.key) * 60 }?.key
        }
        if decision == .hold(.agentWoke) { new.agentWake = lastAgentWake.map { AgentWake(platform: $0.platform, at: $0.at) } }
        if [.hold(.waitingForYou), .hold(.agentEnded)].contains(decision) { new.wait = limits.graceMinutes }
        if shown == .hold(.plannedRun) { new.nextRun = plans.next(at: now) }
        else if decision == .allowSleep(.agentsDone), let wake = plans.nextWake(after: now), wake == timedWake.date { new.nextRun = wake + Plans.ahead }
        if new != status { status = new; statusChanged() }
        return decision
    }

    // MARK: - Acting

    /// One change to the hold at a time. News that arrives meanwhile is handled right after.
    private func act() {
        if problems[.saving] != nil, !quitting { save() }       // the disk may have room again
        // If something needs the Mac, it doesn't wait for the end of the connection test.
        // That matters most for a wake request.
        if refresh().isHold { phoneCheck?.cancel() }
        changed = true
        guard worker == nil else { return }
        worker = Task {
            while changed {
                changed = false
                let decision = refresh()
                let again = tryAgain && decision == .allowSleep(.yawnFailed)
                tryAgain = false
                // The wake is set before the Mac may sleep. Setting it can take a moment,
                // and something may need the Mac by then.
                if !decision.isHold, await setWake(for: decision), refresh().isHold { changed = true; continue }
                if decision.isHold || again { await hold() } else if held { await letGo() }
                if decision.isHold { _ = await setWake(for: decision) }
                if case .allowSleep(let reason) = decision, reason != .yawnFailed, !held { gaveUp = false }
                if shouldLook, clock.steady >= nextLook { await look() }
                refresh()
            }
            worker = nil
            setTimer()
        }
    }

    /// The timer only runs if there is something to renew, retry or look at again, or if a run is planned.
    private func setTimer() {
        timer?.cancel()
        guard !quitting else { return }
        let retrying = !held && status.decision == .allowSleep(.yawnFailed)
        let usual: Double? = if shouldLook { max(0, nextLook - clock.steady) }
            else if retrying { min(Self.retry, max(0, Self.retry - (clock.steady - lastTry))) }
            else if failingSince != nil && status.decision.isHold { 1.0 }
            else { held ? Self.renewal : isSaved ? nil : Self.retry }
        // The wait also runs out while the Mac sleeps, so after a timed wake this is the first thing that happens.
        guard let wait = [usual, plans.nextWake(after: clock.now)?.timeIntervalSince(clock.now)].compactMap({ $0 }).min() else { return }
        let due = clock.steady + wait       // the Mac may fall asleep before the task begins
        timer = Task {
            do { try await clock.sleep(max(0, due - clock.steady)) } catch { return }
            guard !Task.isCancelled else { return }
            if retrying {
                guard clock.timeAsleep - asleepAtLastTry < 1 else { return }
                tryAgain = true
            }
            act()
        }
    }

    /// Sets the wake for the next planned run, or cancels it. Returns whether it had to ask the helper. There is only a
    /// wake if the Mac is held awake now or if nothing needs it. There is none after a safety limit or if the user
    /// chose Sleep. That includes a limit that is over but still counts (see `stopped`): the Mac would only wake to
    /// fall asleep again.
    private func setWake(for decision: Decision) async -> Bool {
        if timedWake.wokeTheMac(), !decision.isHold, sleeper == nil { fallAsleep() }     // the lid is checked there
        let isWanted = decision.isHold || decision == .allowSleep(.agentsDone) && stopped == nil
        return await timedWake.set(isWanted ? plans.nextWake(after: clock.now) : nil)
    }

    private var isNeeded: Bool { held || status.decision.isHold || status.decision == .allowSleep(.yawnFailed) }
    /// Nothing needs the helper now, and Yawn knows of no reason why holding would still fail.
    private var holdProblemMayBeOver: Bool { problems[.hold] != nil && !isNeeded && whyHoldingFailed() == nil && !refusedForNoKnownReason }
    /// The helper refused, and Yawn doesn't know why. That it answers doesn't show that it would hold.
    private var refusedForNoKnownReason: Bool { refusedSince != nil && refusedFor == nil }
    /// Whether to look if an earlier problem with the helper is over, so that Yawn stops showing it. Not with the lid
    /// closed, because nobody reads it then.
    private var shouldLook: Bool {
        !quitting && !isNeeded && mac != nil && mac?.lidClosedSince == nil && (problems[.release] != nil || holdProblemMayBeOver)
    }

    private func look() async {
        if problems[.release] != nil, (try? await blocker.setBlocked(false)) != nil { releaseConfirmed = true; problems[.release] = nil }
        if holdProblemMayBeOver {
            goodAnswers = await [.ready, .outdated].contains(blocker.status()) ? goodAnswers + 1 : 0
            // Something may need the Mac again by now, and then only holding it counts.
            if goodAnswers > 1, holdProblemMayBeOver { problems[.hold] = nil }
        }
        nextLook = clock.steady + (goodAnswers == 1 ? Self.secondLook : Self.retry)
    }

    private func hold() async {
        stopSleeper()
        let isNew = !held
        if isNew { heldSince = awake; heldAlone = isInUse ? nil : awake }
        held = true; releaseConfirmed = false
        // Without this, macOS slows down the timers of an app without windows (App Nap),
        // and renewals could come too late.
        activity = activity ?? ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                     reason: "Keeping the Mac awake")
        do {
            try await blocker.hold(until: limits.heatLimit)
            if let asked = askedToSleep, clock.steady - asked.at < Self.timeToFallAsleep, clock.timeAsleep - asked.asleep < 1 {
                sureAt = clock.steady + Self.timeToBeSure
            }
            askedToSleep = nil
            if gaveUp { gaveUp = false; changed = true }
            // Someone is back at the Mac and it is held awake, so why it slept is old news. An agent may
            // have continued before the lid was opened.
            if isNew || status.decision == .hold(.agentsWorking), mac != nil, mac?.lidClosedSince == nil { saved.lastSleep = nil }
            failingSince = nil; releaseFailures = 0; refusedSince = nil
            problems[.hold] = nil; problems[.release] = nil; problems[.sleep] = nil
        } catch {
            let since = failingSince ?? clock.steady
            failingSince = since
            goodAnswers = 0; nextLook = -.infinity
            let refusedBefore = clock.timeAsleep == asleepAtLastTry ? refusedSince : nil
            refusedSince = nil
            if error as? BlockerError == .refused {
                let since = refusedBefore ?? clock.steady
                gaveUp = true; refusedSince = since
                refusedFor = whyHoldingFailed(near: clock.steady - since < Self.newsIsLate)
                problems[.hold] = switch refusedFor {
                case .heat: "Yawn stopped keeping your Mac awake because it got too hot."
                case .batteryFloor: "Yawn stopped keeping your Mac awake because the battery got too low."
                default: "Yawn stopped keeping your Mac awake because it can't check the battery or heat."
                }
            } else if error as? BlockerError == .notOnScreen {
                gaveUp = true
                problems[.hold] = "Yawn only keeps your Mac awake while your account is the one on screen."
            } else {
                problems[.hold] = "Yawn can't keep your Mac awake, so it sleeps as usual."
                if clock.steady - since >= Self.longestOutage { gaveUp = true }
            }
            guard gaveUp else { return }
            midHold = false     // the Mac may sleep from here on
            lastTry = clock.steady; asleepAtLastTry = clock.timeAsleep
            await letGo()
        }
    }

    private func letGo() async {
        // A Mac that falls asleep with a dead connection can't be woken from the iPhone. So Yawn tests the
        // connection while the Mac is still held awake. An agent may also continue meanwhile: sometimes one task has
        // ended, and the next only begins a moment later.
        if wasOnline || status.decision == .allowSleep(.agentsDone), mac?.lidClosedSince != nil, releaseFailures == 0, !quitting {
            if wasOnline { phone.check() }
            let check = Task {
                _ = try? await clock.sleep(Self.timeToCheckPhone)
                while !Task.isCancelled, status.decision == .allowSleep(.agentsDone), sinceAnAgentStopped < Self.timeToGoOn {
                    try? await blocker.hold(until: limits.heatLimit)
                    _ = try? await clock.sleep(1)
                }
                if !Task.isCancelled { await lookAgain() }
            }
            phoneCheck = check
            await check.value
            phoneCheck = nil
            if refresh().isHold { changed = true; return }
            if check.isCancelled, !quitting {
                // Something needed the Mac during the wait but is over already. So Yawn renews the hold and begins the
                // whole wait again, as after any other hold.
                try? await blocker.hold(until: limits.heatLimit)
                changed = true
                return
            }
        }
        do {
            try await blocker.setBlocked(false)
            releaseConfirmed = true
            problems[.release] = nil
            // The helper answers again after an outage, so Yawn tries once more to hold. Otherwise the Mac
            // would sleep in the middle of the work.
            if gaveUp, releaseFailures > 0 { releaseFailures = 0; tryAgain = true; changed = true; return }
        } catch {
            problems[.release] = "Yawn couldn't let your Mac sleep. It should be able to again in about 15 seconds."
            releaseFailures += 1
            if quitting {
                if releaseFailures < 3 { try? await clock.sleep(1); changed = true; return }
            } else if releaseFailures < 5 {
                return  // tried again at the next renewal, four times at most. By then the helper's 15 s limit has restored sleep.
            }
        }
        let failure = gaveUp ? (refusedSince == nil ? whyHoldingFailed() : refusedFor) : nil
        held = false; midHold = false; failingSince = nil; releaseFailures = 0
        releasedAt = clock.steady
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        // The iPhone or an agent may have asked for the Mac during the release.
        if refresh().isHold { changed = true; return }
        fallAsleep(failure: failure)
        saved.wokenBy = []
    }

    private var lastAgentWake: (platform: WakePlatform, at: Date, heard: Double, steady: Double)? { agentWakes.values.max { $0.steady < $1.steady } }

    private var sinceAnAgentStopped: Double { sessions.map { abs(clock.now.timeIntervalSince($0.since)) }.min() ?? .infinity }

    /// Waits until the agent monitor has looked at the agents once more. On a busy Mac its news can be many seconds
    /// late, so waiting alone proves nothing. After about a minute Yawn stops waiting, because a look that hangs must
    /// not keep a Mac awake in a bag. At a safety limit it doesn't wait either.
    private func lookAgain() async {
        let wait = Task {
            for _ in 1...60 where status.decision == .allowSleep(.agentsDone) {
                try? await blocker.hold(until: limits.heatLimit)
                try await clock.sleep(1)
            }
        }
        Task { if let new = await agents.look() { agentsChanged(to: new) }; wait.cancel() }
        await withTaskCancellationHandler { _ = try? await wait.value } onCancel: { wait.cancel() }
    }

    private var awake: Double { clock.steady - clock.timeAsleep }
    /// How far the clock is ahead of `steady`. Only changes when the clock is set.
    private var clockIs: Double { clock.now.timeIntervalSinceReferenceDate - clock.steady }

    /// A safety limit is only the reason if it cut off an agent: one that was working, or one with a question that Yawn
    /// was still waiting for. Otherwise the Mac would have slept soon anyway, and the reason is `agentsDone`.
    private func whySleep(_ reason: SleepReason, at time: Date) -> SleepReason {
        guard reason == .batteryFloor || reason == .heat else { return reason }
        let busy = sessions.filter { $0.isBusy || $0.question != nil }
        return decide(sessions: busy, phoneSeen: nil, mac: MacState(), settings: limits, now: time).isHold ? reason : .agentsDone
    }

    /// Notes why the Mac falls asleep now. If it has slept already, pass how long it had
    /// been asleep before that as `asleep`.
    private func sleeps(because reason: SleepReason, at time: Date, asleep: Double? = nil) {
        let why = whySleep(reason, at: time)
        saved.lastSleep = why
        let isCutOff = [.batteryFloor, .heat].contains(why) && sessions.contains(where: \.isBusy)
        saved.cutOff = isCutOff && why != saved.cutOffTold ? .init(reason: why, asleep: asleep ?? clock.timeAsleep) : nil
    }

    /// Call this when the user has read why the Mac slept in the middle of an agent's
    /// work, or doesn't want to hear of it.
    public func cutOffWasSeen() {
        if let cut = saved.cutOff { saved.cutOffTold = cut.reason }
        saved.cutOff = nil
        refresh()
    }

    /// Whether this safety limit would allow the Mac to stay awake again.
    private func isOver(_ limit: SleepReason, for mac: MacState) -> Bool {
        limit == .heat ? mac.heat < limits.heatLimit : mac.batteryPercent > (mac.onBattery ? limits.batteryFloor : Self.empty)
    }

    /// When a session last changed its state, in `steady` time. A lost connection only counts from then on,
    /// so an agent still gets its wait after it stops. It may be about to continue by itself, for example
    /// if only Yawn's server can't be reached.
    private func waitingSince(_ now: Date) -> Double {
        guard settings.enabled, let last = sessions.map(\.since).max() else { return -.infinity }
        return clock.steady - max(0, now.timeIntervalSince(last))
    }

    /// The helper only says no, so this works out which safety limit it was, or returns nil. The helper reads the Mac
    /// itself and may have been first to see a change. So with `near`, a value just before the limit is enough.
    private func whyHoldingFailed(near: Bool = false) -> SleepReason? {
        if status.mac.heat >= limits.heatLimit { return .heat }
        if status.mac.batteryPercent <= Self.empty + (near ? 1 : 0) { return .batteryFloor }    // this limit also counts on the charger
        return near && status.mac.heat.rawValue == limits.heatLimit.rawValue - 1 ? .heat : nil
    }

    /// If the lid was already closed when the hold ended, the Mac usually stays awake until something asks for
    /// sleep. Asking works even if another app prevents idle sleep. Yawn only asks again if the Mac didn't
    /// sleep at all, so that it doesn't send a Mac back to sleep that has just woken. It stops when the lid
    /// opens or a new hold starts. News of the lid can be late, above all when opening the lid woke the Mac,
    /// so Yawn reads the lid before every try.
    private func fallAsleep(after delay: Double = 0, failure: SleepReason? = nil) {
        stopSleeper()
        guard mac?.lidClosedSince != nil, mayAskForSleep else { return }
        leaving = (clock.timeAsleep, saved.lastSleep, saved.cutOff)
        // If the iPhone was used a short time ago, what ended the hold is also the reason for
        // the sleep, even if it cut off no agent.
        let pressed = phoneSeen.contains { clock.steady - $1 < settings.minutes(after: $0) * 60 }
        if let failure {
            sleeps(because: failure, at: clock.now)
            if pressed { saved.lastSleep = failure }
        } else if delay == 0, case .allowSleep(let reason) = refresh() { sleeps(because: reason, at: clock.now) }
        let before = clock.timeAsleep
        sleeper = Task {
            func stillAwake() -> Bool { !Task.isCancelled && clock.timeAsleep - before < 1 }
            if delay > 0 { try? await clock.sleep(delay) }
            var tries = 0
            while stillAwake() {
                if await sensors.lidIsClosed(), !Task.isCancelled {
                    askedToSleep = (clock.steady, clock.timeAsleep)
                    log("asks for sleep")
                    do { try await blocker.sleepNow() } catch { log("asking for sleep failed") }
                }
                if quitting { return }
                tries += 1
                if gaveUp, !Task.isCancelled { sleeper = nil; return }  // holding is tried again first
                if stillAwake() { try? await clock.sleep(tries < 3 ? Self.timeToFallAsleep : 600) }
                if stillAwake() {
                    problems[.sleep] = YawnStatus.stayedAwake
                    refresh()
                }
            }
            guard !Task.isCancelled else { return }
            problems[.sleep] = nil
            sleeper = nil
            if refresh().isHold { act() }       // macOS woke the Mac, perhaps minutes before a planned run
        }
    }

    private func stopSleeper() {
        sleeper?.cancel()
        sleeper = nil
        // The Mac never slept, for example because the charger was only unplugged for a
        // moment. So what was noted before is put back.
        if let leaving, clock.timeAsleep - leaving.asleep < 1 { (saved.lastSleep, saved.cutOff) = (leaving.lastSleep, leaving.cutOff) }
        leaving = nil
    }

    // MARK: - For a report

    /// What the log said last, and when.
    @ObservationIgnored private var noted = (line: "", problem: String?.none, at: 0.0, asleep: 0.0)

    /// Writes a line to the Mac's log whenever something changes that decides about sleep. Without it, nobody could
    /// find out later why a Mac slept or didn't. People may post these lines in an issue. So they only contain fixed
    /// words from Yawn's code and numbers: no chat, no folder, no name.
    private func note() {
        guard !quitting, mac != nil || status.problem != nil else { return }
        let agents = (AgentKind.allCases + [.grokBot]).compactMap { kind -> String? in
            let busy = sessions.filter { $0.agent == kind && $0.isBusy }
            if busy.isEmpty { return nil }
            // Only the strongest sign that the agent is busy goes into the log.
            return busy.contains { $0.state == .working && !$0.isGuessed } ? "\(kind.rawValue) works"
                : busy.contains { !$0.isGuessed } ? "\(kind.rawValue) left a command running" : "\(kind.rawValue) seems busy, but says nothing"
        }
        let why = switch status.decision {
        case .hold(let reason): "stays awake (\(reason.rawValue))"
        case .allowSleep(let reason): "may sleep (\(reason.rawValue))"
        }
        let lid = mac.map { $0.lidClosedSince != nil ? "lid closed" : $0.lidIsOpen ? "lid open" : "at a display" } ?? "lid unknown"
        let heat = mac.map { $0.heat >= .serious ? ["hot"] : [] } ?? []
        let line = ([why] + agents + [lid] + heat).joined(separator: ", ")
        guard line != noted.line || status.problem != noted.problem else { return }

        let passed = clock.steady - noted.at, slept = clock.timeAsleep - noted.asleep
        if slept > 1 { log("slept \(Self.minutes(slept)) of the last \(Self.minutes(passed)) minutes") }
        if line != noted.line { log(line + (mac.map { ", \($0.batteryPercent)% \($0.onBattery ? "on battery" : "plugged in")" } ?? "")) }
        if status.problem != noted.problem { log("problem: \(status.problem ?? "none any more")") }
        noted = (line, status.problem, clock.steady, clock.timeAsleep)
    }

    private static func minutes(_ seconds: Double) -> Int { Int((seconds / 60).rounded(.up)) }

    // MARK: - Remembering

    private struct Saved: Codable, Equatable {
        var settings = YawnSettings()
        var lastSleep: SleepReason?
        /// `timeAsleep` at Yawn's last check. It starts at 0 again when the Mac restarts.
        var asleep = 0.0
        /// A safety limit sent the Mac to sleep in the middle of an agent's work, and the user hasn't read that yet.
        /// `asleep` is how long the Mac had slept before that.
        struct CutOff: Codable, Equatable { var reason: SleepReason, asleep: Double }
        var cutOff: CutOff?
        /// The safety limit that the user has read about. Until it is over, the Mac may fall asleep because of it
        /// again and again, and that is no news.
        var cutOffTold: SleepReason?
        var heardFromPhone = false
        var madePhoneKeys = false
        /// Not in the file of someone who never added an agent.
        var keysAreForAgents: Bool?, openedAgents: Set<WakePlatform>?, lostAgents: [WakePlatform: Date]?
        var awaitsFirstPress = false
        /// The iPhone was told that this Mac can't stay awake, and nothing has changed that since.
        var saidNoStay = false
        /// When Wake Mac was last tapped, and when an agent app was last opened on the iPhone.
        var pressed: Date?, opened: Date?
        /// How the iPhone was used since the closed Mac was last released or slept. Empty while the lid is open.
        var wokenBy: Set<PhoneWay> = []
        /// The Wake Mac in use says when the user taps it. So every other wake request counts as opening an app.
        var saysTaps = false
        /// `chat` is nil in the file of an older Yawn, which saved only the date. Then it counts for every chat.
        struct SkippedRun: Codable, Hashable { var chat: AgentSession.ID?, date: Date }
        /// The planned runs that the user skipped. They are saved, because an update may restart Yawn before their time
        /// comes.
        var skipped: Set<SkippedRun> = []
        var loginItemWasSet = false
        var loginItemMac: String?
        var setupWasBegun = false
        var setupWasFinished = false
        var lastCounted: Int?
        var stepsThatWorked: Set<String> = []
        var knowsSleepIsOff = false
        private static let unknownDay = 0

        init() {}

        init(from decoder: any Decoder) throws {
            let saved = try decoder.container(keyedBy: CodingKeys.self)
            settings = try saved.decode(YawnSettings.self, forKey: .settings)       // always there, or the file is damaged
            lastSleep = try? saved.decode(SleepReason.self, forKey: .lastSleep)
            cutOff = try? saved.decode(CutOff.self, forKey: .cutOff)
            cutOffTold = try? saved.decode(SleepReason.self, forKey: .cutOffTold)
            knowsSleepIsOff = (try? saved.decode(Bool.self, forKey: .knowsSleepIsOff)) ?? false
            asleep = (try? saved.decode(Double.self, forKey: .asleep)) ?? 0
            heardFromPhone = (try? saved.decode(Bool.self, forKey: .heardFromPhone)) ?? false
            madePhoneKeys = (try? saved.decode(Bool.self, forKey: .madePhoneKeys)) ?? false
            keysAreForAgents = try? saved.decode(Bool.self, forKey: .keysAreForAgents)
            openedAgents = try? saved.decode(Set<WakePlatform>.self, forKey: .openedAgents)
            lostAgents = try? saved.decode([WakePlatform: Date].self, forKey: .lostAgents)
            awaitsFirstPress = (try? saved.decode(Bool.self, forKey: .awaitsFirstPress)) ?? false
            saidNoStay = (try? saved.decode(Bool.self, forKey: .saidNoStay)) ?? false
            pressed = try? saved.decode(Date.self, forKey: .pressed)
            opened = try? saved.decode(Date.self, forKey: .opened)
            wokenBy = (try? saved.decode(Set<PhoneWay>.self, forKey: .wokenBy)) ?? []
            saysTaps = (try? saved.decode(Bool.self, forKey: .saysTaps)) ?? false
            skipped = (try? saved.decode(Set<SkippedRun>.self, forKey: .skipped))
                ?? Set(((try? saved.decode(Set<Date>.self, forKey: .skipped)) ?? []).map { SkippedRun(chat: nil, date: $0) })
            setupWasBegun = (try? saved.decode(Bool.self, forKey: .setupWasBegun)) ?? false
            if saved.contains(.lastCounted) { lastCounted = (try? saved.decode(Int.self, forKey: .lastCounted)) ?? Self.unknownDay }
            setupWasFinished = (try? saved.decode(Bool.self, forKey: .setupWasFinished)) ?? false
            stepsThatWorked = (try? saved.decode(Set<String>.self, forKey: .stepsThatWorked)) ?? []
            loginItemWasSet = (try? saved.decode(Bool.self, forKey: .loginItemWasSet)) ?? false
            loginItemMac = try? saved.decode(String.self, forKey: .loginItemMac)
        }

        init(_ data: Data) {
            if let saved = try? JSONDecoder().decode(Saved.self, from: data) { self = saved; return }
            // The file is damaged. Pick out every simple `"name": value` that is still whole.
            let text = String(decoding: data, as: UTF8.self)
            // A switch that can't be read may have been off.
            var whole = Dictionary(uniqueKeysWithValues: ["enabled", "wakesFromPhone", "popsUp", "countsThisMac"].map { ($0, "\"\($0)\":false") })
            whole["stopsAtHot"] = "\"stopsAtHot\":true"      // the careful choice
            for match in text.matches(of: /"(\w+)"\s*:\s*(true|false|-?[0-9]+(?:\.[0-9]+)?|"\w*")\s*[,}]/) {
                whole[String(match.1)] = "\"\(match.1)\":\(match.2)"
            }
            let found = whole.values.joined(separator: ",")
            if let saved = try? JSONDecoder().decode(Saved.self, from: Data("{\(found),\"settings\":{\(found)}}".utf8)) { self = saved }
            if lastCounted == nil { lastCounted = Self.unknownDay }               // or this Mac might count as new again
        }
    }

    public nonisolated static var defaultFile: URL {
        URL.applicationSupportDirectory.appending(path: "Yawn/state.json")
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: file, options: .atomic)
            problems[.saving] = nil
        } catch {
            problems[.saving] = "Yawn couldn't save your settings."
        }
    }

    /// What can go wrong, most important first.
    private enum Part: CaseIterable { case sensors, release, hold, sleep, agents, saving }
}

extension YawnStatus {
    static let stayedAwake = "Your Mac stayed awake with the lid closed. Another app may be keeping it awake."
    /// Nothing went wrong, except perhaps that the closed Mac didn't go to sleep.
    public var isFineBesidesSleep: Bool { problem == nil || problem == Self.stayedAwake }
}

private extension Decision {
    var isHold: Bool { if case .hold = self { true } else { false } }
}
