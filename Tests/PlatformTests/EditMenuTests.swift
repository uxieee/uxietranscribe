import AppKit
import Testing

@testable import Platform

@MainActor @Suite struct EditMenuTests {
    /// Notes which command reached it, without touching the clipboard.
    private final class Field: NSTextView {
        var received: [String] = []
        override func cut(_ sender: Any?) { received.append("cut") }
        override func copy(_ sender: Any?) { received.append("copy") }
        override func paste(_ sender: Any?) { received.append("paste") }
        override func selectAll(_ sender: Any?) { received.append("selectAll") }
        override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool { true }
    }

    @Test func onlyTheEditMenuWithItsFourItems() {
        let menu = EditMenu.mainMenu()
        #expect(menu.items.map { $0.submenu?.title } == ["Edit"])
        #expect(menu.items.first?.submenu?.items.map(\.title) == ["Cut", "Copy", "Paste", "Select All"])
    }

    @Test(arguments: [("x", "cut"), ("c", "copy"), ("v", "paste"), ("a", "selectAll")])
    func theKeyReachesTheFieldInUse(key: String, command: String) throws {
        let item = try #require(EditMenu.mainMenu().items.first?.submenu?.items.first { $0.keyEquivalent == key })
        #expect(item.keyEquivalentModifierMask == .command)
        // No target means macOS sends it to whichever field is in use.
        #expect(item.target == nil)
        let field = Field()
        #expect(field.tryToPerform(try #require(item.action), with: nil))
        #expect(field.received == [command])
    }
}
