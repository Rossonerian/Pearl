import AppKit
import Foundation
import PearlTools

/// Bridge to Droppy (bundle id iordv.Droppy) through its "Add to Droppy Shelf" macOS service.
enum DroppyBridge {
    static let bundleIdentifier = "iordv.Droppy"
    static let shelfServiceName = "Add to Droppy Shelf"
    private static let privatePasteboardName = NSPasteboard.Name("ai.pearl.droppy")
    private static let maxItems = 20

    private struct ValidationFailure: Error {
        let message: String
    }

    static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    /// Hands file URLs to Droppy's shelf. Uses a private named pasteboard so the general pasteboard is untouched.
    @discardableResult
    static func addToShelf(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, isInstalled else { return false }
        let pasteboard = NSPasteboard(name: privatePasteboardName)
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(urls.map { $0 as NSURL }) else { return false }
        return NSPerformService(shelfServiceName, pasteboard)
    }

    /// Entry point for the `droppy_add` socket command. `commaSeparated` is a list of paths.
    /// Each path must exist, resolve inside the user's home folder, be owned by the current user,
    /// and sit in a folder the user has approved for Pearl. Call on the main thread.
    static func addPaths(_ commaSeparated: String) -> (success: Bool, message: String) {
        guard isInstalled else {
            return (false, "Droppy is not installed (\(bundleIdentifier)).")
        }
        let rawPaths = commaSeparated
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !rawPaths.isEmpty, rawPaths.count <= maxItems else {
            return (false, "Provide 1 to \(maxItems) comma-separated paths in 'paths'.")
        }

        var urls: [URL] = []
        for raw in rawPaths {
            do {
                urls.append(try validate(raw))
            } catch let failure as ValidationFailure {
                return (false, failure.message)
            } catch {
                return (false, "Could not validate \(raw).")
            }
        }

        guard addToShelf(urls) else {
            return (false, "Droppy did not accept the items.")
        }
        return (true, "Added \(urls.count) item(s) to the Droppy shelf.")
    }

    private static func validate(_ rawPath: String) throws -> URL {
        let expanded = (rawPath as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw ValidationFailure(message: "Path must be absolute: \(rawPath)")
        }
        let fileManager = FileManager.default
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        guard fileManager.fileExists(atPath: url.path) else {
            throw ValidationFailure(message: "Path does not exist: \(rawPath)")
        }

        let home = fileManager.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        guard url.path.hasPrefix(home + "/") else {
            throw ValidationFailure(message: "Path is outside your home folder: \(rawPath)")
        }

        let owner = (try? fileManager.attributesOfItem(atPath: url.path))?[.ownerAccountID] as? NSNumber
        guard owner?.uint32Value == getuid() else {
            throw ValidationFailure(message: "Path is not owned by you: \(rawPath)")
        }

        do {
            _ = try FilesystemPermissionManager.shared.validateApprovedPath(url.path, requireExisting: true)
        } catch {
            throw ValidationFailure(message: "Path is not in a folder Pearl is authorized to access: \(rawPath)")
        }
        return url
    }
}
