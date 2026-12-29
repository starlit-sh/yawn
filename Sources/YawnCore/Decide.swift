import Foundation

/// The main rule for holding the Mac awake or letting it sleep. `Coordinator.refresh` adds the exceptions that depend
/// on what happened before, for example after a safety limit. Safety limits always win over agents and the iPhone.
/// `settings.enabled` is only about the agents on this Mac: the iPhone and an agent in the cloud that woke the Mac can keep it
/// awake without it too.
public func decide(sessions: [AgentSession], phoneSeen: [PhoneWay: Date]?, agentWoke: Date? = nil, mac: MacState, settings: YawnSettings, runIsNear: Bool = false, now: Date) -> Decision {
    // `Coordinator` moves the dates of the sessions if the clock is set. A date more than a minute in the future
    // doesn't count, or it could hold the Mac awake for too long.
    func recent(_ date: Date, minutes: Double) -> Bool {
        let age = now.timeIntervalSince(date)
        return age < minutes * 60 && age > -60
    }
    // Each way has its own time, so opening an app never shortens what a tap began.
    let phone = phoneSeen?.contains { recent($1, minutes: settings.minutes(after: $0)) } ?? false
    let agent = agentWoke.map { recent($0, minutes: AgentLimits.minutes) } ?? false
    guard settings.enabled || phone || agent else { return .allowSleep(.turnedOff) }
    if mac.heat >= settings.heatLimit { return .allowSleep(.heat) }
    if mac.onBattery && mac.batteryPercent <= settings.batteryFloor { return .allowSleep(.batteryFloor) }
    if settings.enabled, sessions.contains(where: \.isBusy) { return .hold(.agentsWorking) }
    if phone { return .hold(.phoneInUse) }
    if agent { return .hold(.agentWoke) }
    let waiting = sessions.filter { recent($0.since, minutes: settings.graceMinutes) }
    if !waiting.isEmpty { return .hold(waiting.allSatisfy(\.hasEnded) ? .agentEnded : .waitingForYou) }
    if settings.enabled, runIsNear { return .hold(.plannedRun) }
    return .allowSleep(.agentsDone)
}
