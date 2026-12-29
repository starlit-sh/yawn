import Foundation
import Testing
import YawnCore
@testable import YawnAgents

/// Everything that `AgentMonitor` hands on to the installer, and would silently not do otherwise.
@Test func theMonitorAsksTheInstaller() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = AgentPaths(claude: root.appending(path: "claude"), codex: root.appending(path: "codex"), yawn: root.appending(path: "yawn"))
    for folder in [paths.claude, paths.events] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("program".utf8).write(to: root.appending(path: "YawnHook"))
    let version = Version()
    var hooks = HookInstaller(paths: paths, program: root.appending(path: "YawnHook"))
    hooks.claudeCode = { version.now }
    let update = Date(timeIntervalSince1970: 1_800_000_000)
    hooks.codexUpdated = { update }
    try hooks.install(for: .claude)
    let monitor = AgentMonitor(hooks: hooks)

    #expect(monitor.installed(.claude) != nil, "installed")
    #expect(!monitor.tellsInterrupts(.claude), "tellsInterrupts: this Claude Code is too old")
    #expect(monitor.updated(.codex) == update, "updated")
    #expect(monitor.note(.claude, false, nil) && hooks.status(of: .claude) == .silent, "note")
    let before = try Data(contentsOf: paths.settings(.claude))
    version.now = AgentVersion(3, 0, 0)
    monitor.hourly()
    #expect(try Data(contentsOf: paths.settings(.claude)) != before, "hourly: Claude Code was updated")
}

/// And what it hands on to the tracker. Without the first a turn that the user stopped would count for an hour.
@Test(arguments: [true, false]) func theMonitorKnowsWhoTellsOfInterrupts(tells: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())"), now = Clock.read()
    defer { try? FileManager.default.removeItem(at: folder) }
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder)
    try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
    let event = AgentEvent(agent: .claude, session: "s", event: "UserPromptSubmit", time: now.now.time - 1800, total: now.now.total - 1800,
                           awake: now.now.awake - 1800, boot: now.boot)
    try JSONEncoder().encode(event).write(to: paths.events.appending(path: "claude_s_UserPromptSubmit.json"))
    var monitor = AgentMonitor(paths: paths, pace: .init(), hooksWork: { _ in true }, processes: { [] })
    monitor.tellsInterrupts = { _ in tells }
    var updates = monitor.sessions().makeAsyncIterator()
    #expect(await updates.next()?.map(\.state) == [tells ? .working : .waitingForUser])
}

/// Two that work and never say a word, although they were started long after Yawn was set up. Or before it.
@Test(arguments: [true, false]) func theMonitorSaysThatNothingIsHeard(startedAfterwards: Bool) async {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())"), looks = Looks(), start = Date(timeIntervalSinceNow: -1000)
    var monitor = AgentMonitor(paths: AgentPaths(claude: folder, codex: folder, yawn: folder), pace: .init(working: 0.02, report: 0.05), hooksWork: { _ in true }) {
        let cpu = looks.add() * 1000
        return [7, 8].map { pid in
            AgentProcess(agent: .claude, pid: pid, started: start.timeIntervalSince1970 + Double(pid), cpu: cpu, commands: (1...3).map { .init(pid: pid * 10 + $0, started: Double($0), cpu: 0, listens: false) })
        }
    }
    monitor.installed = { _ in start + (startedAfterwards ? -1000 : 1000) }
    monitor.note = { agent, heard, _ in looks.note(agent, heard); return false }
    var updates = monitor.sessions().makeAsyncIterator()
    for _ in 0..<20 where looks.noted.isEmpty { _ = await updates.next() }
    #expect(looks.noted == (startedAfterwards ? [.claude] : []))
}

/// Somebody sends a prompt and closes the lid. With a low priority, a busy Mac would let Yawn notice the prompt too late.
/// While an agent works the Mac is held anyway, and there are many looks: a high priority would cost them several times the energy.
@Test func aPromptIsNoticedAheadOfOtherWork() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-tests-\(UUID())"), seen = Priorities()
    defer { try? FileManager.default.removeItem(at: folder) }
    let paths = AgentPaths(claude: folder, codex: folder, yawn: folder)
    try FileManager.default.createDirectory(at: paths.events, withIntermediateDirectories: true)
    // By itself it would look again after hours.
    var monitor = AgentMonitor(paths: paths, pace: .init(waiting: 9999, idle: 9999, report: 9999), hooksWork: { _ in true }) { seen.look(); return [] }
    monitor.note = { agent, _, _ in seen.hears(agent); return false }
    var updates = monitor.sessions().makeAsyncIterator()
    #expect(await updates.next() == [])
    func send(_ agent: AgentKind, _ name: String) throws {
        let now = Clock.read()
        let event = AgentEvent(agent: agent, session: "s", event: name, time: now.now.time, total: now.now.total, awake: now.now.awake, boot: now.boot)
        try JSONEncoder().encode(event).write(to: paths.events.appending(path: "\(agent.rawValue)_s_\(name).json"), options: .atomic)
    }
    // Only the look that first hears of an agent counts. The next ones come by themselves, and may be there before this goes on.
    try send(.claude, "UserPromptSubmit")
    #expect(await updates.next()?.map(\.state) == [.working])
    #expect(seen.first[.claude] == QOS_CLASS_USER_INITIATED)
    try send(.claude, "Stop")
    #expect(await updates.next()?.map(\.state) == [.waitingForUser])
    #expect(seen.looks.contains(QOS_CLASS_UTILITY), "it worked until then")
    try send(.codex, "UserPromptSubmit")
    #expect(await updates.next()?.filter(\.isBusy).map(\.agent) == [.codex])
    #expect(seen.first[.codex] == QOS_CLASS_USER_INITIATED)
}

private final class Priorities: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [qos_class_t] = [], heard: [AgentKind: qos_class_t] = [:]
    var looks: [qos_class_t] { lock.withLock { all } }
    /// Of the look that heard of each agent first.
    var first: [AgentKind: qos_class_t] { lock.withLock { heard } }
    func look() { lock.withLock { all.append(qos_class_self()) } }
    func hears(_ agent: AgentKind) { lock.withLock { heard[agent] = heard[agent] ?? qos_class_self() } }
}

private final class Looks: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0.0, unheard: Set<AgentKind> = []
    var noted: Set<AgentKind> { lock.withLock { unheard } }
    func add() -> Double { lock.withLock { count += 1; return count } }
    func note(_ agent: AgentKind, _ heard: Bool) { lock.withLock { if !heard { unheard.insert(agent) } } }
}

private final class Version: @unchecked Sendable { var now = AgentVersion(2, 1, 300) }
