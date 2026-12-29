import Foundation
import Testing
@testable import Yawn

/// Each test crashes or ends a process of its own. Instead of opening an app, the shell writes down what it was told.
@Suite(.serialized) @MainActor struct OpenAgainTests {
    /// Where the processes find their folder.
    private nonisolated static let variable = "YAWN_CRASH_TEST"
    private let folder: URL

    init() throws {
        folder = .temporaryDirectory.appending(path: "yawn-crash-test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let opener = folder.appending(path: "open")
        try "#!/bin/sh\necho \"$@\" >> \"$(dirname \"$0\")/opened\"\n".write(to: opener, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
        setenv(Self.variable, folder.path, 1)
    }

    private nonisolated static var inside: URL { URL(filePath: ProcessInfo.processInfo.environment[variable]!) }
    /// In the process that is about to end.
    @discardableResult private static func watch(_ app: URL = URL(filePath: "/nowhere/Yawn.app")) -> Process {
        let shell = OpenAgain(app: app, opener: inside.appending(path: "open").path).watch()!
        try! "\(shell.processIdentifier)".write(to: inside.appending(path: "shell"), atomically: true, encoding: .utf8)
        return shell
    }

    /// What was opened by the time the shell is gone.
    private func opened() async throws -> String {
        let shell = try #require(pid_t(String(contentsOf: folder.appending(path: "shell"), encoding: .utf8)))
        for _ in 0..<1000 where kill(shell, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(shell, 0) != 0, "nothing stays behind")
        defer { try? FileManager.default.removeItem(at: folder) }
        return (try? String(contentsOf: folder.appending(path: "opened"), encoding: .utf8)) ?? ""
    }
    private let once = "-g /nowhere/Yawn.app --args --after-crash\n"

    @Test func afterASwiftError() async throws {
        await #expect(processExitsWith: .signal(SIGTRAP)) { await Self.watch(); fatalError() }
        #expect(try await opened() == once)
    }
    @Test func afterAnAbort() async throws {
        await #expect(processExitsWith: .signal(SIGABRT)) { await Self.watch(); abort() }
        #expect(try await opened() == once)
    }
    @Test func afterACrashOnAnotherThread() async throws {
        await #expect(processExitsWith: .signal(SIGSEGV)) {
            await Self.watch()
            Thread.detachNewThread { UnsafeMutablePointer<Int>(bitPattern: 8)!.pointee = 1 }
            sleep(10)
        }
        #expect(try await opened() == once)
    }
    @Test func afterRunningOutOfStack() async throws {
        await #expect(processExitsWith: .failure) {
            await MainActor.run {
                Self.watch()
                func deeper(_ n: Int) -> Int {
                    withUnsafeTemporaryAllocation(byteCount: 4096, alignment: 8) {
                        $0[0] = UInt8(truncatingIfNeeded: n)
                        return deeper(n + 1) + Int($0[0])
                    }
                }
                print(deeper(0))
            }
        }
        #expect(try await opened() == once)
    }
    @Test func theCrashStaysTheSameWithoutTheShell() async throws {
        await #expect(processExitsWith: .signal(SIGTRAP)) {
            let shell = await Self.watch()
            kill(shell.processIdentifier, SIGKILL)
            while shell.isRunning { usleep(10_000) }        // `waitUntilExit` can wait forever here, because the main thread started it
            fatalError()
        }
        #expect(try await opened() == "")
    }

    @Test func notAfterQuitting() async throws {
        await #expect(processExitsWith: .exitCode(0)) { await Self.watch(); exit(0) }
        #expect(try await opened() == "")
    }
    @Test func notAfterACrashWhileQuitting() async throws {
        await #expect(processExitsWith: .signal(SIGABRT)) { await Self.watch(); await OpenAgain.stop(); abort() }
        #expect(try await opened() == "")
    }
    @Test func notAfterBeingForcedToQuit() async throws {
        await #expect(processExitsWith: .signal(SIGKILL)) {
            await Self.watch()
            kill(getpid(), SIGKILL)
            while true { pause() }      // the signal may take a moment
        }
        #expect(try await opened() == "")
    }

    /// Another Yawn is in its place, so this one quits and opens that.
    @Test func afterQuittingForAnotherYawn() async throws {
        await #expect(processExitsWith: .exitCode(0)) {
            let shell = await OpenAgain(app: URL(filePath: "/nowhere/Yawn.app"), opener: Self.inside.appending(path: "open").path).afterQuitting()!
            try! "\(shell.processIdentifier)".write(to: Self.inside.appending(path: "shell"), atomically: true, encoding: .utf8)
            exit(0)
        }
        #expect(try await opened() == "-g /nowhere/Yawn.app\n")
    }

    /// The programs that are running.
    private static func names() -> [String] {
        let list = Process(), pipe = Pipe()
        list.executableURL = URL(filePath: "/bin/ps"); list.arguments = ["-axo", "comm="]; list.standardOutput = pipe
        guard (try? list.run()) != nil else { return [] }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).components(separatedBy: "\n")
    }

    /// Someone was faster and opened it by hand.
    @Test func notTwice() async throws {
        let program = folder.appending(path: "Twice.app/Contents/MacOS/Twice"), info = folder.appending(path: "Twice.app/Contents/Info.plist")
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "".write(to: program, atomically: true, encoding: .utf8)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Twice", "CFBundleIdentifier": "test.twice"], format: .xml, options: 0).write(to: info)
        // Only the name of the app: macOS would tell whoever sits at the Mac that a made-up app is damaged.
        let other = Process()
        other.executableURL = URL(filePath: "/bin/bash"); other.arguments = ["-c", "exec -a \"$0\" /bin/sleep 30", program.path]
        try other.run()
        let patience = Date.now + 10
        while !Self.names().contains(program.path) { try #require(Date.now < patience); try await Task.sleep(for: .milliseconds(10)) }
        await #expect(processExitsWith: .signal(SIGABRT)) { await Self.watch(Self.inside.appending(path: "Twice.app")); abort() }
        #expect(try await opened() == "")
        other.terminate()
    }

    /// launchd stands in for the Yawn of another user who is logged in too: it runs from the same path, but not as this user.
    @Test func anotherUsersYawnDoesNotCount() async throws {
        await #expect(processExitsWith: .signal(SIGABRT)) { await Self.watch(URL(filePath: "/sbin/launchd")); abort() }
        #expect(try await opened() == "-g /sbin/launchd --args --after-crash\n")
    }

    @Test func aCrashSoonAfterACrashIsTheLast() async throws {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let folder = Self.inside
            try! "\(getpid())".write(to: folder.appending(path: "shell"), atomically: true, encoding: .utf8)
            let again = await OpenAgain(app: URL(filePath: "/nowhere/Yawn.app"), opener: folder.appending(path: "open").path,
                                        arguments: ["Yawn", OpenAgain.mark]) { _ in abort() }
            await again.start()
        }
        #expect(try await opened() == "")
    }
    @Test func laterItCounts() async throws {
        await #expect(processExitsWith: .signal(SIGABRT)) {
            let folder = Self.inside
            let again = await OpenAgain(app: URL(filePath: "/nowhere/Yawn.app"), opener: folder.appending(path: "open").path,
                                        arguments: ["Yawn", OpenAgain.mark]) { precondition($0 == 600) }
            await again.start()
            abort()
        }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: folder.appending(path: "opened").path) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try String(contentsOf: folder.appending(path: "opened"), encoding: .utf8) == once)
        try? FileManager.default.removeItem(at: folder)
    }
}
