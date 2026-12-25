import Contracts
import Foundation

/// Looks whether GitHub has a newer version. It only says so: nothing is downloaded or installed.
@MainActor public final class UpdateController {
    private static let day = Duration.seconds(86_400)
    private static let hour = Duration.seconds(3_600)

    private let model: AppModel
    private let current: String
    private let newest: @MainActor () async throws -> Data
    private let isOn: () -> Bool
    private let isRecording: () -> Bool
    private let now: () -> ContinuousClock.Instant
    /// Not asked before this.
    private var due: ContinuousClock.Instant
    private var found: String?

    public init(
        model: AppModel, current: String, newest: @escaping @MainActor () async throws -> Data,
        isOn: @escaping () -> Bool, isRecording: @escaping () -> Bool, open: @escaping @MainActor () -> Void,
        after delay: Duration = .seconds(20), now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.model = model
        self.current = current
        self.newest = newest
        self.isOn = isOn
        self.isRecording = isRecording
        self.now = now
        // Not at once: after a login, the network may not be there yet.
        due = now() + delay
        model.openNewVersion = open
    }

    /// Call it every minute, and when the switch changes: it asks only when it is time, a day after an answer and
    /// an hour after a try that got none.
    public func tick() async {
        guard isOn() else {
            model.newVersion = nil
            return
        }
        model.newVersion = found
        let asked = now()
        guard !isRecording(), asked >= due else { return }
        // Before asking, so that nobody else asks meanwhile.
        due = asked + Self.day
        // No internet, no release yet, an answer that can't be read: nothing is shown, and what was found stays.
        guard let data = try? await newest() else {
            due = asked + Self.hour
            return
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { return }
        let version = String(release.tag_name.drop { $0 == "v" })
        found = Self.isNewer(version, than: current) ? version : nil
        if isOn() { model.newVersion = found }
    }

    /// By number, part by part: 1.10 is above 1.9, and 1.0.0 is 1.0. Anything that isn't a version is never newer.
    public nonisolated static func isNewer(_ version: String, than other: String) -> Bool {
        func parts(_ text: String) -> [Int]? {
            let pieces = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            return pieces.contains(nil) ? nil : pieces.compactMap { $0 }
        }
        guard var new = parts(version), var old = parts(other) else { return false }
        let count = max(new.count, old.count)
        new += Array(repeating: 0, count: count - new.count)
        old += Array(repeating: 0, count: count - old.count)
        return old.lexicographicallyPrecedes(new)
    }

    private struct Release: Decodable { let tag_name: String }
}
