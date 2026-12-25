import AppKit
import FluidAudio
import Platform
import Screens

// Must stay first: FluidAudio's debug logs can contain what was said.
AppLogger.minimumLevel = .warning; AppLogger.mirrorsToConsole = false

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.mainMenu = EditMenu.mainMenu()

// Each of these checks one thing and quits. They save no sound. Without one, the app itself starts.
let arguments = CommandLine.arguments
let delegate = AppDelegate()
var galleryIcon: NSStatusItem?
var isMeetingCheck = false
// It saves sound, and anything may start an app with arguments, so only a build made for the check has it.
#if MEETING_CHECK
isMeetingCheck = arguments.contains("--meeting-check")
if isMeetingCheck { Task { await MeetingCheck.run() } }
#endif

if isMeetingCheck {
} else if arguments.contains("--gallery") {
    Gallery.show()
    galleryIcon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    galleryIcon?.button?.image = NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: "Gallery")
    galleryIcon?.menu = NSMenu()
    galleryIcon?.menu?.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
} else if let kind = arguments.lazy.compactMap(PermissionCheck.Kind.init(rawValue:)).first {
    Task { await PermissionCheck().run(kind) }
} else if arguments.contains("--measure-mic") {
    Task { await MicrophoneMeasure.run() }
} else if arguments.contains("--live-levels") {
    Task { await LiveLevels.run() }
} else if arguments.contains("--stop-time") {
    Task { await StopTime.run() }
} else if arguments.contains("--self-test") {
    Task { await SelfTest.run() }
} else if let name = LaunchArgument.value(after: "--read-clipboard") {
    ClipboardReader.run(name)
} else if arguments.contains("--import-totals") {
    Task { ImportTotals.run() }
} else {
    app.delegate = delegate
}

app.run()
