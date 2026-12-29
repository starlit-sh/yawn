import AppKit
import os
import ServiceManagement
import YawnAgents
import YawnCore
import YawnLink
import YawnMac
import YawnPower

enum Config {
    /// Without it, setup doesn't show the step about the iPhone.
    static let relay = URL(string: "https://wake.getyawn.dev")
    /// The iCloud link of the shared Wake Mac, for the QR code. Without it, there is only the Wake Mac that Yawn makes.
    static let shortcut: URL? = nil
    /// Counts how many Macs use Yawn, see counter/. Without it nothing is sent, and nothing on the screens mentions it.
    static let counter = URL(string: "https://count.getyawn.dev")
}

enum SavedFiles {
    static let folder = URL.applicationSupportDirectory.appending(path: "Yawn")
}

extension Pieces {
    @MainActor static func real() -> Pieces {
        precondition(Launch.current == .real, "Only the real app may touch the Mac.")
        let helper = HelperSleepBlocker(), phone = phone()
        var reachable: Pieces.KeepReachable?
        if let link = phone?.link {
            reachable = { tell in
                await keepReachable(link.liveConnections().map { PhoneConnection($0) }, isOn: SleepNetwork.isOn, log: macOSLog, tell: tell) {
                    try await helper.keep($0)
                }
            }
        }
        let airDrop = AirDrop(), place = OwnPlace()
        let hooks = HookInstaller(program: Bundle.main.bundleURL.appending(path: "Contents/MacOS/YawnHook"))
        // Setup asks about each agent, one right after the other. The answer stays the same that long.
        var found: [AgentKind: AgentForm] = [:], looked = -1.0
        return Pieces(
            agents: AgentMonitor(hooks: hooks),
            hooks: hooks,
            installedAgents: {
                if ProcessInfo.processInfo.systemUptime - looked > 0.2 {
                    found = Dictionary(AgentFinder().installed().map { ($0.agent, $0.app == nil ? .command : .app) } + hooks.foundNewer().map { ($0, .app) }, uniquingKeysWith: { $1 })
                    looked = ProcessInfo.processInfo.systemUptime
                }
                return found
            },
            sensors: MacSensor(),
            blocker: RealBlocker(helper: helper),
            phone: phone.map { ($0.link, $0.shortcut) },
            server: Config.relay, servers: phone?.link,
            wakeAgents: phone?.link, openInBrowser: { await openInBrowser($0, from: $1) },
            copy: { NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string) },
            ownShortcut: phone.flatMap { phone in
                Bundle.main.url(forResource: "Wake Mac", withExtension: "xml").map { OwnShortcut(phone.link, template: $0, open: openInShortcuts) }
            },
            airDrop: { await airDrop.send($0) },
            login: RealLoginItem(),
            thisMac: ThisMac.mark(for: "login"),
            updates: updates(at: Bundle.main.bundlePath, realUpdates),
            sendCount: UsageSender(to: Config.counter, version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?.send,
            isInUse: { HelperSleepBlocker.isAskingForPassword || isInUse(keyWindow: NSApp.keyWindow, windows: NSApp.windows) },
            log: { [log = Logger(subsystem: Launch.bundleID, category: "sleep")] in log.notice("\($0, privacy: .public)") },
            folder: SavedFiles.folder,
            sleepIsOff: { MacSensor.sleepIsOff() }, sleepIsOffForYawn: { HelperSleepBlocker.mayHaveTurnedSleepOff() },
            allowSleep: { do { try await helper.allowSleep() } catch { macOSLog("helper: \(error)"); throw error } },
            open: { open($0) },
            openRemoteControl: { agent in Task { await openFirst(remoteControl(of: agent, app: AgentFinder().app(of: agent)), with: openPage) } },
            wasReplaced: { !MoveToApplications.isNeeded(bundlePath: Bundle.main.bundlePath) && place.hasAnotherYawn },
            // Quits as if install.sh asked for it, so that a closed Mac isn't put to sleep. If the shell that opens the new Yawn
            // can't be started, this one stays open.
            reopen: { if OpenAgain().afterQuitting() != nil { kill(getpid(), SIGTERM) } },
            forgetPreferences: {
                OpenAgain.stop()        // this is the end of removing Yawn, so it shouldn't open again
                UserDefaults.standard.removePersistentDomain(forName: Launch.bundleID)
            },
            trashYawn: {
                NSApp.disableRelaunchOnLogin()      // the last page may still be open when the Mac restarts, and macOS would open Yawn again
                try Trash.move(Bundle.main.bundleURL)
            },
            quit: quitYawn, surroundings: MacSurroundings(),
            keepPhoneReachable: reachable, isOnline: { Online.isOn() })
    }

    /// Nil unless this copy is in Applications. Anywhere else, every new version would ask again to be moved there.
    @MainActor static func updates(at bundlePath: String, _ make: () -> (any Updating)?) -> (any Updating)? {
        MoveToApplications.isNeeded(bundlePath: bundlePath) ? nil : make()
    }

    /// Setup and Settings have a title bar. The menu doesn't, but it has the keyboard while it is open.
    @MainActor static func isInUse(keyWindow: NSWindow?, windows: [NSWindow]) -> Bool {
        keyWindow != nil || windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) }
    }

    private static func phone() -> (link: PhoneLink, shortcut: URL?)? {
        guard let relay = Config.relay else { return nil }
        let shortcuts = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Mobile Documents/iCloud~is~workflow~my~workflows/Documents")
        return (try? PhoneLink(relay: relay, pairingFolder: shortcuts)).map { ($0, Config.shortcut) }
    }

    /// Uses Apple's Shortcuts, even if another app opens such files on this Mac.
    @Sendable private static func openInShortcuts(_ file: URL) async -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") else { return false }
        return (try? await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init())) != nil
    }

    @MainActor private static func open(_ agent: AgentKind) {
        let app = AgentFinder().app(of: agent), configuration = NSWorkspace.OpenConfiguration()
        guard let (app, page) = place(of: agent, app: app, terminal: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")) else { return }
        if let page { NSWorkspace.shared.open([page], withApplicationAt: app, configuration: configuration) } else {
            NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        }
    }

    /// Which app setup opens for an agent, and which page or folder in it.
    static func place(of agent: AgentKind, app: URL?, terminal: URL?) -> (app: URL, page: URL?)? {
        // Yawn gets approved in ChatGPT's settings. There is no link to the page inside them.
        if let app { return (app, agent == .codex ? URL(string: "codex://settings") : nil) }
        // Opening a folder gives a new Terminal window. A window that is already open may be busy, and a Codex that
        // already runs doesn't ask about Yawn.
        return terminal.map { ($0, .homeDirectory) }
    }
}

extension Pieces {
    /// The user is signed in to the agent in the browser that the click came from. That may not be the default one.
    @MainActor private static func openInBrowser(_ page: URL, from sender: pid_t?) async -> Bool {
        let app = sender.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleURL }
        if let browser = browser(app, among: NSWorkspace.shared.urlsForApplications(toOpen: page)),
           (try? await NSWorkspace.shared.open([page], withApplicationAt: browser, configuration: .init())) != nil { return true }
        return NSWorkspace.shared.open(page)
    }

    /// `app`, if it is one of the `browsers`.
    static func browser(_ app: URL?, among browsers: [URL]) -> URL? {
        guard let app else { return nil }
        return browsers.first { $0.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path }
    }

    /// Something to open: a page in an app, only the app, or a page in the browser.
    struct Place: Equatable { var app: URL?, page: URL? }

    /// The places where the user can allow the iPhone to start work, best one first. The last one is a help page, in
    /// case the app is missing or can't be opened.
    static func remoteControl(of agent: AgentKind, app: URL?) -> [Place] {
        let (page, help) = switch agent {
        case .claude: ("claude://claude.ai/settings/claude-code", "https://code.claude.com/docs/en/remote-control")
        case .codex: ("codex://settings/connections/computer", "https://learn.chatgpt.com/docs/remote-connections")
        default: ("", "")       // the newer agents, which nobody asks for
        }
        return (app.map { [Place(app: $0, page: URL(string: page)), Place(app: $0)] } ?? []) + [Place(page: URL(string: help))]
    }

    /// Goes on to the next one until something opens.
    @MainActor static func openFirst(_ places: [Place], with open: (Place) async -> Bool) async {
        for place in places where await open(place) { return }
    }

    @MainActor private static func openPage(_ place: Place) async -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        return switch (place.app, place.page) {
        case (let app?, let page?): (try? await NSWorkspace.shared.open([page], withApplicationAt: app, configuration: configuration)) != nil
        case (let app?, nil): (try? await NSWorkspace.shared.openApplication(at: app, configuration: configuration)) != nil
        case (nil, let page?): NSWorkspace.shared.open(page)
        case (nil, nil): false
        }
    }
}

enum PhoneConnection: Equatable {
    /// macOS can't keep `unusable` and `vpnOrCable` alive during sleep.
    case none, unusable, vpnOrCable, usable(KeptConnection)

    init(_ live: LiveConnection?, canKeep: (_ address: String) -> Bool = SleepNetwork.keeps,
         isWithoutWiFi: (_ address: String) -> Bool = SleepNetwork.isWithoutWiFi) {
        guard let live else { self = .none; return }
        guard let kept = KeptConnection(live), canKeep(live.mac.address) else {
            self = isWithoutWiFi(live.mac.address) ? .vpnOrCable : .unusable
            return
        }
        self = .usable(kept)
    }
}

/// Tells the helper about every new connection of the iPhone link, so that it is kept alive during sleep. There is only
/// a connection while an iPhone is paired and may wake this Mac.
///
/// This asks again every minute, because the helper may have been restarted, updated or installed since, and already
/// after 20 s if it didn't work.
///
/// `isOn` says whether macOS keeps connections alive at all. `log` gets a line for each connection, and one more
/// whenever the result changes. `tell` gets the reason if the iPhone can't wake this Mac, or nil if none is known.
func keepReachable<Connections: AsyncSequence>(_ connections: Connections, clock: any TimeKeeping = SystemClock(),
                   isOn: @escaping @Sendable () -> Bool, log: @escaping @Sendable (String) -> Void = { _ in }, tell: @escaping @Sendable (PhoneTrouble?) async -> Void,
                   _ keep: @escaping @Sendable (KeptConnection?) async throws -> Void) async
where Connections.Element == PhoneConnection {
    var asking: Task<Void, Never>?
    var news = connections.makeAsyncIterator()
    while let connection = try? await news.next() {
        asking?.cancel()
        // One at a time, so an old request never arrives after a new one.
        asking = Task { [asking] in
            await asking?.value
            guard !Task.isCancelled else { return }
            guard case .usable(let usable) = connection else {
                if connection != .none { log("not kept in sleep: \(connection == .vpnOrCable ? "VPN or cable" : "this network")") }
                await tell(connection == .none ? .noServer : connection == .vpnOrCable ? .vpnOrCable : .network)
                return _ = try? await keep(nil)
            }
            var said = ""
            while !Task.isCancelled {
                var worked = false, trouble: PhoneTrouble? = .helper, line = "helper: "
                do {
                    try await keep(usable)
                    worked = isOn(); trouble = worked ? nil : .macOS
                    line = worked ? "kept in sleep" : "not kept in sleep: macOS"
                } catch {
                    line += (error as? HelperError).map { "\($0)" } ?? "error"
                    switch error as? HelperError {
                    case .refused: trouble = .macOS
                    // The helper refuses because this user isn't on screen, so what macOS would say isn't known. This
                    // user can't see Yawn now either.
                    case .notOnScreen: trouble = nil
                    default: break
                    }
                }
                if Task.isCancelled { return }
                if line != said { log(line); said = line }
                await tell(trouble)
                try? await clock.sleep(worked ? 60 : 20)
            }
        }
    }
    asking?.cancel()
}

extension KeptConnection {
    init?(_ live: LiveConnection) {
        self.init(mac: live.mac.address, port: live.mac.port, server: live.server.address, serverPort: live.server.port)
    }
}

/// Only ever for Yawn itself, and only out of an Applications folder. The user can take it back out of the Trash.
enum Trash {
    struct NotAllowed: Error {}

    static func isAllowed(_ app: URL, id: String?, home: URL = .homeDirectory) -> Bool {
        id == Launch.bundleID && app.pathExtension == "app"
            && ["/Applications", home.appending(path: "Applications").path].contains(app.deletingLastPathComponent().path)
    }

    /// The app's ID, read from the disk now.
    static func id(of app: URL) -> String? { MoveToApplications.info(app)?["CFBundleIdentifier"] as? String }

    static func move(_ app: URL) throws {
        guard isAllowed(app, id: id(of: app)) else { throw NotAllowed() }
        try FileManager.default.trashItem(at: app, resultingItemURL: nil)
    }
}

struct RealLoginItem: LoginItem {
    var state: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: .on
        case .requiresApproval: .turnedOffInSystemSettings
        case .notRegistered, .notFound: .off
        @unknown default: .off
        }
    }
    func turnOn() throws { try SMAppService.mainApp.register() }
    func turnOff() throws { try SMAppService.mainApp.unregister() }
    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

extension OwnShortcut: ShortcutMaking {}
extension PhoneLink: ServerChoosing {}

extension PhoneLink: PhonePairing {
    func makeKeys(new: Bool) async throws -> Bool { try await makeKeys(replacing: new) }
    func pairIfNeeded(replacing: Bool, newKey: Bool) async throws {
        do { try await pair(replacing: newKey, takingOver: replacing) } catch PhoneLinkError.pairedWithAnotherMac { throw PhoneIsTaken() }
    }
}

/// The helper, with "Cancel" in the password window turned into the shared error.
struct RealBlocker<Helper: SleepBlocking>: RemovableBlocking {
    let helper: Helper
    let remove: @Sendable () async throws -> Void
    var needsPassword: @Sendable () -> Bool = { false }

    func status() async -> BlockerStatus { await helper.status() }
    func setBlocked(_ blocked: Bool) async throws { try await helper.setBlocked(blocked) }
    func hold(until heat: Heat) async throws { try await helper.hold(until: heat) }
    func sleepNow() async throws { try await helper.sleepNow() }
    func setWake(_ date: Date?) async throws { try await helper.setWake(date) }
    func prepare() async throws { try await minding { try await helper.prepare() } }
    func uninstall() async throws { try await minding(remove) }
    var asksBeforeUninstall: Bool { needsPassword() }

    private func minding(_ work: () async throws -> Void) async throws {
        do { try await work() } catch HelperError.cancelled { throw BlockerError.cancelled }
    }
}

extension RealBlocker {
    init(helper: HelperSleepBlocker) where Helper == HelperSleepBlocker {
        self.init(helper: helper, remove: { try await helper.uninstall() }, needsPassword: { helper.removingNeedsPassword })
    }
}
