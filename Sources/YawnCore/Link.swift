import Foundation

// How the iPhone and this Mac's own sensors reach the rest of the app.

public enum PhoneEvent: Equatable, Sendable {
    /// The iPhone ran Wake Mac, and the proof in its request was checked. The date is when the request arrived.
    /// `byHand` is true if the request says that the user tapped it. Only a Wake Mac with the key inside says that, on
    /// iOS 27 or newer. Otherwise it may be a tap or the iPhone's automation, and `Coordinator` decides which of them
    /// it counts as.
    case wake(Date, byHand: Bool = false)
    /// An agent in the cloud asked for this Mac, with a key that was checked and within its limits. The date is when the wake
    /// was counted, so the same call a moment later has the same date.
    case agentWake(Date, WakeAgent)
    /// Whether the server can reach this Mac right now.
    case connected(Bool)
}

/// All that the Mac ever tells the iPhone.
public struct PhoneReply: Codable, Equatable, Sendable {
    public var awake = true
    public var battery: Int
    public var charging: Bool
    public var agents: [AgentKind]
    public var lastSleep: SleepReason?
    /// Only there when true: this is the first tap on a new Wake Mac while setup waits for one. The iPhone then opens
    /// its list of automations.
    public var first: Bool?
    /// Only there when true: the Mac can't stay awake, and the last answer said so already. The automation then stays quiet.
    public var again: Bool?
    /// Only for an agent in the cloud, and only there when true: the battery is low, and Yawn won't hold the Mac for this wake later either.
    public var refused: Bool?
    public init(battery: Int, charging: Bool, agents: [AgentKind], lastSleep: SleepReason?) {
        self.battery = battery; self.charging = charging; self.agents = agents; self.lastSleep = lastSleep
    }
}

/// The connection to the server. `answer` is called when a genuine wake request arrives.
public protocol PhoneLinking: Sendable {
    func events() -> AsyncStream<PhoneEvent>
    /// `answer` gets the event itself, because `events` may deliver it later.
    func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async
    func stop() async
    /// Tests the connection now and repairs it if it died quietly. Doesn't wait for the result.
    func check()
}

/// Lid, battery, heat and screen, sent whenever one of them changes.
public protocol MacSensing: Sendable {
    func states() -> AsyncStream<MacState>
    /// Looks now, because news about the lid may still be on its way. False at a desk with an external display.
    func lidIsClosed() async -> Bool
    /// Reads everything now. Nil if the sensors can't do that or aren't running.
    func look() async -> MacState?
}

extension MacSensing {
    public func look() async -> MacState? { nil }
}
