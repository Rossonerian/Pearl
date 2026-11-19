import Foundation
import PearlCore
import XCTest
@testable import PearlTools

final class AgentSkillsFileTests: XCTestCase {

    private var root: URL!
    private var downloads: URL!
    private var desktop: URL!
    private var journal: UndoJournal!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("AgentSkillsFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
        downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        desktop = root.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        journal = UndoJournal()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    @discardableResult
    private func file(_ url: URL, modified: Date? = nil, contents: String = "x") throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func date(year: Int, month: Int, day: Int) -> Date {
        var components = DateComponents()
        components.year = year; components.month = month; components.day = day; components.hour = 12
        return Calendar.current.date(from: components) ?? Date()
    }

    private func run(_ name: String, _ arguments: [String: String], services: AgentSkillServices? = nil, now: Date = SkillTestSupport.fixedNow) async throws -> String {
        let context = SkillTestSupport.context(
            root: root,
            services: services ?? SkillTestSupport.services(),
            journal: journal,
            now: now
        )
        return try await AgentSkillCatalog(context: context).run(name: name, arguments: arguments)
    }

    // MARK: - organize_downloads

    func testOrganizeByTypeSortsFilesAndLeavesHiddenAndPartialDownloads() async throws {
        try file(downloads.appendingPathComponent("photo.PNG"))
        try file(downloads.appendingPathComponent("statement.pdf"))
        try file(downloads.appendingPathComponent("backup.zip"))
        try file(downloads.appendingPathComponent("song.mp3"))
        try file(downloads.appendingPathComponent("README"))
        try file(downloads.appendingPathComponent(".DS_Store"))
        try file(downloads.appendingPathComponent("big.iso.crdownload"))

        let output = try await run("organize_downloads", ["by": "type"])

        XCTAssertTrue(exists(downloads.appendingPathComponent("Images/photo.PNG")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("Documents/statement.pdf")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("Archives/backup.zip")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("Audio/song.mp3")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("Other/README")))
        XCTAssertTrue(exists(downloads.appendingPathComponent(".DS_Store")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("big.iso.crdownload")))
        XCTAssertTrue(output.contains("Undo is available"))
    }

    func testOrganizeByDateUsesMonthFolders() async throws {
        try file(downloads.appendingPathComponent("notes.txt"), modified: date(year: 2026, month: 3, day: 15))
        _ = try await run("organize_downloads", ["by": "date"])
        XCTAssertTrue(exists(downloads.appendingPathComponent("2026-03/notes.txt")))
    }

    func testOrganizeNeverOverwritesAnExistingFile() async throws {
        try file(downloads.appendingPathComponent("Images/a.png"), contents: "existing")
        try file(downloads.appendingPathComponent("a.png"), contents: "new")
        _ = try await run("organize_downloads", [:])
        XCTAssertEqual(try String(contentsOf: downloads.appendingPathComponent("Images/a.png"), encoding: .utf8), "existing")
        XCTAssertEqual(try String(contentsOf: downloads.appendingPathComponent("Images/a (2).png"), encoding: .utf8), "new")
    }

    func testOrganizeRecordsOneUndoEntryThatRestoresEverything() async throws {
        try file(downloads.appendingPathComponent("a.png"))
        try file(downloads.appendingPathComponent("b.pdf"))
        _ = try await run("organize_downloads", [:])
        let journalCount = await journal.count
        XCTAssertEqual(journalCount, 1)

        let undoMessage = try await journal.undoLast()
        XCTAssertTrue(undoMessage.contains("organize_downloads"))
        XCTAssertTrue(exists(downloads.appendingPathComponent("a.png")))
        XCTAssertTrue(exists(downloads.appendingPathComponent("b.pdf")))
        XCTAssertFalse(exists(downloads.appendingPathComponent("Images/a.png")))
    }

    func testOrganizeWithNothingToDoRecordsNoUndo() async throws {
        _ = try await run("organize_downloads", [:])
        let journalCount = await journal.count
        XCTAssertEqual(journalCount, 0)
    }

    // MARK: - file_invoices

    func testFileInvoicesMovesMatchesByNameOrPDFText() async throws {
        let source = root.appendingPathComponent("Mail", isDirectory: true)
        let target = root.appendingPathComponent("Finance", isDirectory: true)
        try file(source.appendingPathComponent("Invoice-May.pdf"))
        try file(source.appendingPathComponent("scan-0042.pdf"))
        try file(source.appendingPathComponent("holiday.pdf"))
        try file(source.appendingPathComponent("bill.txt"))

        let services = SkillTestSupport.services(pdfText: { url in
            url.lastPathComponent == "scan-0042.pdf" ? "Your receipt, total 40 EUR" : "Vacation photos"
        })
        let output = try await run("file_invoices", ["source": source.path, "destination": target.path], services: services)

        XCTAssertTrue(exists(target.appendingPathComponent("Invoice-May.pdf")))
        XCTAssertTrue(exists(target.appendingPathComponent("scan-0042.pdf")))
        XCTAssertTrue(exists(source.appendingPathComponent("holiday.pdf")))
        XCTAssertTrue(exists(source.appendingPathComponent("bill.txt")))
        XCTAssertTrue(output.contains("Filed invoices"))
    }

    func testFileInvoicesRefusesSameFolder() async {
        do {
            _ = try await run("file_invoices", ["source": downloads.path, "destination": downloads.path])
            XCTFail("same source and destination must be refused")
        } catch let error as AgentSkillError {
            guard case .invalidArgument(_, let name, _) = error else { return XCTFail("wrong error \(error)") }
            XCTAssertEqual(name, "destination")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - rename_files

    func testRenameFilesAppliesDateCounterAndNameAndUndoes() async throws {
        let folder = root.appendingPathComponent("Scans", isDirectory: true)
        try file(folder.appendingPathComponent("scan.pdf"), modified: date(year: 2026, month: 3, day: 15))
        try file(folder.appendingPathComponent("photo.jpg"), modified: date(year: 2026, month: 3, day: 15))

        _ = try await run("rename_files", [
            "folder": folder.path,
            "pattern": "{date}-{n}-{name}",
            "filter": ".pdf"
        ])

        XCTAssertTrue(exists(folder.appendingPathComponent("2026-03-15-001-scan.pdf")))
        XCTAssertTrue(exists(folder.appendingPathComponent("photo.jpg")), "filter must leave other files alone")

        _ = try await journal.undoLast()
        XCTAssertTrue(exists(folder.appendingPathComponent("scan.pdf")))
    }

    func testRenameFilesRejectsPatternWithoutTokens() async {
        do {
            _ = try await run("rename_files", ["folder": downloads.path, "pattern": "fixed-name"])
            XCTFail("pattern without tokens must be refused")
        } catch let error as AgentSkillError {
            guard case .invalidArgument(_, let name, _) = error else { return XCTFail("wrong error \(error)") }
            XCTAssertEqual(name, "pattern")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testRenameFilesRefusesMoreThan200WithoutConfirm() async throws {
        let folder = root.appendingPathComponent("Bulk", isDirectory: true)
        for index in 0..<201 {
            try file(folder.appendingPathComponent("f\(index).txt"))
        }
        do {
            _ = try await run("rename_files", ["folder": folder.path, "pattern": "{name}-old"])
            XCTFail("more than 200 files need confirm")
        } catch let error as AgentSkillError {
            guard case .confirmationRequired = error else { return XCTFail("wrong error \(error)") }
        }
        XCTAssertTrue(exists(folder.appendingPathComponent("f0.txt")), "nothing may be renamed on refusal")
        let journalCount = await journal.count
        XCTAssertEqual(journalCount, 0)
    }

    // MARK: - clean_desktop

    func testCleanDesktopArchivesOnlyFilesOlderThanSevenDays() async throws {
        let now = SkillTestSupport.fixedNow
        let old = now.addingTimeInterval(-10 * 24 * 60 * 60)
        let recent = now.addingTimeInterval(-2 * 24 * 60 * 60)
        try file(desktop.appendingPathComponent("old-shot.png"), modified: old)
        try file(desktop.appendingPathComponent("fresh.txt"), modified: recent)
        try file(desktop.appendingPathComponent(".hidden-old"), modified: old)

        _ = try await run("clean_desktop", [:], now: now)

        let archiveMonth = AgentFileOps.formatted(old, "yyyy-MM")
        XCTAssertTrue(exists(desktop.appendingPathComponent("Archive/\(archiveMonth)/old-shot.png")))
        XCTAssertTrue(exists(desktop.appendingPathComponent("fresh.txt")))
        XCTAssertTrue(exists(desktop.appendingPathComponent(".hidden-old")))

        _ = try await journal.undoLast()
        XCTAssertTrue(exists(desktop.appendingPathComponent("old-shot.png")))
    }

    func testCleanDesktopWithNothingOldSaysSo() async throws {
        try file(desktop.appendingPathComponent("today.txt"))
        let output = try await run("clean_desktop", [:])
        XCTAssertTrue(output.contains("Nothing on the Desktop is older than 7 days."))
        let journalCount = await journal.count
        XCTAssertEqual(journalCount, 0)
    }

    // MARK: - Approved folders

    func testFileSkillsRefuseFoldersOutsideApprovedRoots() async {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        do {
            _ = try await run("rename_files", ["folder": outside.path, "pattern": "{name}-x"])
            XCTFail("folder outside the approved roots must be refused")
        } catch {
            // Expected: validation rejects the path before any rename.
        }
    }
}
