import Foundation
import PearlCore

/// Central tool registry catalog for PearlTools framework.
public struct PearlToolsRegistry {
    
    /// Returns instances of all native macOS tools provided by PearlTools.
    public static func allTools() -> [any PearlTool] {
        return [
            // Hardware & System Context
            BatteryTool(),
            VolumeTool(),
            GetDisplayInfoTool(),
            DisplayContextTool(),
            
            // App & Window Management
            AppTool(),
            CloseAppTool(),
            FrontmostAppTool(),
            
            // Screen & Storage
            ScreenshotTool(),
            TrashScreenshotsTool(),
            
            // Version Control
            GitTool(),
            GitStatusTool(),
            
            // Reminders & Calendar
            ReminderTool(),
            ListCalendarEventsTool(),
            CheckCalendarAvailabilityTool(),
            CreateCalendarEventTool(),
            DeleteCalendarEventTool(),
            CalendarTool(),
            
            // Clipboard & Pasteboard
            ReadClipboardTool(),
            WriteClipboardTool(),
            ClipboardTool(),
            
            // Notifications & UI
            PostNotificationTool(),
            NotificationTool(),
            
            // History & Rollback
            UndoTool(),
            
            // File & Directory Operations (Allowlisted & Quarantined)
            CreateDirectoryTool(),
            ListDirectoryTool(),
            RenameFileTool(),
            TrashFileTool(),
            SearchFilesTool(),
            ReadFileSafeTool(),
            CopyFileTool(),
            MoveFileTool(),
            
            // Window Management
            ListWindowsTool(),
            ManageWindowTool(),
            
            // Shortcuts
            ListShortcutsTool(),
            RunShortcutTool(),
            
            // Browser Operations
            ListBrowserTabsTool(),
            OpenURLTool(),
            ReadActiveTabTool(),
            
            // Skills, Recipes & Proposals
            ProposeSkillTool(),
            UseRecipeTool(),
            SearchSkillCatalogTool(),
            
            // SubBots & Autonomous Web Operations
            SubBotRunTool(),
            SubBotWorkflowTool(),
            
            // Obsidian Brain Vault & Atomic Output
            VaultListTool(),
            VaultReadTool(),
            VaultWriteTool(),
            VaultSearchTool(),
            OutputFileTool(),
            
            // Communication & Mail Drafts
            CreateMailDraftTool(),
            SendMailTool(),
            
            // Screen OCR (In-Memory)
            ScreenReadTool(),
            
            // Timers, system facts, weather, and capability answers
            TimerTool(),
            DiskSpaceTool(),
            SystemInfoTool(),
            WeatherTool(),
            PearlCapabilitiesTool()
        ]
    }
    
    /// Registers all standard native tools into the provided `ToolRegistry` and `CentralToolCatalog`.
    public static func registerAll(
        into registry: ToolRegistry = .shared,
        catalog: CentralToolCatalog = .shared
    ) {
        for tool in allTools() {
            registry.register(tool)
            catalog.register(tool)
        }
        auditCatalogLabels(catalog, tools: allTools())
    }

    /// Corrects catalog labels after registration:
    /// - read-only (t0) tools have nothing to undo, so they are never labelled irreversible;
    /// - arguments a tool declares but the canonical catalog entry lacks are added (for example the reminder `due` and `window`).
    private static let notificationTools: Set<String> = ["post_notification", "notification"]

    public static func auditCatalogLabels(_ catalog: CentralToolCatalog, tools: [any PearlTool]) {
        let declared = Dictionary(uniqueKeysWithValues: tools.map { ($0.name.lowercased(), $0) })
        for meta in catalog.allMetadata() {
            var updated = meta
            // Notification tools change what the user sees, so they keep their honest label.
            if meta.tier == .t0Observe && !meta.isReversible && !notificationTools.contains(meta.name.lowercased()) {
                updated = relabel(updated, isReversible: true)
            }
            if let tool = declared[meta.name.lowercased()] {
                let existing = Set(meta.arguments.map { $0.name })
                let missing = tool.argumentDescriptors.filter { !existing.contains($0.name) }
                if !missing.isEmpty {
                    updated = relabel(updated, arguments: meta.arguments + missing)
                }
            }
            if updated.isReversible != meta.isReversible || updated.arguments.count != meta.arguments.count {
                catalog.registerMetadata(updated)
            }
        }
    }

    private static func relabel(_ meta: ToolMetadata, isReversible: Bool? = nil, arguments: [ToolArgumentDescriptor]? = nil) -> ToolMetadata {
        ToolMetadata(
            name: meta.name,
            description: meta.description,
            arguments: arguments ?? meta.arguments,
            tier: meta.tier,
            requiredTCC: meta.requiredTCC,
            isReversible: isReversible ?? meta.isReversible,
            requiresConfirmation: meta.requiresConfirmation,
            timeoutSeconds: meta.timeoutSeconds,
            supportsUndo: meta.supportsUndo,
            nativeAssistantExposed: meta.nativeAssistantExposed,
            cliExposed: meta.cliExposed,
            mcpExposed: meta.mcpExposed
        )
    }

    /// Bootstraps all PearlTools and core task tools into both the provided `ToolRegistry` and `CentralToolCatalog`.
    public static func bootstrapAllTools(
        into registry: ToolRegistry = .shared,
        catalog: CentralToolCatalog = .shared
    ) {
        registerAll(into: registry, catalog: catalog)
        registry.registerTaskTools()
        catalog.registerDefaultCoreTools()
    }
}

public extension ToolRegistry {
    /// Registers all standard native tools from PearlTools into this `ToolRegistry`.
    func registerDefaultPearlTools() {
        PearlToolsRegistry.registerAll(into: self, catalog: .shared)
    }
}

public extension CentralToolCatalog {
    /// Registers all standard native tools from PearlTools into this `CentralToolCatalog`.
    func registerDefaultPearlTools() {
        PearlToolsRegistry.registerAll(into: .shared, catalog: self)
    }
}
