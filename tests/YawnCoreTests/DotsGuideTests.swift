import Testing
import YawnCore

struct DotsGuideTests {
    private func guide(_ change: (inout DotsGuide) -> Void = { _ in }) -> DotsGuide {
        var guide = DotsGuide()
        guide.copies(.name, at: 0)
        change(&guide)
        return guide
    }

    @Test func thePageTurnsAfterBothTexts() {
        var one = guide()
        #expect(one.page == 0 && one.filled.isEmpty && one.copied == .name)
        #expect(one.wasTaken(at: 9) == .address && one.page == 0 && one.filled == [.name] && one.copied == .address)
        #expect(one.wasTaken(at: 9.5) == nil && one.page == 1 && one.copied == nil && !one.isByHand, "the address may be pasted right away")
        #expect(DotsGuide.Field.name.text(for: "https://x/mcp/1") == "Wake Mac" && DotsGuide.Field.address.text(for: "https://x/mcp/1") == "https://x/mcp/1")
    }

    /// Otherwise the address would land in the field for the name.
    @Test func aProgramThatKeepsWhatIsCopiedIsNoPaste() {
        var one = guide()
        #expect(one.wasTaken(at: 0.1) == nil && one.isByHand && one.filled.isEmpty && one.page == 0 && one.copied == .name)
        one.copies(.address, at: 5)
        #expect(one.wasTaken(at: 50) == nil && one.filled.isEmpty)
    }

    @Test func somethingElseWasCopied() {
        for changed in [guide { $0.wasReplaced() }, guide { _ = $0.wasTaken(at: 9); $0.wasReplaced() }] { #expect(changed.isByHand && changed.copied == nil && changed.page == 0) }
        let done = guide { _ = $0.wasTaken(at: 9); _ = $0.wasTaken(at: 10); $0.wasReplaced() }
        #expect(!done.isByHand && done.page == 1, "afterwards that doesn't matter")
    }

    @Test func theUserTurnsThePage() {
        var early = guide { $0.turn(to: 1) }
        #expect(early.page == 1)
        #expect(early.wasTaken(at: 9) == .address && early.page == 0, "the address is still missing")
        let back = guide { $0.turn(to: 1); $0.turn(to: 0) }
        #expect(back.page == 0 && !back.isByHand && back.copied == .name)
        let again = guide { _ = $0.wasTaken(at: 9); _ = $0.wasTaken(at: 10); $0.turn(to: 0) }
        #expect(again.page == 0 && again.isByHand && again.filled.isEmpty, "something landed in the wrong field")
    }
}
