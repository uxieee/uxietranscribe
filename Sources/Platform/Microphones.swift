import Contracts
import CoreAudio
import Foundation
import IOKit
import os

public struct Microphone: Equatable, Sendable {
    public let uid: String
    public let name: String
    public let isBluetooth: Bool
    public let isBuiltIn: Bool

    public init(uid: String, name: String, isBluetooth: Bool, isBuiltIn: Bool = false) {
        self.uid = uid
        self.name = name
        self.isBluetooth = isBluetooth
        self.isBuiltIn = isBuiltIn
    }
}

public enum Microphones {
    public static func all() -> [Microphone] {
        devices().compactMap { id in
            guard hasInput(id), number(id, kAudioDevicePropertyIsHidden) != 1,
                let uid = text(id, kAudioDevicePropertyDeviceUID),
                // AVAudioEngine makes a device of its own while it runs.
                !uid.hasPrefix("CADefaultDeviceAggregate")
            else { return nil }
            let transport = number(id, kAudioDevicePropertyTransportType)
            return Microphone(
                uid: uid, name: text(id, kAudioObjectPropertyName) ?? uid,
                isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                    || transport == kAudioDeviceTransportTypeBluetoothLE,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    /// The chosen microphone. While it isn't connected: one with its name, else the Mac's own unless the lid is
    /// closed, else macOS's default, which is also what no choice gets.
    public static func resolve(_ uid: String?, name: String? = nil) -> Microphone? {
        return resolve(uid, name: name, among: all(), defaultUID: defaultUID(), lidClosed: isLidClosed())
    }

    private static func defaultUID() -> String? {
        number(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice)
            .flatMap { text($0, kAudioDevicePropertyDeviceUID) }
    }

    static func resolve(
        _ uid: String?, name: String? = nil, among microphones: [Microphone], defaultUID: String?, lidClosed: Bool = false
    ) -> Microphone? {
        let fallback = { microphones.first { $0.uid == defaultUID } }
        guard let uid else { return fallback() }
        return microphones.first { $0.uid == uid }
            ?? microphones.first { $0.name == name }
            ?? (lidClosed ? nil : microphones.first(where: \.isBuiltIn))
            ?? fallback()
    }

    /// What to use after `silent` delivered nothing: the Mac's own unless the lid is closed, else macOS's default.
    /// Never the silent one again.
    public static func another(than silent: String) -> Microphone? {
        another(than: silent, among: all(), defaultUID: defaultUID(), lidClosed: isLidClosed())
    }

    static func another(
        than silent: String, among microphones: [Microphone], defaultUID: String?, lidClosed: Bool = false
    ) -> Microphone? {
        let others = microphones.filter { $0.uid != silent }
        return (lidClosed ? nil : others.first(where: \.isBuiltIn)) ?? others.first { $0.uid == defaultUID }
    }

    /// Calls `changed` on the main queue when a microphone is connected or removed, for as long as the app runs.
    public static func watch(_ changed: @escaping @MainActor @Sendable () -> Void) {
        var a = address(kAudioHardwarePropertyDevices)
        let last = OSAllocatedUnfairLock(initialState: all())
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in
            // The list also changes when the app's own audio devices come and go.
            let now = all()
            guard last.withLock({ old in defer { old = now }; return old != now }) else { return }
            MainActor.assumeIsolated(changed)
        }
    }

    static func isLidClosed() -> Bool {
        let power = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(power) }
        let state = IORegistryEntryCreateCFProperty(power, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool ?? false
    }

    static func deviceID(_ uid: String) -> AudioDeviceID? {
        devices().first { text($0, kAudioDevicePropertyDeviceUID) == uid }
    }

    // MARK: CoreAudio

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [AudioDeviceID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    private static func number(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var a = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func text(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var a = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

extension AppSettings {
    /// Keeps the chosen microphone's name beside its identifier. Never changes the choice. `chosenAnew` when the
    /// identifier has just changed, so an earlier choice's name is not kept.
    public mutating func keepMicrophoneName(among microphones: [Microphone], chosenAnew: Bool) {
        if let found = microphones.first(where: { $0.uid == microphoneUID }) {
            microphoneName = found.name
        } else if chosenAnew || microphoneUID == nil {
            microphoneName = nil
        }
    }
}
