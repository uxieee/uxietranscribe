import AppKit
import Testing

@testable import Screens

/// macOS' windows for opening and saving files follow the Mac's own look, though the app keeps its windows light.
/// No window is shown here: a panel is made and asked what it would look like.
@MainActor @Suite struct SystemLookTests {
    @Test(arguments: [("Dark" as String?, NSAppearance.Name.darkAqua), (nil, .aqua), ("Light", .aqua)])
    func aFileWindowTakesTheMacsLook(style: String?, look: NSAppearance.Name) {
        let panel = NSSavePanel()
        let watched = NotificationCenter()
        let token = SystemLook.follow(panel, style: { style }, center: watched)
        defer { watched.removeObserver(token) }
        #expect(panel.appearance?.name == look)
    }

    @Test func itChangesWithTheMacWhileItIsUp() async {
        var style: String?
        let panel = NSOpenPanel()
        let watched = NotificationCenter()
        let token = SystemLook.follow(panel, style: { style }, center: watched)
        defer { watched.removeObserver(token) }
        #expect(panel.appearance?.name == .aqua)
        style = "Dark"
        watched.post(name: SystemLook.changed, object: nil)
        await eventually { panel.appearance?.name == .darkAqua }
        #expect(panel.appearance?.name == .darkAqua)
    }

    /// The look the panel really ends up with, while the light one is forced on the app as the app itself does.
    @Test func thePanelReallyIsDarkOnADarkMac() async {
        let forced = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        defer { NSApplication.shared.appearance = forced }
        var style: String? = "Dark"
        let panel = NSOpenPanel()
        let looks = { panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) }
        #expect(looks() == .aqua, "left alone it takes the app's")
        let watched = NotificationCenter()
        let token = SystemLook.follow(panel, style: { style }, center: watched)
        defer { watched.removeObserver(token) }
        #expect(looks() == .darkAqua)
        // The Mac goes light while the window is up, and dark again.
        for (next, look) in [(nil as String?, NSAppearance.Name.aqua), ("Dark", .darkAqua)] {
            style = next
            watched.post(name: SystemLook.changed, object: nil)
            await eventually { looks() == look }
            #expect(looks() == look)
        }
    }

    /// The other look than the Mac's is forced on the app, so that asking the app is noticed on a dark Mac and a light
    /// one alike.
    @Test func theStyleIsTheMacsWhateverTheAppIsGiven() {
        let mac = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleInterfaceStyle"]
            as? String
        let forced = NSApplication.shared.appearance
        NSApplication.shared.appearance = NSAppearance(named: mac == "Dark" ? .aqua : .darkAqua)
        defer { NSApplication.shared.appearance = forced }
        #expect(SystemLook.style == mac)
    }

    @Test func theNoticeWaitedForIsMacOSs() {
        #expect(SystemLook.changed.rawValue == "AppleInterfaceThemeChangedNotification")
    }

    @Test func thePanelThatIsShownIsTheOneDressed() throws {
        let panel = NSSavePanel()
        var shown: (look: NSAppearance.Name?, isThatOne: Bool)?
        var chosen = 0
        var finish: ((NSApplication.ModalResponse) -> Void)?
        SystemLook.present(panel, show: { up, done in
            shown = (up.appearance?.name, up === panel)
            finish = done
        }) { chosen += 1 }
        let seen = try #require(shown)
        #expect(seen.isThatOne)
        #expect(seen.look == .aqua || seen.look == .darkAqua, "it has a look of its own as it comes up")
        let done = try #require(finish)
        done(.OK)
        #expect(chosen == 1)
    }

    /// Every window of macOS' for files that the screens make is shown through it.
    @Test func everyFileWindowIsDressed() throws {
        for (file, made) in [("Sources/Screens/Window/FilesPage.swift", 2), ("Sources/Screens/Window/MeetingsPage.swift", 1)] {
            let source = try NoticeTests.source(file)
            let count = { (words: String) in source.components(separatedBy: words).count - 1 }
            #expect(count("NSOpenPanel()") + count("NSSavePanel()") == made, "a new one needs the look, and a line here")
            #expect(count("SystemLook.present(") >= 1, "\(file)")
            #expect(count("beginSheetModal") + count("panel.begin(") == 0, "shown past the helper in \(file)")
            let calls = source.split(separator: "\n").filter { $0.contains("SystemLook.present(") }
            #expect(!calls.contains { $0.contains("show:") }, "only a test says how it is shown: \(file)")
        }
    }
}
