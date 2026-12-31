import AppKit
import Testing
@testable import Yawn

/// On a clipboard of their own. The user's stays as it is.
@MainActor struct ClipboardTests {
    private final class Heard { var news: [Clipboard.News] = [] }
    private func wait(until done: () -> Bool) async -> Bool {
        for _ in 0..<600 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        return done()
    }

    @Test func eachPasteBringsTheNextText() async {
        let board = NSPasteboard.withUniqueName(), clipboard = Clipboard(board), heard = Heard()
        defer { board.releaseGlobally() }
        let turn = clipboard.copyInTurn("name") { heard.news.append($0); return heard.news.count == 1 ? "address" : nil }
        // What a browser looks at for its menu isn't a paste.
        #expect(board.availableType(from: [.string]) == .string && board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(heard.news.isEmpty)
        let before = board.changeCount
        #expect(board.string(forType: .string) == "name")
        #expect(await wait { board.changeCount != before })
        #expect(board.string(forType: .string) == "address")
        await turn.value
        #expect(heard.news == [.taken, .taken] && board.string(forType: .string) == "address")
    }

    /// Also right after a paste, before the next text is there.
    @Test(arguments: [false, true]) func whatTheUserCopiesStays(afterAPaste: Bool) async {
        let board = NSPasteboard.withUniqueName(), clipboard = Clipboard(board), heard = Heard()
        defer { board.releaseGlobally() }
        let turn = clipboard.copyInTurn("name") { heard.news.append($0); return "address" }
        if afterAPaste {
            #expect(board.string(forType: .string) == "name")
            #expect(await wait { heard.news == [.taken] })
        }
        board.clearContents()
        board.setString("mine", forType: .string)
        await turn.value
        #expect(heard.news.last == .replaced && heard.news.count == (afterAPaste ? 2 : 1) && board.string(forType: .string) == "mine")
    }

    @Test func afterTheEndNothingIsHeard() async {
        let board = NSPasteboard.withUniqueName(), clipboard = Clipboard(board), heard = Heard()
        defer { board.releaseGlobally() }
        let turn = clipboard.copyInTurn("name") { heard.news.append($0); return "address" }
        turn.cancel()
        await turn.value
        #expect(board.string(forType: .string) == "name" && heard.news.isEmpty)
        clipboard.copy("other")
        #expect(board.string(forType: .string) == "other")
    }
}
