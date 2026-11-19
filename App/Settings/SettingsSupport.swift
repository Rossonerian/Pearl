import SwiftUI
import Foundation

/// Read-only facts about this Mac, shown in Settings instead of hardcoded hardware claims.
enum MacHardware {
    /// Marketing chip name from `machdep.cpu.brand_string`, such as "Apple M3 Pro".
    static var chipName: String {
        sysctlString("machdep.cpu.brand_string") ?? sysctlString("hw.model") ?? "Unknown Mac"
    }

    /// Installed unified memory, such as "16 GB".
    static var memoryDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

extension TextScale {
    /// Maps Pearl's text scale onto the system Dynamic Type sizes used by Settings and Onboarding.
    var dynamicTypeSize: DynamicTypeSize {
        switch self {
        case .small: return .small
        case .regular: return .large
        case .large: return .xLarge
        }
    }
}
