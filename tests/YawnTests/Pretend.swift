import Foundation
import Testing
import YawnAgents
import YawnCore
import os
@testable import Yawn

// What more than one test of the app pretends. Nothing here touches the real Mac.

/// Nobody works and nothing changes.
struct QuietMac: AgentMonitoring, MacSensing, Surroundings {
    func sessions() -> AsyncStream<[AgentSession]> { AsyncStream { $0.yield([]) } }
    func states() -> AsyncStream<MacState> { AsyncStream { $0.yield(MacState()) } }
    func lidIsClosed() async -> Bool { false }
    func frontApps() -> AsyncStream<pid_t?> { AsyncStream { $0.yield(50) } }
    func screenVisible() -> AsyncStream<Bool> { AsyncStream { $0.yield(true) } }
    func app(of question: AgentQuestion) -> HostApp? { nil }
    func open(_ app: HostApp) {}
}

/// Says again and again what the test has put in, so a change arrives soon.
@MainActor final class ChangingMac: AgentMonitoring, MacSensing {
    var working: [AgentSession] = [], mac = MacState()
    nonisolated func sessions() -> AsyncStream<[AgentSession]> { again { await self.working } }
    nonisolated func states() -> AsyncStream<MacState> { again { await self.mac } }
    nonisolated func lidIsClosed() async -> Bool { false }
    private nonisolated func again<Value: Sendable>(_ value: @escaping @Sendable () async -> Value) -> AsyncStream<Value> {
        AsyncStream { continuation in
            let task = Task { while !Task.isCancelled { continuation.yield(await value()); try? await Task.sleep(for: .milliseconds(3)) } }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Installed, and always does what it should.
struct WorkingHelper: RemovableBlocking {
    func status() -> BlockerStatus { .ready }
    func prepare() {}
    func uninstall() {}
    func setBlocked(_ blocked: Bool) {}
    func sleepNow() {}
    var asksBeforeUninstall: Bool { false }
}

/// The same for all agents.
final class PretendHooks: HookInstalling, @unchecked Sendable {
    var state: HookStatus
    /// Holds up `refresh`.
    var slow: DispatchSemaphore?
    init(_ state: HookStatus = .installed) { self.state = state }
    func status(of agent: AgentKind) -> HookStatus { state }
    func install(for agent: AgentKind) {}
    func uninstall(for agent: AgentKind) {}
    func refresh() { slow?.wait() }
}

/// An agent that is a beta. Its settings take a moment, as real files may.
final class PretendBeta: BetaConnecting {
    struct State { var isFound = true, isOn = false, fails = false, work: [String] = [], onMain = false }
    let state = OSAllocatedUnfairLock(initialState: State())
    private func look<Value: Sendable>(_ read: @Sendable (inout State) -> Value) -> Value {
        state.withLock { if Thread.isMainThread { $0.onMain = true }; return read(&$0) }
    }
    var isFound: Bool { look { $0.isFound } }
    var isOn: Bool { look { $0.isOn } }
    var isThere: Bool { isOn }
    func turnOn() throws { try change(true) }
    func turnOff() throws { try change(false) }
    func refresh() {}
    private func change(_ on: Bool) throws {
        Thread.sleep(forTimeInterval: 0.02)
        let fails = look { $0.work.append(on ? "on" : "off"); if !$0.fails { $0.isOn = on }; return $0.fails }
        if fails { throw HookError.readOnly("yawn.js") }
    }
}

final class PretendLogin: LoginItem {
    var state: LoginItemState
    init(_ state: LoginItemState = .off) { self.state = state }
    func turnOn() { state = .on }
    func turnOff() { state = .off }
    func openSystemSettings() {}
}

/// For tests that hold up `refresh`. Each takes one of Swift's few threads until it goes on, and on a Mac with three cores
/// three of them at once would leave none for anybody. So only one at a time.
struct HoldsAThread: TestTrait, TestScoping {
    private static let turn = Turn()

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        await Self.turn.take()
        do { try await function() } catch { await Self.turn.pass(); throw error }
        await Self.turn.pass()
    }

    private actor Turn {
        private var taken = false, waiting: [CheckedContinuation<Void, Never>] = []
        func take() async { if taken { await withCheckedContinuation { waiting.append($0) } } else { taken = true } }
        func pass() { if waiting.isEmpty { taken = false } else { waiting.removeFirst().resume() } }
    }
}
extension Trait where Self == HoldsAThread { static var holdsAThread: Self { Self() } }
