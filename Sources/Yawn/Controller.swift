import Foundation
import Observation
import YawnAgents
import YawnCore

/// Everything the app is made of. The real pieces are in Real.swift, the pretend ones in Demo.swift.
struct Pieces {
    var agents: any AgentMonitoring
    var hooks: any HookInstalling
    var installedAgents: @MainActor () -> [AgentKind: AgentForm]
    var sensors: any MacSensing
    var blocker: any RemovableBlocking
    /// Nil if this copy has no server. `shortcut` is the link to the shared Wake Mac. Without it, there is no QR code.
    var phone: (link: any PhonePairing, shortcut: URL?)?
    /// The address of Yawn's server.
    var server: URL?
    /// Without it, there is only Yawn's server.
    var servers: (any ServerChoosing)?
    /// The agents in the cloud that may wake this Mac. Nil if this copy has no server.
    var wakeAgents: (any WakeAgentLinking)?
    var offeredAgents = WakePlatform.offered
    /// Opens a page in the program with this ID if that is a browser, otherwise in the default one. Returns whether that worked.
    var openInBrowser: @MainActor (URL, pid_t?) async -> Bool = { _, _ in false }
    var copy: @MainActor (String) -> Void = { _ in }
    /// Copies a text and says when it was pasted, see `Clipboard`.
    var copyInTurn: @MainActor (String, @escaping @MainActor (Clipboard.News) -> String?) -> Task<Void, Never> = { _, _ in Task {} }
    /// Makes a Wake Mac shortcut with the keys inside. If nil, the iPhone gets the shared Wake Mac through the QR code.
    var ownShortcut: (any ShortcutMaking)?
    /// Sends a file with AirDrop, and waits until macOS's window for that is closed.
    var airDrop: (@MainActor (URL) async -> PhoneSending)?
    var login: any LoginItem
    /// The first number of the macOS version, for example 27.
    var macOS = Self.macOS
    /// Identifies this Mac. Nil if macOS doesn't give its hardware ID.
    var thisMac: String?
    /// Nil if this copy can't update itself.
    var updates: (any Updating)?
    /// Sends Yawn's version, and whether this is the first time. Returns false only if the message surely wasn't
    /// counted. Nil if this copy never sends it.
    var sendCount: (@Sendable (_ isFirst: Bool) async -> Bool)?
    /// Whether one of Yawn's windows, its menu or the password window is open.
    var isInUse: @MainActor () -> Bool = { false }
    var clock: any TimeKeeping = SystemClock()
    /// Logs why the Mac may or may not sleep.
    var log: @Sendable (String) -> Void = { _ in }
    /// Holds everything Yawn saves.
    var folder: URL
    var sleepIsOff: @MainActor () -> Bool?
    /// Whether sleep is off because of Yawn, for any user of this Mac. Also true if Yawn can't find out.
    var sleepIsOffForYawn: @MainActor () -> Bool = { true }
    /// Has the helper turn sleep back on, whoever turned it off.
    var allowSleep: @MainActor () async throws -> Void = { throw CancellationError() }
    var open: @MainActor (AgentKind) -> Void
    var openRemoteControl: @MainActor (AgentKind) -> Void = { _ in }
    /// Whether another Yawn is in this one's place now.
    var wasReplaced: @MainActor () -> Bool = { false }
    /// Quits, and opens the Yawn that is in this one's place.
    var reopen: @MainActor () -> Void = {}
    var forgetPreferences: @MainActor () -> Void
    /// Moves Yawn itself to the Trash. Throws if it can't.
    var trashYawn: @MainActor () throws -> Void
    var quit: @MainActor () -> Void
    var surroundings: (any Surroundings)?
    /// Has the helper keep the iPhone link's connection alive during sleep, until the task is cancelled. Calls `tell`
    /// with the reason if the iPhone can't wake this Mac, or with nil if it knows of none.
    typealias KeepReachable = @Sendable (_ tell: @escaping @Sendable (PhoneTrouble?) async -> Void) async -> Void
    var keepPhoneReachable: KeepReachable?
    /// Whether this Mac has a network that could lead to the internet. A router without internet counts too.
    var isOnline: @MainActor () -> Bool = { true }

    /// Read with `sysctl`, because macOS may tell a program that was built with an older Xcode another number.
    static let macOS: Int = {
        var text = [UInt8](repeating: 0, count: 32), size = text.count
        guard sysctlbyname("kern.osproductversion", &text, &size, nil, 0) == 0 else { return 0 }
        return Int(String(decoding: text.prefix { $0 != UInt8(ascii: ".") && $0 != 0 }, as: UTF8.self)) ?? 0
    }()
}

/// Whether an agent is there as an app, or only as a command in Terminal. Setup explains the approval differently then.
enum AgentForm { case app, command }

/// `prepare` and `uninstall` may show macOS's password window, so they only run after the user pressed a button.
/// Both throw `BlockerError.cancelled` if the user says no there.
protocol RemovableBlocking: SleepBlocking {
    /// Whether `uninstall` would show the password window now.
    var asksBeforeUninstall: Bool { get }
    func uninstall() async throws
}

protocol PhonePairing: PhoneLinking {
    var isPaired: Bool { get }
    /// There are surely none. `isPaired` is also false while they can't be read.
    var hasNoKeys: Bool { get }
    /// Throws `PhoneIsTaken` if the pairing file has another Mac's key, unless `replacing`. `newKey` makes new keys.
    func pairIfNeeded(replacing: Bool, newKey: Bool) async throws
    /// Makes the keys for the Wake Mac shortcut that Yawn makes. If the QR code was used before, there may be a pairing
    /// file in iCloud Drive. New keys then go in there too, and this returns true.
    func makeKeys(new: Bool) async throws -> Bool
    /// Returns whether the iPhone was set up for this Mac until now, or nil if Yawn can't tell.
    func unpair() async throws -> Bool?
    /// Returns whether the keys are gone. They stay if a wake request was accepted.
    func unpairIfUnused() async throws -> Bool
    func owner() async -> ButtonOwner
}

extension PhonePairing {
    var hasNoKeys: Bool { !isPaired }
}

struct PhoneIsTaken: Error {}

/// The choice of the server that passes on the iPhone's wake requests. Nil always stands for Yawn's own.
protocol ServerChoosing: Sendable {
    var ownServer: URL? { get }
    /// Throws a `ServerProblem` if no Yawn server answers at that address. Changes nothing.
    func server(at typed: String) async throws -> URL?
    /// Also deletes the iPhone's keys.
    func use(_ server: URL?) async throws
}

/// Makes the Wake Mac shortcut with this Mac's keys inside. That takes a file, and `clean` deletes all of these files.
protocol ShortcutMaking: Sendable {
    /// Opens Wake Mac in Shortcuts. Returns whether there may have been one before. Then `wasAdded`
    /// may not notice the new one.
    func add() async throws -> Bool
    func wasAdded() async -> Bool
    /// Makes the same Wake Mac as a new file, for AirDrop. The caller has to `delete` it.
    func file() async throws -> URL
    func delete(_ file: URL)
    /// Whether the user has any Wake Mac. Also true if Yawn can't find out.
    func isThere() async -> Bool
    func clean()
}

enum LoginItemState { case on, off, turnedOffInSystemSettings }

@MainActor protocol LoginItem {
    var state: LoginItemState { get }
    func turnOn() throws
    func turnOff() throws
    /// If the user turned Yawn off in System Settings, only the user can turn it on again, and only there.
    func openSystemSettings()
}

struct NoPhone: PhoneLinking {
    func events() -> AsyncStream<PhoneEvent> { AsyncStream { $0.finish() } }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {}
    func stop() async {}
    func check() {}
}

/// Does the work behind Yawn's windows and menu. It knows nothing about how they look.
@MainActor @Observable final class Controller: YawnControlling {
    private(set) var steps: [SetupStep: StepState] { didSet { stepsChanged(from: oldValue) } }
    @ObservationIgnored let popUps: PopUpKeeper?
    private(set) var helperIsOutdated = false
    private(set) var phoneLink: URL?
    private(set) var phoneShortcut: PhoneShortcut?
    var hasPhoneCode: Bool { pieces.phone?.shortcut != nil }
    private(set) var sawShortcut = false
    var lastPhoneAutomation: Date? { coordinator.lastAutomation }
    var phoneShowsList: Bool { coordinator.lastWasFirst }
    var sendsAutomation: Bool { pieces.macOS >= 27 }
    var macOSWarnsAboutYawn: Bool { pieces.macOS >= 27 }
    private(set) var ownServer: String?
    private(set) var phoneIsPaired = false
    var phoneIsLost: Bool {
        steps[.phone] != .notNeeded && !phoneIsPaired && coordinator.stepsThatWorked.contains(SetupStep.phone.rawValue)
    }
    /// Whether this Mac has keys for the iPhone, even if no wake request has arrived yet.
    private var hasPhoneKeys = false
    private var keyIsMissing = false
    private(set) var phoneIsTaken = false
    var phoneTrouble: PhoneTrouble? { hasPhoneKeys && !coordinator.keysAreForAgents && !phoneIsTaken && settings.wakesFromPhone ? lastingTrouble ?? (keyIsMissing ? .noKey : nil) : nil }
    private var lastingTrouble: PhoneTrouble?
    var steadyPhoneTrouble: PhoneTrouble? { phoneTrouble == nil ? nil : steadyTrouble }
    private var steadyTrouble: PhoneTrouble?
    var status: YawnStatus { coordinator.status }
    var settings: YawnSettings {
        get { coordinator.settings }
        set {
            if removed { return }       // or the deleted folder would come back
            let phoneSwitched = newValue.wakesFromPhone != settings.wakesFromPhone
            coordinator.settings = newValue
            if phoneSwitched { agentSwitch?.setPhoneMayWake(newValue.wakesFromPhone); waitForPhone() }
            updatePopUp()
        }
    }
    var opensAtLogin: Bool {
        get { loginIsOn }
        set {
            if removed { return }
            coordinator.loginItemWasSet = true
            coordinator.loginItemMac = nil
            do { if newValue { try pieces.login.turnOn() } else { try pieces.login.turnOff() } } catch {}
            readLoginItem()     // if macOS said no, the switch goes back
            if newValue, pieces.login.state == .turnedOffInSystemSettings { pieces.login.openSystemSettings() }
        }
    }
    private var loginIsOn = false
    var updatesItself: Bool? {
        get { updatesAreOn }
        set {
            guard !removed, let newValue, let updates = pieces.updates, updates.canInstall else { return }
            updates.isOn = newValue
            updatesAreOn = updates.isOn
        }
    }
    private var updatesAreOn: Bool?
    var countsThisMac: Bool? {
        get { pieces.sendCount == nil ? nil : settings.countsThisMac }
        set { if let newValue, pieces.sendCount != nil { settings.countsThisMac = newValue } }
    }
    private let agentSwitch: WakeAgentSwitch?
    let accountCannotUpdate: Bool
    private(set) var removal = Removal.no
    var removingNeedsPassword: Bool { pieces.blocker.asksBeforeUninstall }
    /// Whether any step of setup ever worked. Then the user doesn't need the welcome page again, even if
    /// something stopped working.
    var hasBegunSetup: Bool { !coordinator.stepsThatWorked.isEmpty }
    /// Whether the user never entered the password, so that Yawn could never keep this Mac awake. An outdated
    /// helper shows that the user did.
    var neverHadPassword: Bool { !coordinator.stepsThatWorked.contains(SetupStep.keepAwake.rawValue) && !helperIsOutdated }

    /// Whether Yawn opens setup when it starts. Call once, after `start`. `quietly` means that macOS opened Yawn at
    /// login. If the user never entered the password, setup opens every time except at login.
    ///
    /// If the helper worked before and is gone, the user may think that everything still works. That happens if Yawn was
    /// in the Trash for a while, or came to a new Mac without the helper. The user then sees setup once, even at login,
    /// and not again until a helper has worked in between. A helper that is outdated or slow to answer isn't gone.
    func opensSetup(quietly: Bool) -> Bool {
        if neverHadPassword { return !quietly }
        guard helperIsGone, removal == .no, !coordinator.stepsThatWorked.contains(Self.told(.keepAwake)) else { return false }
        coordinator.stepsThatWorked.insert(Self.told(.keepAwake))
        guard coordinator.isSaved || !quietly else { return false }     // if this can't be saved, setup would open at every login
        setupSaidIt = true
        return true
    }

    var isSetUp: Bool { steps.values.allSatisfy { $0 == .done || $0 == .notNeeded } }

    @ObservationIgnored private let pieces: Pieces
    @ObservationIgnored private let coordinator: Coordinator
    /// How many times each step is running now. A step the user left may still be finishing.
    @ObservationIgnored private var running: [SetupStep: Int] = [:]
    @ObservationIgnored private var settingUpBlocker: Task<Void, any Error>?
    @ObservationIgnored private var checker: Task<Void, Never>?
    @ObservationIgnored private var helperCheck: Task<Void, Never>?
    /// The helper worked before, and still didn't answer after a while.
    @ObservationIgnored private var helperIsLost = false
    /// The helper isn't installed on this Mac at all.
    @ObservationIgnored private var helperIsGone = false
    /// Setup was opened because the helper is gone, so no pop-up has to say it again.
    @ObservationIgnored private var setupSaidIt = false
    /// The user has seen the pop-up about the helper since Yawn was opened.
    @ObservationIgnored private var helperWasTold = false
    @ObservationIgnored private var reachable: Task<Void, Never>?
    /// Why the iPhone can't wake this Mac right now. Nil if it can, or if Yawn doesn't know yet.
    @ObservationIgnored private var trouble: PhoneTrouble?
    @ObservationIgnored private var troubleLasts: Task<Void, Never>?
    @ObservationIgnored private var phoneCheck: Task<Void, Never>?
    @ObservationIgnored private var forgetting: Task<Void, Never>?
    @ObservationIgnored private var afterWake: Task<Void, Never>?
    /// Brings Yawn's hooks in the agents' settings up to date, for example after an update of Yawn. Nothing else may
    /// change them before this is done.
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshed = false
    @ObservationIgnored private var watching: Task<Void, Never>?
    /// Agents that are still installed but not connected to Yawn any more, and the user hasn't been told yet.
    @ObservationIgnored private var lost: Set<SetupStep> = []
    /// Agents that Yawn has tried to connect by itself since it was opened, see `connectNewer`.
    @ObservationIgnored private var tried: Set<AgentKind> = []
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private var counting: Task<Void, Never>?
    /// Yawn was just asked to quit for a new version.
    @ObservationIgnored private var quitsForUpdate = false
    /// Yawn is quitting for the one in its place.
    @ObservationIgnored private var isReopening = false
    private(set) var sleepTrouble: SleepTrouble?
    @ObservationIgnored private var isTurningSleepOn = false
    @ObservationIgnored private var sleepWatch: Task<Void, Never>?
    @ObservationIgnored private var sleepLook: Task<Void, Never>?
    @ObservationIgnored private var newAgentLook: Task<Void, Never>?
    /// Something else had turned sleep off at both of the last two checks, ten minutes apart.
    @ObservationIgnored private var sleepStaysOff = false
    @ObservationIgnored private var removing: Task<Void, Never>?
    /// Removing Yawn has passed the point where the user could still cancel.
    @ObservationIgnored private var removed = false
    /// For the next run of the iPhone step only: the user agreed to replace the other Mac.
    @ObservationIgnored private var mayReplacePhone = false
    /// Wake Mac was opened in Shortcuts with the current key. Its window there may still be open, so the user may still
    /// add it. That is also true after a later run of the step that ended before it opened another one.
    @ObservationIgnored private var mayStillBeAdded = false
    /// For the next run only: the user asked for the QR code.
    @ObservationIgnored private var usesPhoneCode = false
    /// For the next run only: open Wake Mac in Shortcuts, even if there seems to be one already.
    @ObservationIgnored private var addsShortcut = false
    /// The iPhone step was opened again after setup. The iPhone may still be set up from before, and this keeps
    /// `checkSteps` from setting the step back to done in the meantime.
    @ObservationIgnored private var phoneStepIsOpen = false
    /// When the reopened iPhone step turned waking from the iPhone back on. If no wake request arrives after that,
    /// closing the step turns it off again.
    @ObservationIgnored private var turnedPhoneOn: Date?
    /// For the next run only: make a new key.
    @ObservationIgnored private var makesNewKey = false
    /// Deletes keys that were made for an agent which then wasn't added.
    @ObservationIgnored private var forgettingAgentKeys: Task<Void, Never>?

    init(_ pieces: Pieces) {
        self.pieces = pieces
        agentSwitch = pieces.wakeAgents.map { WakeAgentSwitch($0, offered: pieces.offeredAgents, clock: pieces.clock, openPage: pieces.openInBrowser, copy: pieces.copy, copyInTurn: pieces.copyInTurn) }
        popUps = pieces.surroundings.map { PopUpKeeper(mac: $0, clock: pieces.clock) }
        steps = Dictionary(uniqueKeysWithValues: SetupStep.allCases.map { ($0, .waiting) })
        accountCannotUpdate = pieces.updates?.canInstall == false
        updatesAreOn = accountCannotUpdate ? nil : pieces.updates?.isOn
        ownServer = pieces.servers.map { $0.ownServer?.absoluteString ?? "" }
        coordinator = Coordinator(agents: pieces.agents, phone: pieces.phone?.link ?? NoPhone(), sensors: pieces.sensors,
                                  blocker: pieces.blocker, clock: pieces.clock, file: pieces.folder.appending(path: "state.json"), log: pieces.log)
        coordinator.appsWakeIt = sendsAutomation
    }

    func start() async {
        // First, so that a new version can still come if a mistake in this one stops what follows.
        if !accountCannotUpdate { pieces.updates?.start { [weak self] in self?.update($0) } }
        // Codex may take a while, and holding the Mac awake shouldn't wait for it.
        refreshing = Task {
            await Task.detached { [hooks = pieces.hooks] in hooks.refresh() }.value
            refreshed = true
            if !removed { await checkSteps() }
            updatePopUp()
        }
        watching = Task { await watchAgents() }
        sleepLook = Task { await watchSleep() }
        lookForNewAgents()
        popUps?.needWasSeen = { [weak self] in self?.wasSeen($0) }
        readLoginItem()
        pieces.ownShortcut?.clean()     // Yawn may have crashed
        forgetUnusedKeys()
        await checkSteps()
        coordinator.statusChanged = { [weak self] in
            self?.updatePopUp()
            self?.missHelper()
        }
        coordinator.setupWaitsForPress = { [weak self] in self?.running[.phone, default: 0] ?? 0 > 0 }
        popUps?.start()
        reachable = pieces.keepPhoneReachable.map { keep in Task { await keep { await self.phoneHas($0) } } }
        counting = pieces.sendCount.map { send in Task { await countDaily(send) } }
        startAgents()
        await coordinator.start()
    }

    private func updatePopUp() {
        if !settings.popsUp, status.cutOff != nil { coordinator.cutOffWasSeen() }      // or it would come up much later
        popUps?.update(questions: status.questions, need: need, lidClosed: status.mac.lidClosedSince != nil,
                       turnedOn: settings.popsUp)
    }

    private func stepsChanged(from old: [SetupStep: StepState]) {
        // The iPhone link only asks the new helper in a moment. Until then its last answer is out of date.
        if old[.keepAwake] != .done, steps[.keepAwake] == .done, lastingTrouble == .helper { waitForPhone() }
        if !removed {
            let done = steps.filter { $0.value == .done }.keys
            let worked = coordinator.stepsThatWorked.union(done.map(\.rawValue)).subtracting(done.map(Self.told))
            if worked != coordinator.stepsThatWorked { coordinator.stepsThatWorked = worked }
        }
        if steps[.keepAwake] == .done { (helperIsLost, setupSaidIt) = (false, false) }
        updatePopUp()
    }

    /// What the pop-up says that Yawn needs. Only about things that worked before, because skipping a
    /// step is the user's choice.
    private var need: YawnNeed? {
        let password: YawnNeed? = helperIsLost && steps[.keepAwake] == .waiting ? .password : nil
        if password != nil, !helperIsOutdated { return setupSaidIt ? nil : password }
        if let reason = status.cutOff { return .cutOff(reason) }
        // An outdated helper still works, so a lost connection to an agent comes first. The pop-up about the update
        // only has to be seen once each time Yawn is opened.
        let update = helperWasTold ? nil : password
        guard refreshed else { return update }
        if Self.agents.contains(where: stoppedWorking) { return .setup }
        let gone = Self.agents.filter { steps[$0] == .waiting && lost.contains($0) && isLost($0, $1) }.map(\.1)
        if !gone.isEmpty { return .connection(gone) }
        if case .allowSleep = status.decision, status.isFineBesidesSleep, sleepStaysOff, sleepIsOffElsewhere, !knowsSleepIsOff { return update ?? .sleep }
        return update
    }

    /// An agent that was uninstalled is `.notNeeded`.
    private func stoppedWorking(_ step: SetupStep, _ agent: AgentKind) -> Bool {
        steps[step] == .waiting && coordinator.stepsThatWorked.contains(step.rawValue)
            && ([.outdated, .needsTrust].contains(pieces.hooks.status(of: agent)) || isSilent(agent) && !coordinator.stepsThatWorked.contains(Self.silent(step)))
    }

    private func isSilent(_ agent: AgentKind) -> Bool { pieces.hooks.status(of: agent) == .silent }

    /// Saved like `told`, but never removed. After another try the step looks done, until the agent works again without
    /// telling Yawn. That shouldn't bring the pop-up back.
    private static func silent(_ step: SetupStep) -> String { "\(step.rawValue) is silent" }

    // MARK: - An agent's settings without Yawn

    private static let agents = AgentKind.offered.map { (SetupStep($0), $0) }

    /// The entry in `stepsThatWorked` that means the user was told about the loss of this agent or the helper. It is
    /// removed once that works again.
    private static func told(_ step: SetupStep) -> String { "\(step.rawValue) is gone" }

    /// Yawn's entries are gone, or the file can't be read or turns them off. The agent may have been reset, or its settings
    /// come from an older copy. But someone may also have done it on purpose, so Yawn says it once and changes nothing.
    private func isLost(_ step: SetupStep, _ agent: AgentKind) -> Bool {
        refreshed && removal == .no && running[step, default: 0] == 0 && !coordinator.stepsThatWorked.contains(Self.told(step))
            && coordinator.stepsThatWorked.contains(step.rawValue)
            && pieces.hooks.status(of: agent) == .notInstalled && pieces.installedAgents()[agent] != nil
    }

    /// Looks now and then, because nothing tells Yawn. Twice in a row, because somebody may just be writing the file.
    private func watchAgents() async {
        await refreshing?.value
        var before: Set<SetupStep> = []
        while !Task.isCancelled {
            let now = Set(Self.agents.filter(isLost).map(\.0))
            let sure = now.intersection(before)
            before = now
            if lost != sure || Self.agents.contains(where: { steps[$0] == .done && isSilent($1) }) {
                lost = sure
                await checkSteps()
                updatePopUp()
            }
            do { try await pieces.clock.sleep(now == sure ? 600 : 60) } catch { return }
        }
    }

    /// Often, because somebody may close the Mac soon after the first prompt. Only once Yawn runs and setup was finished.
    private func lookForNewAgents() {
        guard watching != nil, newAgentLook == nil, coordinator.setupWasFinished else { return }
        newAgentLook = Task {
            await refreshing?.value
            while !Task.isCancelled {
                if hasNewAgent { await checkSteps() }
                do { try await pieces.clock.sleep(45) } catch { return }
            }
        }
    }

    /// Whether a newer agent came, or was opened for the first time. Only looks for the programs if one has a folder by now, or if
    /// Yawn has no agent at all.
    private var hasNewAgent: Bool {
        let hasNone = !Self.agents.contains { steps[$0.0] == .done }
        return AgentKind.newer.contains { steps[SetupStep($0)] == .notNeeded && (hasNone || pieces.hooks.status(of: $0) != .agentMissing) && hookState($0) == .waiting }
    }

    /// Looks now and then, because macOS tells nobody. Twice in a row, because an app may only do it for a moment.
    private func watchSleep() async {
        var before = false
        while !Task.isCancelled {
            let now = sleepIsOffElsewhere
            sleepStaysOff = now && before
            before = now
            if sleepStaysOff { updatePopUp() }
            do { try await pieces.clock.sleep(600) } catch { return }
        }
    }

    /// The user has seen a pop-up. "Finish setup" covers every lost agent. The pop-up about the connection names the
    /// agents, so one that is lost later still gets its own.
    private func wasSeen(_ need: YawnNeed) {
        var told: Set<SetupStep> = [], silent: [SetupStep] = []
        switch need {
        case .password: helperWasTold = true
        case .sleep: knowsSleepIsOff = true     // the menu still says so
        case .cutOff: coordinator.cutOffWasSeen()
        case .setup: (told, silent) = (lost, Self.agents.filter { isSilent($1) }.map(\.0))
        case .connection(let agents): told = lost.intersection(Self.agents.filter { agents.contains($0.1) }.map(\.0))
        }
        guard !removed, !told.isEmpty || !silent.isEmpty else { return }
        coordinator.stepsThatWorked.formUnion(told.map(Self.told) + silent.map(Self.silent))
        lost.subtract(told)
        updatePopUp()
    }

    /// Nothing tells Yawn when the helper is turned off or deleted. So check it if holding the Mac awake fails.
    private func missHelper() {
        // At the first failure, because the helper lets a closed Mac sleep after 15 s.
        if status.problem != nil { reopenIfReplaced() }
        if status.decision == .allowSleep(.yawnFailed), steps[.keepAwake] == .done { Task { await checkSteps() } }
    }

    /// The helper may only be slow, for example just after the Mac started. So look for 30 s before asking for the
    /// password again, and then for a while longer, to take that back if the helper does answer.
    private func checkHelper() {
        guard helperCheck == nil, !helperIsLost, !removed, steps[.keepAwake] == .waiting,
              coordinator.stepsThatWorked.contains(SetupStep.keepAwake.rawValue) else { return }
        helperCheck = Task {
            defer { helperCheck = nil }
            for _ in 0..<6 where steps[.keepAwake] == .waiting {
                do { try await pieces.clock.sleep(5) } catch { return }
                await checkSteps()
            }
            guard !Task.isCancelled, steps[.keepAwake] == .waiting else { return }
            helperIsLost = true
            updatePopUp()
            checkForAWhile()
        }
    }

    /// Call when one of Yawn's windows comes to the front, the menu included. Nothing tells Yawn when the user changes
    /// something in System Settings or in an agent, so this looks.
    func cameToFront() {
        readLoginItem()
        if sleepTrouble != nil, !sleepIsOffElsewhere { sleepTrouble = nil }
        if removal == .no { Task { await checkSteps() } }     // also finds an agent that was installed later
        checkPhone()
        Task { await checkShortcut() }      // the user may be back from Shortcuts, after a break too
    }

    /// Looks whether the user has added Wake Mac.
    private func checkShortcut() async {
        guard running[.phone, default: 0] > 0 else { return }
        switch phoneShortcut {
        case .open: break
        case .added where !sawShortcut: break       // so far only the user said so
        default: return
        }
        if await pieces.ownShortcut?.wasAdded() == true { sawShortcut = true; shortcutWasAdded() }
    }

    /// Call this when the Mac wakes. A window of Yawn may have stayed open, so `cameToFront` isn't called. iCloud Drive
    /// needs a moment for what changed during sleep, so this waits a minute.
    func wokeUp() {
        afterWake?.cancel()
        afterWake = Task {
            do { try await pieces.clock.sleep(60) } catch { return }
            checkPhone()
        }
    }

    /// Looks whether another Mac took over the iPhone. Never for someone who hasn't set one up, because macOS may ask the
    /// user about iCloud Drive then.
    private func checkPhone() {
        guard let link = pieces.phone?.link, link.isPaired, phoneCheck == nil, removal == .no,
              running[.phone, default: 0] == 0, !phoneStepIsOpen else { return }
        phoneCheck = Task {
            let owner = await link.owner()
            if Task.isCancelled { return }      // the user is setting it up now
            phoneCheck = nil
            if phoneIsTaken, case .needsYou = steps[.phone] { return }      // the question about the other Mac is open
            if owner != .unknown { phoneIsTaken = owner == .anotherMac; keyIsMissing = owner == .missing }
        }
    }

    /// Notices what the user finishes just after leaving a step. It gives up after ten minutes, so a skipped step
    /// doesn't keep Yawn busy for good.
    private func checkForAWhile() {
        checker?.cancel()
        checker = Task {
            for _ in 0..<20 where !isSetUp {
                do { try await pieces.clock.sleep(30) } catch { return }
                await checkSteps()
            }
        }
    }

    func stop(macIsShuttingDown: Bool = false) async {
        await removing?.value       // half removed would be worse than quitting a moment later
        forgetting?.cancel()
        pieces.ownShortcut?.clean()
        stopWatching()
        updating?.cancel()
        popUps?.stop()
        await agentSwitch?.stop()
        if macIsShuttingDown, worksAlready { finishSetup() }
        if !macIsShuttingDown { readLoginItem() }       // it may have been switched off meanwhile
        await coordinator.stop(macIsShuttingDown: macIsShuttingDown)
    }

    func skipPlannedRuns() { coordinator.skipPlannedRuns() }

    func quit() {
        if removal != .running { pieces.quit() }
    }

    private func stopWatching() {
        checker?.cancel()
        watching?.cancel()
        watching = nil
        helperCheck?.cancel()
        sleepWatch?.cancel()
        sleepLook?.cancel()
        newAgentLook?.cancel()
        newAgentLook = nil
        reachable?.cancel()
        troubleLasts?.cancel()
        afterWake?.cancel()
        counting?.cancel()
    }

    // MARK: - Sleep turned off by something else

    /// Whether something other than Yawn turned sleep off. That can be another app, or settings that came from an old Mac.
    ///
    /// The helper creates its marker file before it turns sleep off, and deletes it after sleep is back on. So this checks
    /// sleep, then the marker file, then sleep again. If sleep is off both times and there is no file, it wasn't Yawn.
    var sleepIsOffElsewhere: Bool {
        access(keyPath: \.sleepIsOffElsewhere)      // macOS doesn't say when this changes. After Yawn changed it, `lookAtSleep` does
        return removal == .no && !quitsForUpdate && pieces.sleepIsOff() == true && !pieces.sleepIsOffForYawn() && pieces.sleepIsOff() == true
    }

    var knowsSleepIsOff: Bool {
        get { coordinator.knowsSleepIsOff }
        set {
            sleepTrouble = nil
            if !removed { coordinator.knowsSleepIsOff = newValue }
        }
    }

    func turnSleepBackOn() async {
        guard removal == .no, !isTurningSleepOn else { return }
        isTurningSleepOn = true
        defer { isTurningSleepOn = false; lookAtSleep() }
        sleepWatch?.cancel()
        sleepTrouble = nil
        if steps[.keepAwake] != .done {
            let before = steps[.keepAwake]
            await run(.keepAwake)
            // The user only cancelled the password for this. That is no reason for setup to ask for something now.
            if before == .waiting, steps[.keepAwake] == .needsYou("") { show(.waiting, for: .keepAwake) }
            guard steps[.keepAwake] == .done, removal == .no else { return }
        }
        var worked = true
        do { try await pieces.allowSleep() } catch { worked = false }
        guard removal == .no else { return }
        // What macOS says counts, not what the helper says.
        if sleepIsOffElsewhere { return sleepTrouble = worked ? .offAgain : .failed }
        knowsSleepIsOff = false      // if something turns sleep off again later, the user should hear about it
        coordinator.sleepIsBack()
        // An app that wants it off may do that again right away.
        sleepWatch = Task {
            for _ in 0..<5 {
                do { try await pieces.clock.sleep(1) } catch { return }
                if sleepIsOffElsewhere {
                    sleepTrouble = .offAgain
                    return lookAtSleep()
                }
            }
        }
    }

    /// Has the open menu look again.
    private func lookAtSleep() { withMutation(keyPath: \.sleepIsOffElsewhere) {} }

    // MARK: - Opening at login

    func readLoginItem() {
        let state = pieces.login.state, on = state == .on
        if loginIsOn != on { loginIsOn = on }
        guard removal == .no, let thisMac = pieces.thisMac else { return }
        // If Yawn's files came from another Mac, "off" only means that macOS doesn't know Yawn on this one yet.
        // So keep the other Mac's mark.
        let mac = on ? thisMac : state == .off && isOnNewMac ? coordinator.loginItemMac : nil
        if coordinator.loginItemMac != mac { coordinator.loginItemMac = mac }
    }

    /// Yawn's files came from another Mac, and at the last check there Yawn opened at login.
    private var isOnNewMac: Bool {
        guard let before = coordinator.loginItemMac, let thisMac = pieces.thisMac else { return false }
        return before != thisMac
    }

    func finishSetup() {
        if removed { return }       // or the deleted folder would come back
        coordinator.setupWasFinished = true
        lookForNewAgents()
        openAtLoginOnce()
    }

    /// Whether Yawn is useful already. Then restarting the Mac with setup still open finishes setup, like closing its
    /// window. Otherwise Yawn wouldn't open again, and the user might count on it.
    private var worksAlready: Bool {
        steps[.keepAwake] == .done && (!wakeAgents.isEmpty || steps.contains { $0 != .keepAwake && $1 == .done })
    }

    /// Turns on opening at login once, and once more on a new Mac if Yawn still opened at login on the old one. Only
    /// does it if Yawn can keep the Mac awake.
    ///
    /// Setup counts as finished on its last page. It also does when every step is done, because some people close the
    /// window before the last page. The password may come later than that, so this runs whenever a step may have changed.
    private func openAtLoginOnce() {
        guard !removed, coordinator.setupWasFinished || isSetUp, !coordinator.loginItemWasSet || isOnNewMac, steps[.keepAwake] == .done else { return }
        if pieces.login.state == .off { try? pieces.login.turnOn() }
        if pieces.login.state != .off { coordinator.loginItemWasSet = true }
        readLoginItem()
    }

    // MARK: - Updating

    /// Installs a new version once three checks in a row, 20 s apart, found nothing that this would disturb. If Yawn
    /// didn't quit, this tries again.
    ///
    /// A check only counts if the Mac stayed awake since the one before. A sleeping Mac with an open lid wakes for a few
    /// seconds now and then. It could be asleep again before the new Yawn is connected, and then the iPhone couldn't wake it.
    private func update(_ install: @escaping () -> Void) {
        updating?.cancel()
        updating = Task {
            var quiet = 0
            while true {
                let asleep = pieces.clock.timeAsleep
                do { try await pieces.clock.sleep(20) } catch { return }
                quitsForUpdate = false
                quiet = mayUpdate && pieces.clock.timeAsleep - asleep < 1 ? quiet + 1 : 0
                guard quiet == 3 else { continue }
                quiet = 0
                quitsForUpdate = true
                install()
            }
        }
    }

    /// Whether nothing is going on that restarting Yawn would disturb. Without the password, the new version would open
    /// setup by itself, so that counts too. In the minutes after an agent stopped or the iPhone woke the Mac,
    /// `decision` is still `.hold`.
    private var mayUpdate: Bool {
        pieces.updates?.isOn == true && removal == .no && refreshed && !neverHadPassword
            && running.values.allSatisfy { $0 == 0 } && !isTurningSleepOn && !agentAdding.isGoingOn && !pieces.isInUse()
            && [.allowSleep(.agentsDone), .allowSleep(.turnedOff)].contains(status.decision)
            && status.questions.isEmpty && status.mac.lidClosedSince == nil
    }

    /// Whether Yawn should refuse to quit for a new version, because something began a moment ago. Never if macOS
    /// asked: then it is logging out, restarting or shutting down.
    func updateCameTooLate(macOSAsked: Bool = false) -> Bool { !macOSAsked && quitsForUpdate && !mayUpdate }

    /// The helper only listens to the app in Applications. Another user of this Mac can put a new Yawn there without this one
    /// being asked to quit. Then the helper ignores this one, and entering the password again wouldn't change that.
    private func reopenIfReplaced() {
        guard !isReopening, removal == .no, !pieces.isInUse(), pieces.wasReplaced() else { return }
        (isReopening, quitsForUpdate) = (true, false)
        pieces.reopen()
    }

    // MARK: - Telemetry

    /// Checks once an hour whether to send today's message. The first check is an hour after Yawn was opened, so that
    /// the user has time to turn this off.
    ///
    /// If a wait runs out while the Mac sleeps, it ends right at the wake. The last minute is a wait of its own, so
    /// that the message usually isn't sent in that moment.
    private func countDaily(_ send: @Sendable (Bool) async -> Bool) async {
        while true {
            do { try await pieces.clock.sleep(3540); try await pieces.clock.sleep(60) } catch { return }
            let today = Int(pieces.clock.now.timeIntervalSince1970 / 86_400), before = coordinator.lastCounted
            guard mayCount, today != before else { continue }
            // Saved before sending. If the answer gets lost, this day or this Mac may be missing in the count,
            // but it is never counted twice.
            coordinator.lastCounted = today
            let mayHaveLeft = coordinator.isSaved ? await send(before == nil) : false
            if !mayHaveLeft, !removed { coordinator.lastCounted = before }
        }
    }

    /// Only while Yawn holds the Mac awake or the lid is open. A closed Mac may just be awake for a moment by itself.
    private var mayCount: Bool {
        guard settings.countsThisMac, coordinator.setupWasBegun, removal == .no else { return false }
        if case .hold = status.decision { return true }
        return status.mac.lidClosedSince == nil
    }

    // MARK: - Setup

    /// Without a counter, setup's first page doesn't mention it. So nothing is saved then, or a later version with a
    /// counter would take it for a yes.
    func beginSetup() { if pieces.sendCount != nil { coordinator.setupWasBegun = true } }

    /// Updates `steps` with what is really in place, without asking the user for anything. It may also turn on opening
    /// at login, see `openAtLoginOnce`.
    private func checkSteps() async {
        // While the helper is being replaced, it would look broken.
        for step in SetupStep.allCases where step != .keepAwake || settingUpBlocker == nil {
            let found = await state(of: step)
            guard running[step, default: 0] == 0, steps[step] != found, step != .phone || !phoneStepIsOpen else { continue }
            if found == .waiting {
                // If the step asks the user for something or shows an error, that stays.
                switch steps[step] {
                case .needsYou, .failed: continue
                default: break
                }
            }
            steps[step] = found
            if step == .keepAwake, found == .done { coordinator.recheck() }
        }
        readPairing()
        connectNewer()
        openAtLoginOnce()
        checkHelper()
    }

    /// Once setup is over, an agent that came later, or that Yawn only knows since an update, is connected without a click. If that
    /// fails, the menu says to finish setup, and there is why. One that was connected before stays as somebody left it.
    private func connectNewer() {
        guard refreshed, removal == .no, coordinator.setupWasFinished else { return }
        for agent in AgentKind.newer {
            let step = SetupStep(agent)
            guard steps[step] == .waiting, running[step, default: 0] == 0, !coordinator.stepsThatWorked.contains(step.rawValue),
                  tried.insert(agent).inserted else { continue }
            Task { await run(step) }
        }
    }

    private func readPairing() {
        let hasKeys = pieces.phone?.link.isPaired == true, paired = hasKeys && coordinator.heardFromPhone
        if hasPhoneKeys != hasKeys { hasPhoneKeys = hasKeys; waitForPhone() }
        if phoneIsPaired != paired { phoneIsPaired = paired }
        if phoneShortcut == nil, running[.phone, default: 0] == 0, lacksOnlyPress { phoneShortcut = .added }
    }

    /// Opening the iPhone step makes keys if there are none. If the user leaves it before the first wake request, this
    /// deletes them again, and Wake Mac on the iPhone then says to finish setup. If Yawn quit during the step, this
    /// happens when Yawn is opened again.
    ///
    /// After taking over from another Mac with the code, the keys stay, because the iPhone already has the shortcut. They
    /// also stay if the user added the Wake Mac that Yawn made, or may have added it. Without its key that shortcut would
    /// never work, and nobody would know why.
    private func forgetUnusedKeys() {
        guard coordinator.madePhoneKeys, !coordinator.heardFromPhone, forgetting == nil, let link = pieces.phone?.link, removal == .no,
              running[.phone, default: 0] == 0, !phoneStepIsOpen else { return }
        forgetting = Task {
            await forget(link, wasOpened: mayStillBeAdded)
            forgetting = nil
            readPairing()
        }
    }

    private func forget(_ link: any PhonePairing, wasOpened: Bool) async {
        // The window in Shortcuts stays open when the user leaves the step here. So for ten minutes, check
        // whether they still add Wake Mac.
        for look in 0...20 {
            if await pieces.ownShortcut?.isThere() == true {
                if wasOpened, await pieces.ownShortcut?.wasAdded() == true { sawShortcut = true; keepAddedShortcut() }
                return
            }
            guard wasOpened, look < 20 else { break }
            do { try await pieces.clock.sleep(30) } catch { return }        // the user is back on that page, or removes Yawn
        }
        // An agent in the cloud needs them too. Then they stay, but nobody may believe that an iPhone has them.
        if agentSwitch?.needsLink == true, !Task.isCancelled {
            coordinator.keysAreForAgents = true
            coordinator.madePhoneKeys = false
            phoneShortcut = nil
            mayStillBeAdded = false
            return
        }
        // If a wake request came first after all, the keys stay. `checkForAWhile` notices it once the
        // coordinator has heard of it.
        guard !Task.isCancelled, (try? await link.unpairIfUnused()) == true else { return }
        coordinator.deletedPhoneKeys()
        phoneShortcut = nil
        mayStillBeAdded = false
    }

    private func phoneHas(_ new: PhoneTrouble?) {
        let old = trouble
        trouble = new
        if new == .helper { reopenIfReplaced() }
        if lastingTrouble != nil, new != nil {
            guard new != lastingTrouble else { return }
            lastingTrouble = new
            troubleLasts?.cancel()
            if steadyTrouble == .noServer { steadyTrouble = nil }       // any other reason means that the server is reached again
            if new != steadyTrouble { waitUntilItLasts() }
        } else if (old == nil) != (new == nil) { waitForPhone() }
    }

    /// Wi-Fi drops now and then, and after a wake it's gone for a moment. So a trouble only counts after 45 s awake.
    private func waitForPhone() {
        troubleLasts?.cancel()
        if lastingTrouble != nil { lastingTrouble = nil }
        if steadyTrouble != nil { steadyTrouble = nil }
        if trouble != nil { waitUntilItLasts() }
    }

    private func waitUntilItLasts() {
        troubleLasts = Task { [clock = pieces.clock] in
            var waits = 0
            while waits < 3 {
                let asleep = clock.timeAsleep
                do { try await clock.sleep(15) } catch { return }
                waits = clock.timeAsleep - asleep > 1 ? 0 : waits + 1
            }
            guard !Task.isCancelled else { return }
            lastingTrouble = trouble
            steadyTrouble = trouble == .noServer ? nil : trouble
            if trouble == .noServer { await waitForServer(clock) }
        }
    }

    /// The server mostly comes back by itself, and macOS already shows when the Mac has no network. So the menu only
    /// mentions the server after ten more minutes in a row, awake and with a network. Without an iPhone or an agent
    /// in the cloud that may wake this Mac there is nothing to wait for. `waitForPhone` runs again when the
    /// iPhone may, and adding an agent needs the server, so then the wait begins again too.
    private func waitForServer(_ clock: any TimeKeeping) async {
        var minutes = 0
        while hasPhoneKeys && settings.wakesFromPhone || !wakeAgents.isEmpty {
            let asleep = clock.timeAsleep
            do { try await clock.sleep(60) } catch { return }
            guard !Task.isCancelled else { return }
            if !pieces.isOnline() { minutes = 0 } else if minutes < 10 { minutes = clock.timeAsleep - asleep > 1 ? 0 : minutes + 1 }
            let new: PhoneTrouble? = minutes < 10 ? nil : .noServer
            if steadyTrouble != new { steadyTrouble = new }
        }
    }

    private func state(of step: SetupStep) async -> StepState {
        switch step {
        case .keepAwake:
            let found = await lookAtHelper()
            // Outside the Applications folder nothing works, not even installing the helper. So show this error now,
            // not only after the user has clicked to enter the password.
            if case .unavailable(let why) = found, why.contains("Applications folder") { return .failed(why) }
            return found == .ready ? .done : .waiting
        case .claude, .codex, .grok, .antigravity, .opencode: return step.agent.map(hookState) ?? .notNeeded
        case .phone:
            guard let phone = pieces.phone else { return .notNeeded }
            return phone.link.isPaired && coordinator.heardFromPhone ? .done : .waiting
        }
    }

    private func lookAtHelper() async -> BlockerStatus {
        let found = await pieces.blocker.status()
        helperIsGone = found == .notInstalled
        if helperIsOutdated != (found == .outdated) { helperIsOutdated.toggle() }
        coordinator.helperStopsAtHot = helperIsOutdated
        if case .unavailable = found { reopenIfReplaced() }
        return found
    }

    /// Agents that Yawn connected since it was opened, before they were ever used.
    private var neverOpened: Set<AgentKind> = []

    private func hookState(_ agent: AgentKind) -> StepState {
        guard AgentKind.offered.contains(agent) else { return .notNeeded }
        return switch pieces.hooks.status(of: agent) {
        case .installed: .done
        case .notInstalled, .outdated, .needsTrust, .silent: pieces.installedAgents()[agent] == nil ? .notNeeded : .waiting
        case .agentMissing: pieces.installedAgents()[agent] == nil || otherAgentIsUsed(than: agent) ? .notNeeded : .waiting
        }
    }

    /// Many people only chat in the ChatGPT or Claude app and never use the agent inside. The agent makes its folder
    /// when it is first used. Until then, its step isn't needed if the other agent is used. It isn't needed either if
    /// this agent is an app and the other one a command in Terminal, because nobody only chats there. If nothing tells
    /// the two apart, both are connected before their first start.
    ///
    /// Nobody only chats in the app of a newer agent either.
    private func otherAgentIsUsed(than agent: AgentKind) -> Bool {
        let installed = pieces.installedAgents()
        return AgentKind.offered.contains { other in
            guard other != agent, installed[other] != nil else { return false }
            let isUsed = !neverOpened.contains(other) && pieces.hooks.status(of: other) != .agentMissing
            return isUsed || installed[agent] == .app && AgentKind.main.contains(agent) && (installed[other] == .command || AgentKind.newer.contains(other))
        }
    }

    /// What the user sees when they open Yawn again while it runs: Settings if true, setup if false. Without the
    /// password Yawn can't do its job, so then it is setup.
    var opensSettings: Bool {
        if removal != .no { return true }
        let lacksPassword = switch steps[.keepAwake] {
        case .waiting, .needsYou, .failed: true
        case .working, .done, .notNeeded, nil: false
        }
        return hasBegunSetup && !lacksPassword
    }

    func run(_ step: SetupStep) async {
        guard removal == .no else { return }
        running[step, default: 0] += 1
        defer {
            running[step, default: 1] -= 1
            openAtLoginOnce()
            let hasFailed = if case .failed = steps[step] { true } else { false }
            if step == .phone, Task.isCancelled || hasFailed { Task { forgetUnusedKeys(); await checkSteps() } }
            if !isSetUp { checkForAWhile() }
        }
        show(.working, for: step)
        do {
            switch step {
            case .keepAwake: try await setUpBlockerOnce()
            case .claude, .codex, .grok, .antigravity, .opencode: if let agent = step.agent { try await setUpHooks(agent, step) }
            case .phone: try await setUpPhone()
            }
        } catch BlockerError.cancelled {
            show(.needsYou(""), for: step)
        } catch {
            if Task.isCancelled { return }      // the user left the step
            show(.failed(message(error) ?? ""), for: step)
        }
    }

    private func message(_ error: any Error) -> String? { (error as? any LocalizedError)?.errorDescription }

    private func show(_ state: StepState, for step: SetupStep) {
        if steps[step] != state { steps[step] = state }
    }

    private func setUpBlocker() async throws {
        do { try await pieces.blocker.prepare() } catch { _ = await lookAtHelper(); throw error }
        var silent = 0
        while true {
            switch await lookAtHelper() {
            case .ready:
                show(.done, for: .keepAwake)
                return coordinator.recheck(blockerWorks: true)
            case .notInstalled, .outdated, .unavailable:
                // A new helper may need a moment to start. Trying again could ask for the password, so the user decides.
                silent += 1
                if silent > 8 { throw SetupProblem.helperSilent }
            }
            try await pieces.clock.sleep(1)
        }
    }

    /// Two password windows must never be open at once. If the user closes setup and opens it again, the new run waits
    /// for the same task. Leaving the step doesn't cancel what the user has already agreed to.
    private func setUpBlockerOnce() async throws {
        let task = settingUpBlocker ?? Task { defer { settingUpBlocker = nil }; try await setUpBlocker() }
        settingUpBlocker = task
        try await task.value
    }

    private func setUpHooks(_ agent: AgentKind, _ step: SetupStep) async throws {
        if hookState(agent) == .notNeeded { return show(.notNeeded, for: step) }
        if pieces.hooks.status(of: agent) == .agentMissing { neverOpened.insert(agent) }
        await refreshing?.value
        try await Task.detached { [hooks = pieces.hooks] in try hooks.install(for: agent) }.value     // may run Codex for a moment
        while true {
            switch pieces.hooks.status(of: agent) {
            case .installed: return show(.done, for: step)
            case .needsTrust: show(.needsYou(approval), for: step)
            case .agentMissing, .notInstalled, .outdated, .silent: throw SetupProblem.hookGone(agent)
            }
            try await pieces.clock.sleep(2)
        }
    }

    /// Codex runs nothing new until the user approves it. The words are the ones on its buttons. ChatGPT also has
    /// a button next to the message box, but not for everyone.
    private var approval: String {
        codexIsInTerminal
            ? "Run codex in Terminal and choose “Trust all and continue”. If it counts more than \(HookInstaller.codexCount), some aren’t from Yawn."
            : "In ChatGPT’s settings, choose Hooks, then Yawn, and click “Trust all”."
    }

    var codexIsInTerminal: Bool { pieces.installedAgents()[.codex] == .command }

    private func setUpPhone() async throws {
        guard let phone = pieces.phone else { return show(.notNeeded, for: .phone) }
        try Task.checkCancellation()        // the choices below are meant for the next run
        phoneCheck?.cancel()
        phoneCheck = nil
        forgetting?.cancel()
        await forgetting?.value
        phoneShortcut = nil
        defer { if running[.phone] == 1 { pieces.ownShortcut?.clean() } }     // a newer try has a file of its own
        let replacing = mayReplacePhone && hasPhoneCode, usesCode = usesPhoneCode && hasPhoneCode || replacing
        await forgettingAgentKeys?.value
        let isFirst = !phone.link.isPaired || coordinator.keysAreForAgents
        let addsShortcut = addsShortcut
        // Without the code, this Mac gets a Wake Mac of its own instead, and the other Mac's file stays as it is. With a new
        // key, only a tap on that Wake Mac counts.
        var newKey = makesNewKey || mayReplacePhone && !hasPhoneCode
        (mayReplacePhone, usesPhoneCode, makesNewKey, self.addsShortcut) = (false, false, false, false)
        // If the user has Wake Mac already, another one would only be in the way. But they may have clicked "Next"
        // without adding it, or deleted it since. So look for it.
        let isAdded = lacksOnlyPress && !addsShortcut && !newKey && !usesCode ? await pieces.ownShortcut?.isThere() == true : false
        try Task.checkCancellation()
        var since: Date?        // if set, only a wake request after this time counts

        /// Runs once the keys are there. Only wake requests with these keys count. So if the keys are new, forget the
        /// earlier ones, even those in settings that came from an old Mac.
        func hasKeys(areNew: Bool) {
            if areNew { coordinator.forgetPhone(); coordinator.madePhoneKeys = !replacing; coordinator.keysAreForAgents = false }
            if areNew || newKey { mayStillBeAdded = false }
            if phoneStepIsOpen { since = pieces.clock.now }
            phoneIsTaken = false
            keyIsMissing = false
            readPairing()
            if !settings.wakesFromPhone {
                settings.wakesFromPhone = true
                if phoneStepIsOpen, !replacing { turnedPhoneOn = pieces.clock.now }
            }
        }

        if let own = pieces.ownShortcut, !usesCode {
            phoneShortcut = isAdded ? .added : .making
            do {
                let hasFile = try await phone.link.makeKeys(new: newKey)
                // The iPhone only gets a new key by itself through the pairing file.
                hasKeys(areNew: isFirst || newKey && !hasFile)
                newKey = false
                if !isAdded {
                    sawShortcut = false
                    phoneShortcut = .open(mayReplace: try await own.add())
                    mayStillBeAdded = true
                    if sendsAutomation { coordinator.madeWakeMac() }       // without an automation in Wake Mac, the iPhone's list would be empty
                }
            } catch {
                try Task.checkCancellation()
                phoneShortcut = nil         // use the QR code instead. What went wrong here wouldn't help the user
                if !hasPhoneCode { throw error }
            }
        }
        if phoneShortcut == nil {
            guard let code = phone.shortcut else { return show(.failed(""), for: .phone) }
            phoneShortcut = .code
            do {
                try await phone.link.pairIfNeeded(replacing: replacing, newKey: newKey)
                hasKeys(areNew: replacing || isFirst)
            } catch is PhoneIsTaken {
                phoneIsTaken = true
                return show(.needsYou(""), for: .phone)
            }
            phoneLink = code
        }
        if phoneShortcut != .added { coordinator.addedWakeMac() }
        try Task.checkCancellation()        // the user may have left the step during a slow pairing
        var seconds = 0
        while since.map({ (coordinator.lastPress ?? .distantPast) < $0 }) ?? !coordinator.heardFromPhone {
            show(.needsYou(""), for: .phone)
            seconds += 1        // checking starts a program, and the window may stay open all day
            if seconds % (seconds < 300 ? 2 : 30) == 0 { await checkShortcut() }
            try await pieces.clock.sleep(1)
        }
        readPairing()
        show(.done, for: .phone)
    }

    func useServer(_ address: String) async -> ServerProblem? {
        guard let servers = pieces.servers else { return nil }
        let server: URL?
        do { server = try await servers.server(at: address) } catch { return error as? ServerProblem ?? .noAnswer }
        guard removal == .no, server != servers.ownServer else { return nil }
        forgetting?.cancel()        // it can take minutes, and all keys go now
        await forgetting?.value
        guard removal == .no else { return nil }
        guard running[.phone, default: 0] == 0, !phoneStepIsOpen, forgetting == nil else { return .setupIsOpen }
        phoneCheck?.cancel()
        phoneCheck = nil
        let moving = Task { () -> ServerProblem? in
            do { try await servers.use(server); return nil } catch { return DiskIsFull.caused(error) ? .diskFull : .notSaved }
        }
        forgetting = Task { _ = await moving.value }        // the iPhone step waits for this
        let problem = await moving.value
        forgetting = nil
        if problem == nil {
            coordinator.forgetPhone()
            coordinator.deletedPhoneKeys()
            (phoneShortcut, phoneIsTaken, keyIsMissing) = (nil, false, false)
            ownServer = server?.absoluteString ?? ""
        }
        readPairing()
        await checkSteps()
        return problem
    }

    /// Only the first wake request is missing: the iPhone should have Wake Mac from an earlier run of this step.
    private var lacksOnlyPress: Bool {
        pieces.ownShortcut != nil && pieces.phone?.link.isPaired == true && !coordinator.madePhoneKeys && !coordinator.keysAreForAgents && !coordinator.heardFromPhone
    }

    // MARK: - Agents in the cloud

    var wakeAgents: [WakeAgent] { agentSwitch?.agents ?? [] }
    var offeredAgents: [WakePlatform] { agentSwitch?.offered ?? [] }
    var agentTrouble: PhoneTrouble? { wakeAgents.isEmpty ? nil : lastingTrouble }
    var steadyAgentTrouble: PhoneTrouble? { wakeAgents.isEmpty ? nil : steadyTrouble }
    var agentAdding: AgentAdding.Page { agentSwitch?.adding.page ?? .closed }
    var agentWasOpened: Bool { agentSwitch?.wasOpened ?? false }
    var agentThatStays: WakePlatform? { agentSwitch?.cameBack }
    var lostAgents: [WakePlatform] { coordinator.lostAgents }
    func addAgent(_ platform: WakePlatform) { if removal == .no { agentSwitch?.add(platform) } }
    func openAgentPage() { agentSwitch?.goThereAgain() }
    var dotsGuide: DotsGuide { agentSwitch?.guide ?? DotsGuide() }
    func turnDotsGuide(to page: Int) { agentSwitch?.turnGuide(to: page) }
    func copyForDots(_ field: DotsGuide.Field) { agentSwitch?.copyForDots(field) }
    func tryAgent() { agentSwitch?.tryIt() }
    func answerAgent(allow: Bool) { agentSwitch?.answer(allow: allow) }
    func closeAddAgent() { agentSwitch?.close() }
    func removeAgent(_ id: WakeAgent.ID) { agentSwitch?.remove(id) { [coordinator] in coordinator.forgetAgentWake(id) } }

    /// Call this for a link that opens Yawn. Returns whether there is something to show now.
    func opened(_ link: URL, from sender: pid_t?) -> Bool {
        guard removal == .no, let agentSwitch, let server = pieces.servers?.ownServer ?? pieces.server else { return false }
        return agentSwitch.opened(link, server: server, from: sender)
    }

    private func startAgents() {
        guard let agentSwitch else { return }
        agentSwitch.setPhoneMayWake(settings.wakesFromPhone)
        agentSwitch.makesKeys = { [weak self] in await self?.makesAgentKeys() }
        agentSwitch.isFirst = { [coordinator] in coordinator.opens($0) }
        agentSwitch.changed = { [weak self] in self?.agentsChanged($0) }
        agentSwitch.lost = { [coordinator] in coordinator.newKeysEnded($0) }
        agentSwitch.start()
    }

    /// Saved before the keys are made, in case Yawn stops in between.
    private func makesAgentKeys() async {
        await forgettingAgentKeys?.value
        guard pieces.phone?.link.hasNoKeys == true else { return }
        coordinator.keysAreForAgents = true
        // Settings from an old Mac may say otherwise, but no iPhone has the new keys.
        coordinator.madePhoneKeys = false
        coordinator.forgetPhone()
    }

    private func agentsChanged(_ first: [WakeAgent]?) {
        guard !removed, let agentSwitch else { return }
        if let first { coordinator.remember(first) }
        coordinator.areConnected(wakeAgents.map(\.platform))
        coordinator.hasWakeAgents = agentSwitch.needsLink
        readPairing()
        forgetAgentKeys()
    }

    /// If nobody was added after all, this Mac has no use for the keys.
    private func forgetAgentKeys() {
        guard let agentSwitch, !agentSwitch.needsLink, coordinator.keysAreForAgents, forgettingAgentKeys == nil, removal == .no,
              running[.phone, default: 0] == 0, let link = pieces.phone?.link, link.isPaired else { return }
        forgettingAgentKeys = Task {
            if (try? await pieces.wakeAgents?.forgetKeysWithoutAgents()) == true { coordinator.deletedPhoneKeys() }
            forgettingAgentKeys = nil
            readPairing()
        }
    }

    /// Wake Mac has its key inside, so that key has to stay, even if the user taps it on another day.
    func shortcutWasAdded() {
        guard case .open = phoneShortcut else { return }
        keepAddedShortcut()
    }

    private func keepAddedShortcut() {
        phoneShortcut = .added
        coordinator.madePhoneKeys = false
        pieces.ownShortcut?.clean()
    }

    func openShortcutAgain() {
        addsShortcut = true
        phoneShortcut = .making
    }

    /// The file has the key inside, so it is deleted as soon as macOS's AirDrop window is closed or the user leaves the
    /// page. If it was sent, it stays for 90 s more, because macOS can say so before it has read the file. It is also
    /// deleted when the iPhone step ends or Yawn quits.
    func sendShortcut() async -> PhoneSending {
        guard let own = pieces.ownShortcut, let airDrop = pieces.airDrop, pieces.phone?.link.isPaired == true, removal == .no else { return .notPossible }
        guard let file = try? await own.file() else { return Task.isCancelled ? .closed : .notPossible }
        let end = Task.isCancelled ? .closed : await airDrop(file)
        if end == .sent {
            Task { [clock = pieces.clock] in
                try? await clock.sleep(90)
                own.delete(file)
            }
        } else { own.delete(file) }
        return end
    }

    func useCodeForPhone() { usesPhoneCode = true }

    func replaceOtherMac() {
        mayReplacePhone = true
        if !hasPhoneCode { phoneIsTaken = false }       // nothing is left to ask, and `checkPhone` looks again
    }

    func setUpPhoneAgain(newKey: Bool) {
        guard pieces.phone != nil, removal == .no else { return }
        phoneStepIsOpen = true
        phoneShortcut = lacksOnlyPress && !newKey ? .added : nil
        makesNewKey = newKey
        show(.waiting, for: .phone)
    }

    /// If the user only looked at the step, the iPhone stays set up. If waking from the iPhone was off before and no
    /// wake request has arrived since, it is turned off again.
    func closePhoneStep() {
        guard phoneStepIsOpen else { return }
        phoneStepIsOpen = false
        (makesNewKey, mayReplacePhone) = (false, false)
        if let turnedPhoneOn, (coordinator.lastPress ?? .distantPast) < turnedPhoneOn { settings.wakesFromPhone = false }
        turnedPhoneOn = nil
        Task { forgetUnusedKeys(); await checkSteps() }
    }

    func openHelp(for step: SetupStep) {
        switch step {
        case .keepAwake, .phone, .grok, .antigravity, .opencode: break      // macOS's own password window or the iPhone's page is all there is
        case .claude: pieces.open(.claude)
        case .codex: pieces.open(.codex)
        }
    }

    var claudeIsInTerminal: Bool { pieces.installedAgents()[.claude] == .command }
    func openRemoteControl(for agent: AgentKind) { pieces.openRemoteControl(agent) }

    // MARK: - Removing

    func remove() async {
        // Otherwise the helper would be installed after Yawn is gone.
        if settingUpBlocker != nil { return }
        if removing == nil, removal == .no {
            removal = .running
            removing = Task {
                let end = await takeAway()
                (removing, removal) = (nil, end)
            }
        }
        await removing?.value
    }

    /// Returns how it ended. `.no` means that the user cancelled in macOS's password window and nothing changed.
    private func takeAway() async -> Removal {
        var left: [String] = []
        // The helper goes first, because the user can still cancel in the password window. Removing the
        // helper also turns sleep back on.
        var helperGone = true
        do { try await pieces.blocker.uninstall() } catch BlockerError.cancelled { return .no } catch {
            helperGone = false
            left.append("Yawn's helper is still on this Mac. It does nothing without Yawn.")
        }
        removed = true
        popUps?.stop()
        stopWatching()
        pieces.updates?.forget()
        do { if pieces.login.state != .off { try pieces.login.turnOff() } } catch {
            left.append("Remove Yawn in System Settings, under General > Login Items.")
        }
        let released = await coordinator.stop()
        // Ask macOS itself rather than trusting the helper's word. It may need a few seconds.
        for _ in 0..<10 where pieces.sleepIsOff() == true { try? await pieces.clock.sleep(1) }
        let off = pieces.sleepIsOff()
        if off == true || off == nil && !(released && helperGone) {
            left.insert("Sleep may still be turned off. If no other app does that, run this in Terminal: sudo pmset -a disablesleep 0", at: 0)
        }

        await refreshing?.value
        var hooksGone = true
        for agent in AgentKind.allCases {
            do { try await Task.detached { [hooks = pieces.hooks] in try hooks.uninstall(for: agent) }.value } catch {
                hooksGone = false
                left.append("Yawn is still in \(agent.name)'s settings. That does nothing once the app is gone.")
            }
        }

        forgetting?.cancel()
        await forgetting?.value
        await agentSwitch?.stop()
        await forgettingAgentKeys?.value
        pieces.ownShortcut?.clean()
        let onlyForAgents = coordinator.keysAreForAgents
        let usedPhone = pieces.phone?.link.isPaired == true && !onlyForAgents || coordinator.heardFromPhone
        // Whether Wake Mac was opened in Shortcuts but never added. The shared one from the QR code isn't added on this
        // Mac, so Yawn can't tell for that one.
        let hasNoShortcut = coordinator.madePhoneKeys && !coordinator.heardFromPhone && phoneShortcut != .code
            ? await pieces.ownShortcut?.isThere() == false : false
        // The iPhone may wake another Mac by now, and then it still needs the shortcut.
        let deleteShortcut = "Delete the Wake Mac shortcut on your iPhone."
        var shortcut: String?
        do {
            switch try await pieces.phone?.link.unpair() {
            case true?: if !hasNoShortcut, !onlyForAgents { shortcut = deleteShortcut }
            case false?: break
            case nil: if usedPhone { shortcut = "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut." }
            }
        } catch {
            shortcut = "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive."
        }

        // If Yawn's entries are left in an agent's settings, the files that say which ones are Yawn's are kept. The
        // files in `own` are deleted in any case, above all the iPhone's keys.
        let own = ["state.json", "events", "iphone.json", "iphone-next.json", "messages.json", "server.txt", "agents.json"]
        let saved = hooksGone ? [pieces.folder] : own.map { pieces.folder.appending(path: $0) }
        saved.forEach { try? FileManager.default.removeItem(at: $0) }
        if FileManager.default.fileExists(atPath: pieces.folder.path) {
            left.append("Some of Yawn's files are left in \(pieces.folder.path).")
        }
        pieces.forgetPreferences()
        readPairing()

        // Move Yawn to the Trash before the user reads the last page. They may close the window, restart the Mac or leave
        // the window open for days, and by then a new Yawn may be in the same place. This one keeps running from the Trash.
        var inTrash = true
        do { try pieces.trashYawn() } catch { inTrash = false }
        if left.isEmpty, inTrash {
            if shortcut == deleteShortcut { return .done("Now delete the Wake Mac shortcut on your iPhone.") }
            // If macOS didn't say whether sleep is on, Yawn doesn't claim that it is.
            return .done(shortcut ?? (off == false ? "Your Mac goes to sleep as usual again." : "The app is in the Trash."))
        }
        if let shortcut { left.append(shortcut) }
        if !inTrash { left.append("Click Done, then drag Yawn to the Trash.") }
        return .left(left)
    }
}

enum SetupProblem: LocalizedError {
    case helperSilent, hookGone(AgentKind)
    var errorDescription: String? {
        switch self {
        case .helperSilent: "macOS didn't start Yawn's helper. Try again, or restart your Mac first."
        case .hookGone(let agent): "Something removed Yawn from \(agent.name)'s settings again. Try again."
        }
    }
}
