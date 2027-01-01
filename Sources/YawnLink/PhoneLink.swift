import Foundation
import os
import YawnCore

public enum PhoneLinkError: LocalizedError, Equatable {
    /// The server must use https, unless it runs on this Mac.
    case badRelay
    /// The secrets can't be read, saved or made. The number is macOS's error code.
    case cannotSave(Int32)
    /// The pairing file in iCloud Drive holds another Mac's key. Only `pair(takingOver: true)` replaces it.
    case pairedWithAnotherMac
    /// There is no Shortcuts folder in iCloud Drive.
    case noShortcutsFolder
    /// macOS doesn't let Yawn into iCloud Drive, for example because the user said no.
    case folderNotAllowed

    /// Shown to the user as it is.
    public var errorDescription: String? {
        switch self {
        case .badRelay: "This copy of Yawn isn't complete. Download it again."
        case .cannotSave: "macOS didn't let Yawn save the pairing. Restart your Mac, then try again."
        case .pairedWithAnotherMac: "Your iPhone already wakes another Mac. Use this Mac instead, or keep the other one."
        case .noShortcutsFolder: "Turn on iCloud Drive in System Settings, open the Shortcuts app once, then try again."
        case .folderNotAllowed: "Allow Yawn to use iCloud Drive in System Settings, under Privacy & Security, then try again."
        }
    }
}

/// This Mac's side of waking it from the iPhone: pairing, the connection to the server and the checks on what arrives.
public final class PhoneLink: PhoneLinking {
    /// A message that was accepted, and what was answered once that is known.
    struct Answered {
        let message: Data, at: Double
        var answer: String?
    }

    struct State {
        var connection: Connection?
        /// The key that `connection` was started with.
        var key: String?
        var answer: (@Sendable (PhoneEvent) async -> PhoneReply)?
        /// Nil until it is read from disk, and after unpairing.
        var check: MessageCheck?
        var answered: [Answered] = []
        /// Nil while disconnected.
        var live: LiveConnection?
        var isPaired: Bool?
        /// Goes up with every `connect`, so an older plan to try again does nothing.
        var turn = 0
        var listeners: [UUID: AsyncStream<PhoneEvent>.Continuation] = [:]
        var liveListeners: [UUID: AsyncStream<LiveConnection?>.Continuation] = [:]
        /// The agents in the cloud, see AgentLink.swift.
        var agents = AgentState()

        func tell(_ event: PhoneEvent) { listeners.values.forEach { $0.yield(event) } }
        mutating func set(_ new: LiveConnection?) {
            live = new
            tell(.connected(new != nil))
            liveListeners.values.forEach { $0.yield(new) }
        }
    }

    /// Yawn's server. The user may have chosen another one.
    let usual: URL
    private let own: OSAllocatedUnfairLock<URL?>
    /// The address of the user's own server. Missing or empty while Yawn's is used.
    private let ownFile: URL
    private var relay: URL { ownServer ?? usual }
    private let region: String?, folder: URL, history: URL
    let agentsFile: URL
    /// `next` holds new secrets until the pairing file has them. See `current`.
    private let store: any SecretStore, next: any SecretStore, anchors: [SecCertificate]?, readAgain: Double
    let clock: Clock, waits: AgentWaits
    let log: @Sendable (String) -> Void
    let state = OSAllocatedUnfairLock(initialState: State())
    /// Pairing, starting and stopping, one after the other.
    private let queue = DispatchQueue(label: "Yawn iPhone link", qos: .userInitiated)
    private static let lane = "main"
    /// How long answers are kept to repeat them, and how many. The server may send a request again within 20 s, and it
    /// passes on at most 6 a minute.
    private static let keepAnswers = (seconds: 60.0, count: 10)

    /// Without a `region`, the server's part for this Mac runs near whoever connects first, which is this Mac.
    /// `pairingFolder` is the Shortcuts folder in iCloud Drive. It must already exist. `supportFolder` is Yawn's own
    /// folder, for the secrets, the user's own server and the state of `MessageCheck`.
    public convenience init(relay: URL, region: String? = nil, pairingFolder: URL,
                            supportFolder: URL = .applicationSupportDirectory.appending(path: "Yawn")) throws {
        try self.init(relay: relay, region: region, pairingFolder: pairingFolder, supportFolder: supportFolder,
                      store: FileStore(folder: supportFolder), next: FileStore(folder: supportFolder, name: FileStore.nextName))
    }

    init(relay: URL, region: String? = nil, pairingFolder: URL, supportFolder: URL, store: any SecretStore, next: any SecretStore, clock: Clock = Clock(),
         anchors: [SecCertificate]? = nil, readAgain: Double = 60, waits: AgentWaits = AgentWaits(), log: @escaping @Sendable (String) -> Void = macOSLog) throws {
        guard relay.scheme == "https" && relay.host() != nil || relay.scheme == "http" && relay.host() == "127.0.0.1" else {
            throw PhoneLinkError.badRelay
        }
        usual = relay; self.region = region; folder = pairingFolder
        ownFile = supportFolder.appending(path: "server.txt")
        own = .init(initialState: (try? String(contentsOf: ownFile, encoding: .utf8)).flatMap(Server.address))
        self.store = store; self.next = next; self.clock = clock; self.anchors = anchors; self.readAgain = readAgain; self.waits = waits; self.log = log
        agentsFile = supportFolder.appending(path: "agents.json")
        history = supportFolder.appending(path: "messages.json")
    }

    deinit { state.withLock { $0.connection?.stop() } }

    // MARK: Pairing

    /// Reads the saved secrets from disk until that has worked once.
    public var isPaired: Bool {
        if let known = state.withLock({ $0.isPaired }) { return known }
        guard let found = try? store.load() != nil else { return false }
        return state.withLock { state in
            let answer = state.isPaired ?? found
            state.isPaired = answer
            return answer
        }
    }

    /// Whether there are surely no secrets. `isPaired` is also false while they can't be read.
    public var hasNoKeys: Bool { !isPaired && state.withLock { $0.isPaired == false } }

    /// Writes the pairing file, which the shared Wake Mac shortcut reads, and makes the secrets first if there are none.
    ///
    /// `replacing` makes new secrets. The user's own iPhone goes on working if it has the shared shortcut, because that
    /// reads the file each time it runs. A copy of the old secrets is refused from the moment this starts.
    ///
    /// Throws `pairedWithAnotherMac` if the file belongs to another Mac, unless `takingOver`.
    public func pair(replacing: Bool = false, takingOver: Bool = false) async throws {
        try await inOrder { [self] in
            let old = try current()
            if !takingOver, let key = try PairingFile.key(in: folder), key != old?.key { throw PhoneLinkError.pairedWithAnotherMac }
            var secrets = try replacing ? .random() : old ?? .random()
            let isNew = secrets.key != old?.key
            secrets.hasFile = true
            let base = relay.absoluteString.trimmingCharacters(in: ["/"])
            let file = PairingFile(url: base, key: secrets.key, pass: secrets.pass, region: region ?? "", lane: Self.lane)
            if isNew { state.withLock { disconnect(&$0) } }
            do {
                if isNew { try next.save(secrets) } else if secrets != old { try store.save(secrets) }
                try file.write(to: folder)
                if isNew { _ = try current() }
            } catch {
                if !isNew, let old, secrets != old { try? store.save(old) }     // there still is no file
                if isNew { connect() }      // with whichever secrets the file has now
                throw error
            }
            // `current` may just have found that newer secrets count than the ones of the open
            // connection. Then this connects again.
            connect(for: secrets)
        }
    }

    /// Makes the secrets if there are none, for a Wake Mac shortcut that has them inside. `replacing` makes new ones.
    ///
    /// This doesn't add a pairing file. But if this Mac already has one, new secrets go in there too.
    /// Returns whether there is one.
    @discardableResult public func makeKeys(replacing: Bool = false) async throws -> Bool {
        let hasFile = try await inOrder { [self] in
            guard let old = try current(), old.hasFile else { return false }
            return switch PairingFile.presence(in: folder) {
            case .here: (try? PairingFile.key(in: folder)) == old.key       // false if it is damaged or another Mac has taken it over
            case .missing: false
            case .notDownloaded, .unknown: true
            }
        }
        if hasFile, replacing {
            try await pair(replacing: true)
            return true
        }
        try await inOrder { [self] in
            let old = try current()
            var secrets = try replacing ? .random() : old ?? .random()
            let isNew = secrets.key != old?.key
            secrets.hasFile = hasFile
            if isNew { state.withLock { disconnect(&$0) } }
            if secrets != old {
                do { try store.save(secrets) } catch {
                    if isNew { connect() }
                    throw error
                }
                try next.delete()
            }
            if isNew { forgetMessages() }
            connect(for: secrets)
        }
        return hasFile
    }

    /// Nil while this Mac uses Yawn's server.
    public var ownServer: URL? { own.withLock { $0 } }

    /// Moves to another server, or back to Yawn's if `server` is nil. Check the address with `server(at:)` first. This
    /// also deletes the secrets: Wake Mac has the old server's address inside, so the iPhone has to be set up again. If
    /// this fails, the server stays as it was.
    public func use(_ server: URL?) async throws {
        try await inOrder { [self] in
            // Save the new address before the secrets are deleted, but only put that file in place afterwards. Otherwise,
            // if Yawn was stopped in between, it would wait at the new server for an iPhone that still uses the old one.
            let new = ownFile.appendingPathExtension("new")
            do {
                try FileManager.default.createDirectory(at: ownFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try Data((server?.absoluteString ?? "").utf8).write(to: new)
                try removePairing()
                guard rename(new.path, ownFile.path) == 0 else { throw PhoneLinkError.cannotSave(errno) }
            } catch {
                try? FileManager.default.removeItem(at: new)
                throw error
            }
            own.withLock { $0 = server }
        }
    }

    /// Only used inside `inOrder`.
    private func connect(for secrets: Secrets) {
        let isConnecting = state.withLock { $0.isPaired = true; return $0.connection != nil && $0.key == secrets.key }
        if !isConnecting { connect() }
    }

    /// What goes into a shortcut that needs no pairing file.
    func inside() async throws -> (address: String, key: String, pass: String) {
        try await inOrder { [self] in
            guard let secrets = try current() else { throw PhoneLinkError.cannotSave(ENOENT) }
            return (relay.absoluteString.trimmingCharacters(in: ["/"]), secrets.key, secrets.pass)
        }
    }

    /// The messages that were accepted with the old secrets say nothing about new ones.
    private func forgetMessages() {
        state.withLock { state in
            state.check = MessageCheck(now: clock.now())
            state.answered = []
            save(state.check)
        }
    }

    /// The secrets that count now. If Yawn was stopped while it replaced them, the pairing file decides, because the
    /// iPhone uses what is in there. If there is no file, for example because iCloud Drive is off, the old secrets
    /// count, and the new ones are kept until there is a file again.
    ///
    /// Only used inside `inOrder`.
    func current() throws -> Secrets? {
        if let new = try next.load() {
            PairingFile.removeUnfinished(in: folder)
            guard let key = try PairingFile.key(in: folder) else { return try store.load() }
            if key == new.key {
                try store.save(new)
                forgetMessages()
            }
            try next.delete()
        }
        return try store.load()
    }

    /// Disconnects and deletes the secrets and this Mac's pairing file, but never another Mac's file. Safe to call
    /// again. Returns whether the iPhone was set up for this Mac until now, or nil if Yawn can't tell, for example
    /// because iCloud Drive is off.
    @discardableResult public func unpair() async throws -> Bool? { try await inOrder { [self] in try removePairing() } }

    /// Like `unpair`, but does nothing if a wake request was accepted since the secrets were made, or if an agent needs them.
    /// Returns whether they are gone.
    public func unpairIfUnused() async throws -> Bool {
        try await inOrder { [self] in
            readAgents(for: try current())      // not done yet if Yawn was only just opened
            if agentsNeedKeys { return false }
            // `handle` uses the same lock. So a wake request either came first, and the secrets stay, or it is ignored.
            let (isUsed, check) = state.withLock { state in
                // `check` is still nil if Yawn was only just opened.
                let check = state.check ?? MessageCheck(saved: try? Data(contentsOf: history), now: clock.now())
                guard !check.hasAccepted else { return (true, check) }
                state.check = nil
                return (false, check)
            }
            if isUsed { return false }
            do { try removePairing() } catch {
                state.withLock { if $0.isPaired != false { $0.check = check } }
                throw error
            }
            return true
        }
    }

    /// Only used inside `inOrder`.
    @discardableResult private func removePairing() throws -> Bool? {
        // Delete the pairing file first: without the saved key, Yawn couldn't tell whose file it is. If this Mac has no
        // pairing file, leave iCloud Drive alone, because macOS may ask the user for permission.
        let secrets = try current(), ours = secrets?.key, hasFile = secrets?.hasFile == true
        let now = try hasFile ? PairingFile.key(in: folder) : ours
        if hasFile, let now, now == ours {
            try FileManager.default.removeItem(at: folder.appending(path: PairingFile.name))
            PairingFile.removeUnfinished(in: folder)
        }
        try next.delete()
        try store.delete()
        state.withLock { $0.isPaired = false; $0.check = nil; $0.answered = [] }
        connect()
        do { try FileManager.default.removeItem(at: history) } catch CocoaError.fileNoSuchFile {}
        return now.map { $0 == ours }
    }

    /// Whether the iPhone still wakes this Mac, because another Mac may have taken over the pairing file. `missing`
    /// also means a damaged file.
    ///
    /// `unknown` means that Yawn can't tell, for example because the file isn't downloaded yet, or because this Mac's
    /// new secrets aren't in it yet. In the first case this starts the download. It changes nothing else.
    public func owner() async -> ButtonOwner { await owner(presence: PairingFile.presence) }

    func owner(presence: @escaping @Sendable (URL) -> PairingFile.Presence) async -> ButtonOwner {
        (try? await inOrder { [self] in
            // Without secrets of its own, this Mac leaves iCloud Drive alone. See `removePairing`.
            guard let secrets = try store.load(), try next.load() == nil else { return .unknown }
            guard secrets.hasFile else { return .thisMac }
            let ours = secrets.key
            switch presence(folder) {
            case .here: return try PairingFile.key(in: folder).map { $0 == ours ? .thisMac : .anotherMac } ?? .missing
            case .missing: return .missing
            case .notDownloaded:
                try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appending(path: PairingFile.name))   // for the next look
                return .unknown
            case .unknown: return .unknown
            }
        }) ?? .unknown
    }

    /// Runs one change at a time, away from the caller's thread: iCloud Drive can be slow.
    func inOrder<Answer: Sendable>(_ work: @escaping @Sendable () throws -> Answer) async throws -> Answer {
        try await withCheckedThrowingContinuation { done in
            queue.async {
                done.resume(with: Result(catching: work).mapError { error in
                    if case PhoneLinkError.cannotSave(let reason) = error, DiskIsFull.isReason(reason) { return DiskIsFull() }
                    return DiskIsFull.caused(error) ? DiskIsFull() : error
                })
            }
        }
    }

    // MARK: PhoneLinking

    public func events() -> AsyncStream<PhoneEvent> {
        AsyncStream { continuation in
            let id = UUID()
            // Later, because Swift holds a lock of the cancelled task here. Whoever tells it something has both locks, in the
            // other order, and then neither would ever go on.
            continuation.onTermination = { [weak self] _ in Task { self?.state.withLock { $0.listeners[id] = nil } } }
            state.withLock {
                $0.listeners[id] = continuation
                continuation.yield(.connected($0.live != nil))
            }
        }
    }

    /// The connection that is up, or nil while there is none. Sends the current value first, then every change.
    public func liveConnections() -> AsyncStream<LiveConnection?> {
        AsyncStream { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in Task { self?.state.withLock { $0.liveListeners[id] = nil } } }
            state.withLock {
                $0.liveListeners[id] = continuation
                continuation.yield($0.live)
            }
        }
    }

    /// If there are no secrets yet, Yawn connects as soon as `pair` or `makeKeys` has made them.
    public func start(answer: @escaping @Sendable (PhoneEvent) async -> PhoneReply) async {
        try? await inOrder { [self] in
            state.withLock { $0.answer = answer }
            connect()
        }
    }

    public func stop() async {
        try? await inOrder { [self] in
            state.withLock { $0.answer = nil }
            connect()
        }
    }

    /// Starts a check of the connection, or a new attempt if it is down. For right before the Mac is allowed to sleep.
    public func check() { state.withLock { $0.connection?.check() } }

    /// For tests: looks at the clock now instead of at the next tick.
    func poke() { state.withLock { $0.connection?.poke() } }

    private func save(_ check: MessageCheck?) {
        try? FileManager.default.createDirectory(at: history.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(check).write(to: history, options: .atomic)
    }

    /// Replaces the current connection with one for the current secrets, or with none after `stop` or without secrets.
    /// Only used inside `inOrder`.
    private func connect(failures: Int = 0) {
        let secrets: Secrets?, failed: Bool
        do { (secrets, failed) = (try current(), false) } catch { (secrets, failed) = (nil, true) }
        let relay = relay, turn = state.withLock { state in
            state.turn += 1
            return state.turn
        }
        if !failed { readAgents(for: secrets) }
        // Try again later in two cases. If the secrets couldn't be read, there may still be some. And if new ones still
        // wait for the pairing file, the iPhone may no longer have the old ones.
        if failed || (try? next.load()) != nil {
            // Time asleep counts towards this wait, so after a long sleep this runs right away.
            queue.asyncAfter(wallDeadline: .now() + min(3600, readAgain * pow(2, Double(failures)))) { [weak self] in
                guard let self, self.state.withLock({ $0.turn == turn && $0.answer != nil }) else { return }
                connect(failures: failures + 1)
            }
        }
        state.withLock { state in
            disconnect(&state)
            if !failed { state.isPaired = secrets != nil }
            guard state.answer != nil, let secrets else { return }
            if state.check == nil {
                state.check = MessageCheck(saved: try? Data(contentsOf: history), now: clock.now())
                save(state.check)
            }
            let address = Connection.Address(url: relay, lane: Self.lane, region: region, pass: secrets.pass, anchors: anchors)
            let id = Box()
            let connection = Connection(address, clock: clock, log: log) { [weak self] in self?.handle($0, from: id, key: secrets.key) ?? false }
            id.connection = connection
            (state.connection, state.key) = (connection, secrets.key)
            connection.start()
        }
    }

    /// From here on, messages that still arrive over the old connection are ignored.
    private func disconnect(_ state: inout State) {
        state.connection?.stop()
        state.connection = nil
        if state.live != nil { state.set(nil) }
    }

    /// For a message, returns false if it was useless: not genuine, or a repeat.
    private func handle(_ event: Connection.Event, from id: Box, key: String) -> Bool {
        state.withLock { state in
            // This connection was just replaced, so nothing that comes from it counts.
            guard let connection = state.connection, connection === id.connection else { return true }
            switch event {
            case .up(let live):
                tellServer(&state, isNew: true)      // before anything else
                state.set(live)
            case .down: state.set(nil)
            case .message(let text):
                if let message = AgentMessage(text) { return heard(message, &state, key: key) }
                let now = clock.now(), uptime = clock.uptime, message = Data(text.utf8)
                state.answered.removeAll { uptime - $0.at > Self.keepAnswers.seconds }
                if let repeated = state.answered.first(where: { $0.message == message }) {
                    // After a reconnect the server sends the request again, because the first answer may
                    // be lost. That is no new wake.
                    log("the same press again")
                    if let text = repeated.answer { connection.send(text) }  // otherwise it is still being made
                    return false
                }
                guard let request = state.check?.accept(text, key: key, now: now) else {
                    log("ignored something")
                    return false
                }
                guard state.agents.phoneMayWake else {
                    // The connection is only there for the agents. This was a genuine request, so it isn't useless.
                    log("ignored a press")
                    save(state.check)
                    return true
                }
                log("press")
                save(state.check)
                guard let ask = state.answer else { return true }
                // Told first, so the app can hold the Mac awake while the answer is made.
                let wake = PhoneEvent.wake(Date(timeIntervalSince1970: now), byHand: request.isByHand(key: key))
                state.tell(wake)
                state.answered = (state.answered + [Answered(message: message, at: uptime)]).suffix(Self.keepAnswers.count)
                Task { [weak self, log] in
                    guard let text = answer(to: request.nonce, with: await ask(wake), key: key) else { return }
                    self?.state.withLock { state in
                        guard state.key == key else { return }      // there are new secrets now
                        if let index = state.answered.firstIndex(where: { $0.message == message }) { state.answered[index].answer = text }
                        state.connection?.send(text)
                        log("answered")
                    }
                }
            }
            return true
        }
    }
}

/// Lets a connection's own callback know which connection it belongs to.
private final class Box: @unchecked Sendable { weak var connection: Connection? }
