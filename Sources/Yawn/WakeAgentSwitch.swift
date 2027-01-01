import Foundation
import Observation
import YawnCore

/// The agents in the cloud that may wake this Mac, and the page that adds one.
@MainActor @Observable final class WakeAgentSwitch {
    private(set) var agents: [WakeAgent] = []
    private(set) var adding = AgentAdding()
    /// Whether the user was sent to the place of this agent before.
    private(set) var wasOpened = false
    private(set) var guide = DotsGuide()
    /// The last one whose removal couldn't be saved.
    private(set) var cameBack: WakePlatform?
    let offered: [WakePlatform]
    @ObservationIgnored private let link: any WakeAgentLinking
    @ObservationIgnored private let clock: any TimeKeeping
    @ObservationIgnored private let openPage: @MainActor (URL, pid_t?) async -> Bool
    @ObservationIgnored private let copy: @MainActor (String) -> Void
    @ObservationIgnored private let copyInTurn: @MainActor (String, @escaping @MainActor (Clipboard.News) -> String?) -> Task<Void, Never>
    /// Hears what is pasted for Dots.
    @ObservationIgnored private var hearing: Task<Void, Never>?
    /// Runs after every change. `first` has the saved agents, once.
    @ObservationIgnored var changed: (_ first: [WakeAgent]?) -> Void = { _ in }
    /// Runs when agents are gone although the user didn't remove them: this Mac got new keys.
    @ObservationIgnored var lost: ([WakePlatform]) -> Void = { _ in }
    @ObservationIgnored private var removed: Set<WakeAgent.ID> = []
    /// Runs before this Mac may get keys because of an agent.
    @ObservationIgnored var makesKeys: () async -> Void = {}
    /// Notes that the user is sent to this agent's place, and returns whether that is the first time.
    @ObservationIgnored var isFirst: (WakePlatform) -> Bool = { _ in true }
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var limit: Task<Void, Never>?
    /// The browser that the link came from, and when.
    @ObservationIgnored private var browser: pid_t?
    @ObservationIgnored private var askedAt = 0.0
    /// A click in the first second may have been meant for a web page.
    static let tooSoon = 1.0

    init(_ link: any WakeAgentLinking, offered: [WakePlatform], clock: any TimeKeeping,
         openPage: @escaping @MainActor (URL, pid_t?) async -> Bool, copy: @escaping @MainActor (String) -> Void,
         copyInTurn: @escaping @MainActor (String, @escaping @MainActor (Clipboard.News) -> String?) -> Task<Void, Never>) {
        self.link = link; self.offered = offered; self.clock = clock; self.openPage = openPage; self.copy = copy; self.copyInTurn = copyInTurn
    }

    /// Whether the connection to the server is needed, and with it this Mac's keys.
    var needsLink: Bool {
        // The news that an agent was added may come a moment after the page says so.
        if case .added = adding.page { return true }
        return !agents.isEmpty || adding.page.isGoingOn
    }

    func start() {
        guard listener == nil else { return }
        listener = Task { [weak self, news = link.agents()] in
            var isFirst = true
            for await agents in news {
                guard let self else { return }
                let gone = self.agents.filter { old in !removed.contains(old.id) && !agents.contains { $0.id == old.id } }
                if self.agents != agents { self.agents = agents }
                if !gone.isEmpty { lost(gone.map(\.platform)) }
                adding.woke(Set(agents.filter { !$0.wakes.isEmpty }.map(\.platform)))
                changed(isFirst ? agents : nil)
                isFirst = false
            }
        }
    }

    /// Waits until a sign-in that was going on has cleaned up.
    func stop() async {
        listener?.cancel()
        close()
        await work?.value
    }

    func setPhoneMayWake(_ mayWake: Bool) { link.setPhoneMayWake(mayWake) }

    // MARK: Adding

    /// The user clicked on the agent's button.
    func add(_ platform: WakePlatform) {
        guard !adding.page.isGoingOn, offered.contains(platform) else { return }
        adding.open(platform, at: clock.steady)
        waitForTheEnd()
        changed(nil)
        run { [link, makesKeys, weak self] in
            await makesKeys()
            let address = try await link.prepareForAgents()
            return { $0.isReady(address: address); self?.goThere(platform, address) }
        }
    }

    private func waitForTheEnd() {
        limit?.cancel()
        limit = Task { [weak self, clock] in
            do { try await clock.sleep(AgentAdding.lasts) } catch { return }
            self?.tick()
        }
    }

    /// Opens the place where the user connects the agent, with everything that can be brought along.
    private func goThere(_ platform: WakePlatform, _ address: String) {
        wasOpened = !isFirst(platform)
        if platform == .chatgpt { startGuide(address) } else if let text = platform.pasted(for: address) { copy(text) }
        open(platform.place(for: address), of: platform)
    }

    private func open(_ place: URL, of platform: WakePlatform) {
        Task { [openPage] in
            if await !openPage(place, nil), let page = platform.download { _ = await openPage(page, nil) }
        }
    }

    // MARK: The guide for Dots

    /// From its first page, because the form in the browser is empty too.
    private func startGuide(_ address: String) {
        guide = DotsGuide()
        guide.copies(.name, at: clock.steady)
        hearing?.cancel()
        hearing = copyInTurn(DotsGuide.Field.name.text(for: address)) { [weak self] news in
            guard let self, adding.page == .steps(.chatgpt, address: address) else { return nil }
            switch news {
            case .taken: return guide.wasTaken(at: clock.steady)?.text(for: address)
            case .replaced:
                guide.wasReplaced()
                return nil
            }
        }
    }

    func turnGuide(to page: Int) { guide.turn(to: page) }

    func copyForDots(_ field: DotsGuide.Field) {
        guard case .steps(.chatgpt, let address) = adding.page else { return }
        hearing?.cancel()
        guide.copies(field, at: clock.steady)
        copy(field.text(for: address))
    }

    /// Someone who closed the page in the browser goes on from here.
    func goThereAgain() {
        guard case .steps(let platform, let address) = adding.page else { return }
        adding.goOn(at: clock.steady)
        waitForTheEnd()
        goThere(platform, address)
    }

    /// Opens the agent's chat. Its first message is copied, because only the user can send it.
    func tryIt() {
        guard let platform = adding.tries(at: clock.steady) else { return }
        waitForTheEnd()
        copy(WakePlatform.trial)
        open(platform.chat, of: platform)
    }

    private func tick() {
        hearing?.cancel()
        adding.tick(at: clock.steady)
        changed(nil)
    }

    /// One after another. The page changes at the end, unless the user has closed it.
    private func run(_ step: @escaping @MainActor () async throws -> (inout AgentAdding) -> Void) {
        work = Task { [before = work] in
            await before?.value
            do {
                let end = try await step()
                if !Task.isCancelled { end(&adding) }
            } catch { if !Task.isCancelled { adding.ended(error as? AgentProblem ?? .noServer) } }
            if !Task.isCancelled { changed(nil) }
        }
    }

    func close() {
        guard adding.page != .closed else { return }
        limit?.cancel()
        hearing?.cancel()
        adding.close()
        // The connection is needed until the sign-in has cleaned up.
        work?.cancel()
        work = Task { [before = work] in
            await before?.value
            if !Task.isCancelled { changed(nil) }
        }
    }

    /// A link from the page of the server, and the program that sent it. Returns whether Yawn has something to show.
    func opened(_ url: URL, server: URL, from sender: pid_t?) -> Bool {
        // Yawn may be behind the browser. A web page can do this too, so the next click may be meant for that one again.
        if adding.answers(url, server: server, at: clock.steady) {
            if case .steps = adding.page { wasOpened = true }       // it may be from an old Wake Mac, and then the page says what to do
            askedAt = clock.steady
            return true
        }
        let before = adding.page
        if adding.opened(url, server: server, at: clock.steady) { (browser, askedAt) = (sender, clock.steady) }
        guard adding.page != before else { return false }
        changed(nil)
        return true
    }

    func answer(allow: Bool) {
        guard case .asking = adding.page, !allow || clock.steady - askedAt >= Self.tooSoon else { return }
        guard let request = adding.answer(at: clock.steady) else { return changed(nil) }
        limit?.cancel()
        hearing?.cancel()
        let open: @MainActor @Sendable (URL) async -> Bool = { [openPage, browser] in await openPage($0, browser) }
        guard allow else {
            adding.ended(nil)
            Task { _ = await open(request.refused) }
            return changed(nil)
        }
        changed(nil)
        run { [link] in
            try await link.add(request) { await open($0) }
            return { $0.allowed() }
        }
    }

    // MARK: Removing

    /// `done` runs in any case: the agent is gone now, even if that couldn't be saved.
    func remove(_ id: WakeAgent.ID, done: @escaping () -> Void) {
        guard let agent = agents.first(where: { $0.id == id }) else { return }
        cameBack = nil
        removed.insert(id)
        Task {
            do { try await link.remove(id) } catch { cameBack = agent.platform }
            done()
        }
    }
}
