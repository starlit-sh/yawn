import Foundation
import os

/// What happened and when, to find out later why a wake request didn't work: tests/phone/why.mjs reads it. This is
/// macOS's own log on this Mac, which macOS clears by itself. No address, key, message or answer ever goes in.
/// People may post it in an issue.
public let macOSLog: @Sendable (String) -> Void = { [log = Logger(subsystem: "sh.starlit.yawn", category: "iphone")] in log.notice("\($0, privacy: .public)") }

enum LinkFailure: Error, Equatable {
    case stopped, interrupted, timeout, noAddress, closed, refused, badData, untrusted, tls(OSStatus)
    /// Another connection with the same secrets took over.
    case replaced
    /// Too much useless data arrived, or this Mac sent the server too many messages.
    case noisy
}

/// One long, nearly silent connection to the server (the code in relay/). It runs on its own thread, and connects again
/// whenever it is lost, until `stop` is called.
///
/// It uses an ordinary BSD socket, because macOS gives the ports of those to the Wi-Fi chip, which can then wake the
/// sleeping Mac for them (`inpcb_get_ports_used` in Apple's kernel source).
final class Connection: @unchecked Sendable {
    enum Event: Equatable { case up(LiveConnection), down, message(String) }
    struct Address: Sendable {
        let url: URL
        let lane: String, region: String?, pass: String
        var anchors: [SecCertificate]?
    }

    /// If the network had forgotten the connection, it works again 1.5 to 2.5 s after a ping, and a wake request that
    /// was stuck arrives too. A shorter limit would lose that request.
    static let pingLimit = 4.0
    /// If a connection over IPv6 works first, IPv4 still gets the rest of this time, counted from the start of connecting.
    static let ipv4HeadStart = 0.5
    /// If the network changes or `check` is called during an attempt to connect, the attempt fails after this long
    /// without an answer, because it probably hangs on the old network. A slow network answers sooner, even if its
    /// first packet gets lost and is sent again after a second.
    static let silenceLimit = 1.5
    static let lookUpLimit = 1.0, connectLimit = 8.0, restTime = 300.0
    /// How long a connection over IPv6 looks for a way over IPv4. A message has to wait meanwhile, and after `check` the Mac
    /// may soon sleep.
    static let ipv4Limit = 1.5
    /// Anything that arrives can wake a closed Mac. So a server that sends more useless things than this in an hour is
    /// left alone for a while. An honest one sends almost none.
    static let junkPerHour = 100
    /// Many routers and providers forget a silent connection, some after only a few minutes. So Yawn sends a ping
    /// once the Mac was awake this long without sending anything. That is often enough that one ping may get lost. It
    /// also finds a dead connection.
    static let quietLimit = 120.0
    /// If a connection is replaced this soon, the cause may be an earlier attempt of this Mac that reached the server late.
    static let settling = 15.0
    /// The server closes a connection that sends more than this in a minute.
    static let messagesPerMinute = 20

    private struct Shared { var stopped = false, check = false, outbox: [(text: String, counts: Bool)] = [] }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    private let waiter: Waiter
    private let address: Address
    private let clock: Clock
    private let resolver: Resolver
    private let log: @Sendable (String) -> Void
    /// Whether this Mac still has the address that a connection was made from.
    private let hasAddress: @Sendable (String) -> Bool
    /// For a message, false means that it was useless: not genuine, or a repeat. For the other events the result isn't used.
    private let onEvent: @Sendable (Event) -> Bool

    // Only used on the connection's own thread.
    private var lastAsleep: Double
    /// When the current attempt to connect last got an answer (at first, when it began), and whether the network changed
    /// or `check` was called since it began. Nil if the attempt is only meant to replace a connection that is still up.
    private var attempt: (answered: Double, hasNews: Bool)?
    /// Whether to check the connection, or to try to connect again now. The Mac slept, its network changed, `check` was
    /// called or nothing was sent for `quietLimit`.
    private var changed = false
    private var sent: [Double] = [], lastSent = 0.0
    private var upSince = 0.0
    /// When something useless arrived, in the last hour and on any connection.
    private var junk: [Double] = []
    private typealias Ready = (channel: any Channel, fd: Int32, early: [UInt8])
    /// A new connection that is already up, and takes the place of the current one next.
    private var better: Ready?
    /// The socket of the current connection while a new one is being made that may replace it. If anything arrives
    /// here, the current connection is kept.
    private var watched: Int32?
    /// `reachedRelay`: the last attempt got as far as the server. `replacedItself`: that attempt failed afterwards, but
    /// the server may still let it replace the connection that is up.
    private var reachedRelay = false, replacedItself = false

    init(_ address: Address, clock: Clock = Clock(), resolver: Resolver = Resolver(), log: @escaping @Sendable (String) -> Void = macOSLog,
         hasAddress: @escaping @Sendable (String) -> Bool = { LiveConnection.isOnThisMac($0) }, onEvent: @escaping @Sendable (Event) -> Bool) {
        self.address = address; self.clock = clock; self.resolver = resolver; self.log = log; self.hasAddress = hasAddress; self.onEvent = onEvent
        waiter = Waiter(hearsNetwork: clock.hearsNetwork)
        lastAsleep = clock.asleep()
    }

    func start() {
        let thread = Thread { [self] in
            // Keeps macOS from slowing a hidden app down. It does not keep the Mac awake.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Wake from iPhone")
            run()
            ProcessInfo.processInfo.endActivity(activity)
        }
        thread.name = "Yawn iPhone link"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() { shared.withLock { $0.stopped = true }; waiter.poke() }
    func check() { shared.withLock { $0.check = true }; waiter.poke() }
    func poke() { waiter.poke() }
    /// `counts` is false for an answer to an agent: the server doesn't count those, so that an agent that asks again and again
    /// leaves the iPhone its answers.
    func send(_ text: String, counts: Bool = true) { shared.withLock { $0.outbox.append((text, counts)) }; waiter.poke() }

    /// Seconds to wait after this many failures in a row: 0, 1, 2, 4 and so on, up to 5 minutes. If the server wasn't
    /// even reached, the limit is 1 minute. macOS doesn't tell Yawn when the internet is back behind a Wi-Fi that
    /// stayed up, and a Mac that is closed before the next attempt can't be woken.
    static func delay(after failures: Int, reachedServer: Bool = true) -> Double {
        failures == 0 ? 0 : min(reachedServer ? 300 : 60, pow(2, Double(min(failures, 10) - 1)))
    }

    private func run() {
        var failures = 0, lastReplaced = -Double.infinity
        while !isStopped {
            changed = false
            replacedItself = false
            var refused = false, wasUp = false, rest: Double?
            do {
                try connected { channel, fd, early in
                    let live = try LiveConnection(socket: fd)
                    // macOS's Wi-Fi log names the port that woke the Mac, so this line has it too. macOS doesn't keep
                    // IPv6 connections alive during sleep, so those don't need it.
                    log("connected: \(live.mac.address.contains(":") ? "IPv6" : "\(live.mac.port)")")
                    upSince = clock.uptime
                    wasUp = true
                    shared.withLock { $0.outbox = [] }  // answers to messages from an older connection
                    _ = onEvent(.up(live))
                    defer {
                        _ = onEvent(.down)
                        if clock.uptime - upSince > 60 { failures = 0 }
                    }
                    do { try listen(channel, fd, early, from: live.mac.address) } catch {
                        if better != nil { throw error }
                        // A connection that the other side closes wakes the Mac too, and so does connecting again.
                        switch error as? LinkFailure {
                        case .closed, .badData, .tls: try countJunk()
                        default: break
                        }
                        throw error
                    }
                }
            } catch {
                if better != nil { continue }
                let failure = error as? LinkFailure
                log("not connected: \(failure.map { "\($0)" } ?? "error")")
                switch failure {
                case .replaced:
                    // The cause was either another attempt of this Mac, or another Mac or a second Yawn with the same
                    // secrets. The newest connection wins. So in the second case, wait before connecting again, or the
                    // two would keep replacing each other.
                    let mayBeOurs = replacedItself || clock.uptime - upSince < Self.settling && clock.uptime - lastReplaced > 2 * Self.restTime
                    rest = mayBeOurs ? nil : Self.restTime
                    lastReplaced = clock.uptime
                case .noisy: rest = Self.restTime
                case .refused: refused = true  // the server itself said no, so a new network is no reason to start hurrying again
                default: break
                }
            }
            if let rest {
                // Unlike the wait below, this one isn't cut short by a wake or a new network. Otherwise two sleeping
                // Macs with the same secrets would keep waking each other. `check` does cut it short, because this Mac
                // is about to sleep then and must be reachable.
                let end = clock.uptime + rest * .random(in: 1...1.2)
                while !isStopped, clock.uptime < end, !pause(seconds: end - clock.uptime).asked {}
                failures = 0
                continue
            }
            let until = clock.awake() + Self.delay(after: failures, reachedServer: refused || wasUp) * .random(in: 0.8...1.2)
            while !changed, !isStopped, clock.awake() < until { pause(seconds: until - clock.awake()) }
            failures = changed && !refused ? 0 : failures + 1
        }
        if let better { close(better.fd) }
    }

    private var isStopped: Bool { shared.withLock { $0.stopped } }

    /// Every wait goes through here, so no sleep or network change is missed.
    @discardableResult
    private func pause(for sockets: [Int32] = [], _ readiness: Waiter.Readiness = .read, seconds: Double?) -> (ready: [Int32], slept: Bool, newNetwork: Bool, asked: Bool) {
        let event = waiter.wait(for: sockets, readiness, other: watched, seconds: seconds)
        let asleep = clock.asleep(), slept = asleep - lastAsleep > 1
        lastAsleep = asleep
        let asked = shared.withLock { state in defer { state.check = false }; return state.check }
        if slept || event.networkChanged || asked { changed = true }
        return (event.ready, slept, event.networkChanged, asked)
    }

    /// Waits for one step of connecting. Throws if the Mac slept meanwhile, because the attempt is worthless then. Also
    /// throws if something arrived on the connection that this attempt should replace.
    private func step(_ sockets: [Int32], _ readiness: Waiter.Readiness, until limit: Double) throws -> [Int32] {
        let silence = attempt.map { $0.hasNews ? $0.answered + Self.silenceLimit : limit } ?? limit
        let left = min(limit, silence) - clock.awake()
        guard left > 0 else { throw LinkFailure.timeout }
        let result = pause(for: sockets, readiness, seconds: left)
        if !result.ready.isEmpty { attempt?.answered = clock.awake() }
        if result.newNetwork || result.asked { attempt?.hasNews = true }
        if isStopped { throw LinkFailure.stopped }
        if result.slept || watched.map(result.ready.contains) == true { throw LinkFailure.interrupted }
        return result.ready
    }

    // MARK: Connecting

    private func connected(_ use: (any Channel, Int32, [UInt8]) throws -> Void) throws {
        attempt = better == nil ? (clock.awake(), false) : nil
        let ready = try better ?? openConnection(until: clock.awake() + Self.connectLimit)
        better = nil
        attempt = nil
        defer { close(ready.fd) }
        try use(ready.channel, ready.fd, ready.early)
    }

    private func openConnection(until limit: Double, onlyIPv4: Bool = false) throws -> Ready {
        let secure = address.url.scheme == "https", host = address.url.host() ?? ""
        let addresses = try addresses(of: host, port: address.url.port ?? (secure ? 443 : 80), until: limit)
        let fd = try firstToConnect(onlyIPv4 ? addresses.filter(Self.isIPv4) : addresses, until: limit)
        var isUp = false
        defer { if !isUp { Self.drop(fd) } }
        let channel: any Channel = secure ? TLSChannel(fd: fd, host: host, anchors: address.anchors) : PlainChannel(fd: fd)
        while try !channel.handshake() { _ = try step([fd], .read, until: limit) }

        let key = Data(try randomBytes(16)).base64EncodedString()
        try send(WebSocket.upgradeRequest(url: address.url, lane: address.lane, region: address.region, pass: address.pass, key: key), channel, fd)
        reachedRelay = true
        watched = nil   // the server is about to close that connection
        var bytes: [UInt8] = []
        let blank = Array("\r\n\r\n".utf8)
        while true {
            bytes += try channel.read()
            if let end = bytes.firstRange(of: blank) {
                guard WebSocket.isUpgraded(String(decoding: bytes[..<end.lowerBound], as: UTF8.self), key: key) else { throw LinkFailure.refused }
                isUp = true
                return (channel, fd, Array(bytes[end.upperBound...]))
            }
            guard bytes.count <= WebSocket.maxSize else { throw LinkFailure.badData }
            _ = try step([fd], .read, until: limit)
        }
    }

    /// Closes the socket so that macOS also discards what wasn't delivered yet. Otherwise the server could get that
    /// much later, and take this old attempt for the newest connection.
    private static func drop(_ fd: Int32) {
        var now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
        close(fd)
    }

    private static func isIPv4(_ address: Data) -> Bool { address.withUnsafeBytes { $0.load(as: sockaddr.self).sa_family } == AF_INET }

    /// Looks up the server's addresses. If an earlier lookup found some, this only waits briefly, and returns those if
    /// it finds no new ones in time.
    private func addresses(of host: String, port: Int, until limit: Double) throws -> [Data] {
        let began = clock.awake()
        let answer = resolver.look(up: host, port: port) { [weak self] in self?.poke() }
        while true {
            // Read `found` only once per round. A second read could see an answer that came after the first, and the
            // older `known` would be returned instead of it.
            let known = resolver.known, found = answer.withLock { $0 }
            if let found, !found.isEmpty || known.isEmpty {
                if found.isEmpty { throw LinkFailure.noAddress }
                return found
            }
            let patience = known.isEmpty ? limit : min(limit, began + Self.lookUpLimit)
            if !known.isEmpty, clock.awake() >= patience || found != nil { return known }
            _ = try step([], .read, until: patience + 0.01)
            if changed { throw LinkFailure.interrupted }  // a new lookup may be answered at once where this one is stuck
        }
    }

    /// Tries every address at once, so a broken route costs little time. IPv4 is preferred, because only that is known to
    /// stay alive while the Mac sleeps.
    private func firstToConnect(_ addresses: [Data], until limit: Double) throws -> Int32 {
        var trying: Set<Int32> = [], ipv4: Set<Int32> = [], spare: Int32?
        defer { trying.forEach { close($0) } }
        let patience = clock.awake() + Self.ipv4HeadStart
        for address in addresses {
            let status = address.withUnsafeBytes { raw -> (Int32, Int32) in
                let target = raw.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                let fd = socket(Int32(target.pointee.sa_family), SOCK_STREAM, 0)
                guard fd >= 0 else { return (fd, -1) }
                var on: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, 4)
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                return (fd, connect(fd, target, socklen_t(address.count)) == 0 ? 0 : errno)
            }
            guard status.1 == 0 || status.1 == EINPROGRESS else {
                if status.0 >= 0 { close(status.0) }
                continue
            }
            trying.insert(status.0)
            if Self.isIPv4(address) { ipv4.insert(status.0) }
        }
        while !trying.isEmpty {
            // `spare` is a working IPv6 connection. It stays in `trying` until it is returned, so that it
            // is closed if it isn't used.
            if let spare, clock.awake() >= patience || ipv4.isDisjoint(with: trying) {
                trying.remove(spare)
                return spare
            }
            let waiting = trying.filter { $0 != spare }
            for fd in try step(Array(waiting), .write, until: spare == nil ? limit : patience + 0.01) where trying.contains(fd) {
                var error: Int32 = 0, size = socklen_t(4)
                let works = getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
                if works, !ipv4.contains(fd), spare == nil { spare = fd; continue }
                trying.remove(fd)
                if works, ipv4.contains(fd) { return fd }
                close(fd)
            }
        }
        throw LinkFailure.closed
    }

    private func send(_ data: [UInt8], _ channel: any Channel, _ fd: Int32) throws {
        var rest = data
        let limit = clock.awake() + Self.pingLimit
        while try !channel.write(&rest) { _ = try step([fd], .write, until: limit) }
    }

    // MARK: Connected

    /// Sends nothing unless there is an answer to send, a reason to doubt the connection, or a long silence to break.
    private func listen(_ channel: any Channel, _ fd: Int32, _ early: [UInt8], from address: String) throws {
        var reader = WebSocket.Reader()
        reader.buffer = early
        var pongLimit: Double?, unanswered = 0, woken = false, cameInSleep = false
        /// The value of `clock.asleep` when the first ping was sent that nothing has arrived after.
        /// Nil if there is no such ping.
        var doubtedSince: Double?
        let isIPv4 = !address.contains(":"), knowsAddress = hasAddress(address)
        lastSent = clock.awake()
        while true {
            while let frame = try reader.next() {
                woken = false
                switch frame {
                case .text("yawn-pong") where unanswered > 0:
                    unanswered -= 1
                    // Each wake asks again, so answers that always come during sleep would keep waking the Mac.
                    if cameInSleep { try countJunk() }
                case .text(let text): if !onEvent(.message(text)) { try countJunk() }
                case .other: try countJunk()
                case .ping(let data):
                    try countJunk()
                    if mayTalk(leaving: 6) { try send(WebSocket.frame(.pong, data), channel, fd) }
                case .close(4000): throw LinkFailure.replaced
                case .close(4008): throw LinkFailure.noisy
                case .close: throw LinkFailure.closed
                }
            }
            if woken { try countJunk() }  // something arrived that isn't a whole frame yet, and may never be
            if isStopped {
                try send(WebSocket.frame(.close, [3, 232]), channel, fd)  // 1000, a normal goodbye
                throw LinkFailure.stopped
            }
            for (text, counts) in shared.withLock({ state in defer { state.outbox = [] }; return state.outbox }) where !counts || mayTalk() {
                lastSent = clock.awake()
                try send(WebSocket.frame(.text, Array(text.utf8)), channel, fd)
            }
            var askAgain = false
            if clock.awake() - lastSent >= Self.quietLimit { changed = true }
            if changed, pongLimit != nil || mayTalk(leaving: 6) {  // otherwise tried again at the next tick
                changed = false
                if pongLimit == nil {
                    try send(WebSocket.frame(.text, Array("yawn-ping".utf8)), channel, fd)
                    pongLimit = clock.awake() + Self.pingLimit
                    unanswered += 1
                    // Many wakes are shorter than `pingLimit`, so on a dead connection that time may never run out. So
                    // a sleep without any answer to the ping counts too.
                    let sleptWithoutAnswer = doubtedSince.map { lastAsleep - $0 > 1 } ?? false
                    doubtedSince = doubtedSince ?? lastAsleep
                    if sleptWithoutAnswer {
                        try replace(fd)
                    } else if knowsAddress, !hasAddress(address) {
                        // Another network, or the Wi-Fi is only just coming back. IPv6 is often there first, but macOS doesn't
                        // keep that alive in sleep, so it is no reason to give up a connection that may work again in a moment.
                        try replace(fd, onlyIPv4: isIPv4)
                    } else if !isIPv4 { try moveToIPv4() }
                    // The Mac slept or the network changed meanwhile, so ask again, after a look at what has arrived.
                    if changed { pongLimit = nil; askAgain = true }
                }
            }
            if let pongLimit, clock.awake() >= pongLimit { throw LinkFailure.timeout }
            let next = pongLimit ?? (askAgain ? clock.awake() : changed ? nil : lastSent + Self.quietLimit)
            let news = pause(for: [fd], seconds: next.map { $0 - clock.awake() })
            let bytes = try channel.read()
            woken = !news.ready.isEmpty
            cameInSleep = news.slept && !bytes.isEmpty
            // Anything at all shows it works. After a sleep or on a new network the last ping says nothing, so ask again.
            if !bytes.isEmpty || news.slept || news.newNetwork { pongLimit = nil }
            if !bytes.isEmpty { doubtedSince = nil }
            reader.buffer += bytes
        }
    }

    /// Tries to replace an IPv6 connection with one over IPv4, because macOS doesn't keep IPv6 connections alive while the
    /// Mac sleeps. Right after joining a network, IPv4 may not work yet, or its first packet may get lost. The old connection
    /// stays until the new one is up, so nothing is lost if there is no IPv4 here or the Mac falls asleep meanwhile.
    private func moveToIPv4() throws { try change(until: clock.awake() + Self.ipv4Limit, onlyIPv4: true) }

    /// Makes a new connection because this one may be dead. It may also just be slow, so it stays until the new one is
    /// up. If anything arrives on it before the new one gets as far as the server, the old one is kept.
    private func replace(_ fd: Int32, onlyIPv4: Bool = false) throws {
        watched = fd
        defer { watched = nil }
        try change(until: clock.awake() + (onlyIPv4 ? Self.pingLimit : Self.connectLimit), onlyIPv4: onlyIPv4)
    }

    private func change(until limit: Double, onlyIPv4: Bool = false) throws {
        reachedRelay = false
        better = try? openConnection(until: limit, onlyIPv4: onlyIPv4)
        if better != nil { throw LinkFailure.interrupted }
        if reachedRelay { replacedItself = true }
    }

    private func countJunk() throws {
        let now = clock.uptime
        junk.removeAll { now - $0 > 3600 }
        junk.append(now)
        if junk.count > Self.junkPerHour { throw LinkFailure.noisy }
    }

    /// Counts one message and returns true, unless that would go over `messagesPerMinute`. `leaving` keeps room for
    /// answers. Time asleep counts, as it does for the server: one minute awake can be spread over a whole night of
    /// short wakes, each with a ping of its own.
    private func mayTalk(leaving room: Int = 0) -> Bool {
        let now = clock.uptime
        sent.removeAll { now - $0 > 60 }
        guard sent.count < Self.messagesPerMinute - room else { return false }
        sent.append(now)
        lastSent = clock.awake()
        return true
    }
}
