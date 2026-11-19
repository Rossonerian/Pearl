import XCTest
@testable import PearlCore

/// Pipeline-level checks for the audit fixes: stop phrases must not trip the kill switch unless they are whole
/// stop utterances, and a pending offer runs on "yes" and is dropped by any other reply.
final class AuditFixPipelineTests: XCTestCase {

    private func makePipeline() -> AssistantPipeline {
        let registry = ToolRegistry()
        return AssistantPipeline(
            router: DeterministicRouter(),
            toolRegistry: registry,
            policyEngine: PolicyEngine(),
            toolExecutor: ModelToolExecutor(registry: registry),
            fallbackChain: FallbackChain(pccEnabled: false),
            sessionManager: SessionManager(),
            referenceResolver: ContextReferenceResolver()
        )
    }

    override func setUp() {
        super.setUp()
        KillSwitch.shared.reset()
    }

    override func tearDown() {
        KillSwitch.shared.reset()
        super.tearDown()
    }

    // MARK: - Kill switch scoping

    func testStopTheTimerDoesNotTriggerKillSwitch() async {
        let pipeline = makePipeline()
        _ = await pipeline.process(request: AssistantRequest(utterance: "stop the timer", origin: .cli, sessionID: "k1"))
        XCTAssertFalse(KillSwitch.shared.isAborted, "An object-bearing stop is not a global stop")
    }

    func testStopTheMusicDoesNotTriggerKillSwitch() async {
        let pipeline = makePipeline()
        _ = await pipeline.process(request: AssistantRequest(utterance: "stop the music", origin: .cli, sessionID: "k2"))
        XCTAssertFalse(KillSwitch.shared.isAborted)
    }

    func testBareStopTriggersKillSwitch() async {
        let pipeline = makePipeline()
        _ = await pipeline.process(request: AssistantRequest(utterance: "stop", origin: .cli, sessionID: "k3"))
        XCTAssertTrue(KillSwitch.shared.isAborted)
    }

    // MARK: - Pending offers

    func testYesRunsTheLastOfferAndClearsIt() async {
        let pipeline = makePipeline()
        pipeline.pendingOffers.set(OfferProposal(description: "tell the time", request: "what time is it"), sessionID: "o1")
        let resp = await pipeline.process(request: AssistantRequest(utterance: "yes", origin: .cli, sessionID: "o1"))
        XCTAssertNotEqual(resp.responseText, "Action cancelled.")
        XCTAssertNil(pipeline.pendingOffers.take(sessionID: "o1"), "An accepted offer is consumed")
    }

    func testNoClearsTheOffer() async {
        let pipeline = makePipeline()
        pipeline.pendingOffers.set(OfferProposal(description: "tell the time", request: "what time is it"), sessionID: "o2")
        _ = await pipeline.process(request: AssistantRequest(utterance: "no", origin: .cli, sessionID: "o2"))
        XCTAssertNil(pipeline.pendingOffers.take(sessionID: "o2"), "A refusal drops the offer")
    }

    func testOfferStoreDropsOfferAfterSixtySeconds() {
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let store = PendingOfferStore(clock: { clock.now })
        store.set(OfferProposal(description: "x", request: "x"), sessionID: "s")
        clock.now.addTimeInterval(PendingOffer.lifetime + 1)
        XCTAssertNil(store.take(sessionID: "s"))
    }
}
