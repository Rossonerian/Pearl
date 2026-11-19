import Foundation
import PearlCore

// MARK: - Shared file helpers

/// Loose-file listing, naming and date helpers for the file skills.
enum AgentFileOps {
    typealias Undo = @Sendable () async throws -> Void

    static let partialSuffixes = [".crdownload", ".part", ".download", ".tmp"]

    static let categories: [(folder: String, extensions: Set<String>)] = [
        ("Images", ["png", "jpg", "jpeg", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg", "raw", "cr2", "nef", "arw"]),
        ("Documents", ["pdf", "doc", "docx", "pages", "txt", "rtf", "md", "odt", "xls", "xlsx", "csv", "numbers", "ppt", "pptx", "key", "epub"]),
        ("Archives", ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar"]),
        ("Installers", ["dmg", "pkg", "mpkg", "iso"]),
        ("Videos", ["mp4", "mov", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "wmv"]),
        ("Audio", ["mp3", "m4a", "wav", "aiff", "aac", "flac", "ogg"])
    ]

    /// Financial-document keywords, matched against file names and PDF text.
    static let financialPattern = "invoice|receipt|bill(?!board)"

    static func category(forExtension ext: String) -> String {
        let lowered = ext.lowercased()
        return categories.first { $0.extensions.contains(lowered) }?.folder ?? "Other"
    }

    /// Visible regular files directly inside `directory`. Skips folders, symlinks, hidden files and in-progress downloads.
    static func looseFiles(in directory: URL) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let items = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        return items
            .filter { url in
                let values = try? url.resourceValues(forKeys: keys)
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else { return false }
                let lowered = url.lastPathComponent.lowercased()
                return !partialSuffixes.contains { lowered.hasSuffix($0) }
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func modificationDate(_ url: URL) -> Date {
        let value = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        return value ?? Date.distantPast
    }

    static func formatted(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    /// First free name in `directory`: "name.ext", then "name (2).ext", and so on. Never overwrites.
    static func uniqueDestination(in directory: URL, fileName: String) -> URL {
        let fm = FileManager.default
        let first = directory.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: first.path) else { return first }
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidate = directory.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    static func createFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func matches(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Moves several files through `MoveFileTool` and registers one undo entry that reverses them all.
struct MoveBatch {
    private(set) var undos: [AgentFileOps.Undo] = []
    private(set) var movedNames: [String] = []
    private(set) var failures: [String] = []

    /// Moves `source` to `destination` with the existing tool, which checks approved folders and returns an undo.
    mutating func move(_ source: URL, to destination: URL, validator: FolderAllowlistValidator) async -> Bool {
        do {
            let result = try await MoveFileTool(validator: validator).execute(
                args: ["source": source.path, "destination": destination.path],
                context: ToolExecutionContext()
            )
            if result.success, let undo = result.undoAction {
                undos.append(undo)
                movedNames.append(destination.lastPathComponent)
                return true
            }
            failures.append("\(source.lastPathComponent): \(result.message)")
        } catch {
            failures.append("\(source.lastPathComponent): \(error.localizedDescription)")
        }
        return false
    }

    /// One journal entry per skill run. Undo runs the moves in reverse order.
    func registerUndo(tool: String, in journal: UndoJournal) async {
        guard !undos.isEmpty else { return }
        let ordered = Array(undos.reversed())
        await journal.register(toolName: tool, undoAction: {
            for undo in ordered {
                try await undo()
            }
        })
    }

    func summary(_ verb: String) -> String {
        var line = "\(verb) \(movedNames.count) file\(movedNames.count == 1 ? "" : "s")."
        if !failures.isEmpty {
            line += " \(failures.count) could not be moved: \(failures.prefix(3).joined(separator: "; "))."
        }
        if !movedNames.isEmpty {
            line += " Undo is available."
        }
        return line
    }
}

// MARK: - File skills

enum FileSkills {
    static var all: [AgentSkill] {
        [organizeDownloads, fileInvoices, renameFiles, cleanDesktop]
    }

    static let organizeDownloads = AgentSkill(
        name: "organize_downloads",
        description: "Sort loose Downloads files into type folders (Images, Documents...) or month folders. Undoable.",
        parameters: [
            SkillParameter(name: "by", description: "Group by file type (default) or by download month", required: false, allowedValues: ["type", "date"])
        ],
        risk: .safe
    ) { arguments, context in
        let grouping = arguments.optionalValue("by") ?? "type"
        let root = URL(fileURLWithPath: try context.validator.validateDirectory(path: context.downloadsURL.path).get(), isDirectory: true)
        var batch = MoveBatch()
        var counts: [String: Int] = [:]

        for file in try AgentFileOps.looseFiles(in: root) {
            let folderName = grouping == "date"
                ? AgentFileOps.formatted(AgentFileOps.modificationDate(file), "yyyy-MM")
                : AgentFileOps.category(forExtension: file.pathExtension)
            let directory = root.appendingPathComponent(folderName, isDirectory: true)
            AgentFileOps.createFolder(directory)
            let destination = AgentFileOps.uniqueDestination(in: directory, fileName: file.lastPathComponent)
            if await batch.move(file, to: destination, validator: context.validator) {
                counts[folderName, default: 0] += 1
            }
        }

        await batch.registerUndo(tool: "organize_downloads", in: context.undoJournal)
        let breakdown = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        var summary = batch.summary("Organized Downloads.")
        if !breakdown.isEmpty { summary += " \(breakdown)." }
        return summary
    }

    static let fileInvoices = AgentSkill(
        name: "file_invoices",
        description: "Move PDF invoices, receipts and bills from a source folder into a destination folder. Undoable.",
        parameters: [
            SkillParameter(name: "source", description: "Folder to search for PDFs", required: true),
            SkillParameter(name: "destination", description: "Folder to move matches into (created if missing)", required: true)
        ],
        risk: .safe
    ) { arguments, context in
        let sourcePath = try context.validator.validateDirectory(path: try arguments.value("source", skill: "file_invoices")).get()
        let destinationPath = try context.validator.validate(path: try arguments.value("destination", skill: "file_invoices")).get()
        let sourceURL = URL(fileURLWithPath: sourcePath, isDirectory: true)
        let destinationURL = URL(fileURLWithPath: destinationPath, isDirectory: true)
        guard sourceURL.standardizedFileURL != destinationURL.standardizedFileURL else {
            throw AgentSkillError.invalidArgument(skill: "file_invoices", name: "destination", reason: "must be different from source")
        }
        AgentFileOps.createFolder(destinationURL)

        var batch = MoveBatch()
        var matched = 0
        for pdf in try AgentFileOps.looseFiles(in: sourceURL) where pdf.pathExtension.lowercased() == "pdf" {
            let nameMatch = AgentFileOps.matches(pdf.lastPathComponent, pattern: AgentFileOps.financialPattern)
            let textMatch = !nameMatch && (context.services.pdfText(pdf).map {
                AgentFileOps.matches($0, pattern: AgentFileOps.financialPattern)
            } ?? false)
            guard nameMatch || textMatch else { continue }
            matched += 1
            let destination = AgentFileOps.uniqueDestination(in: destinationURL, fileName: pdf.lastPathComponent)
            _ = await batch.move(pdf, to: destination, validator: context.validator)
        }

        await batch.registerUndo(tool: "file_invoices", in: context.undoJournal)
        if matched == 0 {
            return "No invoices, receipts or bills found in \(sourcePath)."
        }
        return batch.summary("Filed invoices and receipts into \(destinationPath).")
    }

    static let renameFiles = AgentSkill(
        name: "rename_files",
        description: "Rename files with a {name}/{date}/{n} pattern. Undoable. Over 200 files need confirm.",
        parameters: [
            SkillParameter(name: "folder", description: "Folder whose files to rename", required: true),
            SkillParameter(name: "pattern", description: "New name pattern, e.g. {date}-{name}; {n} is a 3-digit counter", required: true),
            SkillParameter(name: "filter", description: "Only files whose name contains this text, or '.ext' for an extension", required: false),
            SkillParameter(name: "confirm", description: "Set to 'true' to rename more than 200 files", required: false, allowedValues: ["true"])
        ],
        risk: .safe
    ) { arguments, context in
        let folderPath = try context.validator.validateDirectory(path: try arguments.value("folder", skill: "rename_files")).get()
        let pattern = try arguments.value("pattern", skill: "rename_files")
        guard !pattern.contains("/") else {
            throw AgentSkillError.invalidArgument(skill: "rename_files", name: "pattern", reason: "cannot contain '/'")
        }
        guard ["{name}", "{date}", "{n}"].contains(where: { pattern.contains($0) }) else {
            throw AgentSkillError.invalidArgument(skill: "rename_files", name: "pattern", reason: "must contain {name}, {date} or {n}")
        }

        let root = URL(fileURLWithPath: folderPath, isDirectory: true)
        let filter = arguments.optionalValue("filter")
        let files = try AgentFileOps.looseFiles(in: root).filter { file in
            guard let filter else { return true }
            if filter.hasPrefix(".") {
                return file.pathExtension.lowercased() == filter.dropFirst().lowercased()
            }
            return file.lastPathComponent.lowercased().contains(filter.lowercased())
        }

        if files.count > 200 && arguments.optionalValue("confirm") != "true" {
            throw AgentSkillError.confirmationRequired("\(files.count) files match. Pass confirm=true to rename more than 200 at once.")
        }

        var batch = MoveBatch()
        for (index, file) in files.enumerated() {
            let stem = (file.lastPathComponent as NSString).deletingPathExtension
            let ext = file.pathExtension
            let newStem = pattern
                .replacingOccurrences(of: "{name}", with: stem)
                .replacingOccurrences(of: "{date}", with: AgentFileOps.formatted(AgentFileOps.modificationDate(file), "yyyy-MM-dd"))
                .replacingOccurrences(of: "{n}", with: String(format: "%03ld", index + 1))
                .replacingOccurrences(of: ":", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newStem.isEmpty else { continue }
            let newName = ext.isEmpty ? newStem : "\(newStem).\(ext)"
            guard newName != file.lastPathComponent else { continue }
            let destination = AgentFileOps.uniqueDestination(in: root, fileName: newName)
            _ = await batch.move(file, to: destination, validator: context.validator)
        }

        await batch.registerUndo(tool: "rename_files", in: context.undoJournal)
        return batch.summary("Renamed files in \(folderPath).")
    }

    static let cleanDesktop = AgentSkill(
        name: "clean_desktop",
        description: "Move Desktop files untouched for 7 or more days into Desktop/Archive/<yyyy-mm>. Undoable.",
        parameters: [],
        risk: .safe
    ) { _, context in
        let root = URL(fileURLWithPath: try context.validator.validateDirectory(path: context.desktopURL.path).get(), isDirectory: true)
        let cutoff = context.now().addingTimeInterval(-7 * 24 * 60 * 60)
        let stale = try AgentFileOps.looseFiles(in: root).filter { AgentFileOps.modificationDate($0) < cutoff }

        var batch = MoveBatch()
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        for file in stale {
            let monthFolder = archive.appendingPathComponent(
                AgentFileOps.formatted(AgentFileOps.modificationDate(file), "yyyy-MM"),
                isDirectory: true
            )
            AgentFileOps.createFolder(monthFolder)
            let destination = AgentFileOps.uniqueDestination(in: monthFolder, fileName: file.lastPathComponent)
            _ = await batch.move(file, to: destination, validator: context.validator)
        }

        await batch.registerUndo(tool: "clean_desktop", in: context.undoJournal)
        if stale.isEmpty {
            return "Nothing on the Desktop is older than 7 days."
        }
        return batch.summary("Archived old Desktop files.")
    }
}
