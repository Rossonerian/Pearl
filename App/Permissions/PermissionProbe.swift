import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import EventKit
import Speech
import PearlTools
import UserNotifications

/// Single source of truth for macOS permission status shared by Settings, Onboarding and the IPC handler.
public enum PermissionProbe {
    /// System Settings deep links for each permission pane.
    public enum Pane {
        public static let microphone = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        public static let speechRecognition = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        public static let accessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        public static let screenRecording = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        public static let calendars = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        public static let reminders = "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
        public static let automation = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        public static let notifications = "x-apple.systempreferences:com.apple.preference.notifications"
    }

    // MARK: - Microphone / Speech / Calendars / Reminders

    public static func microphone() -> TCCPermissionState {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    public static func speechRecognition() -> TCCPermissionState {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .granted
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    public static func calendars() -> TCCPermissionState {
        mapEventKit(EKEventStore.authorizationStatus(for: .event))
    }

    public static func reminders() -> TCCPermissionState {
        mapEventKit(EKEventStore.authorizationStatus(for: .reminder))
    }

    private static func mapEventKit(_ status: EKAuthorizationStatus) -> TCCPermissionState {
        switch status {
        case .fullAccess: return .granted
        case .writeOnly: return .writeOnly
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    // MARK: - Accessibility / Screen Recording

    public static func accessibility() -> TCCPermissionState {
        AXIsProcessTrusted() ? .granted : .notDetermined
    }

    /// Shows the system Accessibility prompt (or adds Pearl to the list) and returns current trust.
    @discardableResult
    public static func requestAccessibility() -> Bool {
        // Literal value of kAXTrustedCheckOptionPrompt, avoids a non-Sendable global in strict builds.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    public static func screenRecording() -> TCCPermissionState {
        // Preflight cannot distinguish "never asked" from "denied", so false maps to notDetermined.
        CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
    }

    // MARK: - Notifications (asynchronous)

    public static func notifications(completion: @escaping @Sendable (TCCPermissionState) -> Void) {
        // UNUserNotificationCenter requires a bundled app; report not determined when run unbundled.
        guard Bundle.main.bundleIdentifier != nil else {
            completion(.notDetermined)
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let mapped: TCCPermissionState
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: mapped = .granted
            case .denied: mapped = .denied
            case .notDetermined: mapped = .notDetermined
            @unknown default: mapped = .notDetermined
            }
            completion(mapped)
        }
    }

    // MARK: - Automation (Apple Events)

    /// Automation status for Finder and System Events.
    /// Safe to call off the main actor; with `prompt: true` it blocks until the consent dialog is answered.
    /// - Parameter prompt: when true, runs a real Apple Event so macOS shows the consent prompt and the
    ///   result is taken from the NSAppleScript error (-1743 = denied). When false, performs a
    ///   non-prompting AppleEvent permission check so refreshing status never shows a dialog.
    /// - Returns: `.granted` only when every target is granted; `.denied` if any target is denied;
    ///   otherwise `.notDetermined`.
    public static func automation(prompt: Bool) -> TCCPermissionState {
        let targets = [("com.apple.finder", "Finder"), ("com.apple.systemevents", "System Events")]
        var results: [TCCPermissionState] = []
        for (bundleID, appName) in targets {
            results.append(prompt ? probeByScript(appName: appName) : probeWithoutPrompt(bundleID: bundleID))
        }
        if results.contains(.denied) { return .denied }
        if results.allSatisfy({ $0 == .granted }) { return .granted }
        return .notDetermined
    }

    private static func probeByScript(appName: String) -> TCCPermissionState {
        var errorInfo: NSDictionary?
        let script = NSAppleScript(source: "tell application \(AppleScriptEscaper.quote(appName)) to return name")
        _ = script?.executeAndReturnError(&errorInfo)
        guard let errorInfo else { return .granted }
        let code = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
        return code == -1743 ? .denied : .notDetermined
    }

    private static func probeWithoutPrompt(bundleID: String) -> TCCPermissionState {
        var targetDesc = AEAddressDesc()
        let err = bundleID.withCString { cStr in
            AECreateDesc(DescType(typeApplicationBundleID), cStr, strlen(cStr), &targetDesc)
        }
        guard err == noErr else { return .notDetermined }
        defer { AEDisposeDesc(&targetDesc) }
        let status = AEDeterminePermissionToAutomateTarget(&targetDesc, DescType(typeWildCard), DescType(typeWildCard), false)
        if status == noErr { return .granted }
        if status == OSStatus(errAEEventNotPermitted) { return .denied }
        return .notDetermined
    }
}
