import Foundation
import PearlCore
import XCTest
@testable import PearlTools

/// Records calls made to stubbed services. Shared across the async closures of one test.
final class SkillCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
    func record(_ call: String) {
        lock.lock(); defer { lock.unlock() }
        storage.append(call)
    }
}

enum SkillTestSupport {
    struct Stub: Error {}

    /// Services that fail or do nothing unless a test overrides them. No system API is reached.
    static func services(
        recorder: SkillCallRecorder = SkillCallRecorder(),
        calendar: @escaping @Sendable () async throws -> String = { throw Stub() },
        reminders: @escaping @Sendable () async throws -> String = { throw Stub() },
        unread: @escaping @Sendable () async -> Int? = { nil },
        battery: @escaping @Sendable () async throws -> String = { throw Stub() },
        openURL: @escaping @Sendable (String) async throws -> String = { _ in "opened" },
        readTab: @escaping @Sendable () async throws -> String = { throw Stub() },
        pdfText: @escaping @Sendable (URL) -> String? = { _ in nil }
    ) -> AgentSkillServices {
        AgentSkillServices(
            createNote: { title, body in
                recorder.record("note|\(title)|\(body)")
                return "Created note '\(title)'."
            },
            createMailDraft: { to, subject, body in
                recorder.record("draft|\(to)|\(subject)|\(body)")
                return "Draft created."
            },
            addReminder: { title in
                recorder.record("reminder|\(title)")
                return "Reminder added."
            },
            addCalendarEvent: { title, start, end in
                recorder.record("event|\(title)|\(start)|\(end ?? "-")")
                return "Event added."
            },
            calendarToday: calendar,
            reminderList: reminders,
            unreadMailCount: unread,
            batteryStatus: battery,
            openSearchPage: { url in
                recorder.record("open|\(url)")
                return try await openURL(url)
            },
            readActiveTab: readTab,
            pdfText: pdfText,
            pause: { _ in }
        )
    }

    static func context(
        root: URL,
        services: AgentSkillServices,
        journal: UndoJournal = UndoJournal(),
        now: Date = SkillTestSupport.fixedNow,
        audit: @escaping AgentSkillContext.Audit = { _, _, _ in }
    ) -> AgentSkillContext {
        AgentSkillContext(
            homeDirectory: root,
            validator: FolderAllowlistValidator(allowedFolders: [root.path]),
            undoJournal: journal,
            services: services,
            audit: audit,
            now: { now }
        )
    }

    static let fixedNow: Date = {
        var components = DateComponents()
        components.year = 2026; components.month = 11; components.day = 18; components.hour = 9
        return Calendar.current.date(from: components) ?? Date()
    }()
}

final class AgentSkillsCatalogTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("AgentSkillsCatalogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeCatalog(services: AgentSkillServices? = nil, skills: [AgentSkill] = AgentSkillCatalog.builtInSkills, audit: @escaping AgentSkillContext.Audit = { _, _, _ in }) -> AgentSkillCatalog {
        AgentSkillCatalog(
            skills: skills,
            context: SkillTestSupport.context(root: root, services: services ?? SkillTestSupport.services(), audit: audit)
        )
    }

    // MARK: - Registry shape

    func testBuiltInSkillsAreTheTenPlannedSkillsAllSafe() {
        let names = AgentSkillCatalog.builtInSkills.map(\.name)
        XCTAssertEqual(Set(names), [
            "organize_downloads", "file_invoices", "rename_files", "create_note", "draft_email",
            "add_reminder", "add_calendar_event", "morning_brief", "web_lookup", "clean_desktop"
        ])
        XCTAssertEqual(names.count, Set(names).count, "skill names must be unique")
        XCTAssertTrue(AgentSkillCatalog.builtInSkills.allSatisfy { $0.risk == .safe })
    }

    func testDescriptionsFitModelBudget() {
        for skill in AgentSkillCatalog.builtInSkills {
            XCTAssertLessThanOrEqual(skill.description.count, AgentSkill.maxDescriptionLength, skill.name)
        }
    }

    func testEmptyTrashAndSendMailAreNotSkills() {
        let names = Set(AgentSkillCatalog.builtInSkills.map(\.name))
        XCTAssertFalse(names.contains("empty_trash"))
        XCTAssertFalse(names.contains("send_mail"))
        XCTAssertFalse(names.contains("send_email"))
    }

    func testHintsListEverySkill() {
        let hints = makeCatalog().hints
        XCTAssertEqual(hints.count, AgentSkillCatalog.builtInSkills.count)
        XCTAssertTrue(hints.contains { $0.name == "draft_email" && !$0.description.isEmpty })
    }

    // MARK: - Argument and name validation

    func testUnknownSkillIsRefused() async {
        let catalog = makeCatalog()
        do {
            _ = try await catalog.run(name: "empty_trash", arguments: [:])
            XCTFail("unknown skill must throw")
        } catch let error as AgentSkillError {
            XCTAssertEqual(error, .unknownSkill("empty_trash"))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testMissingRequiredArgumentIsRefused() async {
        do {
            _ = try await makeCatalog().run(name: "create_note", arguments: [:])
            XCTFail("missing title must throw")
        } catch let error as AgentSkillError {
            XCTAssertEqual(error, .missingArgument(skill: "create_note", name: "title"))
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testWhitespaceOnlyRequiredArgumentCountsAsMissing() {
        let skill = AgentSkillCatalog.builtInSkills.first { $0.name == "create_note" }!
        XCTAssertThrowsError(try AgentSkillCatalog.validate(skill, ["title": "   \n"])) { error in
            XCTAssertEqual(error as? AgentSkillError, .missingArgument(skill: "create_note", name: "title"))
        }
    }

    func testAllowedValuesAreEnforced() {
        let skill = AgentSkillCatalog.builtInSkills.first { $0.name == "organize_downloads" }!
        XCTAssertThrowsError(try AgentSkillCatalog.validate(skill, ["by": "size"])) { error in
            guard case .invalidArgument(_, let name, _) = error as? AgentSkillError else {
                return XCTFail("expected invalidArgument, got \(error)")
            }
            XCTAssertEqual(name, "by")
        }
        XCTAssertEqual((try? AgentSkillCatalog.validate(skill, ["by": " date "]))?["by"], "date")
    }

    func testUndeclaredArgumentsAreDropped() throws {
        let skill = AgentSkillCatalog.builtInSkills.first { $0.name == "create_note" }!
        let validated = try AgentSkillCatalog.validate(skill, ["title": "Hi", "shell": "rm -rf ~"])
        XCTAssertEqual(validated, ["title": "Hi"])
    }

    func testOversizedArgumentIsRefused() {
        let skill = AgentSkillCatalog.builtInSkills.first { $0.name == "create_note" }!
        let huge = String(repeating: "a", count: AgentSkillCatalog.maxArgumentLength + 1)
        XCTAssertThrowsError(try AgentSkillCatalog.validate(skill, ["title": huge]))
    }

    // MARK: - Risk gating

    func testRiskLookupFailsClosedForUnknownNames() {
        let catalog = makeCatalog()
        XCTAssertEqual(catalog.risk(of: "create_note"), .safe)
        XCTAssertEqual(catalog.risk(of: "send_mail"), .confirm)
    }

    func testConfirmSkillRunsOnlyWhenConfirmed() async throws {
        let ran = SkillCallRecorder()
        let skill = AgentSkill(name: "test_confirm", description: "Test", parameters: [], risk: .confirm) { _, _ in
            ran.record("ran")
            return "done"
        }
        let catalog = makeCatalog(skills: [skill])

        do {
            _ = try await catalog.run(name: "test_confirm", arguments: [:])
            XCTFail("confirm-risk skill must not run without approval")
        } catch let error as AgentSkillError {
            guard case .confirmationRequired = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertTrue(ran.calls.isEmpty)

        let output = try await catalog.run(name: "test_confirm", arguments: [:], userConfirmed: true)
        XCTAssertEqual(output, "done")
        XCTAssertEqual(ran.calls, ["ran"])
        XCTAssertEqual(catalog.risk(of: "test_confirm"), .confirm)
    }

    func testForbiddenSkillNeverRuns() async {
        let skill = AgentSkill(name: "test_forbidden", description: "Test", parameters: [], risk: .forbidden) { _, _ in "ran" }
        do {
            _ = try await makeCatalog(skills: [skill]).run(name: "test_forbidden", arguments: [:], userConfirmed: true)
            XCTFail("forbidden skill must not run")
        } catch let error as AgentSkillError {
            guard case .refused = error else { return XCTFail("wrong error \(error)") }
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testAuditRecordsSuccessAndFailure() async throws {
        let log = SkillCallRecorder()
        let audit: AgentSkillContext.Audit = { name, _, succeeded in
            log.record("\(name)=\(succeeded)")
        }
        let failing = AgentSkill(name: "test_fail", description: "Test", parameters: [], risk: .safe) { _, _ in
            throw AgentSkillError.toolFailed("boom")
        }
        let passing = AgentSkill(name: "test_pass", description: "Test", parameters: [], risk: .safe) { _, _ in "ok" }
        let catalog = makeCatalog(skills: [failing, passing], audit: audit)

        _ = try await catalog.run(name: "test_pass", arguments: [:])
        _ = try? await catalog.run(name: "test_fail", arguments: [:])
        XCTAssertEqual(log.calls, ["test_pass=true", "test_fail=false"])
    }

    // MARK: - Skill bodies with stubbed services

    func testDraftEmailCreatesDraftAndNeverSends() async throws {
        let recorder = SkillCallRecorder()
        let output = try await makeCatalog(services: SkillTestSupport.services(recorder: recorder)).run(
            name: "draft_email",
            arguments: ["to": "sam@example.com", "subject": "Running late", "body": "Be there at 10."]
        )
        XCTAssertEqual(recorder.calls, ["draft|sam@example.com|Running late|Be there at 10."])
        XCTAssertTrue(output.contains("does not send"))
    }

    func testDraftEmailRejectsBadRecipient() async {
        do {
            _ = try await makeCatalog().run(name: "draft_email", arguments: ["to": "not an address", "subject": "Hi"])
            XCTFail("bad recipient must throw")
        } catch let error as AgentSkillError {
            guard case .invalidArgument(_, let name, _) = error else { return XCTFail("wrong error \(error)") }
            XCTAssertEqual(name, "to")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testCreateNotePassesTitleAndBody() async throws {
        let recorder = SkillCallRecorder()
        _ = try await makeCatalog(services: SkillTestSupport.services(recorder: recorder)).run(
            name: "create_note", arguments: ["title": "Ideas", "body": "Ship v4"]
        )
        XCTAssertEqual(recorder.calls, ["note|Ideas|Ship v4"])
    }

    func testAddReminderFoldsDueTimeIntoTitle() async throws {
        let recorder = SkillCallRecorder()
        _ = try await makeCatalog(services: SkillTestSupport.services(recorder: recorder)).run(
            name: "add_reminder", arguments: ["title": "Pay rent", "due": "today 5pm"]
        )
        XCTAssertEqual(recorder.calls, ["reminder|Pay rent (due today 5pm)"])
    }

    func testAddCalendarEventPassesOptionalEnd() async throws {
        let recorder = SkillCallRecorder()
        let catalog = makeCatalog(services: SkillTestSupport.services(recorder: recorder))
        _ = try await catalog.run(name: "add_calendar_event", arguments: ["title": "Dentist", "start": "2026-11-19 09:00"])
        _ = try await catalog.run(name: "add_calendar_event", arguments: ["title": "Review", "start": "today 14:00", "end": "today 15:00"])
        XCTAssertEqual(recorder.calls, [
            "event|Dentist|2026-11-19 09:00|-",
            "event|Review|today 14:00|today 15:00"
        ])
    }

    func testWebLookupEncodesQueryAndReturnsPageText() async throws {
        let recorder = SkillCallRecorder()
        let services = SkillTestSupport.services(recorder: recorder, readTab: { "Swift  concurrency\nguide" })
        let output = try await makeCatalog(services: services).run(name: "web_lookup", arguments: ["query": "a&b c"])
        XCTAssertEqual(recorder.calls, ["open|https://duckduckgo.com/?q=a%26b%20c"])
        XCTAssertTrue(output.contains("Swift  concurrency; guide"))
    }

    func testMorningBriefSurvivesFailingSections() async throws {
        let services = SkillTestSupport.services(
            calendar: { "9:00 Standup\n11:00 Lunch" },
            reminders: { throw SkillTestSupport.Stub() },
            unread: { 3 },
            battery: { "Battery 80 percent" }
        )
        let output = try await makeCatalog(services: services).run(name: "morning_brief", arguments: [:])
        XCTAssertTrue(output.contains("Calendar: 9:00 Standup; 11:00 Lunch"))
        XCTAssertTrue(output.contains("Reminders: I could not read your reminders."))
        XCTAssertTrue(output.contains("Mail: 3 unread messages."))
        XCTAssertTrue(output.contains("Battery: Battery 80 percent."))
    }

    func testMorningBriefFormatting() {
        let text = MorningBrief.format(
            now: SkillTestSupport.fixedNow,
            calendar: nil,
            reminders: "Buy milk",
            unreadMail: 1,
            battery: "82%"
        )
        XCTAssertTrue(text.contains("Here is your brief for Wednesday, November 18."))
        XCTAssertTrue(text.contains("Calendar: I could not read your calendar."))
        XCTAssertTrue(text.contains("Reminders: Buy milk"))
        XCTAssertTrue(text.contains("Mail: 1 unread message."))
        XCTAssertTrue(text.contains("Battery: 82%."))
    }

    func testMorningBriefMailUnavailable() {
        let text = MorningBrief.format(now: SkillTestSupport.fixedNow, calendar: "", reminders: "", unreadMail: nil, battery: nil)
        XCTAssertTrue(text.contains("Mail: the unread count is not available."))
        XCTAssertTrue(text.contains("Calendar: nothing listed"))
        XCTAssertTrue(text.contains("Battery: unavailable."))
    }
}
