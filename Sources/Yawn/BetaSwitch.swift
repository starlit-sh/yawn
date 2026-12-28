import Observation
import YawnAgents
import YawnCore

/// A beta's switch in Settings.
@MainActor @Observable final class BetaSwitch {
    /// Nil if the beta isn't on this Mac.
    private(set) var state: BetaState?
    @ObservationIgnored private let beta: any BetaConnecting
    /// The last look at the beta's settings, or change of them.
    @ObservationIgnored private var work: Task<Void, Never>?
    /// How many of those aren't done.
    @ObservationIgnored private var waiting = 0

    init(_ beta: any BetaConnecting) { self.beta = beta }

    func turn(_ on: Bool, after other: Task<Void, Never>?) {
        guard state != nil else { return }
        state = BetaState(isOn: on)
        look(after: other) { [beta] in
            do { if on { try beta.turnOn() } else { try beta.turnOff() } } catch { return error.localizedDescription }
            return nil
        }
    }

    /// One after another, and then shows what is really there. `change` returns what went wrong.
    func look(after other: Task<Void, Never>?, _ change: (@Sendable () -> String?)? = nil) {
        waiting += 1
        work = Task { [before = work, beta] in
            await before?.value
            await other?.value
            let (isOn, problem) = await Task.detached { let problem = change?(); return (beta.isFound ? beta.isOn : nil, problem) }.value
            waiting -= 1
            // A later change is on its way, and the switch shows that one already.
            guard waiting == 0 else { return }
            // Only looking again doesn't take the reason away.
            let now = isOn.map { BetaState(isOn: $0, problem: problem ?? (change == nil && state?.isOn == $0 ? state?.problem : nil)) }
            if state != now { state = now }
        }
    }

    /// For good, together with Yawn.
    func remove() async throws {
        await work?.value
        try await Task.detached { [beta] in try beta.turnOff() }.value
    }
}
