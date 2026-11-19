import XCTest
@testable import PearlCore

final class AgentIntentDetectorTests: XCTestCase {

    private func assertAgent(_ utterance: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(AgentIntentDetector.isAgentTask(utterance), "expected agent task: \(utterance)", file: file, line: line)
    }

    private func assertNotAgent(_ utterance: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(AgentIntentDetector.isAgentTask(utterance), "expected NOT an agent task: \(utterance)", file: file, line: line)
    }

    // MARK: - Multi-step device tasks

    func testChainedAppStepsAreAgentTasks() {
        assertAgent("open Notes and write a grocery list")
        assertAgent("go to github.com and star the repo")
        assertAgent("go to Google and search for weather in Lisbon")
        assertAgent("navigate to Gmail and check my inbox")
        assertAgent("download the latest report and email it to Sam")
    }

    func testFileAndFolderTasksAreAgentTasks() {
        assertAgent("clean up my Downloads")
        assertAgent("rename these files")
        assertAgent("create a folder called Taxes on the desktop")
        assertAgent("make a folder for the invoices")
        assertAgent("move all screenshots to the desktop")
        assertAgent("delete old screenshots from my desktop")
        assertAgent("file the invoices from March")
        assertAgent("copy the file to the desktop")
        assertAgent("organize my desktop")
        assertAgent("sort my downloads by type")
        assertAgent("close all Finder windows")
        assertAgent("empty the trash")
    }

    func testFormAndMailTasksAreAgentTasks() {
        assertAgent("fill this form with my work details")
        assertAgent("reply to Sam that I'm running late")
        assertAgent("send an email to Sam saying hi")
        assertAgent("draft a reply to the last message from Ana")
        assertAgent("mark all emails as read")
        assertAgent("find the invoice from March in my mail")
    }

    func testInAppPrefixTasksAreAgentTasks() {
        assertAgent("in Finder, select all files on the desktop")
        assertAgent("in Notes write down my meeting summary")
        assertAgent("write a letter to my landlord in Pages")
    }

    func testPoliteAndAddressedPhrasingStillMatches() {
        assertAgent("Pearl, open Notes and write hi")
        assertAgent("please clean up my Downloads")
        assertAgent("can you rename these files")
        assertAgent("could you organize my desktop")
    }

    func testExplicitTriggersAlwaysMatch() {
        assertAgent("do it: archive everything older than a year")
        assertAgent("take over and sort my inbox")
        assertAgent("agent: find my tax documents")
        assertAgent("go ahead and empty the trash")
        assertAgent("Agent: do the thing")
        assertAgent("DO IT: move the photos")
    }

    // MARK: - Questions and chat

    func testQuestionsAreNotAgentTasks() {
        assertNotAgent("what time is it")
        assertNotAgent("what's on my calendar today?")
        assertNotAgent("how many files are in my downloads")
        assertNotAgent("is my battery low")
        assertNotAgent("explain how to organize my desktop")
        assertNotAgent("tell me about my downloads")
        assertNotAgent("summarize my unread emails")
        assertNotAgent("can you open Notes?")
    }

    func testPlainChatIsNotAgentTask() {
        assertNotAgent("write a poem about the sea")
        assertNotAgent("salt and pepper recipes")
        assertNotAgent("hello there")
        assertNotAgent("thanks")
        assertNotAgent("search for cats")
        assertNotAgent("play some music")
        assertNotAgent("")
        assertNotAgent("   ")
    }

    // MARK: - Single deterministic commands

    func testVolumeCommandsAreNotAgentTasks() {
        assertNotAgent("set the volume to 30")
        assertNotAgent("turn up the volume")
        assertNotAgent("mute")
        assertNotAgent("unmute the speakers")
    }

    func testBatteryAndBrightnessAreNotAgentTasks() {
        assertNotAgent("what's my battery level")
        assertNotAgent("how much battery do I have")
        assertNotAgent("set brightness to 50")
    }

    func testTimersAndRemindersAreNotAgentTasks() {
        assertNotAgent("set a timer for 10 minutes")
        assertNotAgent("start a 5 minute timer")
        assertNotAgent("remind me to call mom tomorrow")
        assertNotAgent("create a reminder for 5pm")
        assertNotAgent("add a reminder to buy milk")
    }

    func testLoneOpenAndCloseAreNotAgentTasks() {
        assertNotAgent("open Notes")
        assertNotAgent("open Safari")
        assertNotAgent("launch Terminal")
        assertNotAgent("open the downloads folder")
        assertNotAgent("quit Safari")
        assertNotAgent("go to the store")
    }

    // MARK: - Helper

    func testWordTokenizerKeepsApostrophes() {
        XCTAssertEqual(AgentIntentDetector.words(in: "what's up, notes!"), ["what's", "up", "notes"])
    }
}
