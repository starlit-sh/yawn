import Foundation
import os
import Security
@testable import YawnLink

/// The relay's own code, run by Node on 127.0.0.1, behind a small door that can break connections on command.
/// Node leaves by itself when its input closes, so nothing outlives the tests.
final class LocalRelay: @unchecked Sendable {
    struct Failed: Error {}
    struct NoNode: Error, CustomStringConvertible { let description = "These tests need Node 24. It's neither in PATH nor from Homebrew." }
    /// `flooding` sends 100 MB to whoever connects.
    let plain: URL, secure: URL, flooding: URL, certificate: SecCertificate
    private let process = Process(), input = Pipe(), folder: URL
    private let commands = OSAllocatedUnfairLock(initialState: 0)

    private static let script = """
        import net from "node:net"; import tls from "node:tls"; import fs from "node:fs"; import readline from "node:readline";
        const [local, dir] = process.argv.slice(1);
        const { startLocal } = await import(local);
        const { frame, readFrames } = await import(new URL("../../relay/ws.mjs", local));
        const relay = await startLocal();
        const pairs = new Set();
        let refused = -1, silentOverIPv4 = false, stuck = null;
        const count = {}, late = [];
        let told = "", takesAgents = null, answersAgents = false;
        // Whole or not at all, because the tests may be reading it.
        const save = (name, value) => { fs.writeFileSync(dir + "/saving", String(value)); fs.renameSync(dir + "/saving", dir + "/" + name); };
        // Everything that goes to the Mac.
        const give = (pair, data) => {
          if (pair.frozen || pair.lost) return;
          if (pair.held) return pair.held.push(data);
          pair.client.write(data);
          save("told", count.told = (count.told || 0) + data.toString("latin1").split("yawn-pong").length - 1);
        };
        const door = (client) => {
          client.on("error", () => {});
          if (Array.isArray(stuck)) return stuck.push(client.pause());
          let unread = Buffer.alloc(0), upgraded = false, isMac = false;
          client.on("data", (data) => {
            unread = Buffer.concat([unread, data]);
            if (!upgraded) {
              const end = unread.indexOf("\\r\\n\\r\\n");
              if (end < 0) return;
              upgraded = true;
              isMac = unread.toString().startsWith("GET /mac");
              unread = unread.subarray(end + 4);
            }
            if (!isMac) return;
            unread = readFrames(unread, (op, text) => {
              const kind = op === 10 ? "pongs" : op !== 1 ? "other" : text.toString() === "yawn-ping" ? "pings" : "answers";
              if (op === 1 && text.includes('"t":"agent')) save("agents", (told += text + "\\n"));
              count[kind] = (count[kind] || 0) + 1;
              save(kind, count[kind]);
            });
          });
          count.visits = (count.visits || 0) + 1;
          save("visits", count.visits);
          client.once("data", (first) => save("request", first));
          if (refused >= 0) {
            save("refused", ++refused);
            return client.once("data", () => client.end("HTTP/1.1 503 Service Unavailable\\r\\nContent-Type: text/html\\r\\n\\r\\n<html>Error 1101</html>"));
          }
          if (takesAgents) client.once("data", (first) => {
            if (first.toString().startsWith("GET /.well-known/oauth-authorization-server ")) client.end("HTTP/1.1 " + takesAgents);
          });
          const inner = net.connect(Number(new URL(relay.url).port), "127.0.0.1");
          const pair = { client, inner };
          // Only the Mac's connections are broken on command, not the iPhone's requests.
          client.once("data", (first) => {
            if (!first.toString().startsWith("GET /mac")) return;
            pairs.add(pair);
            pair.lost = silentOverIPv4 && client.localFamily === "IPv4";
          });
          // Resets, because the local relay does not notice a connection that is only half closed.
          for (const [from, to] of [[client, inner], [inner, client]]) {
            from.on("error", () => {});
            from.on("close", () => { if (!pair.frozen && !(silentOverIPv4 && to === client)) to.resetAndDestroy(); pairs.delete(pair); });
          }
          client.pipe(inner);
          // Most tests play the server's part for agents themselves, so its own words about them stay here.
          inner.on("data", (data) => { if (answersAgents || !data.includes('"t":"agent')) give(pair, data); });
          // The local relay only hangs up on a connection it replaces. The real one says 4000 first.
          inner.on("end", () => { if (silentOverIPv4 || stuck) client.write(frame(8, Buffer.from([15, 160]), false)); if (!pair.lost) client.end(); });
        };
        const plain = net.createServer({ pauseOnConnect: true }, (client) => { door(client); if (!Array.isArray(stuck)) client.resume(); });
        const identity = { key: fs.readFileSync(dir + "/key.pem"), cert: fs.readFileSync(dir + "/cert.pem") };
        const secure = tls.createServer(identity, door);
        const plain6 = net.createServer(door);
        const flooding = tls.createServer(identity, (client) => { client.on("error", () => {}); client.write(Buffer.alloc(100_000_000)); });
        flooding.on("tlsClientError", () => {});
        secure.on("tlsClientError", () => {});
        const listen = (server, port = 0, address = "127.0.0.1") => new Promise((done, failed) => {
          server.once("error", failed).listen(port, address, () => { server.off("error", failed); done(server.address().port); });
        });
        // Both have the same port. Something else may already use the one that macOS found for IPv4, then it takes another.
        let port = 0;
        while (!port) {
          const found = await listen(plain);
          try { port = await listen(plain6, found, "::1"); } catch (error) {
            if (error.code !== "EADDRINUSE") throw error;
            await new Promise((done) => plain.close(done));
          }
        }
        console.log(port + " " + await listen(secure) + " " + await listen(flooding));
        const lines = readline.createInterface({ input: process.stdin });
        const run = (line) => {
          if (line === "freeze") for (const p of pairs) { p.frozen = true; p.client.unpipe(); p.client.resume(); }
          else if (line === "cut" || line === "refuse") { if (line === "refuse") refused = 0; for (const p of pairs) p.client.destroy(); }
          else if (line === "stall") for (const p of pairs) p.held = [];
          else if (line === "unstall") for (const p of pairs) { const held = p.held; p.held = null; held.forEach((data) => give(p, data)); }
          else if (line === "hold up") stuck = [];
          else if (line === "hurry up") { late.push(...stuck); stuck = true; }
          // On this Mac everything has arrived long ago. On a real network a reset means that the rest never does.
          else if (line === "arrive") for (const client of late.splice(0)) {
            const all = [];
            client.on("data", (data) => all.push(data));
            client.on("end", () => net.connect(Number(new URL(relay.url).port), "127.0.0.1").on("error", () => {}).end(Buffer.concat(all)).resume());
            client.resume();
          }
          else if (line === "macs") save("macs", [...relay.macs.values()].reduce((sum, mac) => sum + mac.sockets.size, 0));
          else if (line === "mute") for (const p of pairs) { p.client.unpipe(); p.client.resume(); }
          else if (line === "silent over IPv4") silentOverIPv4 = true;
          else if (line === "answer agents") answersAgents = true;
          else if (line.startsWith("agents ")) takesAgents = JSON.parse(line.slice(7));
          else if (line === "resend") for (const mac of relay.macs.values()) mac.core.macConnected("main");
          else if (line.startsWith("raw ")) for (const p of pairs) give(p, Buffer.from(line.slice(4), "hex"));
          else if (line.startsWith("frames ")) {
            const [, opcode, count, hex] = line.split(" ");
            const all = Buffer.concat(Array(Number(count)).fill(frame(Number(opcode), Buffer.from(hex, "hex"), false)));
            for (const p of pairs) give(p, all);
          }
          else for (const p of pairs) give(p, frame(1, line, false));
        };
        let done = 0;
        lines.on("line", (line) => { run(line); save("done", ++done); });
        lines.on("close", () => process.exit(0));
        """

    /// A new certificate and its key for each run of the tests. Making one takes longer than most tests.
    private static let identity = Result {
        let folder = FileManager.default.temporaryDirectory.appending(path: "yawn-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = """
            [req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=127.0.0.1
            [ext]\nsubjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:TRUE\n
            """
        try config.write(to: folder.appending(path: "c.cnf"), atomically: true, encoding: .utf8)
        let openssl = Process()
        openssl.executableURL = URL(filePath: "/usr/bin/openssl")
        openssl.currentDirectoryURL = folder
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-sha256", "-config", "c.cnf", "-keyout", "key.pem", "-out", "cert.pem"]
        openssl.standardError = FileHandle.nullDevice
        // Not `waitUntilExit`, which can wait forever on the threads that tests run on.
        let finished = DispatchSemaphore(value: 0)
        openssl.terminationHandler = { _ in finished.signal() }
        try openssl.run()
        finished.wait()
        let pem = try String(contentsOf: folder.appending(path: "cert.pem"), encoding: .utf8)
        let base64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-") }.joined()
        guard let der = Data(base64Encoded: base64), let certificate = SecCertificateCreateWithData(nil, der as CFData) else { throw Failed() }
        return (certificate, pem, key: try String(contentsOf: folder.appending(path: "key.pem"), encoding: .utf8))
    }

    /// The one that `node` in a terminal starts, wherever it comes from. Xcode's PATH lacks Homebrew's folders.
    static func node(path: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> String? {
        (path.split(separator: ":") + ["/opt/homebrew/bin", "/usr/local/bin"]).map { $0 + "/node" }.first(where: FileManager.default.isExecutableFile)
    }

    init() throws {
        let identity = try Self.identity.get()
        certificate = identity.0
        folder = FileManager.default.temporaryDirectory.appending(path: "yawn-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try identity.1.write(to: folder.appending(path: "cert.pem"), atomically: true, encoding: .utf8)
        try identity.key.write(to: folder.appending(path: "key.pem"), atomically: true, encoding: .utf8)

        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        guard let node = Self.node() else { throw NoNode() }
        let output = Pipe()
        process.executableURL = URL(filePath: node)
        process.arguments = ["--input-type=module", "-e", Self.script, tests.appending(path: "server-wake/local-server.mjs").absoluteString, folder.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        var line = ""
        while !line.hasSuffix("\n") {
            let data = output.fileHandleForReading.availableData
            if data.isEmpty { throw Failed() }
            line += String(decoding: data, as: UTF8.self)
        }
        let ports = line.split(whereSeparator: \.isWhitespace)
        plain = URL(string: "http://127.0.0.1:\(ports[0])")!
        secure = URL(string: "https://127.0.0.1:\(ports[1])")!
        flooding = URL(string: "https://127.0.0.1:\(ports[2])")!
    }

    deinit {
        process.terminate()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Keeps every current connection open but silent, like a path that died while the Mac slept.
    func freeze() { command("freeze") }
    /// Nothing reaches the Mac any more. What it misses comes with `unstall`.
    func stall() { command("stall") }
    func unstall() { command("unstall") }
    /// Loses everything the Mac says from now on, on its current connection.
    func mute() { command("mute") }
    /// Takes the Mac's new connections over IPv4 from now on, but its answers get lost.
    func staySilentOverIPv4() { command("silent over IPv4") }
    /// New connections get stuck on the way, from `holdUp` until `hurryUp`. What they said until then gets here with `arrive`, however late.
    func holdUp() { command("hold up") }
    func hurryUp() { command("hurry up") }
    func arrive() { command("arrive") }
    /// What the relay does when the Mac has a new connection: sends the requests again that still wait for an answer.
    func resend() { command("resend") }
    /// From now on the Mac hears what the relay itself says about agents.
    func answerAgents() { command("answer agents") }
    /// Answers the question whether agents can sign in here.
    func takeAgents(_ answer: String = #"{"issuer":"x","yawn_agents":1}"#, status: String = "200 OK") {
        let text = "\(status)\r\nContent-Type: application/json\r\nContent-Length: \(answer.utf8.count)\r\nConnection: close\r\n\r\n\(answer)"
        command("agents " + String(decoding: try! JSONEncoder().encode(text), as: UTF8.self))
    }
    /// Closes the Mac's current connection.
    func cut() { command("cut") }
    /// Closes every connection and answers new ones with a web page, as Cloudflare does when something is wrong.
    func refuse() { command("refuse") }
    /// Sends any text to the Mac, as a broken or hostile relay could.
    func push(_ text: String) { command(text) }
    /// Sends the same frame many times over.
    func push(opcode: Int, _ payload: [UInt8], count: Int = 1) { command("frames \(opcode) \(count) \(payload.hex)") }
    /// Sends bytes as they are.
    func push(raw bytes: [UInt8]) { command("raw \(bytes.hex)") }
    /// Returns once it is done.
    private func command(_ line: String) {
        let count = commands.withLock { $0 += 1; return $0 }, limit = Date() + 60
        input.fileHandleForWriting.write(Data((line + "\n").utf8))
        while saved("done").flatMap(Int.init) ?? 0 < count, Date() < limit { usleep(200) }
    }

    /// What the Mac sent, on all of its connections.
    var answers: Int { saved("answers").flatMap(Int.init) ?? 0 }
    /// What it said about agents, in order.
    var aboutAgents: [String] { (saved("agents") ?? "").split(separator: "\n").map(String.init) }
    var pings: Int { saved("pings").flatMap(Int.init) ?? 0 }
    var pongs: Int { saved("pongs").flatMap(Int.init) ?? 0 }
    /// How many answers to its pings were passed on to the Mac.
    var pongsSent: Int { saved("told").flatMap(Int.init) ?? 0 }
    /// How many Macs the relay itself sees.
    var macs: Int { command("macs"); return saved("macs").flatMap(Int.init) ?? 0 }
    /// How often someone connected, whatever became of it.
    var visits: Int { saved("visits").flatMap(Int.init) ?? 0 }
    var refusals: Int { saved("refused").flatMap(Int.init) ?? 0 }
    var lastRequest: String { saved("request") ?? "" }
    private func saved(_ name: String) -> String? { try? String(contentsOf: folder.appending(path: name), encoding: .utf8) }

    /// What the iPhone does.
    func send(_ type: String, _ secrets: Secrets, nonce: String = newNonce()) async throws -> (status: Int, reply: [String: String]?) {
        var request = URLRequest(url: plain.appending(path: "send"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(secrets.pass)", forHTTPHeaderField: "Authorization")
        let ts = Int(Date().timeIntervalSince1970)
        request.httpBody = try JSONSerialization.data(withJSONObject: message(type, key: secrets.key, ts: ts, nonce: nonce).merging(["v": 1]) { $1 })
        let (data, response) = try await URLSession.shared.data(for: request)
        let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return ((response as! HTTPURLResponse).statusCode, body?["reply"] as? [String: String])
    }
}

func newNonce() -> String { try! randomBytes(16).hex }

func message(_ type: String, key: String, ts: Int, nonce: String = newNonce(), lane: String = "main") -> [String: Any] {
    ["type": type, "ts": ts, "nonce": nonce, "lane": lane, "proof": Proof.make(key, "yawn1\n\(type)\n\(ts)\n\(nonce)\n\(lane)")]
}

/// The JSON text a relay sends to the Mac.
func relayed(_ message: [String: Any], forwarded: Int? = nil) -> String {
    var all = message
    all["t"] = all["t"] ?? "msg"
    all["forwarded"] = forwarded.map { $0 * 1000 }
    return String(decoding: try! JSONSerialization.data(withJSONObject: all), as: UTF8.self)
}
