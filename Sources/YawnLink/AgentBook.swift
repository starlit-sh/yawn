import CryptoKit
import Foundation
import YawnCore

// The agents in the cloud that may wake this Mac: their keys, the file with them, and the messages about them.
// See docs/relay-protocol.md.

/// For everything about agents. Each use has a prefix of its own, so that one hash can never stand for another.
func agentHash(_ prefix: String, _ text: String) -> String { SHA256.hash(data: Data("\(prefix)\n\(text)".utf8)).hex }

/// One agent's key, and the one-time code that it is made from. The platform gets the code through the browser and the salt
/// from the server, so neither the browser nor the server alone ever has the key.
struct NewAgentKey {
    let code: String, codeHash: String, keyHash: String

    init(id: String, codeRandom: String, salt: String) {
        code = "yawn1c.\(id).\(codeRandom)"
        codeHash = agentHash("yawn-agent-code", code)
        keyHash = agentHash("yawn-agent", "yawn1.\(id).\(agentHash("yawn-agent-key", "\(code)\n\(salt)"))")
    }
}

/// What the server needs to swap the code for the key once.
struct WaitingCode: Equatable {
    let hash, salt, challenge, client, returnAddress: String
    /// By `clock.uptime`.
    let until: Double

    init(_ request: AgentRequest, hash: String, salt: String, until: Double) {
        self.hash = hash; self.salt = salt; self.until = until
        challenge = request.challenge
        client = agentHash("yawn-agent-client", request.client)
        returnAddress = agentHash("yawn-agent-return", request.returnAddress)
    }
}

/// agents.json and the checks. A value, so tests need no file.
struct AgentBook: Equatable {
    /// Which of this Mac's keys for the iPhone the agents belong to. With other ones they are gone.
    let id: String
    /// Everyone who may wake this Mac, also the one that is being added now.
    private(set) var agents: [WakeAgent] = []
    /// The agent that is being added now. It isn't saved.
    private(set) var unsure: WakeAgent.ID?
    var kept: [WakeAgent] { agents.filter { $0.id != unsure } }

    enum Answer: Equatable { case unknown, limit, wake(WakeAgent, at: Date, isNew: Bool) }

    static func id(of secrets: Secrets) -> String { agentHash("yawn-id", secrets.pass) }

    private struct File: Codable {
        struct Agent: Codable { let id: String, platform: WakePlatform, added: Double, wakes: [Double], until: Double?, refused: [Double]? }
        var v = 1
        let id: String, agents: [Agent]
    }

    /// Empty if the file belongs to other keys, can't be read or comes from a later version.
    init(id: String, saved: Data?) {
        self.id = id
        guard let file = saved.flatMap({ try? JSONDecoder().decode(File.self, from: $0) }), file.v == 1, file.id == id else { return }
        agents = file.agents.prefix(AgentLimits.mostAgents).filter { Self.isHash($0.id) }.map {
            var agent = WakeAgent(id: $0.id, platform: $0.platform, added: Date(timeIntervalSince1970: $0.added), wakes: $0.wakes.map(Date.init(timeIntervalSince1970:)),
                      until: $0.until.map(Date.init(timeIntervalSince1970:)))
            agent.refused = ($0.refused ?? []).map(Date.init(timeIntervalSince1970:))
            return agent
        }
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(File(id: id, agents: kept.map {
            .init(id: $0.id, platform: $0.platform, added: $0.added.timeIntervalSince1970, wakes: $0.wakes.map(\.timeIntervalSince1970),
                  until: $0.until?.timeIntervalSince1970, refused: $0.refused.isEmpty ? nil : $0.refused.map(\.timeIntervalSince1970))
        }))
    }

    /// The whole decision about a wake. Every one that is accepted counts, even if the heat then says no, because it
    /// woke the Mac. Only after a low battery, `refuse` takes it back. `isHeld`: the Mac is still held awake, so the 15 minutes
    /// begin when the time before is over. Each wake that counts is 15 minutes, however the calls come, so a key can't get more than that out of the limits.
    mutating func check(_ key: String, now: Date, isHeld: Bool = false) -> Answer {
        guard let index = index(of: key) else { return .unknown }
        settle(now: now)
        if let last = agents[index].wakes.max(), now.timeIntervalSince(last) < AgentLimits.sameWake { return .wake(agents[index], at: last, isNew: false) }
        guard agents[index].rest(now: now) == 0 else { return .limit }
        let end = agents[index].end
        agents[index].wakes = agents[index].wakes.filter { now.timeIntervalSince($0) < 86_400 } + [now]
        agents[index].until = (isHeld ? max(now, end ?? now) : now) + AgentLimits.minutes * 60
        return .wake(agents[index], at: now, isNew: true)
    }

    /// The battery was too low for this wake, so the Mac wasn't held awake for it. It still woke the Mac for a moment, so these
    /// have limits too, but a wake for later isn't used up.
    mutating func refuse(_ id: WakeAgent.ID, at date: Date) {
        guard let index = agents.firstIndex(where: { $0.id == id }), agents[index].wakes.contains(date) else { return }
        agents[index].wakes.removeAll { $0 == date }
        // Asked again within a minute, it is the same one, as with a wake that counts.
        if agents[index].refused.max().map({ date.timeIntervalSince($0) >= AgentLimits.sameWake }) ?? true {
            agents[index].refused = agents[index].refused.filter { date.timeIntervalSince($0) < 86_400 } + [date]
        }
        agents[index].until = date
    }

    /// The last wake, if its time isn't over. `isEnough`: this call is the same wake in case the Mac is still held awake.
    /// Changes nothing.
    func lastWake(_ key: String, now: Date) -> (agent: WakeAgent, at: Date, isEnough: Bool)? {
        guard let index = index(of: key), let last = agents[index].wakes.max(), let end = agents[index].end else { return nil }
        let age = now.timeIntervalSince(last), left = end.timeIntervalSince(now)
        let isEnough = age < AgentLimits.sameWakeIfAwake || left >= AgentLimits.minutes * 60
        // Without a wake left, the answer is clear.
        guard age >= AgentLimits.sameWake, left > 0, isEnough || agents[index].rest(now: now) == 0 else { return nil }
        return (agents[index], last, isEnough)
    }

    /// If the clock was set back, wakes from the future count as now. Changed here, so that they grow old from now on.
    /// Otherwise a clock that was wrong once could keep an agent out for years.
    mutating func settle(now: Date) {
        for i in agents.indices where agents[i].wakes.contains(where: { $0 > now }) {
            agents[i].until = agents[i].end.map { min($0, now + AgentLimits.minutes * 60) }
            agents[i].wakes = agents[i].wakes.map { min($0, now) }
        }
        for i in agents.indices { agents[i].refused = agents[i].refused.map { min($0, now) } }
    }

    /// Takes the same time for each key of the right form, whether and where it is on the list.
    private func index(of key: String) -> Int? {
        guard key.utf8.count == 135, let match = key.wholeMatch(of: /yawn1\.([0-9a-f]{64})\.[0-9a-f]{64}/) else { return nil }
        let isOurs = Proof.same(String(match.1), id), hash = agentHash("yawn-agent", key)
        var found: Int?
        for (i, agent) in agents.enumerated() where Proof.same(agent.id, hash) { found = i }
        return isOurs ? found : nil
    }

    /// Not for good until `keep`.
    mutating func add(_ hash: String, _ platform: WakePlatform, now: Date) throws {
        guard agents.count < AgentLimits.mostAgents else { throw AgentProblem.tooMany }
        agents.append(WakeAgent(id: hash, platform: platform, added: now))
        unsure = hash
    }

    /// The platform has its key.
    mutating func keep(_ hash: String) { if unsure == hash { unsure = nil } }

    mutating func remove(_ hash: String) {
        agents.removeAll { $0.id == hash }
        keep(hash)
    }

    /// The message with the list for the server. The times in it are durations, because its clock may differ from this one.
    func list(now: Date, code: WaitingCode? = nil, uptime: Double = 0) -> String {
        struct Message: Encodable {
            struct Key: Encodable { let h: String, rest: Int }
            struct Code: Encodable { let h, salt, challenge, client, `return`: String, left: Int }
            var t = "agents", v = 1
            let keys: [Key], code: Code?
        }
        let left = code.map { Int(min(120, ($0.until - uptime).rounded(.up))) } ?? 0
        let message = Message(keys: agents.map { .init(h: $0.id, rest: min(86_400, Int($0.rest(now: now).rounded(.up)))) },
                              code: left < 1 ? nil : code.map { .init(h: $0.hash, salt: $0.salt, challenge: $0.challenge, client: $0.client, return: $0.returnAddress, left: left) })
        return text(of: message)
    }

    private static func isHash(_ text: String) -> Bool { text.utf8.count == 64 && text.wholeMatch(of: /[0-9a-f]{64}/) != nil }
}

/// Everything about agents that the server can say. Nothing else is accepted, and nothing else in a message is looked at.
/// All that can come of it is a wake.
enum AgentMessage: Equatable {
    case wake(key: String, nonce: String), codeSaved(String), added(String)

    init?(_ text: String) {
        struct Message: Decodable { let t: String, key, nonce, code: String? }
        guard text.utf8.count <= 1024, let message = try? JSONDecoder().decode(Message.self, from: Data(text.utf8)) else { return nil }
        switch (message.t, message.key, message.nonce, message.code) {
        case ("agent-wake", let key?, let nonce?, _) where nonce.utf8.count == 32 && nonce.wholeMatch(of: /[0-9a-f]{32}/) != nil: self = .wake(key: key, nonce: nonce)
        case ("agents-ok", _, _, let code?): self = .codeSaved(code)
        case ("agent-added", _, _, let code?): self = .added(code)
        default: return nil
        }
    }

    enum Result: String, Encodable { case awake, no, limit, unknown }

    static func reply(to nonce: String, _ result: Result) -> String {
        struct Reply: Encodable { var t = "agent-reply"; let nonce: String, result: Result }
        return YawnLink.text(of: Reply(nonce: nonce, result: result))
    }
}

/// Only for these small messages, which can always be encoded.
private func text(of message: some Encodable) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return (try? encoder.encode(message)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
}
