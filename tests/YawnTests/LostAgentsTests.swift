import Foundation
import Testing
import YawnCore
@testable import Yawn
@testable import YawnLink

/// Every address has a server, so that nothing goes online.
private struct AnyServer: ServerChoosing {
    let link: PhoneLink
    var ownServer: URL? { link.ownServer }
    func server(at typed: String) -> URL? { URL(string: typed) }
    func use(_ server: URL?) async throws { try await link.use(server) }
}

/// The user never adds it.
private struct Shortcut: ShortcutMaking {
    func add() -> Bool { false }
    func isThere() -> Bool { false }
    func wasAdded() -> Bool { false }
    func file() -> URL { URL(filePath: "/") }
    func delete(_ file: URL) {}
    func clean() {}
}

/// The agents in the cloud belong to this Mac's keys. Here Yawn replaces those with everything real except the server.
@MainActor struct LostAgentsTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-lost-agents-test-\(UUID())")
    private var support: URL { folder.appending(path: "Yawn") }
    private static let relay = URL(string: "http://127.0.0.1:9")!

    /// Opens Yawn. `agents` are the ones in its file.
    private func open(_ agents: [WakePlatform], hasCode: Bool = true) async throws -> (Controller, PhoneLink) {
        let shortcuts = folder.appending(path: "Shortcuts")
        try FileManager.default.createDirectory(at: shortcuts, withIntermediateDirectories: true)
        try await PhoneLink(relay: Self.relay, pairingFolder: shortcuts, supportFolder: support).pair()     // it has read the agents now, so another one goes on
        let link = try PhoneLink(relay: Self.relay, pairingFolder: shortcuts, supportFolder: support)
        let secrets = try FileStore(folder: support).load()
        var book = AgentBook(id: AgentBook.id(of: try #require(secrets)), saved: nil)
        for agent in agents { try book.add(Self.id(agent), agent, now: Date()); book.keep(Self.id(agent)) }
        try book.data().write(to: support.appending(path: "agents.json"))
        let app = Controller(Pieces(agents: QuietMac(), hooks: PretendHooks(.agentMissing), installedAgents: { [:] }, sensors: QuietMac(), blocker: WorkingHelper(),
                                    phone: (link, hasCode ? URL(filePath: "/") : nil), servers: AnyServer(link: link), wakeAgents: link, offeredAgents: WakePlatform.allCases,
                                    ownShortcut: Shortcut(), login: PretendLogin(), folder: support, sleepIsOff: { false }, open: { _ in }, forgetPreferences: {}, trashYawn: {}, quit: {}))
        await app.start()
        #expect(await until { app.wakeAgents.map(\.platform) == agents })
        return (app, link)
    }

    private static func id(_ agent: WakePlatform) -> String { agentHash("test", agent.rawValue) }

    private func until(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 { if done() { return true }; try? await Task.sleep(for: .milliseconds(3)) }
        return false
    }

    private func end(_ app: Controller) async { await app.stop(); try? FileManager.default.removeItem(at: folder) }

    enum Way: CaseIterable { case replaceWakeMac, useThisMac, anotherServer }

    @Test(arguments: Way.allCases) func remembersWhoLostTheKeyUntilTheyAreConnectedAgain(way: Way) async throws {
        let (app, _) = try await open([.claude, .chatgpt, .grok], hasCode: way != .useThisMac)
        #expect(app.lostAgents.isEmpty)
        switch way {
        case .replaceWakeMac, .useThisMac:
            if way == .useThisMac { app.replaceOtherMac() }
            app.setUpPhoneAgain(newKey: way == .replaceWakeMac)
            let step = Task { await app.run(.phone) }
            #expect(await until { app.wakeAgents.isEmpty })
            step.cancel()
            await step.value
            app.closePhoneStep()
        case .anotherServer: #expect(await app.useServer("https://mine.example.com") == nil)
        }
        #expect(await until { app.lostAgents == [.claude, .chatgpt, .grok] } && app.wakeAgents.isEmpty)
        await app.stop()
        let saved = try String(contentsOf: support.appending(path: "state.json"), encoding: .utf8)
        #expect(saved.contains("lostAgents") && !WakePlatform.allCases.contains { saved.contains(Self.id($0)) }, "only who it was")
        // Yawn is opened again, and then Dots is connected.
        let (again, _) = try await open([])
        #expect(again.lostAgents == [.claude, .chatgpt, .grok])
        await again.stop()
        let (third, _) = try await open([.chatgpt])
        #expect(await until { third.lostAgents == [.claude, .grok] })
        third.removeAgent(Self.id(.chatgpt))
        #expect(await until { third.wakeAgents.isEmpty } && third.lostAgents == [.claude, .grok], "the user wanted that")
        await third.stop()
        let (last, _) = try await open([.claude, .grok])
        #expect(await until { last.lostAgents.isEmpty })
        await end(last)
    }

    @Test func knowsWhetherKeysAreMissingOrUnreadable() async throws {
        let (app, _) = try await open([])
        await app.stop()
        let keys = support.appending(path: FileStore.name), data = try Data(contentsOf: keys)
        func link() throws -> PhoneLink { try PhoneLink(relay: Self.relay, pairingFolder: folder.appending(path: "Shortcuts"), supportFolder: support) }
        #expect(try !link().hasNoKeys)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: keys.path)
        let blind = try link()
        #expect(!blind.isPaired && !blind.hasNoKeys)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keys.path)
        #expect(blind.isPaired && !blind.hasNoKeys)
        // Another Mac's.
        var other = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        other["mac"] = "another"
        try JSONSerialization.data(withJSONObject: other).write(to: keys)
        #expect(try link().hasNoKeys)
        try FileManager.default.removeItem(at: folder)
    }

    @Test func removingAnAgentLosesNobody() async throws {
        let (app, link) = try await open([.claude, .grok])
        app.removeAgent(Self.id(.claude))
        #expect(await until { app.wakeAgents.map(\.platform) == [.grok] } && app.lostAgents.isEmpty)
        try await link.makeKeys(replacing: true)
        #expect(await until { app.lostAgents == [.grok] }, "not the one that was removed before")
        await end(app)
    }

    /// The agents go with Yawn, and a new Yawn knows nothing about them.
    @Test func removingYawnLosesNobody() async throws {
        for wasLost in [false, true] {
            let (app, link) = try await open([.claude])
            if wasLost {
                try await link.makeKeys(replacing: true)
                #expect(await until { app.lostAgents == [.claude] })
            }
            await app.remove()
            #expect(!link.isPaired && !FileManager.default.fileExists(atPath: support.appending(path: "state.json").path))
            await app.stop()
            let (new, _) = try await open([])
            #expect(new.lostAgents.isEmpty)
            await end(new)
        }
    }
}
