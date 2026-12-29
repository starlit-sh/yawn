import Foundation
import Testing
@testable import YawnCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }
private func run(_ sessions: [AgentSession] = [], phone: Date? = nil, mac: MacState = .init(), change: (inout YawnSettings) -> Void = { _ in }) -> Decision {
    var settings = YawnSettings()
    change(&settings)
    return decide(sessions: sessions, phoneSeen: phone.map { [.tap: $0] }, mac: mac, settings: settings, now: now)
}
private func session(_ agent: AgentKind, _ state: AgentSession.State, _ minutes: Double, commands: Int = 0) -> AgentSession {
    AgentSession(id: "s", agent: agent, state: state, since: ago(minutes), runningCommands: commands)
}

@Test func nothingRunningSleeps() { #expect(run() == .allowSleep(.agentsDone)) }

@Test(arguments: AgentKind.main) func bothAgentsAreTreatedTheSame(agent: AgentKind) {
    #expect(run([session(agent, .working, 90)]) == .hold(.agentsWorking))
    #expect(run([session(agent, .waitingForUser, 4)]) == .hold(.waitingForYou))
    #expect(run([session(agent, .waitingForUser, 6)]) == .allowSleep(.agentsDone))
    #expect(run([session(agent, .waitingForUser, 60, commands: 1)]) == .hold(.agentsWorking))
}

/// Somebody closed Codex, or a script's run is over. The wait is the same, but nobody is waiting for the user.
@Test func anAgentThatIsGoneWaitsForNobody() {
    var gone = session(.codex, .waitingForUser, 4)
    gone.hasEnded = true
    #expect(run([gone]) == .hold(.agentEnded))
    #expect(run([gone, session(.claude, .waitingForUser, 1)]) == .hold(.waitingForYou))
    #expect(run([gone, session(.claude, .waitingForUser, 9)]) == .hold(.agentEnded))
    #expect(run([gone, session(.claude, .working, 1)]) == .hold(.agentsWorking))
    #expect(run([gone], phone: ago(1)) == .hold(.phoneInUse))
    gone.since = ago(6)
    #expect(run([gone]) == .allowSleep(.agentsDone))
}

@Test func phoneHoldsForAFewMinutes() {
    #expect(run(phone: ago(14)) == .hold(.phoneInUse))
    #expect(run(phone: ago(16)) == .allowSleep(.agentsDone))
}

@Test func safetyBeatsEverything() {
    let busy = [session(.claude, .working, 1), session(.codex, .working, 1)]
    #expect(run(busy, phone: now, mac: .init(onBattery: true, batteryPercent: 20)) == .allowSleep(.batteryFloor))
    #expect(run(busy, mac: .init(onBattery: false, batteryPercent: 5)) == .hold(.agentsWorking))
    #expect(run(busy, phone: now, mac: .init(heat: .critical)) == .allowSleep(.heat))
    #expect(run(busy, mac: .init(heat: .warm)) == .hold(.agentsWorking))
    #expect(run(busy, mac: .init(lidClosedSince: ago(30 * 60), onBattery: true)) == .hold(.agentsWorking), "work has no time limit")
}

/// The switch says "Keep my Mac awake while agents work", so a press on the iPhone counts without it.
@Test func theSwitchIsOnlyAboutTheAgents() {
    let agents = [session(.claude, .working, 1), session(.codex, .waitingForUser, 1, commands: 1)]
    func off(_ phone: Date? = nil, _ mac: MacState = .init()) -> Decision { run(agents, phone: phone, mac: mac) { $0.enabled = false } }
    #expect(off() == .allowSleep(.turnedOff))
    #expect(off(ago(14)) == .hold(.phoneInUse))
    #expect(off(ago(16)) == .allowSleep(.turnedOff))
    #expect(off(ago(14), .init(onBattery: true, batteryPercent: 20)) == .allowSleep(.batteryFloor))
    #expect(off(ago(14), .init(heat: .critical)) == .allowSleep(.heat))
    #expect(off(nil, .init(onBattery: true, batteryPercent: 20)) == .allowSleep(.turnedOff))
}

@Test func aClockFarInTheFutureCannotHoldForever() {
    #expect(run([session(.codex, .waitingForUser, -500)], phone: ago(-500)) == .allowSleep(.agentsDone))
}

@Test func unknownSettingsAreLeftOut() throws {
    let saved = #"{"enabled":true,"batteryFloor":30,"heatLimit":2,"maxLidClosedHours":3,"maxLidClosedHoursCharging":12,"graceMinutes":10,"popsUp":false}"#
    var expected = YawnSettings()
    expected.batteryFloor = 30; expected.graceMinutes = 10; expected.popsUp = false
    #expect(try JSONDecoder().decode(YawnSettings.self, from: Data(saved.utf8)) == expected)
}

/// "heatLimit" was saved with every other setting, so it doesn't say that anybody chose it. What can't be read counts as careful.
@Test(arguments: [("\"heatLimit\":1", Heat.critical), ("\"heatLimit\":2", .critical), ("\"enabled\":true", .critical), ("\"stopsAtHot\":false", .critical),
                  ("\"stopsAtHot\":true", .serious), ("\"stopsAtHot\":\"?\"", .serious)]) func veryHotIsTheUsualLimit(saved: String, limit: Heat) throws {
    let settings = try JSONDecoder().decode(YawnSettings.self, from: Data("{\"batteryFloor\":30,\(saved)}".utf8))
    #expect(settings.heatLimit == limit && settings.batteryFloor == 30)
    #expect(try JSONDecoder().decode(YawnSettings.self, from: JSONEncoder().encode(settings)) == settings)
    for heat in [Heat.normal, .warm, .serious, .critical] {
        let decision = decide(sessions: [session(.claude, .working, 1)], phoneSeen: nil, mac: .init(heat: heat), settings: settings, now: now)
        #expect(decision == (heat >= limit ? .allowSleep(.heat) : .hold(.agentsWorking)))
    }
}

/// Fifteen minutes, also with "Keep my Mac awake while agents work" off, and never against a limit.
@Test func anAgentInTheCloudKeepsTheMacAwakeForAWhile() {
    func woken(_ minutes: Double, _ sessions: [AgentSession] = [], phone: Date? = nil, mac: MacState = .init(), isOn: Bool = false) -> Decision {
        var settings = YawnSettings()
        settings.enabled = isOn
        return decide(sessions: sessions, phoneSeen: phone.map { [.tap: $0] }, agentWoke: ago(minutes), mac: mac, settings: settings, now: now)
    }
    #expect(woken(14) == .hold(.agentWoke) && woken(16) == .allowSleep(.turnedOff) && woken(16, isOn: true) == .allowSleep(.agentsDone))
    #expect(woken(1, phone: ago(1)) == .hold(.phoneInUse))
    #expect(woken(1, [session(.claude, .working, 1)], isOn: true) == .hold(.agentsWorking))
    #expect(woken(1, [session(.claude, .waitingForUser, 1)], isOn: true) == .hold(.agentWoke))
    #expect(woken(1, mac: MacState(onBattery: true, batteryPercent: 20)) == .allowSleep(.batteryFloor))
    #expect(woken(1, mac: MacState(heat: .critical)) == .allowSleep(.heat))
}
