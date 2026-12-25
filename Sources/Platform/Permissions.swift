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

    /// Asked without macOS putting up its question.
    public static func canSeeScreen() -> Bool { CGPreflightScreenCaptureAccess() }

    /// macOS' question, the first time; after a refusal it shows nothing. Only turning the switch on calls this.
    public static func askToSeeScreen() { _ = CGRequestScreenCaptureAccess() }

    public static func openScreenSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    /// True while a password field or a locked terminal is hiding key presses from other apps.
    public static func secureInputActive() -> Bool { IsSecureEventInputEnabled() }
}
