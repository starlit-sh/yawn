import Foundation
import Testing
@testable import YawnCore

private let server = URL(string: "https://wake.example.com")!
private let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

/// The numbers that the server's tests use too.
nonisolated(unsafe) private let vectors: [String: Any] = {
    let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "YawnLinkTests/agent-vectors.json")
    return try! JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
}()
nonisolated(unsafe) private let signIn = vectors["signIn"] as! [String: Any]

private func link(_ change: (inout [(String, String)]) -> Void = { _ in }, start: String = "sh.starlit.yawn://agent?") -> URL {
    var fields = [("v", "1"), ("server", "https%3A%2F%2Fwake.example.com"), ("return", "https%3A%2F%2Fclaude.ai%2Fapi%2Fmcp%2Fauth_callback"),
                  ("client", "a"), ("challenge", challenge), ("state", "b")]
    change(&fields)
    return URL(string: start + fields.map { "\($0)=\($1)" }.joined(separator: "&"))!
}
private func with(_ name: String, _ value: String) -> URL { link { fields in for i in fields.indices where fields[i].0 == name { fields[i].1 = value } } }
private func fault(_ link: URL, _ picked: WakePlatform = .claude, server: URL = server) -> AgentRequest.Fault? {
    if case .failure(let fault) = AgentRequest.read(link, server: server, picked: picked) { fault } else { nil }
}

@Test func theLimitsAreTheSameAsTheServersNumbers() throws {
    let all = try #require(vectors["limits"] as? [[String: Any]])
    #expect(all.count == 7)
    for one in all {
        let wakes = (one["wakes"] as! [Double]).map { Date(timeIntervalSince1970: $0) }
        #expect(AgentLimits.rest(after: wakes.shuffled(), now: Date(timeIntervalSince1970: one["now"] as! Double)) == one["rest"] as! Double, "\(one)")
    }
}

struct AgentLinkCheckTests {
    @Test func theLinkOfTheVectorsIsRead() throws {
        let text = try #require(signIn["link"] as? String), request = try AgentRequest.read(#require(URL(string: text)), server: server, picked: .claude).get()
        #expect(request.state == signIn["state"] as? String && request.client == signIn["client"] as? String && request.challenge == signIn["challenge"] as? String)
        #expect(request.returnAddress == signIn["return"] as? String && request.platform == .claude)
        #expect(request.allowed(code: signIn["code"] as! String).absoluteString == signIn["location"] as? String)
        #expect(request.refused.absoluteString == signIn["refused"] as? String)
        // The user's own server may be saved with a slash at the end.
        #expect(fault(link(), server: URL(string: "https://wake.example.com/")!) == nil)
    }

    @Test func anythingElseIsIgnored() {
        #expect(fault(link()) == nil)
        let bad: [(String, URL)] = [
            ("scheme", link(start: "yawn://agent?")), ("capitals", link(start: "SH.starlit.yawn://agent?")), ("host", link(start: "sh.starlit.yawn://wake?")),
            ("path", link(start: "sh.starlit.yawn://agent/?")), ("path 2", link(start: "sh.starlit.yawn://agent/x?")), ("port", link(start: "sh.starlit.yawn://agent:1?")),
            ("user", link(start: "sh.starlit.yawn://a@agent?")), ("fragment", URL(string: link().absoluteString + "#x")!), ("too long", with("state", String(repeating: "a", count: 8200))),
            ("no version", link { $0.removeFirst() }), ("two versions", link { $0.append(("v", "1")) }), ("version 0", with("v", "0")), ("version x", with("v", "x")), ("version 01", with("v", "01")),
            ("one more", link { $0.append(("command", "ls")) }), ("minutes", link { $0.append(("minutes", "900")) }), ("twice", link { $0.append(("state", "c")) }), ("empty one", link { $0.append(("", "")) }),
            ("one less", link { $0.removeLast() }), ("no state", with("state", "")), ("no client", with("client", "")), ("long client", with("client", String(repeating: "a", count: 513))),
            ("long state", with("state", String(repeating: "a", count: 2049))), ("not ASCII", with("state", "%C3%A4")), ("a line", with("state", "a%0Ab")), ("broken", with("state", "%FF")),
            ("challenge", with("challenge", String(challenge.dropLast()))), ("challenge 2", with("challenge", challenge.dropLast() + "%3D")),
            ("another site", with("return", "https%3A%2F%2Fclaude.ai.example.com%2Fapi%2Fmcp%2Fauth_callback")), ("a slash more", with("return", "https%3A%2F%2Fclaude.ai%2Fapi%2Fmcp%2Fauth_callback%2F")),
            ("this Mac", with("return", "http%3A%2F%2Flocalhost%3A8787%2Foauth%2Fcallback")), ("this Mac 2", with("return", "http%3A%2F%2F127.0.0.1%3A8787%2F")),
            ("another agent", with("return", "https%3A%2F%2Fchatgpt.com%2Fconnector_platform_oauth_redirect")),
        ]
        for (name, link) in bad { #expect(fault(link) == .ignored, "\(name)") }
        #expect(fault(link(), .chatgpt) == .ignored, "only the one that the user picked")
        // A plus stays one.
        #expect(try! AgentRequest.read(with("state", "a+b"), server: server, picked: .claude).get().state == "a+b")
    }

    @Test func saysWhenYawnOrTheServerIsTheWrongOne() {
        #expect(fault(with("v", "2")) == .tooNew && fault(with("v", "10")) == .tooNew)
        for other in ["https%3A%2F%2Fother.example.com", "https%3A%2F%2Fwake.example.com%2F", "http%3A%2F%2Fwake.example.com", "https%3A%2F%2FWAKE.example.com"] {
            #expect(fault(with("server", other)) == .otherServer, "\(other)")
        }
    }

    @Test func eachAgentOnlyGetsItsOwnAddresses() {
        for agent in WakePlatform.allCases {
            #expect(agent.returnAddresses.allSatisfy { $0.hasPrefix("https://") && !$0.contains("localhost") && !$0.contains("127.0.0.1") })
            for other in WakePlatform.allCases {
                for address in other.returnAddresses { #expect((fault(with("return", AgentRequest.encoded(address)), agent) == nil) == (agent == other)) }
            }
        }
    }

    /// The same addresses as in the server's tests.
    @Test func chatGPTMayNameItsConnectorInTheAddress() throws {
        let all = try #require(vectors["chatgptReturns"] as? [String: [String]]), right = try #require(all["right"]), wrong = try #require(all["wrong"])
        #expect(right.count >= 5 && wrong.count >= 25)
        for address in right {
            let request = try AgentRequest.read(with("return", AgentRequest.encoded(address)), server: server, picked: .chatgpt).get()
            #expect(request.returnAddress == address)
            #expect(request.allowed(code: "yawn1c.x").absoluteString == address + "?code=yawn1c.x&state=b&iss=https%3A%2F%2Fwake.example.com", "the code goes there and nowhere else")
            #expect(request.refused.absoluteString.hasPrefix(address + "?error=access_denied&"))
            #expect([WakePlatform.claude, .grok].allSatisfy { fault(with("return", AgentRequest.encoded(address)), $0) == .ignored })
        }
        for address in wrong {
            let encoded = address.utf8.map { String(format: "%%%02X", $0) }.joined()
            for agent in WakePlatform.allCases {
                #expect(!agent.isReturn(address), "\(address.debugDescription)")
                #expect(fault(with("return", encoded), agent) == .ignored, "\(address.debugDescription)")
            }
        }
    }

    /// Nobody wants to type all of this.
    @Test func bringsEverythingToTheAgentsPage() {
        let address = "https://wake.example.com/mcp"
        #expect(WakePlatform.claude.place(for: address).absoluteString
            == "https://claude.ai/customize/connectors?modal=add-custom-connector&connectorName=Wake%20Mac&connectorUrl=https%3A%2F%2Fwake.example.com%2Fmcp")
        #expect(WakePlatform.claude.pasted(for: address) == nil, "the clipboard stays as it is")
        #expect(WakePlatform.chatgpt.place(for: address).absoluteString == "https://chatgpt.com/plugins" && WakePlatform.chatgpt.pasted(for: address) == address)
        let message = WakePlatform.grok.pasted(for: address) ?? "", link = WakePlatform.grok.place(for: address)
        #expect(link.scheme == "grokbot" && link.host() == "app" && link.path() == "/v1/prompt")
        #expect(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "text", value: message)])
        // Grok Bot takes up to 1,000 characters, and line breaks become spaces.
        #expect(message.contains(address + " ") && message.hasSuffix(WakePlatform.hint) && message.count < 1000 && !message.contains("\n"))
    }
}

/// `#expect` can't change a value.
private final class Adding {
    private var value = AgentAdding()
    var page: AgentAdding.Page { value.page }
    func open(_ agent: WakePlatform, at now: Double) { value.open(agent, at: now) }
    func isReady(address: String) { value.isReady(address: address) }
    func opened(_ link: URL, server: URL, at now: Double) -> Bool { value.opened(link, server: server, at: now) }
    func answers(_ link: URL, at now: Double) -> Bool { value.answers(link, server: server, at: now) }
    func answer(at now: Double) -> AgentRequest? { value.answer(at: now) }
    func allowed() { value.allowed() }
    func goOn(at now: Double) { value.goOn(at: now) }
    func ended(_ problem: AgentProblem?) { value.ended(problem) }
    func close() { value.close() }
    func tick(at now: Double) { value.tick(at: now) }
    func tries(at now: Double) -> WakePlatform? { value.tries(at: now) }
    func woke(_ platforms: Set<WakePlatform>) { value.woke(platforms) }
}

struct AgentAddingTests {
    private func waiting(at now: Double = 100) -> Adding {
        let adding = Adding()
        adding.open(.claude, at: now)
        adding.isReady(address: "x")
        return adding
    }

    @Test func nothingHappensUnlessTheUserAskedForIt() {
        let adding = Adding()
        #expect(!adding.opened(link(), server: server, at: 0) && adding.page == .closed)
        adding.open(.chatgpt, at: 0)
        #expect(!adding.opened(link(), server: server, at: 1) && adding.page == .preparing(.chatgpt))
        adding.isReady(address: "x")
        #expect(!adding.opened(link(), server: server, at: 1) && adding.page == .steps(.chatgpt, address: "x"), "that was the button of ChatGPT")
    }

    @Test func thereIsOneQuestionForEachClick() throws {
        for allows in [true, false] {
            let adding = waiting()
            #expect(adding.opened(link(), server: server, at: 101))
            let page = adding.page
            #expect(!adding.opened(with("state", "other"), server: server, at: 102) && adding.page == page)
            #expect(adding.answer(at: 103)?.state == "b" && adding.page == .finishing(.claude))
            #expect(adding.answer(at: 103) == nil)
            if allows { adding.allowed() } else { adding.ended(nil) }
            #expect(adding.page == (allows ? .added(.claude) : .closed))
            #expect(!adding.opened(link(), server: server, at: 104) && adding.page == (allows ? .added(.claude) : .closed))
        }
    }

    /// The question would look the same for a stranger's sign-in.
    @Test func onlyTheOwnTicketBringsUpTheQuestion() {
        let own = String(repeating: "0a", count: 16), other = String(repeating: "0b", count: 16), adding = Adding()
        func with(ticket: String) -> URL { URL(string: link().absoluteString + "&ticket=\(ticket)")! }
        adding.open(.claude, at: 100)
        adding.isReady(address: AgentRequest.address(of: "https://wake.example.com", ticket: own))
        for link in [link(), with(ticket: other), with(ticket: own.uppercased()), with(ticket: own + "&ticket=" + own), with(ticket: ""), with(ticket: own + "0")] {
            #expect(!adding.opened(link, server: server, at: 101) && adding.page.isGoingOn, "\(link)")
        }
        // An old Wake Mac may have sent these. Yawn comes to the front, but asks nothing.
        for link in [link(), with(ticket: other)] { #expect(adding.answers(link, at: 101) && !adding.answers(link, at: 700)) }
        #expect(!adding.answers(with(ticket: own), at: 101) && !adding.answers(with(ticket: ""), at: 101))
        #expect(adding.opened(with(ticket: own), server: server, at: 102))
        guard case .asking = adding.page else { Issue.record("\(adding.page)"); return }
    }

    @Test func itEndsAfterTenMinutes() {
        var adding = waiting()
        #expect(!adding.opened(link(), server: server, at: 700))
        adding.tick(at: 699)
        #expect(adding.page == .steps(.claude, address: "x"))
        adding.tick(at: 700)
        #expect(adding.page == .failed(.notFinished, .claude))
        adding = waiting()
        #expect(adding.opened(link(), server: server, at: 699))
        #expect(adding.answer(at: 701) == nil && adding.page == .failed(.notFinished, .claude))
    }

    /// The link brings Yawn to the front again, but never for another sign-in, and not days later.
    @Test func theSameLinkOnlyCountsForAWhile() {
        let adding = waiting()
        #expect(!adding.answers(link(), at: 101), "it is a new one")
        #expect(adding.opened(link(), server: server, at: 101))
        #expect(adding.answers(link(), at: 102) && !adding.answers(with("state", "other"), at: 102))
        adding.tick(at: 700)
        #expect(adding.answers(link(), at: 3699) && !adding.answers(link(), at: 3700))
        adding.ended(.noServer)
        #expect(!adding.answers(link(), at: 701))
    }

    /// After a wrong click the user tries again in the browser. A web page can't bring Yawn to the front much later.
    @Test func whoLeftByMistakeIsShownYawnForAWhile() {
        for refuses in [true, false] {
            let adding = waiting(), again = with("state", "other")
            #expect(adding.opened(link(), server: server, at: 101))
            if refuses { #expect(adding.answer(at: 102) != nil); adding.ended(nil) } else { adding.close() }
            #expect(adding.page == .closed && adding.answers(again, at: 1299) && !adding.answers(again, at: 1300))
            #expect(adding.answers(link(), at: 103) == !refuses, "that link got its no")
            #expect(!adding.opened(again, server: server, at: 103) && adding.page == .closed, "and nothing is asked")
        }
    }

    /// The page in the browser may be closed, and opened again from Yawn.
    @Test func openingThePageAgainGivesTheWholeTime() {
        var adding = waiting()
        adding.goOn(at: 650)
        adding.tick(at: 1249)
        #expect(adding.page == .steps(.claude, address: "x") && adding.opened(link(), server: server, at: 1249))
        adding = waiting()
        adding.goOn(at: 700)
        #expect(!adding.opened(link(), server: server, at: 701), "too late")
    }

    @Test func yawnComesBackOnceItIsOver() {
        let end = AgentAdding.Page.finishing(.claude)
        for page in [AgentAdding.Page.added(.claude), .failed(.notFinished, .claude)] { #expect(page.isEnd(of: end) && !page.isEnd(of: .steps(.claude, address: "x"))) }
        #expect(!AgentAdding.Page.closed.isEnd(of: end) && !end.isEnd(of: end))
    }

    /// The first message. Yawn comes back once that agent has woken the Mac, but not for a wake much later.
    @Test func theFirstMessageEndsWithItsWake() {
        func added() -> Adding {
            let adding = waiting()
            _ = adding.opened(link(), server: server, at: 101)
            _ = adding.answer(at: 102)
            adding.allowed()
            return adding
        }
        #expect(waiting().tries(at: 101) == nil, "it isn't connected yet")
        var adding = added()
        #expect(adding.tries(at: 200) == .claude && adding.page == .trying(.claude) && !adding.page.isGoingOn)
        #expect(!adding.opened(link(), server: server, at: 201), "no second sign-in")
        adding.woke([.grok])
        #expect(adding.page == .trying(.claude))
        #expect(adding.tries(at: 300) == .claude)
        adding.tick(at: 899)
        let before = adding.page
        adding.woke([.claude])
        #expect(adding.page == .worked(.claude) && adding.page.isEnd(of: before) && !adding.page.isEnd(of: .added(.claude)))
        #expect(adding.tries(at: 301) == nil)
        adding = added()
        _ = adding.tries(at: 200)
        adding.tick(at: 800)
        adding.woke([.claude])
        #expect(adding.page == .closed)
        // Somebody may write the message without the button.
        adding = added()
        adding.woke([.claude])
        #expect(adding.page == .worked(.claude))
    }

    @Test func theFirstMessageFitsIntoALink() {
        #expect(WakePlatform.chatgpt.chat.absoluteString == "https://chatgpt.com/dots", "a usual chat is not the Dot")
        #expect(WakePlatform.allCases.allSatisfy { ["https", "grokbot"].contains($0.chat.scheme) } && WakePlatform.trial.count < 1000)
        #expect(URLComponents(url: WakePlatform.grok.chat, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "text", value: WakePlatform.trial)])
    }

    @Test func saysWhatIsWrongWithALink() {
        var adding = waiting()
        #expect(!adding.opened(with("v", "2"), server: server, at: 101) && adding.page == .failed(.yawnTooOld, .claude))
        adding = waiting()
        #expect(!adding.opened(link(), server: URL(string: "https://mine.example.com")!, at: 101) && adding.page == .failed(.otherServer, .claude))
    }
}
