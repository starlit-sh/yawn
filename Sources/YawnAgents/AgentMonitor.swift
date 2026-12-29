import Foundation
import os
import YawnCore

public struct AgentMonitor: AgentMonitoring {
    /// All times are in seconds. The first three are between looks at the agents. New events are noticed at once, so these only
    /// matter for changes that no event announces.
    struct Pace {
        /// While an agent works or asks something. No event says when a command has ended or was approved.
        var working = 2.0
        /// While an agent waits for the user and the grace period may still run, or while an agent without events may be at work.
        var waiting = 15.0
        /// While nothing is going on. Only an agent whose hooks don't work can start unnoticed, and it must be busy for minutes
        /// anyway before it counts.
        var idle = 60.0
        /// If nothing changed for this long, the next look still reports the list, to show that the monitor isn't stuck. A little
        /// under a minute.
        var report = 55.0
        /// How long an agent's events still count after its hooks were last found to work.
        var forget = 300.0
        /// Between two calls of `hourly`.
        var hour = 3600.0
    }

    private let watching = OSAllocatedUnfairLock<Watch?>(initialState: nil)
    fileprivate let paths: AgentPaths
    fileprivate let pace: Pace
    fileprivate let processes: @Sendable () -> [AgentProcess]
    /// Whether an agent's hooks can be relied on. If not, its processes are watched instead.
    fileprivate let hooksWork: @Sendable (AgentKind) -> Bool
    /// Whether an agent sends an event when the user stops it. If not, an unfinished turn in which nothing happens is usually
    /// given up after 15 minutes instead of an hour.
    var tellsInterrupts: @Sendable (AgentKind) -> Bool = { _ in true }
    /// An agent that was started after this date should send events.
    var installed: @Sendable (AgentKind) -> Date? = { _ in nil }
    /// When an agent was last updated. Nil if unknown, or if an update makes no difference to its events.
    var updated: @Sendable (AgentKind) -> Date? = { _ in nil }
    /// Called with whether events arrive from an agent, and with the date of its last update. Returns true if that is new.
    var note: @Sendable (_ agent: AgentKind, _ heard: Bool, _ updated: Date?) -> Bool = { _, _, _ in false }
    /// Called with the oldest version among the Claude Codes in Terminal, or nil if one of them doesn't report its version.
    var noteVersion: @Sendable (AgentVersion?) -> Void = { _ in }
    /// Called once an hour, the first time after an hour.
    var hourly: @Sendable () -> Void = {}
    /// Called at the first look, and then at most every 30 seconds.
    var connectNew: @Sendable () -> Void = {}

    public init(hooks: HookInstaller) { self.init(hooks: hooks, pace: Pace()) }

    init(hooks: HookInstaller, pace: Pace) {
        self.init(paths: hooks.paths, pace: pace, hooksWork: hooks.works, processes: ProcessSnapshot.now)
        tellsInterrupts = hooks.tellsInterrupts
        installed = hooks.installed
        updated = hooks.updated
        note = { hooks.note($0, heard: $1, updated: $2) }
        noteVersion = { hooks.note($0) }
        hourly = hooks.followClaudeCode
        connectNew = hooks.connectNew
    }

    init(paths: AgentPaths, pace: Pace, hooksWork: @escaping @Sendable (AgentKind) -> Bool, processes: @escaping @Sendable () -> [AgentProcess]) {
        self.paths = paths; self.pace = pace; self.hooksWork = hooksWork; self.processes = processes
    }

    /// Gives the current list at once, then again each time it changes, and about once a minute if it doesn't.
    public func sessions() -> AsyncStream<[AgentSession]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watch = Watch(self) { continuation.yield($0) }
            watching.withLock { $0 = watch }
            continuation.onTermination = { _ in watch.stop() }
            watch.start()
        }
    }

    public func look() async -> [AgentSession]? { await watching.withLock { $0 }?.lookNow() }
}

/// Looks when the events folder changes, and now and then in between. Everything runs on `queue`.
private final class Watch: @unchecked Sendable {
    private let monitor: AgentMonitor
    private var paths: AgentPaths { monitor.paths }
    private var pace: AgentMonitor.Pace { monitor.pace }
    private let report: @Sendable ([AgentSession]) -> Void

    /// Low priority, so macOS runs the many looks while an agent works on the cores that need little energy.
    private let queue = DispatchQueue(label: "yawn.agents", qos: .utility)
    private let timer: DispatchSourceTimer
    private var folders: [URL: (source: DispatchSourceFileSystemObject, inode: UInt64)] = [:]
    private var tracker = SessionTracker(), previous: [AgentSession]?, reported = 0.0
    private var hooked: Set<AgentKind> = [], checkedHooks = -Double.infinity, worked: [AgentKind: Double] = [:], lastHour: Double?
    private var updated: [AgentKind: Date] = [:], checkedUpdates = -Double.infinity
    private var changed = false, isWorking = false, lastLook = DispatchTime(uptimeNanoseconds: 0), stopped = false

    init(_ monitor: AgentMonitor, report: @escaping @Sendable ([AgentSession]) -> Void) {
        self.monitor = monitor; self.report = report
        timer = DispatchSource.makeTimerSource(queue: queue)
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return timer.activate() }
            if let app = Bundle.main.executableURL { paths.noteApp(app) }   // it may have been moved since
            timer.setEventHandler { [weak self] in self?.look() }
            timer.schedule(deadline: .now())
            timer.activate()
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            timer.cancel()
            folders.values.forEach { $0.source.cancel() }
            folders = [:]
        }
    }

    /// Ahead of other work: with an agent that uses the whole Mac, a look can otherwise be many seconds late.
    func lookNow() async -> [AgentSession]? {
        await withCheckedContinuation { done in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { self.look(); done.resume(returning: self.stopped ? nil : self.previous) }
        }
    }

    private func look() {
        guard !stopped else { return }
        lastLook = .now()
        // Watch the folders before reading them, so nothing written in between is missed. Yawn's own folder is watched because
        // `events` may not exist yet.
        follow(paths.yawn); follow(paths.events)
        let clock = Clock.read()
        if clock.now.total - (lastHour ?? clock.now.total) >= pace.hour { monitor.hourly(); lastHour = nil }
        lastHour = lastHour ?? clock.now.total
        // An event from an agent whose hooks didn't work may mean that they do now.
        if clock.now.total - checkedHooks > 30 || (changed && hooked.count < AgentKind.allCases.count) {
            let working = AgentKind.allCases.filter(monitor.hooksWork)
            for agent in working { worked[agent] = clock.now.awake }
            // The settings may be unreadable for a moment. If the agent's events stopped counting at once, a closed Mac could
            // fall asleep in the middle of the work.
            hooked = hooked.filter { clock.now.awake - (worked[$0] ?? 0) < pace.forget }.union(working); checkedHooks = clock.now.total
            tracker.silentAboutInterrupts = Set(AgentKind.allCases.filter { !monitor.tellsInterrupts($0) })
            tracker.expected = Dictionary(uniqueKeysWithValues: hooked.compactMap { agent in monitor.installed(agent).map { (agent, $0.timeIntervalSince1970) } })
        }
        changed = false
        // Reads the processes before the events. The other way round, an agent that starts in between would be seen without its
        // first event, and look like one whose hooks don't work. In this order it is only missed until the next look, and its
        // event causes that at once.
        let running = monitor.processes()
        let all = AgentEvent.readAndTidy(paths.events, clock, running), events = AgentEvent.withoutStopped(all.filter { AgentKind.allCases.contains($0.agent) })
        if clock.now.total - checkedUpdates > 30 {
            monitor.connectNew()
            let versions = events.compactMap(\.version).map { AgentVersion($0) }
            if !versions.isEmpty { monitor.noteVersion(versions.contains(nil) ? nil : versions.compactMap { $0 }.min()) }
            updated = Dictionary(uniqueKeysWithValues: AgentKind.allCases.compactMap { agent in monitor.updated(agent).map { (agent, $0) } })
            checkedUpdates = clock.now.total
        }
        // An agent that was started before its update still runs the old version, so its events say nothing about the new one.
        let telling = events.filter { ($0.started ?? $0.time) > updated[$0.agent]?.timeIntervalSince1970 ?? 0 }
        for agent in Set(telling.map(\.agent)) where monitor.note(agent, true, updated[agent]) && monitor.hooksWork(agent) { hooked.insert(agent) }
        let current = tracker.sessions(events: events, processes: running, hooked: hooked, clock: clock)
            + Antigravity.sessions(all, clock) + GrokBuild.sessions(all, clock) + OpenCode.sessions(all, clock)
        for agent in tracker.unheard where monitor.note(agent, false, updated[agent]) { hooked.remove(agent) }
        if current != previous || clock.now.awake - reported >= pace.report {
            report(current); previous = current; reported = clock.now.awake
        }

        isWorking = current.contains(where: \.isBusy)
        let busy = isWorking || current.contains { $0.question != nil }
        // An hour is longer than every grace period in Settings.
        let waiting = current.contains { clock.now.time - $0.since.timeIntervalSince1970 < 3600 }
        let next = busy ? pace.working : waiting || tracker.isUnsure ? pace.waiting : pace.idle
        timer.schedule(deadline: lastLook + next, leeway: .milliseconds(Int(next * 100)))
    }

    /// Watches a folder. If it was deleted and created again, watches the new one.
    private func follow(_ folder: URL) {
        var info = stat()
        let inode = stat(folder.path, &info) == 0 ? UInt64(info.st_ino) : nil
        if let known = folders[folder] {
            if known.inode == inode { return }
            known.source.cancel(); folders[folder] = nil
        }
        guard let inode else { return }
        let file = open(folder.path, O_EVTONLY)
        guard file >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: [.write, .delete, .rename], queue: queue)
        source.setEventHandler(qos: .userInitiated, flags: .enforceQoS) { [weak self] in
            guard let self, !changed else { return }
            changed = true
            let next = max(.now(), lastLook + pace.working / 4)     // many events at once need only one look
            if isWorking { return timer.schedule(deadline: next) }
            // High priority, because maybe nothing keeps the Mac awake yet. At low priority, this look came up to 14 seconds
            // after a prompt on a very busy Mac. If the user closes the Mac in that time, it falls asleep in the middle of the
            // turn.
            queue.asyncAfter(deadline: next, qos: .userInitiated, flags: .enforceQoS) { [weak self] in
                if let self, changed { look() }
            }
        }
        source.setCancelHandler { close(file) }
        source.activate()
        folders[folder] = (source, inode)
    }
}
