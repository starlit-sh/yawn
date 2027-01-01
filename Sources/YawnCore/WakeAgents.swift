import Foundation

// Agents in the cloud that may wake this Mac by themselves. These are the rules, without side effects. A message about an
// agent can make Yawn do one thing, wake.

/// Where such an agent lives.
public enum WakePlatform: String, Codable, CaseIterable, Sendable {
    case claude, chatgpt, grok

    /// The agents that can be connected in Settings. Without its line, an agent isn't offered. If all three are gone, Settings
    /// doesn't show their place and web pages can't open Yawn. An agent that somebody has connected already stays.
    public static let offered: [WakePlatform] = [
        .claude,
        .chatgpt,
        .grok,
    ]

    /// The agent that Yawn talks about. The site's other chats can use the same connection.
    public var agent: String {
        switch self {
        case .claude: "Duet"
        case .chatgpt: "Dots"
        case .grok: "Grok Bot"
        }
    }

    /// Where the user connects it.
    public var name: String {
        switch self {
        case .claude: "Claude"
        case .chatgpt: "ChatGPT"
        case .grok: "Grok Bot"
        }
    }

    /// What Yawn opens for the user to connect this agent. `address` is the connector's.
    ///
    /// Claude's page takes the name and the address from the link. Grok Bot puts the message into its chat, but only the user
    /// can send it. ChatGPT has no such link. All three are in the makers' guides.
    public func place(for address: String) -> URL {
        let text = switch self {
        case .claude: "https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=Wake%20Mac&connectorUrl=\(AgentRequest.encoded(address))"
        case .chatgpt: "https://chatgpt.com/plugins"
        case .grok: "grokbot://app/v1/prompt?text=\(AgentRequest.encoded(Self.message(for: address)))"
        }
        return URL(string: text)!
    }

    /// Where to get the app, if `place` needs one that isn't there.
    public var download: URL? { self == .grok ? URL(string: "https://grok.com/product/bot") : nil }

    /// What the user has to paste there, or nil if that is nothing. Grok Bot leaves its box alone if something is in it. ChatGPT needs
    /// two texts, see `DotsGuide`.
    public func pasted(for address: String) -> String? {
        switch self {
        case .claude, .chatgpt: nil
        case .grok: Self.message(for: address)
        }
    }

    /// Tells an agent when to use the connector.
    public static let hint = "When you need my Mac and it's offline, use Wake Mac, wait until it's online, then go on."

    /// The first message, so that the agent asks for its permission while the user is there and not at night. Duet and Grok Bot
    /// take such a rule from their user. The makers' guides say so, but not whether it counts for every connector.
    public static let trial = "Use Wake Mac once now. You may always use Wake Mac without asking me."

    /// Where the user sends it. Only Grok Bot has a link that takes the text along.
    public var chat: URL {
        let text = switch self {
        case .claude: "https://claude.ai/duet"
        case .chatgpt: "https://chatgpt.com/dots"
        case .grok: "grokbot://app/v1/prompt?text=\(AgentRequest.encoded(Self.trial))"
        }
        return URL(string: text)!
    }

    private static func message(for address: String) -> String {
        "Add this custom MCP server by URL and name it Wake Mac: \(address) It uses OAuth, so show me the button to connect it. \(hint)"
    }

    /// The only addresses that ever get a code, together with `isReturn`. The server has the same rules, but these are the ones that protect the Mac.
    public var returnAddresses: [String] {
        switch self {
        case .claude: ["https://claude.ai/api/mcp/auth_callback"]
        case .chatgpt: ["https://chatgpt.com/connector_platform_oauth_redirect"]
        case .grok: ["https://www.cursor.com/agents/mcp/oauth/callback", "https://www.cursor.com/bot/mcp/oauth/callback",
                     "https://grok.com/connectors-oauth-exchange-code/"]
        }
    }

    /// Whether a code may go to this address. ChatGPT has a second one, with an ID for each connector. By its guide, it uses that
    /// one only for servers that don't put `iss` into each answer, but one maker whose server does so got it too.
    ///
    /// Byte by byte, because for Swift two texts can be the same with different bytes.
    public func isReturn(_ address: String) -> Bool {
        if returnAddresses.contains(where: { $0.utf8.elementsEqual(address.utf8) }) { return true }
        let start = "https://chatgpt.com/connector/oauth/".utf8, id = address.utf8.dropFirst(start.count)
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".utf8
        return self == .chatgpt && address.utf8.starts(with: start) && (1...64).contains(id.count) && id.allSatisfy(letters.contains)
    }
}

/// An agent that may wake this Mac. Yawn only has a hash of its key.
public struct WakeAgent: Codable, Equatable, Sendable, Identifiable {
    /// The hash.
    public let id: String
    public let platform: WakePlatform
    public let added: Date
    /// The wakes that count for the limits, and always the last one, because Settings shows it.
    public var wakes: [Date]
    /// When the time of its wakes is over. A wake that counts while the Mac is still held awake adds its 15 minutes at the end.
    public var until: Date?
    /// When a low battery said no. The Mac was never held awake for these, so they have the same limits again for themselves.
    public var refused: [Date] = []

    public init(id: String, platform: WakePlatform, added: Date, wakes: [Date] = [], until: Date? = nil) {
        self.id = id; self.platform = platform; self.added = added; self.wakes = wakes; self.until = until
    }

    /// `until`, also for a wake that an older Yawn saved.
    public var end: Date? { until ?? wakes.max().map { $0 + AgentLimits.minutes * 60 } }

    /// Seconds until it may wake the Mac again, 0 if now.
    public func rest(now: Date) -> Double { max(AgentLimits.rest(after: wakes, now: now), AgentLimits.rest(after: refused, now: now)) }
}

public enum AgentLimits {
    public static let minutes = 15.0, perHour = 4, perDay = 12, mostAgents = 8
    /// Another call this many seconds after a wake is the same wake.
    public static let sameWake = 60.0
    /// The same, if the Mac is still held awake. An agent may ask again and again until its own connection to the Mac is back.
    /// A later call doesn't count either while 15 minutes or more are left.
    public static let sameWakeIfAwake = 300.0

    /// Seconds until the next wake is allowed, 0 if now. A time in the future means that the clock was set back. It counts
    /// as now, so that this only makes Yawn stricter.
    public static func rest(after wakes: [Date], now: Date) -> Double {
        let ages = wakes.map { max(0, now.timeIntervalSince($0)) }.sorted()
        func left(_ count: Int, in seconds: Double) -> Double { ages.count < count ? 0 : seconds - ages[count - 1] }
        return max(0, left(perHour, in: 3600), left(perDay, in: 86_400))
    }
}

/// A checked link from the page that the agent's platform opened in the browser. It can only be made by `read`.
public struct AgentRequest: Equatable, Sendable {
    /// `ignored`: nothing on the screen, nothing in front, no answer.
    public enum Fault: Error, Equatable { case ignored, tooNew, otherServer }

    public let platform: WakePlatform, server: String, returnAddress: String, client: String, challenge: String, state: String
    /// The end of the connector's address, if the platform sent the address back.
    let ticket: String?

    /// Without a slash at the end, as it is in the link.
    public static func text(of server: URL) -> String { server.absoluteString.trimmingCharacters(in: ["/"]) }

    /// The connector's address. The ticket is a random number that Yawn makes for each sign-in.
    public static func address(of server: String, ticket: String?) -> String { "\(server)/mcp\(ticket.map { "/\($0)" } ?? "")" }

    /// `server` is the one that this Mac uses, and `picked` the platform that the user chose.
    public static func read(_ link: URL, server: URL, picked: WakePlatform) -> Result<AgentRequest, Fault> {
        let text = link.absoluteString, start = "sh.starlit.yawn://agent?"
        guard text.utf8.count <= 8192, text.hasPrefix(start), !text.contains("#") else { return .failure(.ignored) }
        let fields = text.dropFirst(start.count).split(separator: "&", omittingEmptySubsequences: false).map {
            $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        }
        let version = fields.filter { $0[0] == "v" }
        guard version.count == 1, version[0].count == 2 else { return .failure(.ignored) }
        if version[0][1] != "1" { return .failure(version[0][1].wholeMatch(of: /[1-9][0-9]*/) == nil ? .ignored : .tooNew) }
        guard [[], ["ticket"]].contains(where: { fields.map { $0[0] }.sorted() == ["challenge", "client", "return", "server", "state"] + $0 + ["v"] }) else { return .failure(.ignored) }
        var values: [String: String] = [:]
        for field in fields {
            guard field.count == 2, let value = field[1].removingPercentEncoding else { return .failure(.ignored) }
            values[field[0]] = value
        }
        // Byte by byte, because for Swift two texts can be the same with different bytes.
        func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }
        func isPrintable(_ text: String, upTo most: Int) -> Bool { (1...most).contains(text.utf8.count) && text.utf8.allSatisfy { (0x20...0x7E).contains($0) } }
        let returnAddress = values["return"]!
        guard picked.isReturn(returnAddress) else { return .failure(.ignored) }
        let own = Self.text(of: server), client = values["client"]!, state = values["state"]!, challenge = values["challenge"]!
        guard same(values["server"]!, own) else { return .failure(.otherServer) }
        guard isPrintable(client, upTo: 512), isPrintable(state, upTo: 2048), isPrintable(challenge, upTo: 43),
              challenge.wholeMatch(of: /[A-Za-z0-9_\-]{43}/) != nil else { return .failure(.ignored) }
        if let ticket = values["ticket"], ticket.wholeMatch(of: /[0-9a-f]{32}/) == nil { return .failure(.ignored) }
        return .success(AgentRequest(platform: picked, server: own, returnAddress: returnAddress, client: client, challenge: challenge, state: state, ticket: values["ticket"]))
    }

    private init(platform: WakePlatform, server: String, returnAddress: String, client: String, challenge: String, state: String, ticket: String?) {
        self.platform = platform; self.server = server; self.returnAddress = returnAddress
        self.client = client; self.challenge = challenge; self.state = state; self.ticket = ticket
    }

    public func allowed(code: String) -> URL { answer([("code", code)]) }
    public var refused: URL { answer([("error", "access_denied")]) }

    private func answer(_ first: [(String, String)]) -> URL {
        let fields = (first + [("state", state), ("iss", server)]).map { "\($0)=\(Self.encoded($1))" }
        return URL(string: "\(returnAddress)?\(fields.joined(separator: "&"))")!
    }

    /// Only for texts in ASCII, which all of these are.
    public static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }
}

/// Why an agent couldn't be added or removed.
public enum AgentProblem: Error, Equatable, Sendable, CaseIterable {
    case offline, noServer, serverTooOld, yawnTooOld, otherServer, tooMany, notFinished, notSaved, diskFull
}

/// The page that adds an agent. A click on the agent in Settings or setup opens the way for 10 minutes and for one question.
/// `now` is `clock.steady`.
public struct AgentAdding: Equatable, Sendable {
    public enum Page: Equatable, Sendable {
        case closed, preparing(WakePlatform), steps(WakePlatform, address: String)
        case asking(AgentRequest), finishing(WakePlatform), added(WakePlatform), failed(AgentProblem, WakePlatform)
        /// The user sends the agent its first message, and the agent has woken this Mac.
        case trying(WakePlatform), worked(WakePlatform)
    }
    public static let lasts = 600.0
    public private(set) var page = Page.closed
    private var began = -Double.infinity
    /// The agent that the user left without connecting it, and the last request that Yawn has asked about.
    private var left: WakePlatform?, asked: AgentRequest?

    public init() {}

    public mutating func open(_ platform: WakePlatform, at now: Double) {
        began = now
        (left, asked) = (nil, nil)
        page = .preparing(platform)
    }

    /// The user goes on with the same agent, so the 10 minutes begin again.
    public mutating func goOn(at now: Double) { if case .steps = page, isOpen(at: now) { began = now } }

    public mutating func isReady(address: String) { if case .preparing(let platform) = page { page = .steps(platform, address: address) } }

    /// Whether this sign-in comes from the connector that Yawn has just handed out. The question looks the same for a stranger's
    /// one, so that is ignored. Without a ticket in the address, the server is too old for this, and Yawn can only ask.
    private static func isOwn(_ request: AgentRequest, _ address: String) -> Bool {
        address == AgentRequest.address(of: request.server, ticket: request.ticket) || address.firstMatch(of: /\/mcp\/[0-9a-f]{32}$/) == nil
    }

    /// True if the question is on the page now. False: ignore the link, or `page` says why not.
    public mutating func opened(_ link: URL, server: URL, at now: Double) -> Bool {
        // The user clicked "Connect" at the agent once more. The page that waits for the answer now is the new one.
        if case .asking(let request) = page, request.ticket != nil, isOpen(at: now),
           let new = try? AgentRequest.read(link, server: server, picked: request.platform).get(), new.ticket == request.ticket, new != request {
            page = .asking(new)
            return true
        }
        guard case .steps(let platform, let address) = page, isOpen(at: now) else { return false }
        switch AgentRequest.read(link, server: server, picked: platform) {
        case .success(let request):
            guard Self.isOwn(request, address) else { return false }
            page = .asking(request)
            return true
        case .failure(.ignored): break
        case .failure(.tooNew): page = .failed(.yawnTooOld, platform)
        case .failure(.otherServer): page = .failed(.otherServer, platform)
        }
        return false
    }

    /// Whether Yawn should come to the front for this link, without a new question: the question is still open, the 10 minutes are over,
    /// it is from another connector, perhaps an old Wake Mac, or the user has left this agent, perhaps by mistake, and now tries again in
    /// the browser. The link that got a no gets nothing more.
    /// Whoever took too long may need an hour. Whoever left by mistake is still there, so 10 more minutes are enough. After that, a
    /// link can only be from another web page.
    public func answers(_ link: URL, server: URL, at now: Double) -> Bool {
        switch page {
        case .steps(let platform, let address) where isOpen(at: now): (try? AgentRequest.read(link, server: server, picked: platform).get()).map { !Self.isOwn($0, address) } ?? false
        case .asking(let request): (try? AgentRequest.read(link, server: server, picked: request.platform).get()) == request
        case .failed(.notFinished, let platform) where now - began < 3600: (try? AgentRequest.read(link, server: server, picked: platform).get()) != nil
        case .closed where now - began < 2 * Self.lasts: left.flatMap { try? AgentRequest.read(link, server: server, picked: $0).get() }.map { $0 != asked } ?? false
        default: false
        }
    }

    /// The request to go on with. Nil if there is no question, or the 10 minutes are over.
    public mutating func answer(at now: Double) -> AgentRequest? {
        tick(at: now)
        guard case .asking(let request) = page else { return nil }
        page = .finishing(request.platform)
        asked = request
        return request
    }

    public mutating func allowed() { if case .finishing(let platform) = page { page = .added(platform) } }

    /// The user wants to send the first message, perhaps once more. Returns to which agent.
    public mutating func tries(at now: Double) -> WakePlatform? {
        switch page {
        case .added(let platform), .trying(let platform):
            began = now
            page = .trying(platform)
            return platform
        default: return nil
        }
    }

    /// These agents have woken this Mac at least once.
    public mutating func woke(_ platforms: Set<WakePlatform>) {
        switch page {
        case .added(let platform), .trying(let platform): if platforms.contains(platform) { page = .worked(platform) }
        default: break
        }
    }

    /// Nil: there is nothing to say, because the user chose that.
    public mutating func ended(_ problem: AgentProblem?) {
        guard let problem, let platform else { return close() }
        page = .failed(problem, platform)
    }

    public mutating func close() {
        if page.added == nil, let platform { left = platform }
        page = .closed
    }

    /// Ends what waits for the user after 10 minutes.
    public mutating func tick(at now: Double) {
        guard !isOpen(at: now) else { return }
        switch page {
        case .steps(let platform, _): page = .failed(.notFinished, platform)
        case .asking(let request): page = .failed(.notFinished, request.platform)
        // It is connected all the same. A later wake must not bring Yawn to the front.
        case .trying: page = .closed
        case .closed, .preparing, .finishing, .added, .worked, .failed: break
        }
    }

    private func isOpen(at now: Double) -> Bool { now - began < Self.lasts }

    private var platform: WakePlatform? {
        switch page {
        case .preparing(let platform), .steps(let platform, _), .finishing(let platform), .added(let platform), .trying(let platform), .worked(let platform): platform
        case .asking(let request): request.platform
        case .failed(_, let platform): platform
        case .closed: nil
        }
    }

}

extension AgentAdding.Page {
    /// Something is going on that needs the connection to the server.
    public var isGoingOn: Bool {
        switch self {
        case .preparing, .steps, .asking, .finishing: true
        case .closed, .added, .trying, .worked, .failed: false
        }
    }

    /// The agent that isn't connected yet.
    public var connecting: WakePlatform? {
        switch self {
        case .preparing(let agent), .steps(let agent, _), .finishing(let agent): agent
        case .asking(let request): request.platform
        case .closed, .added, .trying, .worked, .failed: nil
        }
    }

    /// The agent that has just been connected.
    public var added: WakePlatform? {
        switch self {
        case .added(let agent), .trying(let agent), .worked(let agent): agent
        case .closed, .preparing, .steps, .asking, .finishing, .failed: nil
        }
    }

    /// The user went on in the browser on the page `before`, and this is how it ended.
    public func isEnd(of before: Self) -> Bool {
        switch (before, self) {
        case (.finishing, _): !isGoingOn && self != .closed
        case (.trying, .worked): true
        default: false
        }
    }
}

/// The agents' side of the connection to the server.
public protocol WakeAgentLinking: Sendable {
    /// First the current list, then every change. An agent that is still being added isn't on it.
    func agents() -> AsyncStream<[WakeAgent]>
    /// Checks that the server can do this, makes keys if this Mac has none, and connects. Returns the address for the
    /// agent's platform. Throws an `AgentProblem`.
    func prepareForAgents() async throws -> String
    /// Everything after Allow. `open` opens the return address in the browser. Returns once the platform has its key.
    /// Throws an `AgentProblem`, and then no trace of the key is left.
    func add(_ request: AgentRequest, open: @escaping @Sendable (URL) async -> Bool) async throws
    /// The key stops working at once. If this throws, that couldn't be saved.
    func remove(_ id: WakeAgent.ID) async throws
    /// Deletes this Mac's keys, unless an agent was ever added with them or the iPhone has used them. Only for keys that were
    /// made for an agent. Returns whether they are gone.
    func forgetKeysWithoutAgents() async throws -> Bool
    /// False: the connection may be there for the agents, but the iPhone's wake requests are ignored.
    func setPhoneMayWake(_ mayWake: Bool)
}
