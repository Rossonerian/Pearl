import Foundation
import PearlCore

/// Pure formatting for the startup-disk answer, so the wording is testable without touching the disk.
public enum DiskSpaceReport {
    public static func message(freeBytes: Int64, totalBytes: Int64, volumeName: String?) -> String {
        let name = (volumeName?.isEmpty == false) ? volumeName! : "your startup disk"
        guard totalBytes > 0 else {
            return "I could not read the size of \(name)."
        }
        let free = max(0, min(freeBytes, totalBytes))
        let usedPercent = Int((Double(totalBytes - free) / Double(totalBytes) * 100).rounded())
        return "\(name) has \(format(free)) free of \(format(totalBytes)) (\(usedPercent)% used)."
    }

    static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useGB, .useTB, .useMB]
        return formatter.string(fromByteCount: bytes)
    }
}

/// Reads free and total space for the startup volume. Read-only.
public final class DiskSpaceTool: PearlTool {
    public let name = "disk_space"
    public let description = "Report free and total space on the startup disk"
    public let tier = ToolTier.t0Observe
    public let requiredTCC: [TCCService] = []
    public let isReversible = true

    public init() {}

    public func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        let root = URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey, .volumeNameKey]
        if let values = try? root.resourceValues(forKeys: keys),
           let free = values.volumeAvailableCapacityForImportantUsage,
           let total = values.volumeTotalCapacity, total > 0 {
            return ToolResult(
                success: true,
                message: DiskSpaceReport.message(freeBytes: free, totalBytes: Int64(total), volumeName: values.volumeName),
                errorCode: .completed
            )
        }
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: "/"),
           let free = attributes[.systemFreeSize] as? NSNumber,
           let total = attributes[.systemSize] as? NSNumber {
            return ToolResult(
                success: true,
                message: DiskSpaceReport.message(freeBytes: free.int64Value, totalBytes: total.int64Value, volumeName: nil),
                errorCode: .completed
            )
        }
        return ToolResult(success: false, message: "I could not read the disk space on this Mac.", errorCode: .toolNotImplemented)
    }
}

/// Pure formatting for the system summary.
public enum SystemFacts {
    /// Chip or CPU brand, such as "Apple M3 Pro". Falls back to the hardware model identifier.
    public static func chipName() -> String {
        if let brand = sysctlString("machdep.cpu.brand_string"), !brand.isEmpty {
            return brand
        }
        if let model = sysctlString("hw.model"), !model.isEmpty {
            return model
        }
        return "unknown chip"
    }

    public static func osVersion(_ version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        var text = "macOS \(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion > 0 { text += ".\(version.patchVersion)" }
        return text
    }

    public static func memoryDescription(bytes: UInt64) -> String {
        let gigabytes = Double(bytes) / 1_073_741_824
        if gigabytes >= 1 {
            return "\(Int(gigabytes.rounded())) GB"
        }
        return "\(Int((Double(bytes) / 1_048_576).rounded())) MB"
    }

    public static func uptimeDescription(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3600
        let minutes = (total % 3600) / 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days) day\(days == 1 ? "" : "s")") }
        if hours > 0 { parts.append("\(hours) hour\(hours == 1 ? "" : "s")") }
        if minutes > 0 || parts.isEmpty { parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }

    public static func summary(chip: String, memoryBytes: UInt64, cores: Int, os: String, uptimeSeconds: TimeInterval) -> String {
        "This Mac is running \(os) on \(chip) with \(memoryDescription(bytes: memoryBytes)) of memory and \(cores) CPU cores. It has been on for \(uptimeDescription(seconds: uptimeSeconds))."
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

/// Reports chip, memory, macOS version and uptime. Read-only.
public final class SystemInfoTool: PearlTool {
    public let name = "system_info"
    public let description = "Report this Mac's chip, memory, macOS version, and uptime"
    public let tier = ToolTier.t0Observe
    public let requiredTCC: [TCCService] = []
    public let isReversible = true

    public init() {}

    public func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        let info = ProcessInfo.processInfo
        let message = SystemFacts.summary(
            chip: SystemFacts.chipName(),
            memoryBytes: info.physicalMemory,
            cores: info.activeProcessorCount,
            os: SystemFacts.osVersion(),
            uptimeSeconds: info.systemUptime
        )
        return ToolResult(success: true, message: message, errorCode: .completed)
    }
}

/// Pearl has no weather source and runs locally, so it says so and offers the Weather app instead of guessing.
public final class WeatherTool: PearlTool {
    public let name = "weather"
    public let description = "Explains that Pearl has no weather source and offers to open the Weather app"
    public let tier = ToolTier.t0Observe
    public let requiredTCC: [TCCService] = []
    public let isReversible = true

    public static let answer = "I don't have a weather source, so I can't check the forecast. Want me to open the Weather app?"

    public init() {}

    public func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        ToolResult(
            success: true,
            message: Self.answer,
            errorCode: .completed,
            offer: OfferProposal(description: "open the Weather app", request: "open weather")
        )
    }
}
