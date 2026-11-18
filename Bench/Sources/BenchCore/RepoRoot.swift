import Foundation

/// Resolves the Pearl repository root so benchmarks run from any checkout.
///
/// Resolution order:
/// 1. `PEARL_REPO_ROOT` environment variable (or legacy `PEARL_PROJECT_ROOT`)
/// 2. Walk up from the current working directory
/// 3. Walk up from this source file (`#filePath`), which is the checkout that built the bench
///
/// A directory qualifies when it contains `Package.swift` and `Sources/PearlCore`.
public enum PearlRepo {
    public static let root: URL = {
        let env = ProcessInfo.processInfo.environment
        for key in ["PEARL_REPO_ROOT", "PEARL_PROJECT_ROOT"] {
            if let value = env[key], !value.isEmpty, isRepoRoot(URL(fileURLWithPath: value)) {
                return URL(fileURLWithPath: value).standardizedFileURL
            }
        }
        if let found = walkUp(from: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) {
            return found
        }
        if let found = walkUp(from: URL(fileURLWithPath: #filePath)) {
            return found
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).standardizedFileURL
    }()

    private static func isRepoRoot(_ url: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: url.appendingPathComponent("Package.swift").path)
            && fm.fileExists(atPath: url.appendingPathComponent("Sources/PearlCore").path)
    }

    private static func walkUp(from start: URL) -> URL? {
        var dir = start.standardizedFileURL
        for _ in 0..<12 {
            if isRepoRoot(dir) { return dir }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }
}
