import XCTest
@testable import PearlCore

final class ScreenToolGatingTests: XCTestCase {

    private let entries = [
        FMToolEntry(signature: "read_screen_text()"),
        FMToolEntry(signature: "screenshot()"),
        FMToolEntry(signature: "create_task(title*)"),
        FMToolEntry(signature: "volume(level)"),
        FMToolEntry(signature: "read_file_safe(path*)")
    ]

    private func offersScreenRead(_ utterance: String) -> Bool {
        FMToolRelevance.topTools(for: utterance, in: entries, limit: 8).contains { $0.name == "read_screen_text" }
    }

    func testExplicitScreenRequestsOfferTheScreenTool() {
        XCTAssertTrue(offersScreenRead("what's on my screen"))
        XCTAssertTrue(offersScreenRead("read my screen"))
        XCTAssertTrue(offersScreenRead("read the text in this window"))
        XCTAssertTrue(offersScreenRead("read this"))
        XCTAssertTrue(offersScreenRead("what does this screen say"))
    }

    func testGenericReadAndTextWordsDoNotOfferTheScreenTool() {
        XCTAssertFalse(offersScreenRead("read the text in my notes file"))
        XCTAssertFalse(offersScreenRead("read this document to me"))
        XCTAssertFalse(offersScreenRead("create a task to read the report"))
    }

    func testClockAndSmallTalkNeverOfferTheScreenTool() {
        XCTAssertFalse(offersScreenRead("what time is it"))
        XCTAssertFalse(offersScreenRead("tell me a joke about cats"))
    }

    func testOtherToolsStillMatchWithoutScreenCue() {
        XCTAssertFalse(offersScreenRead("read the text in my notes file"))
        XCTAssertTrue(FMToolRelevance.topTools(for: "mute the sound", in: entries, limit: 8).contains { $0.name == "volume" })
    }
}
