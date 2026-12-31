import AppKit

/// Copies texts for the user. It never reads what is on the clipboard.
@MainActor final class Clipboard {
    enum News { case taken, replaced }

    private let board: NSPasteboard
    /// The clipboard doesn't keep it.
    private var promise: Promise?

    init(_ board: NSPasteboard) { self.board = board }

    func copy(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    /// Copies a text and hands it over only when a program asks for it, so Yawn hears of the paste without any permission.
    /// `heard` returns what to copy next. If something else was copied, that stays, and it was `replaced`.
    ///
    /// macOS doesn't say when something else is copied, so this looks at the clipboard's number, which says nothing about what is on
    /// it. That ends with the last text, or when the task is cancelled.
    func copyInTurn(_ text: String, heard: @escaping @MainActor (News) -> String?) -> Task<Void, Never> {
        var count = offer(text)
        return Task { [weak self] in
            while !Task.isCancelled, let self {
                guard board.changeCount == count else { return _ = heard(.replaced) }
                if promise?.wasTaken == true {
                    guard let next = heard(.taken) else { return }
                    // The browser may still be busy with the last one.
                    try? await Task.sleep(for: .seconds(0.4))
                    guard !Task.isCancelled else { return }
                    guard board.changeCount == count else { return _ = heard(.replaced) }
                    count = offer(next)
                }
                await promise?.wait(for: .seconds(1))
            }
        }
    }

    /// Returns the clipboard's number.
    private func offer(_ text: String) -> Int {
        let promise = Promise(text), item = NSPasteboardItem()
        item.setDataProvider(promise, forTypes: [.string])
        // Asks programs that keep everything that is copied to leave this out.
        item.setString("", forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        board.writeObjects([item])
        self.promise = promise
        return board.changeCount
    }

    @MainActor private final class Promise: NSObject, NSPasteboardItemDataProvider {
        private let text: String
        private(set) var wasTaken = false
        private var waiting: Task<Void, Never>?

        init(_ text: String) { self.text = text }

        /// Until it is taken, but not longer than this.
        func wait(for time: Duration) async {
            guard !wasTaken else { return }
            let task = Task { _ = try? await Task.sleep(for: time) }
            waiting = task
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }

        nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            nonisolated(unsafe) let item = item
            // macOS asks on the thread that copied.
            MainActor.assumeIsolated {
                item.setString(text, forType: .string)
                wasTaken = true
                waiting?.cancel()
            }
        }
    }
}
