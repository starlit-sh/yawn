import Foundation
import YawnCore

/// A server other than Yawn's own that passes the iPhone's wake requests on to this Mac. The code for one is in relay/.
enum Server {
    /// The address in what the user typed or pasted, or nil if that isn't the address of a server. Only https is
    /// accepted, and nothing after the name but a slash. A port isn't accepted either, because macOS only keeps
    /// connections to the usual one (443) alive during sleep.
    static func address(_ typed: String) -> URL? {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard typed.count <= 200, let match = typed.wholeMatch(of: /(?:https:\/\/)?((?:[a-z0-9\-]+\.)+[a-z][a-z0-9\-]*)\/?/) else { return nil }
        return URL(string: "https://\(match.1)")
    }

    /// Sends one wake request for a Mac that doesn't exist, with a random pass. Only a Yawn server that works can
    /// answer that this Mac isn't connected. The server learns nothing about this Mac's own secrets.
    static func check(_ server: URL, ask: (URLRequest) async throws -> Data = ask) async throws {
        struct Press: Encodable { var v = 1, type = "wake", ts: Int, nonce: String, lane = "main", proof: String }
        struct Answer: Decodable { let ok: Bool, error: String }
        var request = URLRequest(url: server.appending(path: "send"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(try randomBytes(32).hex)", forHTTPHeaderField: "Authorization")
        request.setValue("Yawn", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(Press(ts: Int(Date().timeIntervalSince1970), nonce: randomBytes(16).hex, proof: randomBytes(32).hex))
        let data: Data
        do { data = try await ask(request) } catch URLError.notConnectedToInternet { throw ServerProblem.offline } catch { throw ServerProblem.noAnswer }
        // The other two answers also come from a Yawn server: `stale` if this Mac's clock is wrong, and `rate_limited`
        // if the server got too many requests.
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data), !answer.ok,
              ["mac_not_connected", "stale", "rate_limited"].contains(answer.error) else { throw ServerProblem.noAnswer }
    }

    /// Whether agents in the cloud can sign in at this server. Throws an `AgentProblem` if not. Returns whether it knows tickets.
    static func takesAgents(_ server: URL, ask: (URLRequest) async throws -> (Data, status: Int) = { try await fetch($0, upTo: 4096) }) async throws -> Bool {
        struct Answer: Decodable { let yawn_agents: Int, yawn_ticket: Int? }
        var request = URLRequest(url: server.appending(path: ".well-known/oauth-authorization-server"))
        request.setValue("Yawn", forHTTPHeaderField: "User-Agent")
        let data: Data, status: Int
        do { (data, status) = try await ask(request) } catch URLError.notConnectedToInternet { throw AgentProblem.offline } catch { throw AgentProblem.noServer }
        if status >= 500 || status == 429 { throw AgentProblem.noServer }
        guard status == 200, let answer = try? JSONDecoder().decode(Answer.self, from: data), answer.yawn_agents >= 1 else { throw AgentProblem.serverTooOld }
        return answer.yawn_ticket == 1
    }

    private static func ask(_ request: URLRequest) async throws -> Data { try await fetch(request, upTo: 1000).0 }

    /// A Yawn server never says more than `most` bytes, and another one might never stop.
    private static func fetch(_ request: URLRequest, upTo most: Int) async throws -> (Data, status: Int) {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 10
        settings.timeoutIntervalForResource = 10
        let session = URLSession(configuration: settings, delegate: StayThere(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var data = Data()
        let (bytes, response) = try await session.bytes(for: request)
        for try await byte in bytes {
            data.append(byte)
            if data.count > most { break }
        }
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// Doesn't follow a redirect to another address, because the real connection doesn't either.
    private final class StayThere: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

extension PhoneLink {
    /// The server at an address the user typed, or nil for Yawn's own. Throws a `ServerProblem` if no
    /// Yawn server answers there.
    public func server(at typed: String) async throws -> URL? {
        guard typed.contains(where: { !$0.isWhitespace }) else {
            try await Server.check(usual)
            return nil
        }
        guard let server = Server.address(typed) else { throw ServerProblem.notAnAddress }
        try await Server.check(server)
        return server == usual ? nil : server
    }
}
