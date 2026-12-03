import XCTest
@testable import PearlCore

final class SpeakableTextTests: XCTestCase {
    func testURLsBecomeTheirSite() {
        let out = SpeakableText.make(from: "See https://docs.example.com/guide/setup?x=1 for details.")
        XCTAssertEqual(out, "See a link to docs.example.com for details.")
    }

    func testMarkdownLinkKeepsItsTitle() {
        XCTAssertEqual(SpeakableText.make(from: "Read [the guide](https://example.com/g)."), "Read the guide.")
    }

    func testPathsAreReadAsFileNames() {
        XCTAssertEqual(SpeakableText.make(from: "Saved to ~/Documents/Reports/q3-summary.pdf"), "Saved to q3-summary.pdf")
        XCTAssertEqual(
            SpeakableText.make(from: "The bug is in Sources/PearlVoice/SentenceChunker.swift today."),
            "The bug is in SentenceChunker.swift today."
        )
        XCTAssertEqual(SpeakableText.make(from: "Wrote /tmp/out/log.txt"), "Wrote log.txt")
    }

    func testOrdinaryTextIsUnchanged() {
        let samples = [
            "Volume set to 40%.",
            "Your meeting is at 3:30 pm on 12/03/2026.",
            "It is 1/2.5 of the size and/or smaller.",
            "Battery is at 82 percent."
        ]
        for sample in samples {
            XCTAssertEqual(SpeakableText.make(from: sample), sample)
        }
    }

    func testMakeIsIdempotent() {
        let once = SpeakableText.make(from: "## Done\n**Saved** to `~/Desktop/a/b.txt`, see https://x.io/y")
        XCTAssertEqual(SpeakableText.make(from: once), once)
        XCTAssertFalse(once.contains("**"))
        XCTAssertFalse(once.contains("`"))
        XCTAssertFalse(once.contains("https://"))
    }
}

final class StreamingCodeFenceFilterTests: XCTestCase {
    func testFenceSplitAcrossDeltasIsRemoved() {
        var filter = StreamingCodeFenceFilter()
        var out = ""
        for delta in ["Here it is:\n`", "``swi", "ft\nlet x = 1\n", "print(x)\n``", "`\nThat's all."] {
            out += filter.filter(delta)
        }
        out += filter.finish()
        XCTAssertFalse(out.contains("let x"))
        XCTAssertFalse(out.contains("swift"))
        XCTAssertFalse(out.contains("`"))
        XCTAssertTrue(out.hasPrefix("Here it is:"))
        XCTAssertTrue(out.contains(SpeakableText.codeBlockNotice))
        XCTAssertTrue(out.hasSuffix("That's all."))
    }

    func testInlineCodeTicksPassThrough() {
        var filter = StreamingCodeFenceFilter()
        let out = filter.filter("Run `pearl ping` now.") + filter.finish()
        XCTAssertEqual(out, "Run `pearl ping` now.")
    }

    func testTicksAtEndOfDeltaAreHeldUntilKnown() {
        var filter = StreamingCodeFenceFilter()
        XCTAssertEqual(filter.filter("Use `"), "Use ")
        XCTAssertEqual(filter.filter("ls` here"), "`ls` here")
    }

    func testUnclosedFenceDropsTheRest() {
        var filter = StreamingCodeFenceFilter()
        let out = filter.filter("Before\n```\nhiddenBody") + filter.finish()
        XCTAssertFalse(out.contains("hiddenBody"))
        XCTAssertTrue(out.hasPrefix("Before"))
    }

    func testResetClearsFenceState() {
        var filter = StreamingCodeFenceFilter()
        _ = filter.filter("```\ninside")
        filter.reset()
        XCTAssertEqual(filter.filter("outside"), "outside")
    }
}
