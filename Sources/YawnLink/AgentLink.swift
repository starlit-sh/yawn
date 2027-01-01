import Foundation
import YawnCore

/// What `PhoneLink` knows about the agents in the cloud. All of it is behind its lock.
struct AgentState {
    /// Nil until the file was looked for, and while this Mac has no keys.
    var book: AgentBook?
    /// Whether agents.json exists. Without it and outside of a sign-in, the server never hears of agents.
    var hasFile = false
    /// Whether the server was told about an agent that was then given up.
    var hasToldMore = false
    /// When the server last heard of a rest that it should have known, in the clock's `uptime`.
    var toldLimit = -Double.infinity
    var signIn: SignIn?
    var phoneMayWake = true
    var listeners: [UUID: AsyncStream<[WakeAgent]>.Continuation] = [:]

    struct SignIn {
        enum News { case saved, added, failed(AgentProblem), tooLate }
        let key: WakeAgent.ID
        let code: WaitingCode
        let news: AsyncStream<News>.Continuation
    }

    var isUsed: Bool { hasFile || signIn != nil }
    func tell() { let kept = book?.kept ?? []; listeners.values.forEach { $0.yield(kept) } }

    /// Gives up the agent that is being added.
    mutating func end(_ why: SignIn.News) {
        guard let signIn else { return }
        self.signIn = nil
        book?.remove(signIn.key)
        hasToldMore = !hasFile
        signIn.news.yield(why)
    }
}

/// How long `add` waits, in seconds.
struct AgentWaits { var saved = 10.0, added = 150.0, connected = 10.0 }

extension PhoneLink: WakeAgentLinking {

    public func agents() -> AsyncStream<[WakeAgent]> {
        AsyncStream { continuation in
            let id = UUID()
            // Later, for the same reason as in `events`.
            continuation.onTermination = { [weak self] _ in Task { self?.state.withLock { $0.agents.listeners[id] = nil } } }
            Task { [weak self] in
                try? await self?.inOrder { [weak self] in
                    guard let self else { return }
                    // Without the file there is nothing to find out, so the keys aren't read for it.
                    if FileManager.default.fileExists(atPath: agentsFile.path), let secrets = try? current() { readAgents(for: secrets) }
                    state.withLock { state in
                        state.agents.listeners[id] = continuation
                        continuation.yield(state.agents.book?.kept ?? [])
                    }
                }
            }
        }
    }

    public func setPhoneMayWake(_ mayWake: Bool) { state.withLock { $0.agents.phoneMayWake = mayWake } }

    public func prepareForAgents() async throws -> String {
        if state.withLock({ $0.agents.book?.agents.count ?? 0 }) >= AgentLimits.mostAgents { throw AgentProblem.tooMany }
        // First, so that nothing is made for a server that can't do this.
        let server = ownServer ?? usual
        let ticket = try await Server.takesAgents(server) ? try randomBytes(16).hex : nil
        do { try await makeKeys() } catch { throw Self.problem(error) }
        try await waitForConnection()
        return AgentRequest.address(of: AgentRequest.text(of: server), ticket: ticket)
    }

    /// It starts with the keys, and right after sleep it may be gone for a moment. Whoever calls this has turned it on.
    private func waitForConnection() async throws {
        let began = ContinuousClock.now
        while state.withLock({ $0.live == nil }) {
            guard ContinuousClock.now - began < .seconds(waits.connected) else { throw AgentProblem.noServer }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    public func add(_ request: AgentRequest, open: @escaping @Sendable (URL) async -> Bool) async throws {
        let (news, input) = AsyncStream.makeStream(of: AgentState.SignIn.News.self)
        let code: String, key: WakeAgent.ID
        try await waitForConnection()
        do { (code, key) = try await inOrder { [self] in try begin(request, input) } } catch { throw Self.problem(error) }
        do {
            var stages = news.makeAsyncIterator()
            /// What comes first: the next news, or the end of the wait.
            func next(within seconds: Double) async throws -> AgentState.SignIn.News {
                let limit = Task { try await Task.sleep(for: .seconds(seconds)); input.yield(.tooLate) }
                defer { limit.cancel() }
                guard let next = await stages.next() else { throw CancellationError() }     // the user has closed the page
                return next
            }
            switch try await next(within: waits.saved) {
            case .saved: break
            case .added: return
            case .failed(let problem): throw problem
            case .tooLate: throw AgentProblem.noServer
            }
            guard await open(request.allowed(code: code)) else { throw AgentProblem.notFinished }
            let end = ContinuousClock.now + .seconds(waits.added)
            while true {
                switch try await next(within: max(0, (end - .now) / .seconds(1))) {
                case .saved: break       // again, on a new connection
                case .added: return
                case .failed(let problem): throw problem
                case .tooLate: throw AgentProblem.notFinished
                }
            }
        } catch {
            // The agent may have been added at this very moment. Then it stays, and that is what the user hears too.
            let wasAdded = state.withLock { state in
                if state.agents.signIn?.key == key {
                    state.agents.end(.tooLate)
                    tellServer(&state)
                }
                return state.agents.book?.kept.contains { $0.id == key } == true
            }
            if !wasAdded { throw error }
        }
    }

    /// Only used inside `inOrder`. Returns the code for the platform.
    private func begin(_ request: AgentRequest, _ news: AsyncStream<AgentState.SignIn.News>.Continuation) throws -> (code: String, key: WakeAgent.ID) {
        guard let secrets = try current() else { throw AgentProblem.noServer }
        guard request.server == AgentRequest.text(of: ownServer ?? usual) else { throw AgentProblem.otherServer }
        readAgents(for: secrets)
        let id = AgentBook.id(of: secrets), salt = try randomBytes(32).hex, new = NewAgentKey(id: id, codeRandom: try randomBytes(32).hex, salt: salt)
        try state.withLock { state in
            guard state.live != nil else { throw AgentProblem.noServer }
            guard state.agents.signIn == nil else { throw AgentProblem.notFinished }
            try state.agents.book?.add(new.keyHash, request.platform, now: Date(timeIntervalSince1970: clock.now()))
            state.agents.signIn = .init(key: new.keyHash, code: WaitingCode(request, hash: new.codeHash, salt: salt, until: clock.uptime + 120), news: news)
            tellServer(&state)
        }
        return (new.code, new.keyHash)
    }

    public func remove(_ id: WakeAgent.ID) async throws {
        // Not `inOrder`, where it could have to wait for iCloud Drive.
        let failure: (any Error)? = state.withLock { state in
            guard state.agents.book?.kept.contains(where: { $0.id == id }) == true else { return nil }
            state.agents.book?.remove(id)
            log("agent removed")
            let failure = saveAgents(&state)
            tellServer(&state)
            state.agents.tell()
            return failure
        }
        if let failure { throw Self.problem(failure) }
    }

    public func forgetKeysWithoutAgents() async throws -> Bool {
        if state.withLock({ $0.agents.isUsed }) { return false }
        return try await unpairIfUnused()
    }

    private static func problem(_ error: any Error) -> any Error {
        if error is AgentProblem || error is CancellationError { return error }
        return DiskIsFull.caused(error) ? AgentProblem.diskFull : AgentProblem.notSaved
    }

    // MARK: For PhoneLink

    /// Whether the keys are needed for more than the iPhone.
    var agentsNeedKeys: Bool { state.withLock { $0.agents.signIn != nil || $0.agents.book?.agents.isEmpty == false } }

    /// Reads agents.json for the keys that count now, and deletes it if it belongs to other ones. Only used inside `inOrder`.
    func readAgents(for secrets: Secrets?) {
        let id = secrets.map(AgentBook.id), saved = try? Data(contentsOf: agentsFile)
        state.withLock { state in
            if let id, state.agents.book?.id == id { return }
            state.agents.end(.failed(.notFinished))
            let had = state.agents.book?.kept ?? []
            state.agents.book = id.map { AgentBook(id: $0, saved: saved) }
            struct Owner: Decodable { let id: String }
            // Also if Yawn was stopped while it changed the keys, or came to this Mac with a backup.
            let isOurs = id != nil && saved.map { (try? JSONDecoder().decode(Owner.self, from: $0))?.id ?? id == id } == true
            if saved != nil, !isOurs { try? FileManager.default.removeItem(at: agentsFile) }
            (state.agents.hasFile, state.agents.hasToldMore) = (isOurs, false)
            if had != state.agents.book?.kept ?? [] { state.agents.tell() }
        }
    }

    /// Returns what went wrong.
    @discardableResult private func saveAgents(_ state: inout State) -> (any Error)? {
        do {
            guard let data = try state.agents.book?.data() else { return nil }
            let folder = agentsFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let descriptor = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw PhoneLinkError.cannotSave(errno) }
            defer { close(descriptor) }
            try PrivateFile.write(data, to: agentsFile.lastPathComponent, in: descriptor)
            state.agents.hasFile = true
            return nil
        } catch { return error }
    }

    /// Sends the list, but never for someone who has no agents and never had one.
    func tellServer(_ state: inout State, isNew: Bool = false) {
        if isNew { state.agents.hasToldMore = false }       // this connection doesn't know anything yet
        guard state.agents.isUsed || state.agents.hasToldMore, state.agents.book != nil else { return }
        let now = Date(timeIntervalSince1970: clock.now())
        state.agents.book?.settle(now: now)
        if let list = state.agents.book?.list(now: now, code: state.agents.signIn?.code, uptime: clock.uptime) { state.connection?.send(list) }
        if state.agents.signIn == nil { state.agents.hasToldMore = false }
    }

    /// The platform has its key.
    private func added(_ state: inout State) {
        guard let signIn = state.agents.signIn else { return }
        state.agents.book?.keep(signIn.key)
        if let failure = saveAgents(&state) {
            state.agents.end(.failed(Self.problem(failure) as? AgentProblem ?? .notSaved))
        } else {
            state.agents.signIn = nil
            log("agent added")
            signIn.news.yield(.added)
            state.agents.tell()
        }
        tellServer(&state)
    }

    /// For a message about an agent. Returns false if it was useless. `isHeld`: whether the
    /// Mac is still held awake, if that was already asked.
    func heard(_ message: AgentMessage, _ state: inout State, key: String, isHeld: Bool? = nil) -> Bool {
        guard state.agents.isUsed else {
            log("ignored something")
            return false
        }
        switch message {
        case .codeSaved(let code), .added(let code):
            guard let signIn = state.agents.signIn, Proof.same(signIn.code.hash, code) else {
                log("ignored something")
                return false
            }
            if case .added = message { added(&state) } else { signIn.news.yield(.saved) }
            return true
        case .wake(let agentKey, let nonce):
            let now = Date(timeIntervalSince1970: clock.now())
            if isHeld == nil, let last = state.agents.book?.lastWake(agentKey, now: now), let ask = state.answer {
                Task { [weak self] in
                    let isAwake = await ask(.agentWake(last.at, last.agent)).awake
                    guard let self else { return }
                    self.state.withLock { state in
                        guard state.key == key else { return }
                        let isThere = state.agents.book?.agents.contains { $0.id == last.agent.id } == true
                        if isThere, isAwake, last.isEnough { answer(nonce, .awake, &state) } else { _ = heard(message, &state, key: key, isHeld: isAwake) }
                    }
                }
                return true
            }
            switch state.agents.book?.check(agentKey, now: now, isHeld: isHeld ?? false) ?? .unknown {
            case .unknown:
                log("agent unknown")
                answer(nonce, .unknown, &state)
                return false
            case .limit:
                log("agent limit")
                answer(nonce, .limit, &state)
                // An honest server hardly ever sends this, because it knows how long an agent has to rest. If the Mac's clock was set
                // back meanwhile, it doesn't, and hears it again.
                if clock.uptime - state.agents.toldLimit > 60 { state.agents.toldLimit = clock.uptime; tellServer(&state) }
                return false
            case .wake(let agent, let date, let isNew):
                log("agent wake")
                if state.agents.signIn?.key == agent.id { added(&state) }       // so the platform does have the key
                guard state.agents.book?.agents.contains(where: { $0.id == agent.id }) == true else {
                    answer(nonce, .unknown, &state)
                    return true
                }
                if isNew { saveAgents(&state); state.agents.tell() }
                let wake = PhoneEvent.agentWake(date, agent)
                guard let ask = state.answer else { return true }
                // Told first, so the app can hold the Mac awake while the answer is made.
                state.tell(wake)
                Task { [weak self] in
                    let reply = await ask(wake), isAwake = reply.awake
                    guard let self else { return }
                    self.state.withLock { state in
                        guard state.key == key else { return }      // there are new secrets now
                        let isThere = state.agents.book?.agents.contains { $0.id == agent.id } == true
                        answer(nonce, !isThere ? .unknown : isAwake ? .awake : .no, &state)
                        if isNew, reply.refused == true {
                            state.agents.book?.refuse(agent.id, at: date)
                            saveAgents(&state); state.agents.tell()
                        }
                        if isNew, state.agents.book?.agents.first(where: { $0.id == agent.id })?.rest(now: now) ?? 0 > 0 { tellServer(&state) }
                    }
                }
            }
            return true
        }
    }

    private func answer(_ nonce: String, _ result: AgentMessage.Result, _ state: inout State) { state.connection?.send(AgentMessage.reply(to: nonce, result), counts: false) }
}
