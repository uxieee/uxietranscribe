import AVFoundation
import AppKit
import Carbon

@MainActor public enum Permissions {
    public static func canPost() -> Bool { CGPreflightPostEventAccess() }

    /// Shows macOS's own message if it hasn't been shown yet, and opens the settings page.
    public static func request() {
        _ = CGRequestPostEventAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    public static func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    public static func microphone() -> AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// True while a password field or a locked terminal is hiding key presses from other apps.
    public static func secureInputActive() -> Bool { IsSecureEventInputEnabled() }
}
