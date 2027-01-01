import AppKit
import os
import Testing
import YawnCore
import YawnLink
@testable import Yawn
@testable import YawnPower
@testable import YawnUI

// MARK: - Fakes. Nothing here touches the real Mac.

private struct Failure: LocalizedError { var errorDescription: String? { "Pretend failure." } }

private struct Still: AgentMonitoring, MacSensing {
    func sessions() -> AsyncStream<[AgentSession]> {
        AsyncStream { $0.yield([AgentSession(id: "a", agent: .claude, state: .working, since: Date())]) }
    }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    func lidIsClosed() async -> Bool { false }
}

private actor Blocker: RemovableBlocking {
    var now = BlockerStatus.notInstalled, afterPrepare = BlockerStatus.ready
    var prepared = 0, held = false, removed = false, looks = 0
    /// `prepare` takes until this is false.
    private var isPreparing = false
    func keepPreparing(_ keeps: Bool) { isPreparing = keeps }
    var prepareError: (any Error)?, removeError: (any Error)?
    func status() -> BlockerStatus { looks += 1; return now }
    func prepare() async throws {
        prepared += 1
        repeat { try await Task.sleep(for: .milliseconds(5)) } while isPreparing
        if let prepareError { throw prepareError }
        now = afterPrepare
    }
    func setBlocked(_ blocked: Bool) throws {
        if blocked, now != .ready { throw Failure() }
        held = blocked
    }
    func sleepNow() {}
    /// `uninstall` waits here, like the password window does.
    private var asking: CheckedContinuation<Void, Never>?, asksFirst = false
    private(set) var uninstalls = 0
    func askFirst() { asksFirst = true }
    func answer() -> Bool { defer { asking = nil }; asking?.resume(); return asking != nil }
    func uninstall() async throws {
        uninstalls += 1
        if asksFirst { await withCheckedContinuation { asking = $0 } }
        if let removeError { throw removeError }
        removed = true; held = false; now = .notInstalled
    }
    nonisolated var asksBeforeUninstall: Bool { false }
    func set(_ status: BlockerStatus) { now = status }
    func afterPreparing(_ status: BlockerStatus) { afterPrepare = status }
    func fail(prepare: (any Error)? = nil, remove: (any Error)? = nil) { prepareError = prepare; removeError = remove }
}

private final class Hooks: HookInstalling, @unchecked Sendable {
    /// Work that may run Codex, and never belongs on the main thread. `slow` holds up `refresh`.
    var onMain: [String] = [], order: [String] = [], slow: DispatchSemaphore?
    private func note(_ work: String) { order.append(work); if Thread.isMainThread { onMain.append(work) } }
    /// Read on the main thread while `refresh` changes it on another.
    var states: [AgentKind: HookStatus] { get { now.withLock { $0 } } set { now.withLock { $0 = newValue } } }
    private let now = OSAllocatedUnfairLock<[AgentKind: HookStatus]>(initialState: [.claude: .notInstalled, .codex: .agentMissing])
    var afterInstall = HookStatus.installed, fails = false, looks = 0
    func status(of agent: AgentKind) -> HookStatus { if AgentKind.main.contains(agent) { looks += 1 }; return states[agent] ?? .agentMissing }
    func refresh() { slow?.wait(); note("refresh"); for agent in AgentKind.main where states[agent] == .outdated { states[agent] = .installed } }
    func install(for agent: AgentKind) throws { note("install"); if fails { throw Failure() }; states[agent] = afterInstall }
    func uninstall(for agent: AgentKind) throws {
        note("uninstall")
        if fails { throw Failure() }
        if states[agent] != .agentMissing { states[agent] = .notInstalled }
    }
}

private final class Login: LoginItem {
    var state = LoginItemState.off, fails = false, opened = 0, turnedOn = 0
    func turnOn() throws {
        turnedOn += 1
        if fails { throw Failure() }
        if state == .off { state = .on }
    }
    func turnOff() throws { if fails { throw Failure() }; state = .off }
    func openSystemSettings() { opened += 1 }
}

/// Its button wakes another Mac at first, unless it `isFree`.
private final class Phone: PhonePairing, @unchecked Sendable {
    var isPaired = false, isFree = false, takenOver = 0, isConnected = false
    /// The file with the keys.
    var cannotRead = false
    var hasNoKeys: Bool { !isPaired && !cannotRead }
    var error: (any Error)?
    private let stream: AsyncStream<PhoneEvent>, input: AsyncStream<PhoneEvent>.Continuation
    init() { (stream, input) = AsyncStream.makeStream() }
    var newKeys = 0
    /// Pairings that wait until the test lets them go. Cancelling doesn't stop one, like the real ones.
    let held = OSAllocatedUnfairLock<[CheckedContinuation<Void, Never>]>(initialState: [])
    var isSlow = false
    func pairIfNeeded(replacing: Bool, newKey: Bool) async throws {
        if isSlow { await withCheckedContinuation { go in held.withLock { $0.append(go) } } }
        if let error { throw error }
        if newKey { newKeys += 1 }
        if replacing { takenOver += 1; isPaired = true }
        if isFree { isPaired = true }
        if !isPaired { throw PhoneIsTaken() }
    }
    /// Whether the code was used before.
    var hasFile = false
    func makeKeys(new: Bool) async throws -> Bool {
        if let error { throw error }
        if new { newKeys += 1 }
        isPaired = true
        return hasFile
    }
    var unpairFails = false, wasOurs: Bool? = true
    func unpair() async throws -> Bool? {
        if isSlow { await withCheckedContinuation { go in held.withLock { $0.append(go) } } }
        if unpairFails { throw Failure() }
        defer { isPaired = false }
        return isPaired ? wasOurs : nil
    }
    /// A press that Yawn itself hasn't heard of yet. It does right after the question whether there was one.
    var hasNews = false
    var unpaired = 0
    func unpairIfUnused() async throws -> Bool {
        unpaired += 1
        if hasNews { hasNews = false; press(); return false }
        _ = try await unpair()
        return true
    }
    func letGo() { held.withLock { held in defer { held = [] }; return held }.forEach { $0.resume() } }
    /// What the pairing file says, and how often Yawn looked at it. `holdsLooks` keeps the answers back.
    var owns = ButtonOwner.unknown, looks = 0, holdsLooks = false
    func owner() async -> ButtonOwner {
        looks += 1
        let answer = owns
        if holdsLooks { await withCheckedContinuation { go in held.withLock { $0.append(go) } } }
        return answer
    }
    func press(byHand: Bool = false) { input.yield(.wake(Date(), byHand: byHand)) }
    func events() -> AsyncStream<PhoneEvent> { stream }
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async { isConnected = true }
    func stop() async { isConnected = false }
    func check() {}
}

/// Never starts Shortcuts, and writes no file.
private final class Own: ShortcutMaking, @unchecked Sendable {
    var fails = false, mayReplace = false, isAdded = false, wasThere = false, opened = 0, cleaned = 0, looks = 0
    func add() async throws -> Bool {
        if fails { throw Failure() }
        if isSlow { try await Task.sleep(for: .seconds(60)) }
        opened += 1
        return mayReplace
    }
    func wasAdded() async -> Bool { looks += 1; return isAdded }
    func isThere() async -> Bool { isAdded || mayReplace || wasThere }
    func clean() { cleaned += 1 }
    var files: [URL] = [], isSlow = false
    /// The files that are there.
    var left: [URL] = []
    func file() async throws -> URL {
        if fails { throw Failure() }
        let file = URL(filePath: "/\(files.count)")
        files.append(file)
        if isSlow { try await Task.sleep(for: .seconds(60)) }
        left.append(file)
        return file
    }
    func delete(_ file: URL) { left.removeAll { $0 == file } }
}

private struct QuickClock: TimeKeeping {
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { 0 }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .milliseconds(seconds >= 8 ? 50 : 1)) }
}

/// Every wait lasts until the test ends it.
private final class StoppedClock: TimeKeeping, @unchecked Sendable {
    private struct State { var waits: [UUID: (seconds: Double, go: CheckedContinuation<Void, any Error>)] = [:], asleep = 0.0 }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var now: Date { Date() }
    var steady: Double { ProcessInfo.processInfo.systemUptime }
    var timeAsleep: Double { state.withLock { $0.asleep } }
    func waiting(_ seconds: Double) -> Int { state.withLock { $0.waits.values.filter { $0.seconds == seconds }.count } }
    func end(_ seconds: Double, asleep: Double) {
        let ended = state.withLockUnchecked { state in
            state.asleep += asleep
            let ended = state.waits.filter { $0.value.seconds == seconds }
            ended.keys.forEach { state.waits[$0] = nil }
            return ended.values.map(\.go)
        }
        ended.forEach { $0.resume() }
    }
    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { go in
                state.withLockUnchecked { $0.waits[id] = (seconds, go) }
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: { cancel(id) }
    }
    private func cancel(_ id: UUID) {
        state.withLockUnchecked { $0.waits.removeValue(forKey: id)?.go }?.resume(throwing: CancellationError())
    }
}

@MainActor private final class World {
    let blocker = Blocker(), hooks = Hooks(), login = Login()
    let folder: URL
    let thisMac: String?
    init(folder: URL? = nil, thisMac: String? = nil) {
        self.thisMac = thisMac
        self.folder = folder ?? FileManager.default.temporaryDirectory.appending(path: "yawn-app-test-\(UUID())")
    }
    var off: Bool? = false, forgot = false, trashed = 0, quits = 0, trashFails = false
    var installed: [AgentKind: AgentForm] = [.claude: .app], phone: Phone?, own: Own?, airDrop: (@MainActor (URL) async -> PhoneSending)?
    var cloud: Cloud?, offered = WakePlatform.allCases, outside: Outside?
    var realBlocker: (any RemovableBlocking)?, realPhone: (any PhonePairing)?
    /// Whether there is a link to the shared Wake Mac.
    var hasLink = true
    /// Never this Mac's own, so that the tests are the same on every Mac.
    var macOS = 27
    lazy var app = Controller(Pieces(
        agents: Still(), hooks: hooks, installedAgents: { self.installed }, sensors: Still(), blocker: realBlocker ?? blocker,
        phone: (realPhone ?? phone).map { ($0, hasLink ? URL(filePath: "/") : nil) }, server: URL(string: "https://wake.example.com"), wakeAgents: cloud, offeredAgents: offered,
        openInBrowser: { [outside] page, sender in outside?.pages.append(page); outside?.senders.append(sender); return outside?.works ?? false },
        copy: { [outside] in outside?.copied.append($0) },
        copyInTurn: { [outside] text, heard in outside?.copied.append(text); outside?.heard = heard; return Task {} }, ownShortcut: own, airDrop: airDrop, login: login, macOS: macOS, thisMac: thisMac, clock: clock, folder: folder,
        sleepIsOff: { self.off }, open: { _ in }, forgetPreferences: { self.forgot = true },
        trashYawn: { if self.trashFails { throw Failure() }; self.trashed += 1 }, quit: { self.quits += 1 },
        keepPhoneReachable: { [phoneNews] tell in for await news in phoneNews.stream { await tell(news) } }, isOnline: { self.online }))
    var online = true
    let phoneNews = AsyncStream<PhoneTrouble?>.makeStream()
    var clock: any TimeKeeping = QuickClock()

    static func own(_ folder: URL? = nil) -> (World, Phone, Own) {
        let w = World(folder: folder), phone = Phone(), own = Own()
        (w.phone, w.own) = (phone, own)
        return (w, phone, own)
    }

    func needsYou(_ step: SetupStep) -> Bool { if case .needsYou = app.steps[step] { true } else { false } }
    func until(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<1000 { if await done() { return true }; try? await Task.sleep(for: .milliseconds(2)) }
        return false
    }
    func end() async { await app.stop(); try? FileManager.default.removeItem(at: folder) }
}

// MARK: - Tests

/// Codex only asks about Yawn when it starts, and the Terminal window that is open may have one running.
@Test func approvingInTerminalGetsANewWindow() throws {
    let terminal = URL(filePath: "/System/Applications/Utilities/Terminal.app"), chat = URL(filePath: "/Applications/ChatGPT.app")
    let new = try #require(Pieces.place(of: .codex, app: nil, terminal: terminal))
    #expect(new.app == terminal && new.page == .homeDirectory)
    let settings = try #require(Pieces.place(of: .codex, app: chat, terminal: terminal))
    #expect(settings.app == chat && settings.page?.absoluteString == "codex://settings")
    #expect(Pieces.place(of: .codex, app: nil, terminal: nil) == nil)
}

/// Nobody ends up in front of nothing: without the page the app opens, and without the app a page that says how.
@Test @MainActor func remoteControlAlwaysOpensSomething() async {
    let claude = URL(filePath: "/Applications/Claude.app"), chat = URL(filePath: "/Applications/ChatGPT.app")
    let all = Pieces.remoteControl(of: .claude, app: claude)
    #expect(all.map(\.app) == [claude, claude, nil] && all.map { $0.page?.scheme } == ["claude", nil, "https"])
    #expect(Pieces.remoteControl(of: .codex, app: chat).first == .init(app: chat, page: URL(string: "codex://settings/connections/computer")))
    #expect(Pieces.remoteControl(of: .codex, app: nil).map { $0.page?.scheme } == ["https"])
    for works in all.indices {
        var tried: [Pieces.Place] = []
        await Pieces.openFirst(all) { tried.append($0); return tried.count == works + 1 }
        #expect(tried == Array(all[...works]))
    }
    var tried = 0
    await Pieces.openFirst(all) { _ in tried += 1; return false }
    #expect(tried == all.count)
}

@Test func onlyTheRealAppIsReal() {
    func launch(_ id: String?, _ path: String, _ environment: [String: String] = [:]) -> Launch {
        Launch(environment: environment, bundleID: id, bundlePath: path)
    }
    #expect(launch("sh.starlit.yawn", "/Applications/Yawn.app") == .real)
    #expect(launch("sh.starlit.yawn", "/Applications/Yawn.app", ["YAWN_DEMO": "1"]) == .demo)
    #expect(launch(nil, "/tmp/debug", ["YAWN_DEMO": "1"]) == .demo)
    #expect(launch(nil, "/tmp/debug", ["YAWN_DEMO": "last-page"]) == .lastPage(iPhone: false))
    #expect(launch(nil, "/tmp/debug", ["YAWN_DEMO": "last-page-iphone"]) == .lastPage(iPhone: true))
    #expect(launch(nil, "/tmp/debug", ["YAWN_DEMO": "last"]) == .refused)
    #expect(launch(nil, "/tmp/debug") == .refused)
    #expect(launch("com.apple.dt.xctest.tool", "/usr/bin") == .refused)
    #expect(Launch.current == .refused, "tests must never count as the real app")
}

@MainActor struct AppTests {
    @Test func setupFromStartToFinish() async {
        let w = World()
        await w.app.start()
        #expect(w.app.steps == [.keepAwake: .waiting, .claude: .waiting, .codex: .notNeeded, .grok: .notNeeded, .antigravity: .notNeeded, .opencode: .notNeeded, .phone: .notNeeded])
        #expect(await w.blocker.prepared == 0, "nothing may ask for a password at launch")
        await w.app.run(.keepAwake)
        await w.app.run(.claude)
        #expect(w.app.steps[.keepAwake] == .done && w.app.steps[.claude] == .done && w.app.isSetUp)
        // The agent was already working, so finishing setup alone must start the hold.
        #expect(await w.until { await w.blocker.held })
        #expect(w.app.status.decision == .hold(.agentsWorking))
        await w.end()
        #expect(await w.blocker.held == false)
    }

    /// Without a helper Yawn gives up after a while, and then only tries once a minute. The lid may close before that.
    @Test(arguments: [true, false]) func theWorkIsHeldAsSoonAsThereIsAHelper(inSetup: Bool) async {
        let w = World(), clock = PatientClock(step: 0.25)
        w.clock = clock
        await w.app.start()
        #expect(await clock.until(within: 60) { w.app.status.decision == .allowSleep(.yawnFailed) })
        if inSetup { await w.app.run(.keepAwake) } else { await w.blocker.set(.ready); w.app.cameToFront() }
        #expect(await clock.until(within: 20) { await w.blocker.held })
        #expect(w.app.status.decision == .hold(.agentsWorking) && w.app.status.problem == nil)
        await w.end()
    }

    @Test func opensAtLoginOnlyOnceSetupIsFinished() async {
        let w = World()
        await w.app.start()
        await w.app.run(.keepAwake)
        #expect(w.login.turnedOn == 0)
        w.app.finishSetup()
        #expect(w.login.turnedOn == 1 && w.app.opensAtLogin)
        await w.end()
    }

    /// The window is closed before its last page. The last step may be done in Yawn, or noticed later.
    @Test(arguments: [true, false]) func everyStepDoneCountsAsFinished(inYawn: Bool) async {
        let w = World()
        await w.app.start()
        await w.app.run(.keepAwake)
        #expect(w.login.turnedOn == 0)
        if inYawn { await w.app.run(.claude) } else { w.hooks.states[.claude] = .installed; w.app.cameToFront() }
        #expect(await w.until { w.app.opensAtLogin })
        w.app.opensAtLogin = false
        await w.app.run(.claude)
        let again = World(folder: w.folder)
        again.hooks.states[.claude] = .installed
        await again.blocker.set(.ready)
        await again.app.start()
        #expect(again.app.isSetUp && w.login.turnedOn == 1 && again.login.turnedOn == 0)
        await w.end(); await again.end()
    }

    @Test(arguments: [true, false]) func aPasswordGivenLaterStillTurnsItOn(afterARestart: Bool) async {
        var w = World()
        await w.blocker.fail(prepare: BlockerError.cancelled)
        await w.app.start()
        await w.app.run(.keepAwake)
        w.app.finishSetup()
        #expect(w.login.turnedOn == 0)
        if afterARestart { await w.app.stop(); w = World(folder: w.folder); await w.app.start() }
        await w.blocker.fail()
        await w.app.run(.keepAwake)     // from the menu, and the window is closed before its last page
        #expect(w.login.turnedOn == 1 && w.app.opensAtLogin)
        w.app.opensAtLogin = false
        await w.app.run(.keepAwake)
        #expect(w.login.turnedOn == 1 && !w.app.opensAtLogin)
        await w.end()
    }

    @Test func aSkippedStepIsNotCheckedForever() async {
        let w = World()
        await w.app.start()
        await w.app.run(.keepAwake)     // Claude is skipped
        w.app.finishSetup()
        #expect(!w.app.isSetUp)
        var before = -1
        #expect(await w.until {     // the checks take 50 ms each here, and end
            try? await Task.sleep(for: .milliseconds(150))
            defer { before = w.hooks.looks }
            return before == w.hooks.looks
        })
        // Looking at Yawn is enough to notice it later.
        w.hooks.states[.claude] = .installed
        w.app.cameToFront()
        #expect(await w.until { w.app.steps[.claude] == .done })
        await w.end()
    }

    @Test func startingWithUnfinishedSetupChecksOnlyOnce() async {
        let w = World()
        await w.app.start()
        try? await Task.sleep(for: .milliseconds(100))      // once more after bringing the agents up to date
        let looks = w.hooks.looks
        try? await Task.sleep(for: .milliseconds(200))
        #expect(w.hooks.looks == looks)
        await w.end()
    }

    @Test(arguments: [LoginItemState.off, .turnedOffInSystemSettings]) func neverTurnsTheLoginItemBackOn(state: LoginItemState) async {
        let w = World()
        await w.app.run(.keepAwake)
        w.app.finishSetup()
        if state == .off { w.app.opensAtLogin = false } else { w.login.state = state }
        w.app.readLoginItem()
        #expect(!w.app.opensAtLogin)
        // Setup again, also after a restart.
        w.app.finishSetup()
        let again = World(folder: w.folder)
        again.login.state = state
        await again.app.start()
        await again.app.run(.keepAwake)
        again.app.finishSetup()
        #expect(w.login.turnedOn == 1 && again.login.turnedOn == 0 && !again.app.opensAtLogin)
        await w.end(); await again.end()
    }

    enum Off: CaseIterable { case never, inYawn, inSystemSettings, removedInSystemSettings, whileYawnWasClosed }

    /// Everything of Yawn was copied from the old Mac, and macOS has no login item for it on the new one.
    @Test(arguments: Off.allCases) func onANewMacItIsAsItWasOnTheOldOne(off: Off) async {
        let old = World(thisMac: "old")
        await old.app.start()
        await old.app.run(.keepAwake)
        old.app.finishSetup()
        #expect(old.app.opensAtLogin)
        switch off {
        case .never, .whileYawnWasClosed: break
        case .inYawn: old.app.opensAtLogin = false
        case .inSystemSettings: old.login.state = .turnedOffInSystemSettings
        case .removedInSystemSettings: old.login.state = .off
        }
        await old.app.stop()
        if off == .whileYawnWasClosed {
            let again = World(folder: old.folder, thisMac: "old")
            await again.app.start()
            await again.app.stop()
        }
        let new = World(folder: old.folder, thisMac: "new")
        await new.app.start()
        #expect(new.login.turnedOn == 0, "Yawn can't do anything there yet")
        await new.app.run(.keepAwake)
        #expect(new.app.opensAtLogin == (off == .never) && new.login.turnedOn == (off == .never ? 1 : 0))
        // From here on it is the user's choice again.
        new.app.opensAtLogin = false
        new.app.finishSetup()
        await new.app.stop()
        for mac in ["new", "old"] {
            let last = World(folder: old.folder, thisMac: mac)
            await last.blocker.set(.ready)
            await last.app.start()
            last.app.finishSetup()
            #expect(last.login.turnedOn == 0)
            await last.app.stop()
        }
        await old.end()
    }

    @Test func switchedOffOnTheNewMacBeforeItWasOn() async {
        let old = World(thisMac: "old")
        await old.app.run(.keepAwake)
        old.app.finishSetup()
        await old.app.stop()
        let new = World(folder: old.folder, thisMac: "new")
        await new.app.start()
        new.app.opensAtLogin = false
        await new.app.run(.keepAwake)
        new.app.finishSetup()
        #expect(new.login.turnedOn == 0)
        await new.end()
    }

    /// Nobody knows whether it was on until the end.
    @Test(arguments: [nil, "new"]) func aFileThatDoesNotSayWhichMacChangesNothing(thisMac: String?) async {
        let old = World(thisMac: thisMac == nil ? "old" : nil)
        await old.app.run(.keepAwake)
        old.app.finishSetup()
        await old.app.stop()
        let new = World(folder: old.folder, thisMac: thisMac)
        await new.app.start()
        await new.app.run(.keepAwake)
        new.app.finishSetup()
        #expect(new.login.turnedOn == 0)
        await new.end()
    }

    @Test func theSwitchShowsWhatMacOSSays() async {
        let w = World()
        w.login.fails = true
        w.app.opensAtLogin = true
        #expect(!w.app.opensAtLogin)
        w.login.fails = false
        w.app.opensAtLogin = true
        #expect(w.app.opensAtLogin && w.login.opened == 0)
        w.login.state = .turnedOffInSystemSettings
        w.app.opensAtLogin = true
        #expect(!w.app.opensAtLogin && w.login.opened == 1)
        await w.end()
    }

    @Test func aLoginLaunchIsRecognised() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: 0, transactionID: 0)
        #expect(!AppDelegate.isLoginLaunch(nil) && !AppDelegate.isLoginLaunch(event))
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(keyAELaunchedAsLogInItem)), forKeyword: AEKeyword(keyAEPropData))
        #expect(AppDelegate.isLoginLaunch(event))
    }

    @Test func cancelMeansNotNowAndIsNeverAskedAgainByItself() async {
        let w = World()
        await w.blocker.fail(prepare: BlockerError.cancelled)
        await w.app.start()
        await w.app.run(.keepAwake)
        #expect(w.needsYou(.keepAwake))
        try? await Task.sleep(for: .milliseconds(150))  // several background checks
        #expect(await w.blocker.prepared == 1)
        // Only the button does.
        await w.blocker.fail()
        await w.app.run(.keepAwake)
        #expect(w.app.steps[.keepAwake] == .done)
        await w.end()
    }

    @Test func aHelperThatStartsAfterTheUserLeftIsNoticed() async {
        let w = World()
        await w.blocker.afterPreparing(.unavailable("not yet"))
        await w.app.start()
        let run = Task { await w.app.run(.keepAwake) }
        #expect(await w.until { w.app.steps[.keepAwake] == .working })
        run.cancel()
        await run.value
        #expect(await w.blocker.prepared == 1)
        if case .failed = w.app.steps[.keepAwake] { Issue.record("leaving is no failure") }
        await w.blocker.set(.ready)
        #expect(await w.until { w.app.steps[.keepAwake] == .done })
        await w.end()
    }

    @Test func aSilentHelperIsExplainedWithoutAskingAgain() async {
        let w = World()
        await w.blocker.afterPreparing(.unavailable("silent"))
        await w.app.run(.keepAwake)
        #expect(await w.blocker.prepared == 1)
        if case .failed = w.app.steps[.keepAwake] {} else { Issue.record("should have failed") }
    }

    @Test func neverTwoPasswordWindowsAtOnce() async {
        let w = World()
        let one = Task { await w.app.run(.keepAwake) }, two = Task { await w.app.run(.keepAwake) }
        await one.value; await two.value
        #expect(await w.blocker.prepared == 1)
    }

    /// Setup was closed while macOS asked, and opened again. The new helper needs a moment to start, and nobody asks twice.
    @Test func aSecondVisitWaitsForTheSameAnswer() async {
        let w = World()
        await w.blocker.afterPreparing(.unavailable("not yet"))
        let one = Task { await w.app.run(.keepAwake) }
        #expect(await w.until { await w.blocker.looks > 1 })
        one.cancel()
        let two = Task { await w.app.run(.keepAwake) }
        try? await Task.sleep(for: .milliseconds(3))
        await w.blocker.set(.ready)
        await one.value; await two.value
        #expect(await w.blocker.prepared == 1 && w.app.steps[.keepAwake] == .done)
    }

    /// The helper would come onto the Mac after Yawn is gone.
    @Test func nothingIsRemovedWhileTheHelperIsOnItsWay() async {
        let w = World()
        await w.blocker.keepPreparing(true)
        let run = Task { await w.app.run(.keepAwake) }
        #expect(await w.until { await w.blocker.prepared == 1 })
        await w.app.remove()
        #expect(w.app.removal == .no)
        await w.blocker.keepPreparing(false)
        await run.value
        #expect(await w.blocker.uninstalls == 0 && w.app.steps[.keepAwake] == .done)
        await w.app.remove()
        #expect(await w.blocker.uninstalls == 1)
    }

    @Test(arguments: [(AgentForm.app, "In ChatGPT"), (.command, "more than 9, some aren’t from Yawn")]) func codexWaitsForTrust(form: AgentForm, words: String) async {
        let w = World()
        w.hooks.states[.codex] = .notInstalled
        w.installed = [.codex: form]
        w.hooks.afterInstall = .needsTrust
        let run = Task { await w.app.run(.codex) }
        #expect(await w.until { w.needsYou(.codex) })
        if case .needsYou(let text) = w.app.steps[.codex] { #expect(text.contains(words)) }
        #expect(w.app.codexIsInTerminal == (form == .command) && !w.app.claudeIsInTerminal)
        w.installed = [.claude: form]
        #expect(w.app.claudeIsInTerminal == (form == .command) && !w.app.codexIsInTerminal)
        w.installed = [.codex: form]
        w.hooks.states[.codex] = .installed
        await run.value
        #expect(w.app.steps[.codex] == .done)
    }

    @Test func hooksFromAnOlderYawnAreUpdatedAtLaunch() async {
        let w = World()
        w.hooks.states[.claude] = .outdated
        await w.app.start()
        #expect(await w.until { w.app.steps[.claude] == .done } && w.hooks.states[.codex] == .agentMissing)
        #expect(w.hooks.onMain.isEmpty)
        await w.end()
    }

    @Test func onlyInstalledAgentsAreShown() async {
        let w = World()
        w.hooks.states = [.claude: .notInstalled, .codex: .agentMissing]
        w.installed = [.codex: .command]      // never opened, so its settings don't exist yet. Claude Code left some behind.
        await w.app.start()
        #expect(w.app.steps[.claude] == .notNeeded && w.app.steps[.codex] == .waiting)
        w.hooks.fails = true
        await w.app.run(.codex)
        #expect(w.app.steps[.codex] == .failed("Pretend failure."), "the hooks' own reason")
        w.installed[.claude] = .command
        w.app.cameToFront()
        #expect(await w.until { w.app.steps[.claude] == .waiting })
        await w.end()
    }

    /// Someone with both apps may use the agent in either. With one in the Terminal, that one is meant.
    @Test(arguments: [AgentForm.app, .command], [AgentForm.app, .command]) func whichNeverOpenedAgentCounts(claude: AgentForm, codex: AgentForm) async {
        let w = World()
        w.hooks.states = [.claude: .agentMissing, .codex: .agentMissing]
        w.installed = [.claude: claude, .codex: codex]
        await w.app.start()
        let hasClaude = claude == .command || codex == .app, hasCodex = codex == .command || claude == .app
        #expect(w.app.steps[.claude] == (hasClaude ? .waiting : .notNeeded) && w.app.steps[.codex] == (hasCodex ? .waiting : .notNeeded))
        for step in [SetupStep.claude, .codex] { await w.app.run(step) }     // the first may be connected before the second one starts
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(w.app.steps[.claude] == (hasClaude ? .done : .notNeeded) && w.app.steps[.codex] == (hasCodex ? .done : .notNeeded))
        await w.end()
    }

    @Test func anotherMacsButtonIsOnlyReplacedWhenTheUserAgrees() async {
        let w = World(), phone = Phone()
        w.phone = phone
        await w.app.start()
        phone.press()       // an earlier message must not count for the new keys
        let saved = w.folder.appending(path: "state.json")
        #expect(await w.until { (try? String(contentsOf: saved, encoding: .utf8))?.contains("\"heardFromPhone\":true") == true })
        for _ in 0..<2 {
            await w.app.run(.phone)
            #expect(w.app.phoneIsTaken && w.needsYou(.phone) && w.app.phoneLink == nil && phone.takenOver == 0)
        }
        w.app.replaceOtherMac()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneLink != nil })
        #expect(phone.takenOver == 1 && !w.app.phoneIsTaken && w.needsYou(.phone))
        phone.press()
        await run.value
        #expect(w.app.steps[.phone] == .done)
        await w.end()
    }

    /// A phone that already reached this Mac.
    private func withPhone() async -> (World, Phone) {
        let w = World(), phone = Phone()
        w.phone = phone
        phone.isPaired = true
        await w.app.start()
        phone.press()
        await w.app.run(.phone)
        #expect(w.app.steps[.phone] == .done)
        return (w, phone)
    }

    @Test(arguments: [false, true]) func theCodeCanBeShownAgain(newKey: Bool) async {
        let (w, phone) = await withPhone()
        w.app.setUpPhoneAgain(newKey: newKey)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) }, "the press from before doesn't count")
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(w.needsYou(.phone) && phone.newKeys == (newKey ? 1 : 0))
        phone.press()
        await run.value
        #expect(w.app.steps[.phone] == .done)
        w.app.closePhoneStep()
        await w.app.run(.phone)
        #expect(phone.newKeys == (newKey ? 1 : 0) && phone.takenOver == 0, "one new key is enough")
        await w.end()
    }

    @Test func onlyLookingAtTheCodeChangesNothing() async {
        let (w, phone) = await withPhone()
        w.app.setUpPhoneAgain(newKey: false)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        run.cancel()
        w.app.closePhoneStep()
        await run.value
        #expect(await w.until { w.app.steps[.phone] == .done })
        #expect(phone.newKeys == 0 && phone.isPaired && w.app.phoneIsPaired)
        await w.end()
    }

    @Test func aNewKeyThatFailedDoesNotLookDone() async {
        let (w, phone) = await withPhone()
        phone.error = PhoneLinkError.noShortcutsFolder
        w.app.setUpPhoneAgain(newKey: true)
        await w.app.run(.phone)
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(50))
        guard case .failed = w.app.steps[.phone] else { Issue.record("\(String(describing: w.app.steps[.phone]))"); return }
        w.app.closePhoneStep()
        #expect(await w.until { w.app.steps[.phone] == .done }, "the old key still works")
        await w.end()
    }

    @Test func withoutAnIPhonePartThereIsNothingToOpen() async {
        let w = World()
        await w.app.start()
        w.app.setUpPhoneAgain(newKey: true)
        await w.app.run(.phone)
        #expect(w.app.steps[.phone] == .notNeeded)
        await w.end()
    }

    @Test func theIPhoneSwitchComesWithPairingAndClosesTheConnection() async {
        let w = World(), phone = Phone()
        w.phone = phone
        await w.app.start()
        #expect(!w.app.phoneIsPaired)
        phone.isPaired = true
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        #expect(!w.app.phoneIsPaired, "nobody knows yet whether it works")
        phone.press()
        await run.value
        #expect(w.app.phoneIsPaired && w.app.settings.wakesFromPhone && phone.isConnected)
        w.app.settings.wakesFromPhone = false
        #expect(await w.until { !phone.isConnected })
        // Setting the button up again is a clear wish.
        let again = Task { await w.app.run(.phone) }
        #expect(await w.until { phone.isConnected && w.app.settings.wakesFromPhone })
        again.cancel(); await again.value
        await w.end()
    }

    @Test(arguments: [false, true]) func onlyLookingAtTheIPhonePageLeavesTheSwitchOff(pressed: Bool) async {
        let (w, phone) = await withPhone()
        w.app.settings.wakesFromPhone = false
        #expect(await w.until { !phone.isConnected })
        w.app.setUpPhoneAgain(newKey: false)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) && phone.isConnected }, "a press has to arrive")
        if pressed { phone.press(); await run.value }
        run.cancel(); await run.value
        w.app.closePhoneStep()
        #expect(w.app.settings.wakesFromPhone == pressed)
        #expect(await w.until { phone.isConnected == pressed && w.app.steps[.phone] == .done })
        await w.end()
    }

    /// "Not now" on the iPhone's page, or its window was closed. Opening it had made keys.
    @Test(arguments: [true, false]) func skippingTheIPhoneLeavesNothingBehind(fromSettings: Bool) async {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        await w.app.start()
        func open() async -> Task<Void, Never> {
            if fromSettings { w.app.setUpPhoneAgain(newKey: false) }
            let run = Task { await w.app.run(.phone) }
            #expect(await w.until { phone.isPaired && w.needsYou(.phone) })
            return run
        }
        func skip(_ run: Task<Void, Never>) async {
            run.cancel(); await run.value
            if fromSettings { w.app.closePhoneStep() }
        }
        phone.unpairFails = true
        await skip(await open())
        try? await Task.sleep(for: .milliseconds(30))
        #expect(phone.isPaired && !w.app.phoneIsPaired)
        phone.unpairFails = false
        await skip(await open())
        #expect(await w.until { !phone.isPaired }, "it tries again")
        #expect(w.app.steps[.phone] != .done && !w.app.phoneIsPaired)

        // Later after all. Looking at the code once more then changes nothing.
        let run = await open()
        phone.press()
        await run.value
        if fromSettings { w.app.closePhoneStep() }
        #expect(w.app.steps[.phone] == .done && w.app.phoneIsPaired)
        w.app.setUpPhoneAgain(newKey: false)
        await skip(Task { await w.app.run(.phone) })
        w.app.closePhoneStep()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(phone.isPaired && w.app.phoneIsPaired)
        await w.end()
    }

    /// Yawn quits, or the Mac restarts, while the iPhone's page is open.
    @Test(arguments: [false, true]) func quittingOnTheIPhonePageLeavesNoKeysEither(tookOver: Bool) async {
        let first = World(), phone = Phone()
        (first.phone, phone.isFree) = (phone, !tookOver)
        await first.app.start()
        if tookOver { first.app.replaceOtherMac() }
        let run = Task { await first.app.run(.phone) }
        #expect(await first.until { phone.isPaired && first.needsYou(.phone) })
        await first.app.stop()
        #expect(phone.isPaired)
        let next = World(folder: first.folder)
        next.phone = phone
        await next.app.start()
        if tookOver {
            try? await Task.sleep(for: .milliseconds(50))
            #expect(phone.isPaired, "its iPhone has the shortcut already")
        } else {
            #expect(await next.until { !phone.isPaired })
        }
        await next.app.stop()
        run.cancel(); await run.value
        await first.end()
    }

    @Test func quittingAfterAPressKeepsTheKeys() async {
        let first = World(), phone = Phone()
        (first.phone, phone.isFree) = (phone, true)
        await first.app.start()
        let run = Task { await first.app.run(.phone) }
        #expect(await first.until { first.needsYou(.phone) })
        phone.press()
        await run.value
        await first.app.stop()
        let next = World(folder: first.folder)
        next.phone = phone
        await next.app.start()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(phone.isPaired && next.app.phoneIsPaired)
        await next.app.stop(); await first.end()
    }

    /// The press and the click on "Not now" at the same moment.
    @Test(arguments: [true, false]) func aPressJustBeforeSkippingCounts(fromSettings: Bool) async {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        await w.app.start()
        if fromSettings { w.app.setUpPhoneAgain(newKey: false) }
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { phone.isPaired && w.needsYou(.phone) })
        phone.hasNews = true
        run.cancel(); await run.value
        if fromSettings { w.app.closePhoneStep() }
        #expect(await w.until { w.app.steps[.phone] == .done && w.app.phoneIsPaired })
        #expect(phone.isPaired && !phone.hasNews)
        await w.end()
    }

    @Test(arguments: [true, false]) func afterSkippingTheIPhoneNothingIsLeftToDelete(atOnce: Bool) async {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        await w.app.start()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        phone.isSlow = atOnce
        run.cancel(); await run.value
        if atOnce { #expect(await w.until { phone.held.withLock { $0.count } == 1 }) }
        let removing = Task { await w.app.remove() }
        if atOnce { try? await Task.sleep(for: .milliseconds(100)) }       // the keys are still going
        phone.isSlow = false
        phone.letGo()
        await removing.value
        #expect(w.app.removal == .done("Your Mac goes to sleep as usual again.") && !phone.isPaired)
        await w.end()
    }

    /// The iPhone has the shortcut from the other Mac, so a press still gets through later.
    @Test func skippingAfterTakingOverKeepsTheKeys() async {
        let w = World(), phone = Phone()
        w.phone = phone
        await w.app.start()
        w.app.replaceOtherMac()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) && phone.takenOver == 1 })
        run.cancel(); await run.value
        try? await Task.sleep(for: .milliseconds(30))
        #expect(phone.isPaired && !w.app.phoneIsPaired)
        phone.press()
        #expect(await w.until { w.app.cameToFront(); return w.app.phoneIsPaired })
        await w.end()
    }

    /// A new Mac got everything from the old one, where an iPhone was set up. Its keys only work there.
    @Test func aNewMacHasNotHeardFromTheIPhone() async throws {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        try Data(#"{"heardFromPhone":true,"setupWasFinished":true,"stepsThatWorked":["phone"]}"#.utf8).write(to: w.folder.appending(path: "state.json"))
        await w.app.start()
        #expect(w.app.steps[.phone] == .waiting && !w.app.phoneIsPaired)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) }, "it said that the iPhone had just reached this Mac")
        #expect(!w.app.phoneIsPaired && w.app.phoneLink != nil)
        phone.press()
        await run.value
        #expect(w.app.steps[.phone] == .done && w.app.phoneIsPaired)
        await w.end()
    }

    /// Back on the page while the old keys are still going.
    @Test func openingThePageAgainWaitsForTheOldKeysToGo() async {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        await w.app.start()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        phone.isSlow = true
        run.cancel(); await run.value
        #expect(await w.until { phone.held.withLock { $0.count } == 1 })
        phone.isSlow = false
        let again = Task { await w.app.run(.phone) }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(w.app.steps[.phone] == .working)
        phone.letGo()
        #expect(await w.until { w.needsYou(.phone) })
        #expect(phone.isPaired, "with new ones")
        phone.press()
        await again.value
        #expect(w.app.phoneIsPaired)
        await w.end()
    }

    /// Another Mac took over the iPhone after this one was set up.
    @Test func noticesWhenAnotherMacTookTheIPhone() async {
        let (w, phone) = await withPhone()
        func look() async {
            let before = phone.looks
            // A busy Mac may still be at the look before this one, and then Yawn doesn't begin another.
            #expect(await w.until { if phone.looks == before { w.app.cameToFront() }; return phone.looks == before + 1 })
            try? await Task.sleep(for: .milliseconds(20))
        }
        phone.owns = .thisMac
        await look()
        #expect(!w.app.phoneIsTaken)
        phone.owns = .unknown
        await look()
        #expect(!w.app.phoneIsTaken, "not being able to tell is no reason to say so")
        phone.owns = .anotherMac
        await look()
        #expect(w.app.phoneIsTaken && w.app.phoneIsPaired && w.app.steps[.phone] == .done)
        phone.owns = .unknown
        await look()
        #expect(w.app.phoneIsTaken, "nor to take it back")
        phone.owns = .thisMac
        await look()
        #expect(!w.app.phoneIsTaken)

        // The user takes it back here.
        phone.owns = .anotherMac
        await look()
        w.app.setUpPhoneAgain(newKey: false)
        w.app.replaceOtherMac()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) && !w.app.phoneIsTaken })
        let before = phone.looks
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(phone.looks == before, "not while it is being set up")
        phone.press()
        await run.value
        #expect(phone.takenOver == 1 && w.app.steps[.phone] == .done)
        await w.end()
    }

    /// Settings opens the page before anything is asked again, and this button is the only one that goes on.
    @Test func usingThisMacInsteadWorksFromSettingsToo() async {
        let (w, phone) = await withPhone()
        await w.app.run(.keepAwake)
        phone.owns = .anotherMac
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneIsTaken })
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)), phoneAgain: true)
        flow.start()
        #expect(flow.page == .phone && w.app.phoneIsTaken && phone.takenOver == 0)
        flow.useThisMac()
        #expect(await w.until { phone.takenOver == 1 && w.needsYou(.phone) && !w.app.phoneIsTaken })
        #expect(flow.phonePart == .code && w.app.phoneLink != nil)
        flow.close()
        await w.end()
    }

    /// The other Mac removed Yawn again, or iCloud Drive is off here.
    @Test func saysWhenTheKeyIsGone() async {
        let (w, phone) = await withPhone()
        phone.owns = .anotherMac
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneIsTaken })
        phone.owns = .missing
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneTrouble == .noKey })
        #expect(!w.app.phoneIsTaken && w.app.phoneIsPaired)
        phone.owns = .unknown
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(w.app.phoneTrouble == .noKey)
        phone.owns = .thisMac
        #expect(await w.until { w.app.cameToFront(); return w.app.phoneTrouble == nil }, "asked until the look before is over")
        phone.owns = .missing
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneTrouble == .noKey })
        w.app.setUpPhoneAgain(newKey: false)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        #expect(w.app.phoneTrouble == nil, "the file was just written")
        run.cancel(); await run.value
        await w.end()
    }

    /// macOS would ask them about iCloud Drive.
    @Test func neverLooksForSomeoneWithoutAnIPhone() async {
        let w = World(), phone = Phone()
        w.phone = phone
        phone.owns = .anotherMac
        await w.app.start()
        w.app.cameToFront()
        w.app.wokeUp()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(phone.looks == 0 && !w.app.phoneIsTaken)
        await w.end()
    }

    @Test func looksAgainAMinuteAfterWaking() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        (phone.isPaired, phone.owns) = (true, .anotherMac)
        await w.app.start()
        w.app.wokeUp()
        w.app.wokeUp()
        #expect(await w.until { clock.waiting(60) == 1 })
        #expect(phone.looks == 0)
        clock.end(60, asleep: 0)
        #expect(await w.until { w.app.phoneIsTaken })
        #expect(phone.looks == 1)
        await w.end()
    }

    @Test func hearsOfAWindowInFrontAndOfAWake() async {
        let w = World(), phone = Phone(), clock = StoppedClock(), delegate = AppDelegate(), windows = NotificationCenter(), mac = NotificationCenter()
        (w.phone, w.clock) = (phone, clock)
        (phone.isPaired, phone.owns) = (true, .thisMac)
        await w.app.start()
        delegate.controller = w.app
        delegate.listen(to: windows, mac)
        func post() {
            windows.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            mac.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        post()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(phone.looks == 0 && clock.waiting(60) == 0, "not before Yawn has started")
        delegate.started = true
        post()
        #expect(await w.until { phone.looks == 1 && clock.waiting(60) == 1 })
        try? await Task.sleep(for: .milliseconds(20))
        windows.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        #expect(await w.until { phone.looks == 2 })
        await w.end()
    }

    /// The file was read just before the user took the iPhone back.
    @Test func anOldLookSaysNothingAboutTheNewSetup() async {
        let (w, phone) = await withPhone()
        (phone.owns, phone.holdsLooks) = (.anotherMac, true)
        w.app.cameToFront()
        #expect(await w.until { phone.held.withLock { $0.count } == 1 })
        w.app.replaceOtherMac()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { phone.takenOver == 1 && w.needsYou(.phone) })
        phone.press()
        await run.value
        phone.held.withLock { $0 }.forEach { $0.resume() }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(phone.takenOver == 1 && !w.app.phoneIsTaken)
        phone.holdsLooks = false
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneIsTaken }, "and it goes on looking")
        await w.end()
    }

    /// Setup asks whether to use this Mac instead. That page must not turn into a code nobody waits for.
    @Test func theOpenQuestionStays() async {
        let w = World(), phone = Phone()
        w.phone = phone
        await w.app.start()
        await w.app.run(.phone)
        #expect(w.app.phoneIsTaken && w.needsYou(.phone))
        (phone.isPaired, phone.owns) = (true, .thisMac)
        w.app.cameToFront()
        #expect(await w.until { phone.looks == 1 })
        try? await Task.sleep(for: .milliseconds(20))
        #expect(w.app.phoneIsTaken && w.needsYou(.phone))
        await w.end()
    }

    @Test func aTakenIPhoneHasNoOtherTrouble() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        phone.isPaired = true
        await w.app.start()
        w.phoneNews.continuation.yield(.noServer)
        for _ in 0..<3 { #expect(await w.until { clock.waiting(15) == 1 }); clock.end(15, asleep: 0) }
        #expect(await w.until { w.app.phoneTrouble == .noServer })
        phone.owns = .anotherMac
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneIsTaken })
        #expect(w.app.phoneTrouble == nil)
        await w.end()
    }

    /// An iPhone that was connected before Yawn was installed again. The last page comes seconds after the password.
    @Test func aNewHelperIsNotBlamedForTheMissingOne() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        phone.isPaired = true
        await w.app.start()
        w.phoneNews.continuation.yield(.helper)
        for _ in 0..<3 { #expect(await w.until { clock.waiting(15) == 1 }); clock.end(15, asleep: 0) }
        #expect(await w.until { w.app.phoneTrouble == .helper })
        await w.app.run(.keepAwake)
        #expect(w.app.steps[.keepAwake] == .done && w.app.phoneTrouble == nil)
        // If the new one can't do it either, that is said after the usual time.
        for _ in 0..<3 { #expect(await w.until { clock.waiting(15) == 1 }); clock.end(15, asleep: 0) }
        #expect(await w.until { w.app.phoneTrouble == .helper })
        await w.end()
    }

    /// From one network to the next, the reason changes for a few seconds.
    @Test func theMenuDoesNotFlickerBetweenReasons() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        phone.isPaired = true
        await w.app.start()
        func waits(_ times: Int) async { for _ in 0..<times { #expect(await w.until { clock.waiting(15) == 1 }); clock.end(15, asleep: 0) } }
        func says(_ trouble: PhoneTrouble?, settings: PhoneTrouble?) async -> Bool {
            await w.until { w.app.phoneTrouble == settings && w.app.steadyPhoneTrouble == trouble }
        }
        w.phoneNews.continuation.yield(.vpnOrCable)
        await waits(2)
        #expect(w.app.steadyPhoneTrouble == nil)
        await waits(1)
        #expect(await says(.vpnOrCable, settings: .vpnOrCable))
        for passing in [PhoneTrouble.noServer, .network] {
            w.phoneNews.continuation.yield(passing)
            await waits(2)
            #expect(await says(.vpnOrCable, settings: passing))
            w.phoneNews.continuation.yield(.vpnOrCable)
            #expect(await says(.vpnOrCable, settings: .vpnOrCable))
            #expect(await w.until { clock.waiting(15) == 0 })
        }
        w.phoneNews.continuation.yield(.network)
        await waits(3)
        #expect(await says(.network, settings: .network))
        w.phoneNews.continuation.yield(.noServer)
        await waits(1)
        w.app.settings.wakesFromPhone = false
        #expect(w.app.steadyPhoneTrouble == nil)
        w.app.settings.wakesFromPhone = true
        w.phoneNews.continuation.yield(nil)
        #expect(await says(nil, settings: nil), "it works, so gone at once")
        #expect(await w.until { clock.waiting(15) == 0 })
        await w.end()
    }

    /// Settings say it after 45 seconds. The menu waits, because the server mostly comes back by itself.
    @Test func theMenuMentionsTheServerAfterTenMinutes() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        phone.isPaired = true
        await w.app.start()
        /// Unless these are the last ones, it goes on once the next wait has begun.
        func pass(_ seconds: Double, _ times: Int, asleep: Double = 0, last: Bool = false) async {
            for _ in 0..<times { #expect(await w.until { clock.waiting(seconds) == 1 }); clock.end(seconds, asleep: asleep) }
            if !last { #expect(await w.until { clock.waiting(15) + clock.waiting(60) == 1 }) }
        }
        func breaks() async {
            await pass(15, 3)
            #expect(w.app.phoneTrouble == .noServer && w.app.steadyPhoneTrouble == nil)
        }
        w.phoneNews.continuation.yield(.noServer)
        await breaks()
        await pass(60, 9)
        #expect(w.app.steadyPhoneTrouble == nil, "it may only be a moment")
        await pass(60, 1)
        #expect(w.app.steadyPhoneTrouble == .noServer)
        await pass(60, 1, asleep: 3600)
        #expect(w.app.steadyPhoneTrouble == .noServer, "nothing changed")
        #expect(w.app.agentTrouble == nil && w.app.steadyAgentTrouble == nil, "nobody has connected an agent")
        w.phoneNews.continuation.yield(nil)
        #expect(await w.until { w.app.steadyPhoneTrouble == nil && w.app.phoneTrouble == nil }, "gone at once")
        #expect(await w.until { clock.waiting(60) == 0 })

        w.phoneNews.continuation.yield(.noServer)
        await breaks()
        await pass(60, 9)
        await pass(60, 1, asleep: 100)
        await pass(60, 9)
        #expect(w.app.steadyPhoneTrouble == nil, "time asleep doesn't count, and the wait begins again")
        w.online = false
        await pass(60, 20)
        #expect(w.app.steadyPhoneTrouble == nil, "macOS shows that")
        w.online = true
        await pass(60, 9)
        #expect(w.app.steadyPhoneTrouble == nil)
        await pass(60, 1)
        #expect(w.app.steadyPhoneTrouble == .noServer)
        w.online = false
        await pass(60, 1)
        #expect(w.app.steadyPhoneTrouble == nil)
        w.online = true
        await pass(60, 10)
        #expect(w.app.steadyPhoneTrouble == .noServer)

        w.phoneNews.continuation.yield(.network)
        #expect(await w.until { w.app.steadyPhoneTrouble == nil }, "it's connected again, only not in a way that lasts in sleep")
        await pass(15, 3, last: true)
        #expect(await w.until { w.app.steadyPhoneTrouble == .network })
        w.phoneNews.continuation.yield(.noServer)
        await breaks()
        w.app.settings.wakesFromPhone = false
        #expect(await w.until { clock.waiting(15) == 1 })
        await pass(15, 3, last: true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(clock.waiting(60) == 0, "nobody would hear of it")
        await w.end()
    }

    @Test func settingsSayWhenAnIPhoneCannotWakeThisMac() async {
        let w = World(), phone = Phone(), clock = StoppedClock()
        (w.phone, w.clock) = (phone, clock)
        phone.isPaired = true
        await w.app.start()
        /// Lets the next wait end, once there is one.
        func next(asleep: Double = 0) async {
            #expect(await w.until { clock.waiting(15) == 1 })
            clock.end(15, asleep: asleep)
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(30)) }

        w.phoneNews.continuation.yield(.noServer)
        await next(); await next()
        w.phoneNews.continuation.yield(.network)
        await settle()
        #expect(w.app.phoneTrouble == nil, "it may only be a moment")
        await next(asleep: 100)
        await next(); await next()
        await settle()
        #expect(w.app.phoneTrouble == nil, "time asleep doesn't count, and the wait begins again")
        await next()
        #expect(await w.until { w.app.phoneTrouble == .network })
        w.phoneNews.continuation.yield(.noServer)
        #expect(await w.until { w.app.phoneTrouble == .noServer }, "only the reason changed")

        w.phoneNews.continuation.yield(nil)
        #expect(await w.until { w.app.phoneTrouble == nil }, "gone at once")
        await settle()
        #expect(clock.waiting(15) == 0)
        w.phoneNews.continuation.yield(.helper)
        await next(); await next()
        w.phoneNews.continuation.yield(nil)
        await settle()
        #expect(clock.waiting(15) == 0 && w.app.phoneTrouble == nil, "a short drop is never shown")

        w.phoneNews.continuation.yield(.noServer)
        await next(); await next(); await next()
        #expect(await w.until { w.app.phoneTrouble == .noServer })
        w.app.settings.wakesFromPhone = false
        #expect(w.app.phoneTrouble == nil)
        await next(); await next(); await next()
        await settle()
        #expect(w.app.phoneTrouble == nil, "that is what the user wanted")
        w.app.settings.wakesFromPhone = true
        #expect(w.app.phoneTrouble == nil, "it needs a moment to connect")
        await next(); await next(); await next()
        #expect(await w.until { w.app.phoneTrouble == .noServer })
        await w.end()
    }

    // MARK: Yawn's own shortcut

    private func withOwn(_ folder: URL? = nil, clock: any TimeKeeping = QuickClock()) async -> (World, Phone, Own) {
        let (w, phone, own) = World.own(folder)
        w.clock = clock
        await w.app.start()
        return (w, phone, own)
    }

    @Test func itsOwnShortcutNeedsNoCode() async {
        let (w, phone, own) = await withOwn()
        #expect(own.cleaned == 1, "Yawn may have crashed")
        phone.owns = .anotherMac        // that only matters for the file in iCloud Drive
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .open(mayReplace: false) && w.needsYou(.phone) })
        #expect(own.opened == 1 && phone.isPaired && phone.takenOver == 0 && !w.app.phoneIsTaken && phone.takenOver == 0)
        #expect(phone.isConnected && !w.app.phoneIsPaired, "nobody knows yet whether it works")
        #expect(await w.until { own.looks > 1 })
        let cleaned = own.cleaned
        own.isAdded = true
        #expect(await w.until { w.app.phoneShortcut == .added })
        #expect(own.cleaned > cleaned, "the file with the key goes at once")
        #expect(w.needsYou(.phone) && w.app.lastPhoneAutomation == nil)
        phone.press(byHand: true)
        await run.value
        #expect(w.app.steps[.phone] == .done && w.app.phoneIsPaired && w.app.lastPhoneAutomation == nil)
        await w.end()
    }

    /// The user may press Wake Mac again. Setup may only say that the automation works if it did.
    @Test func onlyTheAutomationEndsItsPage() async {
        let (w, phone, own) = await withOwn()
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        phone.press(byHand: true)
        #expect(await w.until { flow.phonePart == .automate })
        // Now the iPhone shows a pop-up instead of its automations, so this page says how to get there.
        phone.press(byHand: true)
        #expect(await w.until { flow.phonePart == .find })
        flow.next()
        #expect(flow.phonePart == .automate)
        for _ in 0..<3 { phone.press(byHand: true) }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(flow.page == .phone && flow.phonePart == .automate && !flow.movesOn)
        phone.press()
        #expect(await w.until { flow.page != .phone })
        flow.close()
        await w.end()
    }

    /// iCloud takes its time, so the user closes setup and comes back, maybe days later. The first press still opens the
    /// iPhone's automations.
    @Test func comingBackBeforeThePressLeadsToTheSwitchToo() async {
        let (w, phone, own) = await withOwn()
        let pace = SetupFlow.Pace(look: .zero, done: .milliseconds(20)), first = SetupFlow(controller: w.app, pace: pace)
        first.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        own.isAdded = true
        #expect(await w.until { first.phonePart == .press })
        first.close()
        let flow = SetupFlow(controller: w.app, pace: pace)
        flow.start(at: .phone)
        #expect(flow.phonePart == .press)
        #expect(await w.until { w.needsYou(.phone) })
        var parts: Set<SetupFlow.PhonePart> = []
        phone.press(byHand: true)
        #expect(await w.until { parts.insert(flow.phonePart); return parts.count == 2 })
        #expect(parts == [.press, .automate] && own.opened == 1)
        flow.close()
        await w.end()
    }

    /// Without setup's page beside it, the iPhone says that the Mac is awake instead of opening its list.
    @Test(arguments: [true, false]) func onlySetupHasTheIPhoneOpenItsList(isOpen: Bool) async {
        let (w, phone, own) = await withOwn()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        own.isAdded = true
        w.app.shortcutWasAdded()
        if !isOpen { run.cancel(); await run.value }
        phone.press(byHand: true)
        #expect(await w.until { w.app.cameToFront(); return w.app.phoneIsPaired })
        #expect(w.app.phoneShowsList == isOpen)
        await run.value
        await w.end()
    }

    /// Opening Claude keeps the Mac awake for a shorter time than a tap. A Wake Mac that never said that it was tapped may be on
    /// an older iPhone, where only a tap runs it.
    @Test(arguments: [26, 27]) func knowsATapFromAnOpenedApp(macOS: Int) async {
        let (w, phone, own) = World.own()
        w.macOS = macOS
        await w.app.start()
        w.app.settings.enabled = false      // an agent works all the time, and that would come first
        func setUp() async {
            let opened = own.opened, run = Task { await w.app.run(.phone) }
            #expect(await w.until { w.needsYou(.phone) && own.opened == opened + 1 })
            phone.press()
            await run.value
            #expect(await w.until { w.app.status.phoneWay == .tap })
        }
        await setUp()
        phone.press(byHand: true)
        phone.press()
        let opened = PhoneWay.open
        (w.app.settings.tapMinutes, w.app.settings.openMinutes) = (5, 30)       // the menu is about the longer one
        #expect(await w.until { w.app.status.phoneWay == (macOS == 27 ? opened : .tap) })
        w.app.setUpPhoneAgain(newKey: false)
        w.app.settings.wakesFromPhone = false       // forgets the wakes, setup turns it on again
        await setUp()
        await w.end()
    }

    /// Its Wake Mac doesn't say that it was pressed, because there is no automation to turn on.
    @Test func beforeIOS27SetupDoesNotAskForTheSwitch() async {
        let (w, phone, own) = await withOwn()
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        var asked = false
        phone.press()
        #expect(await w.until { asked = asked || flow.phonePart == .automate || flow.phonePart == .find; return flow.page != .phone })
        #expect(!asked && w.app.phoneIsPaired)
        flow.close()
        await w.end()
    }

    /// Before macOS 27, Wake Mac loses its automation on the Mac, whatever the iPhone has. The shared one never was on this Mac.
    @Test(arguments: [15, 26, 27], [false, true]) func onlyAWakeMacWithItsAutomationIsAskedToBeTurnedOn(macOS: Int, usesCode: Bool) async {
        let (w, phone, own) = World.own()
        w.macOS = macOS
        await w.app.start()
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        if usesCode {
            flow.showCode()
            #expect(await w.until { w.needsYou(.phone) && w.app.phoneShortcut == .code })
        }
        var asked = false
        phone.press(byHand: !usesCode)      // the shared one never says that somebody pressed it
        #expect(await w.until { asked = asked || flow.phonePart == .automate || flow.phonePart == .find; return asked || flow.page != .phone })
        #expect(asked == (macOS == 27 || usesCode) && w.app.phoneIsPaired)
        #expect(w.app.phoneShowsList == (macOS == 27 && !usesCode), "the list on the iPhone would be empty")
        flow.close()
        await w.end()
    }

    /// Seen in the password windows of macOS 15.8.3, 26.7.3 and 27.0.1.
    @Test(arguments: [15, 26, 27]) func onlyMacOS27WarnsAboutYawn(macOS: Int) async {
        let (w, _, _) = World.own()
        w.macOS = macOS
        await w.app.start()
        #expect(w.app.macOSWarnsAboutYawn == (macOS == 27))
        await w.end()
    }

    @Test func knowsThisMacsVersion() throws {
        let program = Process(), output = Pipe()
        (program.executableURL, program.arguments, program.standardOutput) = (URL(filePath: "/usr/bin/sw_vers"), ["-productVersion"], output)
        try program.run()
        let said = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        #expect(said.hasPrefix("\(Pieces.macOS)."), "\(said)")
    }

    /// After five minutes Yawn only looks twice a minute. But whoever comes back to its window wants to go on.
    @Test func comingBackFromShortcutsIsNoticedAtOnce() async {
        let (w, _, own) = await withOwn(clock: StoppedClock())
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        w.app.cameToFront()
        #expect(await w.until { own.looks == 1 } && w.app.phoneShortcut == .open(mayReplace: false))
        own.isAdded = true
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneShortcut == .added })
        w.app.cameToFront()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(own.looks == 2, "nothing is left to look for")
        run.cancel()
        await run.value
        await w.end()
    }

    @Test func ifItsOwnFailsTheCodeComes() async {
        let (w, phone, own) = await withOwn()
        (own.fails, phone.isFree) = (true, true)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .code && w.app.phoneLink != nil && w.needsYou(.phone) })
        phone.press()
        await run.value
        #expect(w.app.steps[.phone] == .done && phone.newKeys == 0)
        await w.end()
    }

    /// Without a link there is no code to fall back to.
    @Test(arguments: [true, false]) func withoutALinkItSaysThatItsOwnFailed(triesAgain: Bool) async {
        let (w, phone, own) = World.own()
        (w.hasLink, own.fails) = (false, true)
        await w.app.start()
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start(at: .phone)
        #expect(await w.until { flow.problem != nil })
        #expect(w.app.phoneShortcut != .code && w.app.phoneLink == nil && flow.phonePart == .add)
        #expect(await w.until { !phone.isPaired }, "nobody has a Wake Mac with these keys")
        if triesAgain {
            own.fails = false
            flow.retry()
            #expect(await w.until { own.opened == 1 && w.needsYou(.phone) && w.app.phoneShortcut == .open(mayReplace: false) })
            #expect(flow.problem == nil && phone.isPaired)
            phone.press(byHand: true)
            #expect(await w.until { w.app.steps[.phone] == .done && w.app.phoneIsPaired })
        }
        flow.close()
        await w.end()
    }

    @Test func withoutALinkAndAirDropThePageStays() async {
        let (w, phone, own) = World.own()
        (w.hasLink, w.airDrop) = (false, { _ in .notPossible })
        await w.app.start()
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start(at: .phone)
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        own.isAdded = true
        #expect(await w.until { flow.phonePart == .press })
        flow.sendShortcut()
        #expect(await w.until { flow.airDrop == .notPossible })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(flow.phonePart == .press && !flow.usesCode && w.app.phoneShortcut == .added && own.opened == 1 && own.left.isEmpty)
        phone.press(byHand: true)
        #expect(await w.until { flow.phonePart == .automate })
        flow.close()
        await w.end()
    }

    /// With the real link: this Mac was paired through the file in iCloud Drive, and then another Mac took it over.
    @Test(arguments: [true, false]) func withoutALinkThisMacGetsItsOwnWakeMacInstead(leaves: Bool) async throws {
        let w = World(), own = Own(), cloud = FileManager.default.temporaryDirectory.appending(path: "yawn-icloud-test-\(UUID())"), relay = URL(string: "http://127.0.0.1:9")!
        defer { try? FileManager.default.removeItem(at: cloud) }
        for folder in [cloud, w.folder] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data(#"{"heardFromPhone":true,"setupWasFinished":true,"stepsThatWorked":["phone"]}"#.utf8).write(to: w.folder.appending(path: "state.json"))
        let link = try PhoneLink(relay: relay, pairingFolder: cloud, supportFolder: w.folder)
        let other = try PhoneLink(relay: relay, pairingFolder: cloud, supportFolder: cloud.appending(path: "other Mac"))
        try await link.pair()
        try await other.pair(takingOver: true)
        let file = cloud.appending(path: "yawn-pairing.json"), before = try Data(contentsOf: file)
        (w.hasLink, w.own, w.realPhone) = (false, own, link)
        await w.app.start()
        await w.app.run(.keepAwake)
        w.app.cameToFront()
        #expect(await w.until { w.app.phoneIsTaken && w.app.phoneIsPaired })

        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)), phoneAgain: true)
        flow.start()
        try await Task.sleep(for: .milliseconds(50))
        #expect(flow.page == .phone && own.opened == 0, "nothing begins before the button")
        flow.useThisMac()
        #expect(!w.app.phoneIsTaken && flow.phonePart == .add)
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        #expect(w.app.phoneShortcut == .open(mayReplace: false) && !w.app.phoneIsPaired, "the iPhone doesn't have the new key yet")
        if !leaves { own.isAdded = true; #expect(await w.until { flow.phonePart == .press }) }
        flow.close()
        if leaves { #expect(await w.until { !link.isPaired }) } else {
            w.app.cameToFront()
            try await Task.sleep(for: .milliseconds(50))
            #expect(await link.owner() == .thisMac && link.isPaired)
        }
        #expect(!w.app.phoneIsTaken)
        #expect(try Data(contentsOf: file) == before)
        #expect(await other.owner() == .thisMac)
        await w.app.remove()
        #expect(try Data(contentsOf: file) == before, "removing Yawn here leaves it alone too")
        await w.end()
    }

    @Test func leavingWhileItsOwnIsMadeDoesNotLeadToTheCode() async {
        let (w, phone, own) = await withOwn()
        (own.isSlow, phone.isFree) = (true, true)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .making && phone.isPaired })
        run.cancel(); await run.value
        #expect(w.app.phoneShortcut != .code && w.app.phoneLink == nil)
        await w.end()
    }

    /// Without AirDrop. The next visit begins with its own again.
    @Test func theCodeOnlyComesOnce() async {
        let (w, phone, own) = await withOwn()
        phone.isFree = true
        w.app.useCodeForPhone()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .code && w.needsYou(.phone) })
        #expect(own.opened == 0)
        run.cancel(); await run.value
        #expect(await w.until { !phone.isPaired })
        let again = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 })
        again.cancel(); await again.value
        await w.end()
    }

    /// Once it was added, its key has to work, also if the first press comes another day.
    @Test(arguments: [true, false]) func anAddedShortcutKeepsItsKey(noticed: Bool) async {
        let (w, phone, own) = await withOwn()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .open(mayReplace: false) && w.needsYou(.phone) })
        if noticed {
            w.app.shortcutWasAdded()        // "Next"
            #expect(w.app.phoneShortcut == .added)
        } else { own.isAdded = true }       // a moment before the user leaves
        run.cancel(); await run.value
        #expect(await w.until { w.app.phoneShortcut == .added })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(phone.isPaired && !w.app.phoneIsPaired)
        await w.app.stop()

        let next = World(folder: w.folder), other = Own(), later = Phone()
        (next.phone, next.own, later.isPaired, other.wasThere) = (later, other, true, true)
        await next.app.start()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(later.isPaired && next.app.phoneShortcut == .added)
        let again = Task { await next.app.run(.phone) }
        #expect(await next.until { next.needsYou(.phone) })
        #expect(other.opened == 0 && next.app.phoneShortcut == .added, "only the press is missing")
        later.press()
        await again.value
        #expect(next.app.steps[.phone] == .done)
        await next.end()
    }

    /// "Next" without having added it, or deleted again before the first press. The iPhone can't have it then, so waiting for
    /// a press would lead nowhere.
    @Test(arguments: [true, false]) func aWakeMacThatIsGoneIsAddedAgain(fromSettings: Bool) async {
        let (w, phone, own) = await withOwn()
        await w.app.run(.keepAwake)
        let pace = SetupFlow.Pace(look: .zero, done: .milliseconds(20)), first = SetupFlow(controller: w.app, pace: pace)
        first.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 })
        first.addShortcut()     // "Open it again"
        #expect(await w.until { w.needsYou(.phone) && own.opened == 2 && first.hasNext })
        first.next()
        #expect(await w.until { first.phonePart == .press })
        first.close()

        let flow = SetupFlow(controller: w.app, pace: pace, phoneAgain: fromSettings)
        flow.start(at: .phone)
        #expect(flow.page == .phone && flow.phonePart == .press)
        #expect(await w.until { own.opened == 3 && flow.phonePart == .add && flow.sentTo == .shortcuts })
        own.isAdded = true
        #expect(await w.until { flow.phonePart == .press && flow.sentTo == nil })
        #expect(phone.newKeys == 0 && phone.unpaired == 0, "the iPhone may have it all the same")
        phone.press(byHand: true)
        #expect(await w.until { flow.phonePart == .automate })
        flow.close()
        await w.end()
    }

    /// An older one is there, and "Next" came without adding the new one. Yawn can't tell them apart, but the page has a way out.
    @Test(arguments: [true, false]) func withAnOlderWakeMacItCanBeAddedAgain(laterFromSettings: Bool) async {
        let (w, phone, own) = await withOwn()
        await w.app.run(.keepAwake)
        own.mayReplace = true
        let pace = SetupFlow.Pace(look: .zero, done: .milliseconds(20))
        var flow = SetupFlow(controller: w.app, pace: pace)
        flow.start(at: .phone)
        #expect(await w.until { w.needsYou(.phone) && own.opened == 1 && flow.hasNext })
        flow.next()
        #expect(await w.until { flow.phonePart == .press })
        if laterFromSettings {
            flow.close()
            flow = SetupFlow(controller: w.app, pace: pace, phoneAgain: true)
            flow.start()
        }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(flow.phonePart == .press && flow.addsAgain && own.opened == 1 && !w.app.sawShortcut)
        flow.addAgain()
        #expect(await w.until { own.opened == 2 && flow.phonePart == .add && flow.hasNext })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(flow.phonePart == .add, "it stays until it is added")
        own.isAdded = true
        #expect(await w.until { flow.phonePart == .press && w.app.sawShortcut })
        #expect(!flow.addsAgain && flow.canSend && phone.newKeys == 0 && phone.unpaired == 0)
        phone.press(byHand: true)
        #expect(await w.until { flow.phonePart == .automate })
        flow.close()
        await w.end()
    }

    /// "Next" right after adding it, before Yawn looked.
    @Test func nextBeforeYawnLookedIsNoticedToo() async {
        let (w, _, own) = await withOwn(clock: StoppedClock())
        own.mayReplace = true
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        w.app.shortcutWasAdded()
        #expect(w.app.phoneShortcut == .added && !w.app.sawShortcut)
        own.isAdded = true
        w.app.cameToFront()
        #expect(await w.until { w.app.sawShortcut } && w.app.phoneShortcut == .added)
        run.cancel()
        await run.value
        await w.end()
    }

    /// Its window in Shortcuts is still open then.
    @Test func addedOnlyAfterLeavingItWorksToo() async {
        let (w, phone, own) = await withOwn()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .open(mayReplace: false) && w.needsYou(.phone) })
        run.cancel(); await run.value
        try? await Task.sleep(for: .milliseconds(120))
        #expect(phone.isPaired)
        own.isAdded = true
        #expect(await w.until { w.app.phoneShortcut == .added })
        phone.press()
        #expect(await w.until { w.app.cameToFront(); return w.app.steps[.phone] == .done && w.app.phoneIsPaired })
        await w.end()
    }

    /// Back on the page, also with "Open it again", the one that is open already still counts.
    @Test func comingBackKeepsTheKey() async {
        let (w, phone, own) = await withOwn()
        for times in 1...3 {
            let run = Task { await w.app.run(.phone) }
            #expect(await w.until { own.opened == times && w.needsYou(.phone) })
            run.cancel(); await run.value
            try? await Task.sleep(for: .milliseconds(20))
            #expect(phone.isPaired && phone.unpaired == 0)
        }
        await w.end()
    }

    /// The second one has no window in Shortcuts yet, but the first one's may still be open.
    @Test func leavingWhileAnotherIsMadeKeepsTheKeyToo() async {
        let (w, phone, own) = await withOwn()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        run.cancel(); await run.value
        own.isSlow = true
        let again = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .making })
        again.cancel(); await again.value
        try? await Task.sleep(for: .milliseconds(120))
        #expect(phone.isPaired && phone.unpaired == 0)
        own.isAdded = true
        #expect(await w.until { w.app.phoneShortcut == .added })
        phone.press()
        #expect(await w.until { w.app.cameToFront(); return w.app.steps[.phone] == .done && w.app.phoneIsPaired })
        await w.end()
    }

    /// Yawn can't notice that the new one took the old one's place, or was added right before a crash.
    @Test(arguments: [true, false]) func whileThereIsAWakeMacTheKeyStays(crashed: Bool) async {
        let (w, phone, own) = await withOwn()
        own.mayReplace = !crashed
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        if crashed { await w.app.stop() }
        run.cancel(); await run.value
        await w.app.stop()
        for isThere in [true, false] {
            let next = World(folder: w.folder), other = Own(), later = Phone()
            (next.phone, next.own, later.isPaired, other.wasThere) = (later, other, true, isThere)
            await next.app.start()
            if isThere {
                try? await Task.sleep(for: .milliseconds(100))
                #expect(later.isPaired && next.app.phoneShortcut == nil, "nobody knows whether it is this one")
            } else { #expect(await next.until { !later.isPaired }) }
            await next.app.stop()
        }
        #expect(phone.unpaired == 0)
        await w.end()
    }

    @Test func leavingWithoutAddingItLeavesNothing() async {
        let (w, phone, own) = await withOwn()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .open(mayReplace: false) && w.needsYou(.phone) })
        let cleaned = own.cleaned
        run.cancel(); await run.value
        #expect(await w.until { !phone.isPaired })
        #expect(own.cleaned > cleaned)
        await w.end()
    }

    /// The iPhone gets the new key only with the new shortcut, unless it reads the file.
    @Test(arguments: [false, true], [false, true]) func aNewKeyNeedsTheNewShortcut(hasFile: Bool, hasLink: Bool) async {
        let (w, phone, own) = World.own()
        w.hasLink = hasLink
        await w.app.start()
        phone.isPaired = true
        phone.hasFile = hasFile
        phone.press()
        await w.app.run(.phone)
        #expect(w.app.steps[.phone] == .done && w.app.phoneIsPaired)
        own.opened = 0
        w.app.setUpPhoneAgain(newKey: true)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        #expect(phone.newKeys == 1 && w.app.phoneIsPaired == hasFile)
        phone.press()
        await run.value
        w.app.closePhoneStep()
        #expect(w.app.phoneIsPaired && w.app.steps[.phone] == .done && phone.newKeys == 1)
        await w.end()
    }

    /// The iPhone step goes on meanwhile, with the same key, and nothing opens in Shortcuts again.
    @Test(arguments: [PhoneSending.sent, .closed, .notPossible]) func aFileForAirDropGoesOnceItsWindowIsClosed(end: PhoneSending) async {
        let (w, phone, own) = World.own()
        var given: [URL] = [], answer: CheckedContinuation<PhoneSending, Never>?
        w.airDrop = { file in given.append(file); return await withCheckedContinuation { answer = $0 } }
        await w.app.start()
        #expect(await w.app.sendShortcut() == .notPossible && own.files.isEmpty, "there is no key yet")
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.app.phoneShortcut == .open(mayReplace: false) && w.needsYou(.phone) })
        w.app.shortcutWasAdded()
        let sending = Task { await w.app.sendShortcut() }
        #expect(await w.until { answer != nil })
        #expect(given == own.files && own.left == given, "it has to stay while macOS sends it")
        answer?.resume(returning: end)
        #expect(await sending.value == end)
        if end != .sent { #expect(own.left.isEmpty) }
        #expect(await w.until { own.left.isEmpty })
        #expect(own.opened == 1 && phone.newKeys == 0 && phone.isPaired && w.needsYou(.phone))
        phone.press()
        await run.value
        #expect(w.app.steps[.phone] == .done)
        await w.end()
    }

    /// macOS can say that it was shared before the file is on its way.
    @Test func aSentFileStaysForAMoment() async {
        let (w, _, own) = World.own(), clock = StoppedClock()
        w.clock = clock
        w.airDrop = { _ in .sent }
        await w.app.start()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        #expect(await w.app.sendShortcut() == .sent)
        #expect(own.files.count == 1 && own.left == own.files)
        #expect(await w.until { clock.waiting(90) == 1 })
        clock.end(90, asleep: 0)
        #expect(await w.until { own.left.isEmpty })
        run.cancel(); await run.value
        await w.end()
    }

    @Test func leavingWhileItIsSignedSendsNothing() async {
        let (w, _, own) = World.own()
        var sent = 0
        w.airDrop = { _ in sent += 1; return .sent }
        await w.app.start()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        own.isSlow = true
        let sending = Task { await w.app.sendShortcut() }
        #expect(await w.until { own.files.count == 1 })
        sending.cancel()
        #expect(await sending.value == .closed && sent == 0 && own.left.isEmpty)
        (own.isSlow, own.fails) = (false, true)
        #expect(await w.app.sendShortcut() == .notPossible && sent == 0)
        run.cancel(); await run.value
        await w.end()
    }

    @Test func quittingAndRemovingDeleteItsFile() async {
        for removes in [false, true] {
            let (w, _, own) = await withOwn()
            let run = Task { await w.app.run(.phone) }
            #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
            let cleaned = own.cleaned
            if removes { await w.app.remove() } else { await w.app.stop() }
            #expect(own.cleaned > cleaned)
            run.cancel(); await run.value
            await w.end()
        }
    }

    /// The page would say that the old key stopped working, before there is a new one.
    @Test(arguments: [false, true]) func aSlowPairingDoesNotAnswerForTheNextOne(hasStarted: Bool) async {
        let w = World(), phone = Phone()
        w.phone = phone
        phone.isPaired = true
        phone.isSlow = true
        func waiting(_ count: Int) async -> Bool { await w.until { phone.held.withLock { $0.count } == count } }
        var firstEnded = false
        w.app.setUpPhoneAgain(newKey: false)
        let first = Task { await w.app.run(.phone); firstEnded = true }
        if hasStarted { #expect(await waiting(1)) }
        first.cancel()
        w.app.setUpPhoneAgain(newKey: true)
        let second = Task { await w.app.run(.phone) }
        #expect(await waiting(hasStarted ? 2 : 1))
        func letGo(_ count: Int) {
            let some = phone.held.withLock { held in defer { held = Array(held.dropFirst(count)) }; return Array(held.prefix(count)) }
            some.forEach { $0.resume() }
        }
        if hasStarted { letGo(1) }
        #expect(await w.until { firstEnded } && phone.newKeys == 0 && !w.needsYou(.phone))
        letGo(2)
        #expect(await w.until { w.needsYou(.phone) } && phone.newKeys == 1)
        second.cancel(); await second.value
        await w.end()
    }

    @Test(arguments: [PhoneLinkError.badRelay, .cannotSave(5), .noShortcutsFolder, .folderNotAllowed])
    func aPairingProblemSaysWhatToDo(error: PhoneLinkError) async throws {
        let w = World(), phone = Phone()
        w.phone = phone
        phone.error = error
        await w.app.run(.phone)
        let text = try #require(error.errorDescription)
        #expect(w.app.steps[.phone] == .failed(text) && !text.contains("That didn"))
        await w.end()
    }

    /// macOS would never ask for the password there, so nothing may say that it's missing.
    @Test func outsideApplicationsYawnSaysSoAtOnce() async {
        struct Never: AdminRunning, HelperLinking {
            func run(_ request: AdminRequest) async throws { Issue.record("asks for the password") }
            func send(_ op: HelperOp, _ connection: ConnectionEnds?) async throws -> UInt64 { throw HelperError.noAnswer }
            func setWake(at time: UInt64?) async throws { throw HelperError.noAnswer }
        }
        let w = World()
        w.realBlocker = RealBlocker(helper: HelperSleepBlocker(installer: AdminInstaller(app: "/Pretend/Yawn.app", runner: Never()), link: Never(), keepLink: Never()))
        await w.app.start()
        let reason = StepState.failed("Quit Yawn, move it to the Applications folder and open it there.")
        #expect(w.app.steps[.keepAwake] == reason)
        await w.app.run(.keepAwake)
        #expect(w.app.steps[.keepAwake] == reason)
        await w.end()
    }

    /// Without the password Yawn can't do its job, whatever else is done.
    @Test func openingYawnAgainAsksForAMissingPassword() async {
        let w = World()
        await w.app.start()
        #expect(!w.app.opensSettings)
        await w.app.run(.claude)
        #expect(w.app.hasBegunSetup && !w.app.opensSettings)
        await w.app.run(.keepAwake)
        #expect(w.app.steps[.keepAwake] == .done && w.app.opensSettings)
        await w.end()
    }

    /// Setup can be gone through without the password, and from another folder than Applications it has to be. Whoever then
    /// opens Yawn by hand sees setup again.
    @Test func openingYawnShowsSetupUntilItHadThePassword() async {
        let first = World()
        await first.app.start()
        #expect(first.app.neverHadPassword)
        await first.app.run(.claude)
        first.app.finishSetup()
        await first.app.stop()
        let moved = World(folder: first.folder)
        moved.hooks.states[.claude] = .installed
        await moved.app.start()
        #expect(moved.app.hasBegunSetup && moved.app.neverHadPassword)
        await moved.app.run(.keepAwake)
        #expect(!moved.app.neverHadPassword)
        await moved.app.stop()
        // Everything worked before. A new helper, or one that doesn't answer, is for the menu and the pop-up.
        for status in [BlockerStatus.outdated, .notInstalled] {
            let later = World(folder: first.folder)
            await later.blocker.set(status)
            await later.app.start()
            #expect(!later.app.neverHadPassword)
            await later.app.stop()
        }
        // Yawn's own file is gone, but the older helper is there.
        let forgetful = World()
        await forgetful.blocker.set(.outdated)
        await forgetful.app.start()
        #expect(!forgetful.app.neverHadPassword)
        await forgetful.end(); await first.end()
    }

    /// Yawn was in the Trash until its helper left, or came to a new Mac without it. Somebody who says no is left alone.
    @Test(arguments: [false, true]) func aHelperThatIsGoneOpensSetupOnce(quietly: Bool) async {
        let first = World()
        await first.app.start()
        #expect(first.app.opensSetup(quietly: false) && !first.app.opensSetup(quietly: true), "never had the password")
        await first.app.run(.keepAwake)
        #expect(!first.app.opensSetup(quietly: quietly))
        await first.app.stop()
        func open(_ status: BlockerStatus, _ then: (World) async -> Void = { _ in }) async -> Bool {
            let w = World(folder: first.folder)
            await w.blocker.set(status)
            await w.app.start()
            let opens = w.app.opensSetup(quietly: quietly)
            await then(w)
            await w.app.stop()
            return opens
        }
        #expect(await !open(.ready))
        #expect(await !open(.outdated), "after an update")
        #expect(await !open(.unavailable("Not answering.")), "after a restart")
        let opened = await open(.notInstalled) { w in
            #expect(!w.app.opensSetup(quietly: quietly))
            await w.blocker.fail(prepare: BlockerError.cancelled)
            await w.app.run(.keepAwake)
        }
        #expect(opened)
        for _ in 0..<3 { #expect(await !open(.notInstalled), "they said no") }
        let openedAgain = await open(.notInstalled) { w in
            await w.app.run(.keepAwake)
            #expect(w.app.steps[.keepAwake] == .done)
        }
        #expect(!openedAgain)
        #expect(await open(.notInstalled), "gone another time")
        await first.end()
    }

    /// Nobody could remember that it was already said, so it would come after every login.
    @Test func setupStaysClosedAtLoginIfThatCannotBeSaved() async throws {
        let first = World()
        await first.app.start()
        await first.app.run(.keepAwake)
        await first.app.stop()
        let w = World(folder: first.folder)
        await w.blocker.set(.notInstalled)
        await w.app.start()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: first.folder.path)
        #expect(!w.app.opensSetup(quietly: true))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.folder.path)
        await w.end()
    }

    /// Its keys only count on the Mac before this one. Setup may be over, or the password came from the menu.
    @Test func aLostIPhoneKeepsAskingForSetup() async throws {
        let w = World(), phone = Phone()
        (w.phone, phone.isFree) = (phone, true)
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        try Data(#"{"settings":{"wakesFromPhone":true},"heardFromPhone":true,"setupWasFinished":true,"stepsThatWorked":["keepAwake","claude","phone"]}"#.utf8).write(to: w.folder.appending(path: "state.json"))
        await w.blocker.set(.notInstalled)
        await w.app.start()
        #expect(w.app.opensSetup(quietly: true))
        await w.app.run(.keepAwake); await w.app.run(.claude)
        #expect(w.app.phoneIsLost && w.app.needsSetup)
        // They look at the iPhone's page and leave it.
        let look = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        look.cancel(); await look.value
        #expect(await w.until { !phone.isPaired })
        #expect(w.app.phoneIsLost && w.app.needsSetup)
        w.app.settings.wakesFromPhone = false
        #expect(!w.app.needsSetup, "given up")
        w.app.settings.wakesFromPhone = true
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { phone.press(); return w.app.steps[.phone] == .done })       // one before the new keys doesn't count
        run.cancel(); await run.value
        #expect(!w.app.phoneIsLost && !w.app.needsSetup)
        await w.end()
    }

    /// A new Mac with the settings of the old one. An agent in the cloud gets new keys, and Wake Mac still has the old ones.
    @Test func anAgentInTheCloudDoesNotBringBackALostIPhone() async throws {
        let (w, phone, _) = World.own(), cloud = Cloud(phone)
        (w.cloud, w.outside) = (cloud, Outside())
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        try Data(#"{"settings":{"wakesFromPhone":true},"heardFromPhone":true,"madePhoneKeys":true,"setupWasFinished":true,"stepsThatWorked":["keepAwake","claude","phone"]}"#.utf8).write(to: w.folder.appending(path: "state.json"))
        await w.app.start()
        await w.app.run(.keepAwake); await w.app.run(.claude)
        #expect(w.app.phoneIsLost && w.app.needsSetup)
        w.app.addAgent(.grok)
        #expect(await w.until { if case .steps = w.app.agentAdding { true } else { false } })
        w.app.setUpPhoneAgain(newKey: false); w.app.closePhoneStep()        // looks at every step again
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!w.app.phoneIsPaired && w.app.phoneIsLost && w.app.needsSetup && w.app.steps[.phone] == .waiting)
        #expect(phone.isPaired && phone.unpaired == 0, "the agent needs them")
        // Setting up the iPhone afterwards works as usual.
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        phone.press(byHand: true)
        await run.value
        #expect(w.app.phoneIsPaired && !w.app.needsSetup && phone.newKeys == 0)
        await w.end()
    }

    /// The keys may be there although they can't be read for a moment.
    @Test(arguments: [false, true]) func anAgentInTheCloudKeepsAnIPhoneThatWorks(cannotRead: Bool) async {
        let (w, phone, _) = World.own(), cloud = Cloud(phone)
        (w.cloud, w.outside) = (cloud, Outside())
        await w.app.start()
        await w.app.run(.keepAwake); await w.app.run(.claude)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        phone.press(byHand: true)
        await run.value
        #expect(w.app.phoneIsPaired)
        if cannotRead { (phone.isPaired, phone.cannotRead) = (false, true) }
        w.app.addAgent(.grok)
        #expect(await w.until { if case .steps = w.app.agentAdding { true } else { false } })
        phone.cannotRead = false
        w.app.setUpPhoneAgain(newKey: false); w.app.closePhoneStep()        // looks at every step again
        #expect(await w.until { w.app.steps[.phone] == .done })
        #expect(phone.isPaired && w.app.phoneIsPaired && w.app.steps[.phone] == .done && !w.app.needsSetup)
        await w.end()
    }

    /// The user turned it off on the old Mac. Setup on the new one leaves it off, and the last page still offers it.
    @Test func setupLeavesASwitchedOffIPhoneAlone() async throws {
        let (w, phone, _) = World.own()
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        try Data(#"{"settings":{"wakesFromPhone":false},"heardFromPhone":true,"setupWasFinished":true,"stepsThatWorked":["keepAwake","claude","phone"]}"#.utf8).write(to: w.folder.appending(path: "state.json"))
        await w.app.start()
        await w.app.run(.keepAwake); await w.app.run(.claude)
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start()
        #expect(flow.page != .phone && !flow.pages.contains(.phone))
        if flow.page == .alwaysOn { flow.skip() }
        #expect(flow.page == .finish && flow.phone == .notYet && !w.app.settings.wakesFromPhone && !phone.isPaired)
        // They look at it there and change their mind.
        flow.setUpPhone()
        #expect(flow.page == .phone)
        #expect(await w.until { w.needsYou(.phone) })
        flow.skip()
        #expect(flow.page == .finish && !w.app.settings.wakesFromPhone && !w.app.needsSetup)
        flow.setUpPhone()
        #expect(await w.until { w.needsYou(.phone) })
        #expect(await w.until { phone.press(byHand: true); return w.app.steps[.phone] == .done })
        flow.close()
        #expect(w.app.phoneIsPaired && w.app.settings.wakesFromPhone)
        await w.end()
    }

    @Test func theFirstSetupComesToTheIPhone() async {
        let (w, _, _) = World.own()
        await w.app.start()
        await w.app.run(.keepAwake); await w.app.run(.claude)
        let flow = SetupFlow(controller: w.app, pace: .init(look: .zero, done: .milliseconds(20)))
        flow.start()
        #expect(flow.page == .phone && flow.pages.contains(.phone))
        flow.close()
        await w.end()
    }

    /// Without one, or with one that another Mac took over, nothing asks.
    @Test func anIPhoneNobodySetUpIsNotLost() async {
        let w = World(), phone = Phone()
        w.phone = phone
        await w.app.start()
        await w.app.run(.keepAwake); await w.app.run(.claude)
        #expect(w.app.steps[.phone] == .waiting && !w.app.phoneIsLost && !w.app.needsSetup)
        await w.end()
    }

    @Test func aFailedHookSaysWhy() async {
        let w = World()
        w.hooks.fails = true
        await w.app.run(.claude)
        #expect(w.app.steps[.claude] == .failed("Pretend failure."))
    }

    @Test func removingLeavesNothingAndSaysSo() async {
        let w = World(thisMac: "here")      // then there is something to note about opening at login too
        await w.app.start()
        await w.app.run(.keepAwake)
        await w.app.run(.claude)
        w.app.finishSetup()
        #expect(w.login.state == .on)
        w.app.settings.batteryFloor = 30
        #expect(FileManager.default.fileExists(atPath: w.folder.path))
        await w.app.remove()
        #expect(w.app.removal == .done("Your Mac goes to sleep as usual again.") && w.hooks.onMain.isEmpty)
        #expect(w.app.opensSettings, "opening Yawn again shows that it is removed, not setup")
        #expect(w.trashed == 1 && w.quits == 0, "in the Trash before the user reads it, whatever happens to the window")
        #expect(await w.blocker.removed)
        #expect(w.login.state == .off)
        #expect(await w.blocker.held == false)
        #expect(w.hooks.states[.claude] == .notInstalled && w.forgot)
        w.app.settings.enabled = false      // the menu still works for a moment
        w.app.opensAtLogin = true
        await w.app.run(.claude)
        #expect(w.login.state == .off && w.hooks.states[.claude] == .notInstalled)
        await w.app.stop()      // logging out, which must not bring files back
        #expect(w.trashed == 1 && !FileManager.default.fileExists(atPath: w.folder.path))
    }

    /// Its window is still open, and closes once Yawn is removed. That counts as finished, but there is nothing to save any more.
    @Test func removingInTheMiddleOfSetupLeavesNothing() async {
        let w = World()
        await w.app.start()
        await w.app.run(.keepAwake)
        await w.app.remove()
        w.app.finishSetup()
        #expect(!FileManager.default.fileExists(atPath: w.folder.path))
        await w.end()
    }

    @Test func cancellingRemovalChangesNothing() async {
        let w = World()
        await w.app.start()
        await w.app.run(.keepAwake)
        await w.app.run(.claude)
        await w.blocker.fail(remove: BlockerError.cancelled)
        await w.app.remove()
        #expect(w.app.removal == .no)
        w.app.settings.batteryFloor = 30
        #expect(w.app.settings.batteryFloor == 30)
        #expect(w.hooks.states[.claude] == .installed && !w.forgot && w.trashed == 0 && w.quits == 0)
        #expect(await w.until { await w.blocker.held })
        await w.end()
    }

    @Test func removingSaysWhatIsLeft() async {
        let w = World()
        await w.app.run(.claude)
        await w.blocker.fail(remove: Failure())
        w.hooks.fails = true
        w.off = true
        await w.app.remove()
        guard case .left(let left) = w.app.removal else { Issue.record("nothing left?"); return }
        #expect(left.first?.contains("disablesleep 0") == true)
        // Nothing here tells the user to try again: by now Yawn is all but gone.
        #expect(left.contains("Yawn's helper is still on this Mac. It does nothing without Yawn.") && !left.contains("Pretend failure."))
        #expect(!left.contains { $0.localizedCaseInsensitiveContains("again") } && left.contains { $0.contains("Claude Code") })
        #expect(w.trashed == 1 && w.quits == 0, "the user reads it first")
        w.app.quit()
        #expect(w.trashed == 1 && w.quits == 1, "another Yawn may be in its place by now")
        await w.end()
    }

    /// Setup opened Wake Mac in Shortcuts, and the user closed that instead of adding it. Then there is none to delete.
    @Test(arguments: [false, true]) func removingNamesWakeMacOnlyIfThereMayBeOne(isAdded: Bool) async {
        let (w, _, own) = World.own()
        await w.app.start()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { own.opened == 1 && w.needsYou(.phone) })
        if isAdded { own.isAdded = true; #expect(await w.until { w.app.phoneShortcut == .added }) }
        run.cancel(); await run.value
        await w.app.remove()
        #expect(w.app.removal == .done(isAdded ? "Now delete the Wake Mac shortcut on your iPhone." : "Your Mac goes to sleep as usual again."))
        await w.end()
    }

    /// Yawn let go, but macOS didn't say whether the Mac sleeps again.
    @Test func removingOnlySaysWhatIsCertain() async {
        let w = World()
        w.off = nil
        await w.app.remove()
        #expect(w.app.removal == .done("The app is in the Trash."))
        await w.end()
    }

    /// One thing that didn't work, and the last page has all of it.
    @Test func theShortcutComesAfterWhatWentWrong() async {
        let w = World(), phone = Phone()
        (phone.isPaired, phone.wasOurs) = (true, true)
        w.phone = phone
        (w.off, w.trashFails) = (true, true)
        await w.app.remove()
        guard case .left(let left) = w.app.removal else { Issue.record("nothing left?"); return }
        #expect(left.count == 3 && left[0].contains("disablesleep 0"))
        #expect(left.suffix(2) == ["Delete the Wake Mac shortcut on your iPhone.", "Click Done, then drag Yawn to the Trash."])
        await w.end()
    }

    @Test func quittingKeepsYawn() {
        let w = World()
        w.app.quit()
        #expect(w.trashed == 0 && w.quits == 1)
    }

    /// The iPhone may wake another Mac by now, with the same shortcut.
    @Test(arguments: [true, false, nil] as [Bool?]) func theShortcutIsOnlyDeletedIfNoOtherMacNeedsIt(wasOurs: Bool?) async {
        let w = World(), phone = Phone()
        phone.isPaired = true
        phone.wasOurs = wasOurs
        w.phone = phone
        await w.app.remove()
        switch wasOurs {
        case true?: #expect(w.app.removal == .done("Now delete the Wake Mac shortcut on your iPhone."))
        case false?: #expect(w.app.removal == .done("Your Mac goes to sleep as usual again."), "nothing is left to do")
        case nil: #expect(w.app.removal == .done("If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut."))
        }
        #expect(w.trashed == 1 && w.quits == 0)
        await w.end()
    }

    /// Even if taking Yawn out of the agents' settings and out of iCloud Drive both fail.
    @Test func theIPhonesKeysNeverStayBehind() async throws {
        let w = World(), phone = Phone()
        phone.isPaired = true; phone.unpairFails = true
        w.phone = phone
        w.hooks.fails = true
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        for name in ["iphone.json", "iphone-next.json", "messages.json", "server.txt", "events", "claude-settings.backup"] { try Data().write(to: w.folder.appending(path: name)) }
        await w.app.remove()
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.folder.path) == ["claude-settings.backup"])
        guard case .left(let left) = w.app.removal else { Issue.record("nothing left?"); return }
        #expect(left.filter { $0.contains("Wake Mac shortcut") }.count == 1)
        #expect(left.last == "If your iPhone doesn’t wake another Mac, delete its Wake Mac shortcut, and “yawn-pairing.json” from Shortcuts in iCloud Drive.")
        await w.end()
    }

    @Test func ifMacOSKeepsYawnTheUserHearsItOnce() async {
        let w = World()
        w.trashFails = true
        await w.app.remove()
        #expect(w.app.removal == .left(["Click Done, then drag Yawn to the Trash."]) && w.quits == 0)
        w.trashFails = false
        w.app.quit()
        #expect(w.quits == 1 && w.trashed == 0, "the user was asked to do it")
        await w.end()
    }

    /// The settings window can be closed and opened again meanwhile, and so can the menu.
    @Test func removingRunsOnceAndNothingCutsItShort() async {
        let w = World()
        await w.app.start()
        await w.app.run(.claude)
        await w.blocker.askFirst()
        w.hooks.fails = true
        let first = Task { await w.app.remove() }
        #expect(await w.until { await w.blocker.uninstalls == 1 } && w.app.removal == .running)
        let second = Task { await w.app.remove() }
        w.app.quit()
        #expect(w.quits == 0 && w.trashed == 0)
        var stopped = false
        let stop = Task { await w.app.stop(); stopped = true }      // macOS or the installer wants Yawn to quit
        for _ in 0..<50 where !stopped { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(!stopped)
        #expect(await w.blocker.answer())
        await first.value; await second.value; await stop.value
        #expect(await w.blocker.uninstalls == 1)
        guard case .left = w.app.removal else { Issue.record("what is left must stay readable"); return }
        await w.app.remove()
        #expect(await w.blocker.uninstalls == 1)
        await w.end()
    }

    /// Bringing the agents' settings up to date may take long. Until then nothing waits, complains or changes them.
    @Test(.holdsAThread, arguments: [false, true]) func aSlowUpdateOfTheAgentsHoldsNothingUp(removes: Bool) async {
        let w = World(), slow = DispatchSemaphore(value: 0)
        w.hooks.slow = slow
        w.hooks.states[.claude] = .installed
        await w.blocker.set(.ready)
        await w.app.start()
        #expect(await w.until { await w.blocker.held })
        let change = Task { if removes { await w.app.remove() } else { await w.app.run(.claude) } }
        for _ in 0..<50 where w.hooks.order.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(w.hooks.order.isEmpty)
        slow.signal()
        await change.value
        #expect(w.hooks.order == ["refresh"] + (removes ? AgentKind.allCases.map { _ in "uninstall" } : ["install"]) && w.hooks.onMain.isEmpty)
        await w.end()
    }

    @Test func onlyYawnInAnApplicationsFolderMayGoToTheTrash() {
        let home = URL(filePath: "/Users/someone"), id = Launch.bundleID
        func allowed(_ path: String, _ id: String?) -> Bool { Trash.isAllowed(URL(filePath: path), id: id, home: home) }
        #expect(allowed("/Applications/Yawn.app", id) && allowed("/Users/someone/Applications/Yawn.app", id))
        #expect(!allowed("/Applications/Yawn.app", nil) && !allowed("/Applications/Yawn.app", "com.example.other"))
        for path in ["/Applications", "/Applications/Yawn", "/Applications/Other/Yawn.app", "/Users/someone/Downloads/Yawn.app",
                     "/private/var/folders/x/AppTranslocation/y/d/Yawn.app", "/Users/other/Applications/Yawn.app"] {
            #expect(!allowed(path, id), "\(path)")
        }
        #expect(throws: Trash.NotAllowed.self) { try Trash.move(Bundle.main.bundleURL) }
    }

    /// Another app may have taken the place since Yawn was opened, and `Bundle` would still give the old answer.
    @Test func whatIsThereNowDecidesAboutTheTrash() throws {
        let app = FileManager.default.temporaryDirectory.appending(path: "yawn-trash-test-\(UUID()).app"), info = app.appending(path: "Contents/Info.plist")
        defer { try? FileManager.default.removeItem(at: app) }
        #expect(Trash.id(of: app) == nil)
        try FileManager.default.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
        for id in [Launch.bundleID, "com.example.other"] {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0).write(to: info)
            _ = Bundle(url: app)?.bundleIdentifier
            #expect(Trash.id(of: app) == id)
        }
    }

    @Test func demoRunsOnFakesOnly() async {
        var pieces = Pieces.demo()
        pieces.quit = {}        // that would end the tests
        #expect(pieces.folder.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        #expect(pieces.blocker is DemoBlocker && pieces.hooks is DemoHooks && pieces.phone?.link is DemoPhone && pieces.login is DemoLoginItem)
        #expect(pieces.agents is DemoStory && pieces.sensors is DemoStory)
        let app = Controller(pieces)
        await app.start()
        #expect(app.steps[.phone] == .waiting)
        await app.run(.claude)
        #expect(app.steps[.claude] == .done)
        _ = await app.remove()
        #expect(!FileManager.default.fileExists(atPath: pieces.folder.path))
    }

    /// The pretend version that opens the last page of setup.
    @Test(arguments: [false, true]) func demoOfTheLastPageIsSetUp(iPhone: Bool) async {
        let pieces = Pieces.demo(lastPage: true, iPhone: iPhone), app = Controller(pieces)
        #expect(pieces.folder.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        await app.start()
        #expect(app.steps[.keepAwake] == .done && app.steps[.claude] == .done && app.steps[.codex] == .done)
        for _ in 0..<500 where iPhone && app.steps[.phone] != .done { app.cameToFront(); try? await Task.sleep(for: .milliseconds(10)) }
        #expect(app.steps[.phone] == (iPhone ? .done : .waiting))
        await app.stop()
        try? FileManager.default.removeItem(at: pieces.folder)
    }
}

@Test func onlyOneCopyRuns() throws {
    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-lock-\(UUID())")
    defer { try? files.removeItem(at: folder) }
    var first: InstanceLock? = try InstanceLock(folder: folder)
    #expect(throws: InstanceLock.Problem.alreadyRunning) { try InstanceLock(folder: folder) }
    withExtendedLifetime(first) {}
    first = nil
    var next = try? InstanceLock(folder: folder)
    // Another test may start a program right now, and until that begins, it has the lock too.
    for _ in 0..<200 where next == nil { usleep(5000); next = try? InstanceLock(folder: folder) }
    #expect(next != nil)
}

@Test func aFolderThatCannotBeUsedIsNotAnotherYawn() throws {
    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-lock-\(UUID())")
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path); try? files.removeItem(at: folder) }
    try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
    #expect(throws: InstanceLock.Problem.noLock) { try InstanceLock(folder: folder) }
}

/// Reads the code, so a new text can't bring the word back. Only the page in ChatGPT's settings that has this name may be named.
@Test func nobodyHasToKnowWhatAHookIs() throws {
    let sources = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardizedFileURL
    var texts = 0
    for folder in ["Yawn", "YawnUI"] {
        for file in try FileManager.default.contentsOfDirectory(at: sources.appending(path: folder), includingPropertiesForKeys: nil) {
            for line in try String(contentsOf: file, encoding: .utf8).replacing("choose Hooks, then Yawn", with: "").split(separator: "\n") where !line.contains(/^\s*\/\//) {
                for text in line.matches(of: /"[^"]*"/) {
                    texts += 1
                    #expect(!text.output.contains(/\b[Hh]ooks?\b/), "\(file.lastPathComponent): \(text.output)")
                }
            }
        }
    }
    #expect(texts > 100)
}

/// Both keep the main thread busy in their own way, so never at the same time.
@Suite(.serialized) struct QuittingTests {
    /// Like `NSApp.terminate`, the work waits inside the call for a task on the main actor.
    @Test func theStopSignalLeavesTheMainActorFree() async throws {
        nonisolated(unsafe) var finished: Bool?
        let source = await onTerminateSignal {
            var done = false
            Task { @MainActor in done = true }
            let limit = Date(timeIntervalSinceNow: 2)
            while !done, Date() < limit { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
            finished = done
        }
        kill(getpid(), SIGTERM)
        for _ in 0..<600 where finished == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(finished == true)
        source.cancel()
        signal(SIGTERM, SIG_DFL)
    }

    /// The usual way, with a second Yawn, here a pretend one. It ends with the first one, and macOS's window with it.
    @Test func yawnCanQuitWhileMacOSAsks() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try await Task { @MainActor in
                let file = FileManager.default.temporaryDirectory.appending(path: "yawn-quit-\(UUID())")
                try Data("#!/bin/sh\necho asking; read -r line\n".utf8).write(to: file)
                chmod(file.path, 0o755)
                let delegate = AppDelegate()
                let asks = Task { try await PasswordWindow(child: PasswordChild { file }).run(.init(job: .remove, script: "exit 1", explaining: nil)) }
                while !PasswordWindow.isOpen { await Task.yield() }
                try await Task.sleep(for: .milliseconds(300))
                #expect(HelperSleepBlocker.isAskingForPassword && delegate.applicationShouldTerminate(.shared) == .terminateNow)
                _ = asks
                try FileManager.default.removeItem(at: file)
            }.value
            exit(7)
        }
    }

    /// Without the second Yawn, quitting then would freeze Yawn for good. AppleScript lets other things run on the main thread
    /// while it waits, and that is how the wish to quit gets in. This script asks for no password.
    ///
    /// In a process of its own, because AppleScript can stop the main thread's run loop seconds later. That would end all
    /// tests in the middle, and it would look as if they had passed. 7 is only reached at the end.
    @Test func nothingQuitsYawnWhileItStandsStill() async {
        await #expect(processExitsWith: .exitCode(7)) {
            try await Task { @MainActor in
                let delegate = AppDelegate()
                nonisolated(unsafe) var answers: [NSApplication.TerminateReply] = []
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) {
                    outsideMainQueue { #expect(PasswordWindow.standsStill); answers.append(delegate.applicationShouldTerminate(.shared)) }
                }
                let window = PasswordWindow(child: PasswordChild { nil })
                try await window.run(.init(job: .install, script: "sleep 1.5", explaining: nil))
                #expect(answers == [.terminateCancel])
                #expect(delegate.applicationShouldTerminate(.shared) == .terminateNow)
                await #expect(throws: HelperError.failed(1)) { try await window.run(.init(job: .install, script: "exit 1", explaining: nil)) }
                #expect(!PasswordWindow.isOpen && !PasswordWindow.standsStill)
            }.value
            exit(7)
        }
    }
}

/// Its lid is closed, and an agent works.
private struct Closed: AgentMonitoring, MacSensing {
    func sessions() -> AsyncStream<[AgentSession]> { Still().sessions() }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState(lidClosedSince: Date(timeIntervalSinceNow: -60))) } }
    func lidIsClosed() async -> Bool { true }
}

/// Ends the process if it is asked for sleep. Quitting ends it with 0.
private actor SleepIsAsked: RemovableBlocking {
    private(set) var held = false
    func status() -> BlockerStatus { .ready }
    func prepare() {}
    func setBlocked(_ blocked: Bool) { held = blocked }
    func sleepNow() { exit(9) }
    func uninstall() {}
    nonisolated var asksBeforeUninstall: Bool { false }
}

@MainActor private enum Kept { static var delegate: AppDelegate? }

private func quitClosed(byInstaller: Bool) async throws -> Never {
    let blocker = SleepIsAsked(), folder = FileManager.default.temporaryDirectory.appending(path: "yawn-app-test-\(UUID())")
    await MainActor.run {
        let delegate = AppDelegate()
        delegate.controller = Controller(Pieces(agents: Closed(), hooks: Hooks(), installedAgents: { [.claude: .app] }, sensors: Closed(),
                                                blocker: blocker, login: Login(), folder: folder, sleepIsOff: { false }, open: { _ in },
                                                forgetPreferences: {}, trashYawn: {}, quit: {}))
        delegate.started = true
        NSApplication.shared.delegate = delegate
        Kept.delegate = delegate
    }
    await Kept.delegate?.controller.start()
    while await !blocker.held { try await Task.sleep(for: .milliseconds(5)) }
    outsideMainQueue { if byInstaller { Kept.delegate?.quitForInstaller() } else { NSApp.terminate(nil) } }
    try await Task.sleep(for: .seconds(10))
    exit(3)
}

/// Somebody away from home asks Claude Code to update Yawn, and it runs the installer. The Mac must not sleep in the middle.
/// Quitting from the menu still lets a closed Mac sleep.
@Test(arguments: [true, false]) func aClosedMacStaysAwakeWhileYawnIsReplaced(byInstaller: Bool) async {
    await #expect(processExitsWith: .exitCode(byInstaller ? 0 : 9)) { [byInstaller] in try await quitClosed(byInstaller: byInstaller) }
}

@Test func aDifferentOrNewerAppIsNoticed() throws {
    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-move-\(UUID())")
    defer { try? files.removeItem(at: folder) }
    func app(_ name: String, _ id: String?, _ version: String, build: String = "1") throws -> URL {
        let app = folder.appending(path: name)
        try files.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleVersion": build].compactMapValues { $0 }
        if id != nil { try PropertyListEncoder().encode(info).write(to: app.appending(path: "Contents/Info.plist")) }
        return app
    }
    let download = try app("Download.app", Launch.bundleID, "1.9")
    func check(_ target: URL) -> MoveToApplications.Existing { MoveToApplications.existing(at: target, comparedTo: download) }
    #expect(check(folder.appending(path: "none.app")) == .nothing)
    #expect(try check(app("old.app", Launch.bundleID, "1.8.3")) == .sameOrOlder)
    #expect(try check(app("same.app", Launch.bundleID, "1.9")) == .sameOrOlder)
    #expect(try check(app("newer.app", Launch.bundleID, "1.10")) == .newer("1.10"))
    #expect(try check(app("build.app", Launch.bundleID, "1.9", build: "2")) == .newer("1.9"))

    let link = folder.appending(path: "link.app")
    try files.createSymbolicLink(at: link, withDestinationURL: download)
    for other in [try app("other.app", "com.example.yawn", "1.0"), try app("unknown.app", nil, "1.0"), link] {
        #expect(check(other) == .differentApp)
        #expect(throws: MoveToApplications.DifferentApp.self) { try MoveToApplications.copy(from: download, to: other) }
    }
    #expect(!files.fileExists(atPath: folder.appending(path: "other.app/Contents/file").path))
    #expect(try files.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".") }, "nothing half done stays behind")
    #expect(MoveToApplications.explanation.contains("won't ask you again"))
}

/// Two files may have the same version, such as one for a test and the real one. Opening the old download again looks like an update.
@Test func openingTheSameDownloadAgainSaysThatItIsThereAlready() throws {
    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-same-\(UUID())")
    defer { try? files.removeItem(at: folder) }
    func app(_ name: String, _ program: String) throws -> URL {
        let app = folder.appending(path: name)
        try files.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["CFBundleIdentifier": Launch.bundleID, "CFBundleShortVersionString": "1.9"])
            .write(to: app.appending(path: "Contents/Info.plist"))
        try Data(program.utf8).write(to: app.appending(path: "Contents/MacOS/Yawn"))
        return app
    }
    let first = try app("Downloads/Yawn.app", "first"), second = try app("Downloads/Yawn 2.app", "second"), home = folder.appending(path: "Yawn.app")
    #expect(MoveToApplications.existing(at: home, comparedTo: first) == .nothing)
    try MoveToApplications.copy(from: first, to: home)
    #expect(MoveToApplications.existing(at: home, comparedTo: first) == .same("1.9"))
    #expect(MoveToApplications.existing(at: home, comparedTo: second) == .sameOrOlder)
    #expect(MoveToApplications.text(.same("1.9")).hasPrefix("Applications already has Yawn 1.9.\n\nIt can only"))
    #expect(MoveToApplications.text(.newer("1.10")).hasPrefix("Applications already has Yawn 1.10. This copy is older.\n\nIt can only"))
    #expect(MoveToApplications.text(.sameOrOlder) == MoveToApplications.explanation)
    for app in [first, second] {      // the same one again changes nothing, the other one comes
        try MoveToApplications.copy(from: app, to: home)
        #expect(MoveToApplications.existing(at: home, comparedTo: app) == .same("1.9"))
    }
}

/// Another user of this Mac may update Yawn while this one runs.
@Test func anotherYawnInTheSamePlaceIsNoticed() throws {
    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-place-\(UUID())"), home = folder.appending(path: "Yawn.app")
    defer { try? files.removeItem(at: folder) }
    func put(_ id: String = Launch.bundleID) throws {
        let new = folder.appending(path: "new.app")
        try files.createDirectory(at: new.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["CFBundleIdentifier": id]).write(to: new.appending(path: "Contents/Info.plist"))
        try Data("program".utf8).write(to: new.appending(path: "Contents/MacOS/Yawn"))
        if files.fileExists(atPath: home.path) { try files.moveItem(at: home, to: folder.appending(path: "old \(UUID()).app")) }
        try files.moveItem(at: new, to: home)
    }
    try put()
    let place = OwnPlace(home) { _ in true }, careful = OwnPlace(home)
    #expect(!place.hasAnotherYawn)
    try put()
    #expect(place.hasAnotherYawn, "the same version counts too")
    #expect(!careful.hasAnotherYawn, "this one isn't signed, so it may be half a copy")
    #expect(!OwnPlace(home) { _ in true }.hasAnotherYawn, "the new one belongs there")
    try put("com.example.yawn")
    #expect(!place.hasAnotherYawn)
    try files.removeItem(at: home)
    #expect(!place.hasAnotherYawn)
}

@Test func movingItselfCopiesReplacesAndLeavesTheDownload() throws {
    #expect(MoveToApplications.isNeeded(bundlePath: "/Users/me/Applications/Yawn.app"))
    #expect(MoveToApplications.isNeeded(bundlePath: "/private/var/folders/x/AppTranslocation/y/d/Yawn.app"))
    #expect(!MoveToApplications.isNeeded(bundlePath: "/Applications/Yawn.app"))

    let files = FileManager.default, folder = files.temporaryDirectory.appending(path: "yawn-move-\(UUID())")
    defer { try? files.removeItem(at: folder) }
    let download = folder.appending(path: "Downloads/Yawn.app"), target = folder.appending(path: "Applications/Yawn.app")
    for (app, text) in [(download, "new"), (target, "old")] {
        try files.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: app.appending(path: "Contents/file"))
        try PropertyListEncoder().encode(["CFBundleIdentifier": Launch.bundleID]).write(to: app.appending(path: "Contents/Info.plist"))
    }
    let mark = "com.apple.quarantine", inside = download.appending(path: "Contents/file").path
    for path in [download.path, inside] { #expect(setxattr(path, mark, "0081;0;x;", 9, 0, 0) == 0) }

    for _ in 0..<2 {    // once over an old copy, once into an empty place
        try MoveToApplications.copy(from: download, to: target)
        #expect(try String(contentsOf: target.appending(path: "Contents/file"), encoding: .utf8) == "new")
        #expect(getxattr(target.path, mark, nil, 0, 0, 0) < 0)
        #expect(getxattr(target.appending(path: "Contents/file").path, mark, nil, 0, 0, 0) < 0)
        #expect(getxattr(inside, mark, nil, 0, 0, 0) == 9, "the download is left alone")
        #expect(try files.contentsOfDirectory(atPath: target.deletingLastPathComponent().path) == ["Yawn.app"])
        try files.removeItem(at: target)
    }
}

// MARK: - Agents in the cloud

/// The agents' side of the connection. Nothing goes online.
private final class Cloud: WakeAgentLinking, @unchecked Sendable {
    private struct State { var agents: [WakeAgent] = [], news: [AsyncStream<[WakeAgent]>.Continuation] = [], wait: CheckedContinuation<Void, any Error>? }
    private let state = OSAllocatedUnfairLock(uncheckedState: State()), phone: Phone
    var problem: AgentProblem?, address = "https://wake.example.com/mcp", prepared = 0, forgotten = 0, mayWake: [Bool] = [], removeFails = false, added: [AgentRequest] = []
    /// What the browser got.
    var opened: [Bool] = []
    init(_ phone: Phone, _ agents: [WakeAgent] = []) { self.phone = phone; state.withLock { $0.agents = agents } }

    func agents() -> AsyncStream<[WakeAgent]> { AsyncStream { new in state.withLockUnchecked { new.yield($0.agents); $0.news.append(new) } } }
    private func change(_ change: (inout [WakeAgent]) -> Void) { state.withLockUnchecked { change(&$0.agents); for new in $0.news { new.yield($0.agents) } } }
    func prepareForAgents() async throws -> String {
        prepared += 1
        if let problem { throw problem }
        phone.isPaired = true
        return address
    }
    var isAdding: Bool { state.withLockUnchecked { $0.wait != nil } }
    func add(_ request: AgentRequest, open: @escaping @Sendable (URL) async -> Bool) async throws {
        added.append(request)
        opened.append(await open(URL(string: request.returnAddress + "?code=yawn1c.x")!))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { go in
                state.withLockUnchecked { $0.wait = go }
                if Task.isCancelled { finish(CancellationError()) }
            }
        } onCancel: { finish(CancellationError()) }
        change { $0.append(WakeAgent(id: "new", platform: request.platform, added: Date())) }
    }
    /// The new agent wakes the Mac.
    func wake(_ place: Int? = nil) { change { $0[place ?? $0.count - 1].wakes = [Date()] } }
    func finish(_ error: (any Error)? = nil) {
        let wait = state.withLockUnchecked { state in defer { state.wait = nil }; return state.wait }
        if let error { wait?.resume(throwing: error) } else { wait?.resume() }
    }
    func remove(_ id: WakeAgent.ID) async throws {
        change { $0.removeAll { $0.id == id } }
        if removeFails { throw AgentProblem.notSaved }
    }
    func forgetKeysWithoutAgents() async throws -> Bool { forgotten += 1; phone.isPaired = false; return true }
    func setPhoneMayWake(_ mayWake: Bool) { self.mayWake.append(mayWake) }
}

/// Another program is never started, and the clipboard stays as it is.
@MainActor private final class Outside {
    var pages: [URL] = [], senders: [pid_t?] = [], copied: [String] = [], works = true
    var heard: (Clipboard.News) -> String? = { _ in nil }
}

@MainActor struct WakeAgentAppTests {
    private let claude = WakeAgent(id: "old", platform: .claude, added: Date())
    private static let server = URL(string: "https://wake.example.com")!

    private func world(_ agents: [WakeAgent] = [], offered: [WakePlatform] = WakePlatform.allCases, folder: URL? = nil, clock: (any TimeKeeping)? = nil) async -> (World, Phone, Own, Cloud, Outside) {
        let (w, phone, own) = World.own(folder), cloud = Cloud(phone, agents), outside = Outside()
        phone.isPaired = !agents.isEmpty
        (w.cloud, w.offered, w.outside) = (cloud, offered, outside)
        if let clock { w.clock = clock }
        await w.app.start()
        #expect(await w.until { w.app.wakeAgents == agents })
        return (w, phone, own, cloud, outside)
    }

    private func link(_ platform: WakePlatform = .claude, server: URL = server, state: String = "s") -> URL {
        let values = [("v", "1"), ("server", server.absoluteString), ("return", platform.returnAddresses[0]), ("client", "c"),
                      ("challenge", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"), ("state", state)]
        return URL(string: "sh.starlit.yawn://agent?" + values.map { "\($0)=\(AgentRequest.encoded($1))" }.joined(separator: "&"))!
    }

    private func steps(_ w: World, _ platform: WakePlatform = .claude) async {
        w.app.addAgent(platform)
        #expect(await w.until { if case .steps(platform, _) = w.app.agentAdding { true } else { false } })
    }

    // MARK: Off

    /// While no agent is offered, there is nothing to see, no key, and no link does anything.
    @Test func withoutAnyAgentNothingIsDifferent() async {
        let (w, phone, _, cloud, outside) = await world(offered: [])
        for platform in WakePlatform.allCases {
            w.app.addAgent(platform)
            #expect(!w.app.opened(link(platform), from: 5))
        }
        #expect(w.app.agentAdding == .closed && w.app.offeredAgents.isEmpty && w.app.agentTrouble == nil && cloud.prepared == 0 && !phone.isPaired)
        #expect(outside.pages.isEmpty && outside.copied.isEmpty)
        w.app.settings.batteryFloor = 30        // so that it is saved
        await w.app.stop()
        let saved = (try? String(contentsOf: w.folder.appending(path: "state.json"), encoding: .utf8)) ?? ""
        #expect(saved.contains("30") && !saved.localizedCaseInsensitiveContains("agents\""), "\(saved)")
        await w.end()
    }

    // MARK: Adding

    /// One click, and everything that can be brought along is there.
    @Test func oneClickOpensThePageWithEverythingFilledIn() async {
        let address = "https://wake.example.com/mcp"
        for platform in WakePlatform.allCases {
            let (w, _, _, _, outside) = await world()
            #expect(outside.copied.isEmpty)
            await steps(w, platform)
            #expect(await w.until { outside.pages.count == 1 } && !w.app.agentWasOpened, "nobody can have Wake Mac there yet")
            #expect(outside.pages == [platform.place(for: address)] && outside.copied == [platform == .chatgpt ? "Wake Mac" : platform.pasted(for: address)].compactMap { $0 })
            w.app.openAgentPage()
            #expect(await w.until { outside.pages.count == 2 } && w.app.agentWasOpened)
            w.app.closeAddAgent()
            w.app.openAgentPage()
            #expect(w.app.agentAdding == .closed && outside.copied.count == (platform == .claude ? 0 : 2))
            await w.end()
        }
    }

    /// ChatGPT's form gets its two texts one after the other, and the address is the one of this sign-in.
    @Test func dotsGetsBothTextsInTurn() async {
        let clock = PatientClock(step: 0.001), (w, _, _, _, outside) = await world(clock: clock)
        await steps(w, .chatgpt)
        guard case .steps(_, let address) = w.app.agentAdding else { return }
        #expect(await w.until { outside.pages.count == 1 } && outside.copied == ["Wake Mac"] && w.app.dotsGuide.copied == .name)
        clock.nap(5)
        #expect(outside.heard(.taken) == address && w.app.dotsGuide.filled == [.name] && w.app.dotsGuide.page == 0)
        #expect(outside.heard(.taken) == nil && w.app.dotsGuide.page == 1)
        // The form is empty again, so everything begins again.
        w.app.openAgentPage()
        #expect(w.app.dotsGuide.page == 0 && w.app.dotsGuide.filled.isEmpty && outside.copied == ["Wake Mac", "Wake Mac"])
        #expect(outside.heard(.replaced) == nil && w.app.dotsGuide.isByHand)
        w.app.copyForDots(.address)
        #expect(outside.copied.last == address && w.app.dotsGuide.copied == .address)
        // Afterwards nothing is copied any more.
        w.app.closeAddAgent()
        w.app.copyForDots(.name)
        #expect(outside.heard(.taken) == nil && outside.copied.count == 3)
        await w.end()
    }

    /// Without its app there is a page that has it. The message is copied already.
    @Test func grokBotThatIsNotThereLeadsToItsPage() async {
        let (w, _, _, _, outside) = await world()
        outside.works = false
        await steps(w, .grok)
        #expect(await w.until { outside.pages.count == 2 })
        #expect(outside.pages.map(\.scheme) == ["grokbot", "https"])
        await w.end()
    }

    @Test func aWholeSignIn() async {
        let (w, phone, _, cloud, outside) = await world()
        #expect(!w.app.opened(link(), from: 5), "nobody asked for this")
        await steps(w)
        #expect(phone.isConnected)
        #expect(!w.app.opened(link(.chatgpt), from: 5) && !w.app.opened(URL(string: "sh.starlit.yawn://sleep")!, from: 5))
        #expect(w.app.opened(link(), from: 5))
        guard case .asking(let request) = w.app.agentAdding else { Issue.record("\(w.app.agentAdding)"); return }
        #expect(request.platform == .claude)
        w.app.answerAgent(allow: true)
        #expect(w.app.agentAdding == .asking(request), "a click in the first second was meant for the web page")
        try? await Task.sleep(for: .milliseconds(1050))
        #expect(!w.app.opened(link(state: "t"), from: 6), "one question at a time")
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        #expect(w.app.agentAdding == .finishing(.claude) && w.app.wakeAgents.isEmpty)
        #expect(cloud.opened == [true] && outside.senders.last == 5, "in the browser that the click came from")
        cloud.finish()
        #expect(await w.until { w.app.agentAdding == .added(.claude) && w.app.wakeAgents.map(\.platform) == [.claude] })
        // Then the first message: copied and its place opened with one click, and Yawn sees the wake by itself.
        #expect(outside.copied.isEmpty)
        w.app.tryAgent()
        #expect(w.app.agentAdding == .trying(.claude) && outside.copied == [WakePlatform.trial])
        #expect(await w.until { outside.pages.last == WakePlatform.claude.chat })
        cloud.wake()
        #expect(await w.until { w.app.agentAdding == .worked(.claude) })
        w.app.tryAgent()
        #expect(outside.copied.count == 1, "it is over")
        w.app.closeAddAgent()
        #expect(phone.isPaired && cloud.forgotten == 0)
        await w.end()
    }

    /// In setup, after the iPhone was skipped: the keys that its page made must not take the agent's with them.
    @Test func connectingInSetupWithoutAnIPhone() async throws {
        let (w, phone, _, cloud, _) = await world()
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        run.cancel(); await run.value
        let flow = SetupFlow(controller: w.app, page: .alwaysOn)
        flow.start(at: .alwaysOn)
        flow.connect(.claude)
        #expect(await w.until { flow.sentTo == .cloud(.claude) })
        #expect(w.app.opened(link(), from: 5))
        try await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        cloud.finish()
        #expect(await w.until { flow.isConnected(.claude) && flow.stars.contains(.alwaysOn) })
        flow.skip()
        #expect(flow.page == .finish)
        try await Task.sleep(for: .milliseconds(1500))      // it looks 20 times whether Wake Mac was added
        #expect(phone.isPaired && cloud.forgotten == 0 && w.app.wakeAgents.count == 1 && !w.app.phoneIsPaired)
        flow.close()
        await w.end()
    }

    /// Somebody clicked in the browser, and its window covers the question. "Open Yawn" on that page brings it back.
    @Test func theSameLinkShowsTheQuestionAgain() async throws {
        let (w, _, _, cloud, outside) = await world()
        await steps(w)
        #expect(w.app.opened(link(), from: 5))
        let page = w.app.agentAdding
        try await Task.sleep(for: .milliseconds(1050))
        #expect(w.app.opened(link(), from: 6) && w.app.agentAdding == page)
        #expect(!w.app.opened(link(.chatgpt), from: 6) && !w.app.opened(URL(string: "sh.starlit.yawn://sleep")!, from: 6))
        w.app.answerAgent(allow: true)
        #expect(w.app.agentAdding == page, "a web page has just brought it to the front, so this click may have been meant for that page")
        try await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        #expect(outside.senders.last == 5, "it goes on where it began")
        #expect(!w.app.opened(link(), from: 5), "there is no question any more")
        await w.end()
    }

    /// Given up once, then two of them right after each other. Each first message only ends with a wake by its own agent.
    @Test func givenUpOnceAndThenTwoOfThem() async throws {
        let (w, phone, _, cloud, _) = await world()
        let flow = SetupFlow(controller: w.app, page: .alwaysOn)
        flow.start(at: .alwaysOn)
        for _ in 0..<2 {
            flow.connect(.claude)
            #expect(await w.until { flow.sentTo == .cloud(.claude) })
            w.app.closeAddAgent()
            #expect(await w.until { flow.sentTo == nil && !phone.isPaired })
        }
        for platform in [WakePlatform.claude, .chatgpt] {
            flow.connect(platform)
            #expect(await w.until { flow.sentTo == .cloud(platform) })
            #expect(w.app.opened(link(platform), from: 5))
            try await Task.sleep(for: .milliseconds(1050))
            w.app.answerAgent(allow: true)
            #expect(await w.until { cloud.isAdding })
            cloud.finish()
            #expect(await w.until { flow.isConnected(platform) && w.app.agentAdding == .added(platform) })
            w.app.tryAgent()
            #expect(await w.until { flow.sentTo == .chat(platform) })
            phone.press()       // the iPhone at this very moment
            if platform == .chatgpt { cloud.wake(0) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(w.app.agentAdding == .trying(platform))
            cloud.wake()
            #expect(await w.until { w.app.agentAdding == .worked(platform) && flow.sentTo == nil })
        }
        flow.skip()
        #expect(flow.page == .finish && w.app.agentAdding == .closed && w.app.wakeAgents.count == 2 && phone.isPaired)
        flow.close()
        await w.end()
    }

    /// Two ticks in setup. The first one isn't allowed, and the next one begins while Yawn still cleans up after that.
    @Test(arguments: [false, true]) func theSecondOneFollowsInSetup(allowsFirst: Bool) async throws {
        let (w, phone, _, cloud, _) = await world()
        let flow = SetupFlow(controller: w.app, page: .alwaysOn)
        flow.start(at: .alwaysOn)
        flow.choose(.chatgpt); flow.choose(.claude)
        #expect(w.app.agentAdding == .closed, "a tick opens nothing")
        flow.connect(try #require(flow.waiting.first))
        for platform in [WakePlatform.claude, .chatgpt] {
            #expect(await w.until { flow.sentTo == .cloud(platform) })
            #expect(w.app.opened(link(platform), from: 5))
            try await Task.sleep(for: .milliseconds(1050))
            let allows = platform == .chatgpt || allowsFirst
            w.app.answerAgent(allow: allows)
            if allows {
                #expect(await w.until { cloud.isAdding })
                cloud.finish()
                #expect(await w.until { flow.isConnected(platform) && w.app.agentAdding == .added(platform) })
            } else { #expect(await w.until { flow.stopped == platform }) }
            flow.goOnAdding()
        }
        #expect(flow.page == .finish && w.app.agentAdding == .closed && phone.isPaired)
        #expect(Set(w.app.wakeAgents.map(\.platform)) == (allowsFirst ? [.claude, .chatgpt] : [.chatgpt]))
        flow.close()
        await w.end()
    }

    @Test func noMeansNo() async {
        let (w, phone, _, cloud, outside) = await world()
        await steps(w)
        #expect(w.app.opened(link(), from: 5))
        w.app.answerAgent(allow: false)
        #expect(w.app.agentAdding == .closed && cloud.added.isEmpty)
        #expect(await w.until { outside.pages.last?.query()?.contains("error=access_denied") == true })
        #expect(await w.until { !phone.isPaired }, "the keys were only for this")
        #expect(!w.app.opened(link(), from: 5))
        await w.end()
    }

    /// After a wrong click on Don’t Allow or "Back", many go on where they are: with "Connect" in Claude. Yawn asks nothing then, but it
    /// comes to the front, where that agent can be connected.
    @Test(arguments: [true, false]) func connectingAgainInTheBrowserShowsYawn(refused: Bool) async {
        let (w, _, _, cloud, _) = await world()
        await steps(w)
        if refused {
            #expect(w.app.opened(link(), from: 5))
            w.app.answerAgent(allow: false)
        } else { w.app.closeAddAgent() }
        #expect(await w.until { w.app.agentAdding == .closed })
        #expect(w.app.opened(link(state: "again"), from: 5) && w.app.agentAdding == .closed && cloud.added.isEmpty)
        #expect(!w.app.opened(link(.chatgpt, state: "again"), from: 5) && !w.app.opened(URL(string: "sh.starlit.yawn://sleep")!, from: 5))
        await steps(w)
        #expect(w.app.agentWasOpened, "Claude may have Wake Mac now")
        #expect(w.app.opened(link(state: "again"), from: 5))
        guard case .asking = w.app.agentAdding else { Issue.record("\(w.app.agentAdding)"); return await w.end() }
        await w.end()
    }

    /// Somebody clicks "Connect" on an old Wake Mac in Claude. Yawn asks nothing, but it comes to the front and says what to do.
    @Test func anOldWakeMacShowsWhatToDo() async {
        let (w, _, _, cloud, _) = await world()
        let own = String(repeating: "0a", count: 16), old = String(repeating: "0b", count: 16)
        cloud.address += "/" + own
        await steps(w)
        let page = w.app.agentAdding
        #expect(!w.app.agentWasOpened)
        #expect(w.app.opened(URL(string: link().absoluteString + "&ticket=\(old)")!, from: 5) && w.app.agentAdding == page)
        #expect(w.app.agentWasOpened && cloud.added.isEmpty)
        #expect(w.app.opened(URL(string: link().absoluteString + "&ticket=\(own)")!, from: 5) && w.app.agentAdding != page)
        await w.end()
    }

    /// The question is behind the browser, so somebody clicks "Connect" there once more. That is a new sign-in.
    @Test func connectingTwiceAsksAboutTheNewOne() async throws {
        let (w, _, _, cloud, _) = await world()
        let own = String(repeating: "0a", count: 16), old = String(repeating: "0b", count: 16)
        func link(_ state: String, _ ticket: String) -> URL { URL(string: self.link(state: state).absoluteString + "&ticket=\(ticket)")! }
        cloud.address += "/" + own
        await steps(w)
        #expect(w.app.opened(link("1", own), from: 5))
        try await Task.sleep(for: .milliseconds(1050))
        #expect(!w.app.opened(link("x", old), from: 6) && w.app.opened(link("2", own), from: 5))
        w.app.answerAgent(allow: true)
        #expect(cloud.added.isEmpty, "a web page has just brought it to the front, so this click may have been meant for that page")
        try await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding } && cloud.added.map(\.state) == ["2"])
        #expect(!w.app.opened(link("3", own), from: 5), "there is no question any more")
        cloud.finish()
        await w.end()
    }

    @Test func aProblemLeavesNoKeys() async {
        let (w, phone, _, cloud, _) = await world()
        cloud.problem = .serverTooOld
        w.app.addAgent(.claude)
        #expect(await w.until { w.app.agentAdding == .failed(.serverTooOld, .claude) })
        cloud.problem = nil
        await steps(w)          // "Try again"
        #expect(w.app.opened(link(), from: nil))
        try? await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        cloud.finish(AgentProblem.notFinished)
        #expect(await w.until { w.app.agentAdding == .failed(.notFinished, .claude) && !phone.isPaired })
        await w.end()
    }

    @Test func theWayIsOnlyOpenForTenMinutes() async {
        let phone = Phone(), clock = PatientClock(step: 5), w = World(), outside = Outside()
        (w.phone, w.own, w.clock, w.outside, w.cloud, w.offered) = (phone, Own(), clock, outside, Cloud(phone), [.claude])
        await w.app.start()
        let began = clock.steady
        await steps(w)
        #expect(await w.until { w.app.agentAdding == .failed(.notFinished, .claude) })
        #expect(clock.steady - began >= AgentAdding.lasts)
        // Whoever took longer in the browser sees why nothing happens there, but there is no question any more.
        #expect(w.app.opened(link(), from: 5) && w.app.agentAdding == .failed(.notFinished, .claude))
        #expect(!w.app.opened(link(.chatgpt), from: 5) && !w.app.opened(URL(string: "sh.starlit.yawn://agent?v=1")!, from: 5))
        #expect(await w.until { !phone.isPaired })
        await w.end()
    }

    // MARK: What today's code could get wrong

    /// 1. Keys that were made for an agent don't mean that the iPhone has Wake Mac.
    @Test func keysForAnAgentAreNoIPhone() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-app-test-\(UUID())")
        let (w, phone, own, cloud, _) = await world(folder: folder)
        await steps(w)
        #expect(w.app.opened(link(), from: 5))
        try await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        cloud.finish()
        #expect(await w.until { w.app.wakeAgents.count == 1 })
        #expect(phone.isPaired && w.app.phoneShortcut == nil && !w.app.phoneIsPaired && w.app.phoneTrouble == nil)
        await w.app.stop()
        // The same after Yawn was opened again.
        let (again, phone2, own2, _, _) = await world([claude], folder: folder)
        #expect(again.app.phoneShortcut == nil && !again.app.phoneIsPaired)
        let run = Task { await again.app.run(.phone) }
        #expect(await again.until { again.app.phoneShortcut == .open(mayReplace: false) && again.needsYou(.phone) })
        #expect(own2.opened == 1 && own.opened == 0, "Wake Mac opens in Shortcuts, as for the first time")
        phone2.press()
        await run.value
        #expect(again.app.steps[.phone] == .done && again.app.phoneIsPaired)
        await again.end()
    }

    /// 2. Leaving the iPhone's page must not take the agent's keys away.
    @Test func leavingTheIPhoneStepKeepsTheAgentsKeys() async {
        let (w, phone, _, cloud, _) = await world([claude])
        w.app.setUpPhoneAgain(newKey: false)
        let run = Task { await w.app.run(.phone) }
        #expect(await w.until { w.needsYou(.phone) })
        run.cancel(); await run.value
        w.app.closePhoneStep()
        try? await Task.sleep(for: .milliseconds(1500))     // it looks 20 times whether Wake Mac was added
        #expect(phone.isPaired && phone.unpaired == 0 && cloud.forgotten == 0)
        #expect(w.app.phoneShortcut != .added && !w.app.phoneIsPaired)
        await w.end()
    }

    /// 3. The connection stays for the agents, and only the iPhone is ignored.
    @Test func switchingTheIPhoneOffKeepsTheAgentsConnection() async {
        let (w, phone, _, cloud, _) = await world([claude])
        #expect(await w.until { phone.isConnected })
        w.app.settings.wakesFromPhone = false
        #expect(cloud.mayWake == [true, false])
        try? await Task.sleep(for: .milliseconds(100))
        #expect(phone.isConnected)
        w.app.removeAgent("old")
        #expect(await w.until { !phone.isConnected && w.app.wakeAgents.isEmpty })
        w.app.settings.wakesFromPhone = true
        #expect(await w.until { phone.isConnected })
        #expect(cloud.mayWake == [true, false, true])
        await w.end()
    }

    /// 5. The file goes too, and nobody has to delete a shortcut that was never there.
    @Test(arguments: [false, true]) func removingYawnTakesTheAgentsToo(staysInSettings: Bool) async throws {
        let (w, _, _, cloud, _) = await world()
        await steps(w)
        #expect(w.app.opened(link(), from: 5))
        try await Task.sleep(for: .milliseconds(1050))
        w.app.answerAgent(allow: true)
        #expect(await w.until { cloud.isAdding })
        cloud.finish()
        #expect(await w.until { w.app.wakeAgents.count == 1 })
        try FileManager.default.createDirectory(at: w.folder, withIntermediateDirectories: true)
        let file = w.folder.appending(path: "agents.json")
        try Data("{}".utf8).write(to: file)
        w.hooks.fails = staysInSettings
        await w.app.remove()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        switch w.app.removal {
        case .done(let sentence): #expect(!staysInSettings && !sentence.contains("Wake Mac"), "\(sentence)")
        case .left(let left): #expect(staysInSettings && !left.isEmpty && !left.contains { $0.contains("Wake Mac") }, "\(left)")
        default: Issue.record("\(w.app.removal)")
        }
        await w.end()
    }

    /// 6. The agents' trouble shows, even if the iPhone may not wake this Mac.
    @Test func theAgentsHaveTheirOwnTrouble() async {
        let phone = Phone(), clock = StoppedClock(), w = World()
        phone.isPaired = true
        (w.phone, w.own, w.clock, w.cloud, w.online) = (phone, Own(), clock, Cloud(phone, [claude]), true)
        await w.app.start()
        #expect(await w.until { w.app.wakeAgents.count == 1 })
        w.app.settings.wakesFromPhone = false
        w.phoneNews.continuation.yield(.vpnOrCable)
        #expect(await w.until {
            clock.end(15, asleep: 0)
            return w.app.agentTrouble == .vpnOrCable
        })
        #expect(w.app.phoneTrouble == nil && w.app.steadyPhoneTrouble == nil && w.app.steadyAgentTrouble == .vpnOrCable)
        // Like for the iPhone, the menu only mentions the server after ten minutes.
        w.phoneNews.continuation.yield(.noServer)
        #expect(await w.until { w.app.agentTrouble == .noServer })
        for _ in 0..<3 { #expect(await w.until { clock.waiting(15) == 1 }); clock.end(15, asleep: 0) }
        for minute in 0..<10 {
            #expect(await w.until { clock.waiting(60) == 1 })
            #expect(w.app.steadyAgentTrouble == nil, "after \(minute) minutes")
            clock.end(60, asleep: 0)
        }
        #expect(await w.until { w.app.steadyAgentTrouble == .noServer })
        await w.end()
    }

    /// Somebody closed setup right after an agent was connected, with no agent on this Mac and no iPhone. Unless Yawn opens at
    /// login then, nobody can wake this Mac after it was restarted.
    @Test(arguments: [true, false]) func restartingTheMacFinishesSetupForThemToo(connected: Bool) async {
        let (w, _, _, _, _) = await world(connected ? [claude] : [])
        await w.app.run(.keepAwake)
        #expect(w.login.state == .off && w.app.steps[.claude] == .waiting && w.app.steps[.phone] == .waiting)
        await w.app.stop(macIsShuttingDown: true)
        #expect(w.login.state == (connected ? .on : .off))
        await w.end()
    }

    // MARK: Removing

    @Test func removingSaysIfItCouldNotBeSaved() async {
        let (w, _, _, cloud, _) = await world([claude])
        cloud.removeFails = true
        w.app.removeAgent("old")
        #expect(await w.until { w.app.agentThatStays == .claude && w.app.wakeAgents.isEmpty })
        await w.end()
    }

    // MARK: The outside

    @Test func onlyABrowserGetsTheReturnAddress() {
        let safari = URL(filePath: "/Applications/Safari.app"), other = URL(filePath: "/Applications/Other.app")
        #expect(Pieces.browser(safari, among: [other, safari]) == safari)
        #expect(Pieces.browser(URL(filePath: "/Applications/Mail.app"), among: [other, safari]) == nil && Pieces.browser(nil, among: [safari]) == nil)
    }

    @Test func readsTheLinkThatMacOSSends() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL), targetDescriptor: nil, returnID: -1, transactionID: 0)
        #expect(AppDelegate.link(event) == nil && AppDelegate.sender(event) == nil)
        event.setParam(NSAppleEventDescriptor(string: link().absoluteString), forKeyword: AEKeyword(keyDirectObject))
        #expect(AppDelegate.link(event) == link())
    }
}
