import XCTest
@testable import PearlCore

/// Pending offers ("want me to ...?"), the kill-switch phrase rule, and the offer behind an action-claim guard.
final class PendingOfferTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private let weather = OfferProposal(description: "open the Weather app", request: "open weather")

    // MARK: - Store

    func testOfferIsReturnedWithinSixtySeconds() {
        let clock = Clock()
        let store = PendingOfferStore(clock: { clock.now })
        store.set(weather, sessionID: "s1")
        clock.now.addTimeInterval(59)
        XCTAssertEqual(store.take(sessionID: "s1")?.proposal, weather)
    }

    func testOfferExpiresAfterSixtySeconds() {
        let clock = Clock()
        let store = PendingOfferStore(clock: { clock.now })
        store.set(weather, sessionID: "s1")
        clock.now.addTimeInterval(61)
        XCTAssertNil(store.take(sessionID: "s1"))
    }

    func testTakeRemovesTheOffer() {
        let store = PendingOfferStore(clock: { Date() })
        store.set(weather, sessionID: "s1")
        XCTAssertNotNil(store.take(sessionID: "s1"))
        XCTAssertNil(store.take(sessionID: "s1"), "An offer can be answered once")
    }

    func testOffersAreScopedPerSession() {
        let store = PendingOfferStore(clock: { Date() })
        store.set(weather, sessionID: "a")
        XCTAssertNil(store.take(sessionID: "b"))
        XCTAssertEqual(store.take(sessionID: "a")?.proposal, weather)
    }

    func testNewOfferReplacesTheOldOne() {
        let store = PendingOfferStore(clock: { Date() })
        store.set(weather, sessionID: "s1")
        let reminder = OfferProposal(description: "set the reminder", request: "remind me to call mom tomorrow at 5:00pm")
        store.set(reminder, sessionID: "s1")
        XCTAssertEqual(store.take(sessionID: "s1")?.proposal, reminder)
    }

    func testClearDropsTheOffer() {
        let store = PendingOfferStore(clock: { Date() })
        store.set(weather, sessionID: "s1")
        store.clear(sessionID: "s1")
        XCTAssertNil(store.take(sessionID: "s1"))
    }

    // MARK: - Acceptance

    func testAcceptanceWords() {
        for word in ["yes", "Yeah.", "sure", "do it", "Go ahead!", "please", "Yes, please", "okay"] {
            XCTAssertTrue(OfferReplyClassifier.isAcceptance(word), word)
        }
    }

    func testNonAcceptanceIsNotAcceptance() {
        for text in ["yes but not that", "no", "nope", "what time is it", "yes open the calendar"] {
            XCTAssertFalse(OfferReplyClassifier.isAcceptance(text), text)
        }
    }

    // MARK: - Kill phrase

    func testWholeUtteranceStopsAreGlobal() {
        for phrase in ["stop", "Stop.", "stop everything", "stop Pearl", "cancel that", "abort", "stop the task", "stop the agent"] {
            XCTAssertTrue(KillSwitchPhrase.isGlobalStop(phrase), phrase)
        }
    }

    func testStopWithAnObjectIsNotAGlobalStop() {
        for phrase in ["stop the timer", "stop music", "stop the alarm", "stop my reminder", "abort the timer", "cancel that timer", "stop it please"] {
            XCTAssertFalse(KillSwitchPhrase.isGlobalStop(phrase), phrase)
        }
    }

    // MARK: - Claim guard offer

    func testClaimGuardOffersTheRequestedAction() {
        let offer = ActionClaimGuard.offerProposal(
            reply: "Reminder set for 5 PM to call Sam.",
            utterance: "Remind me to call Sam at five.",
            toolSucceeded: false
        )
        XCTAssertEqual(offer?.request, "Remind me to call Sam at five.")
        XCTAssertEqual(offer?.description, "set a reminder to call Sam at five")
    }

    func testClaimGuardOffersNothingWhenNoClaimOrToolSucceeded() {
        XCTAssertNil(ActionClaimGuard.offerProposal(reply: "It is sunny.", utterance: "remind me at five", toolSucceeded: false))
        XCTAssertNil(ActionClaimGuard.offerProposal(reply: "Reminder set.", utterance: "remind me at five", toolSucceeded: true))
    }

    func testClaimGuardOffersNothingForQuestions() {
        XCTAssertNil(ActionClaimGuard.offerProposal(reply: "Done.", utterance: "what is the time?", toolSucceeded: false))
    }

    // MARK: - Stop-with-object routes to the router

    func testStopTheTimerRoutesToTimer() {
        let intent = DeterministicRouter().resolve(utterance: "stop the timer")
        XCTAssertEqual(intent?.toolName, "timer")
    }

    // MARK: - Negation handling

    func testOrdinaryQueriesWithDontOrDoNotAreNotCancelled() {
        for query in [
            "why don't birds fly",
            "do not disturb mode on",
            "I don't know what time it is",
            "please do not forget to remind me"
        ] {
            XCTAssertFalse(AssistantPipeline.isCancellationUtterance(query), query)
        }
    }

    func testShortDontAndCancelPhrasesCancel() {
        for phrase in [
            "don't",
            "dont",
            "do not",
            "don't do it",
            "don't do that",
            "do not do that",
            "never mind",
            "cancel",
            "ignore that",
            "cancel it"
        ] {
            XCTAssertTrue(AssistantPipeline.isCancellationUtterance(phrase), phrase)
        }
    }
}
