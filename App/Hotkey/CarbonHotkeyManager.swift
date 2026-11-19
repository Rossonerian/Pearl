import AppKit
import Carbon

/// Registers global Carbon hotkeys. Each hotkey has its own ID, and one shared event handler dispatches by ID.
///
/// ID 1 is the HUD toggle (Ctrl+Opt+Space). ID 2 is the agent kill switch (Ctrl+Opt+.).
public final class CarbonHotkeyManager {
    public static let shared = CarbonHotkeyManager()

    public static let hudHotKeyID: UInt32 = 1
    public static let agentKillHotKeyID: UInt32 = 2

    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var handlers: [UInt32: () -> Void] = [:]
    private var eventHandlerRef: EventHandlerRef?
    public var onHotKeyTriggered: (() -> Void)?

    private init() {}

    public func registerDefaultHotkey() {
        // Ctrl + Option + Space
        // kVK_Space = 0x31 (49)
        // controlKey = (1 << 12) = 4096
        // optionKey = (1 << 11) = 2048
        registerHotkey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))
    }

    /// Registers the HUD toggle hotkey. Replaces only the previous HUD toggle, not other hotkeys.
    public func registerHotkey(keyCode: UInt32, modifiers: UInt32) {
        register(id: Self.hudHotKeyID, keyCode: keyCode, modifiers: modifiers) { [weak self] in
            self?.onHotKeyTriggered?()
        }
    }

    /// Registers the agent kill switch (Ctrl+Opt+. by default).
    public func registerAgentKillHotkey(handler: @escaping () -> Void) {
        // kVK_ANSI_Period = 0x2F (47)
        register(id: Self.agentKillHotKeyID, keyCode: UInt32(kVK_ANSI_Period), modifiers: UInt32(controlKey | optionKey), handler: handler)
    }

    /// Removes every registered hotkey and the shared event handler.
    public func unregisterHotkey() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        if let ref = eventHandlerRef {
            RemoveEventHandler(ref)
            eventHandlerRef = nil
        }
    }

    private func register(id: UInt32, keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        if let existing = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(existing)
        }
        handlers[id] = handler

        var hotKeyID = EventHotKeyID()
        hotKeyID.signature = OSType(0x50524C31) // 'PRL1'
        hotKeyID.id = id

        var ref: EventHotKeyRef?
        let hotKeyStatus = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard hotKeyStatus == noErr, let ref else {
            NSLog("[CarbonHotkeyManager] Failed to register hotkey %u, status: %d", id, hotKeyStatus)
            handlers[id] = nil
            return
        }
        hotKeyRefs[id] = ref

        installEventHandlerIfNeeded()
    }

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = OSType(kEventHotKeyPressed)

        let handlerUPP: EventHandlerUPP = { _, inEvent, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                inEvent,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            CarbonHotkeyManager.shared.dispatch(id: hotKeyID.id)
            return noErr
        }

        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            handlerUPP,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )

        if handlerStatus != noErr {
            NSLog("[CarbonHotkeyManager] Failed to install event handler, status: %d", handlerStatus)
        }
    }

    private func dispatch(id: UInt32) {
        handlers[id]?()
    }

    deinit {
        unregisterHotkey()
    }
}
