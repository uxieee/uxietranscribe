import Testing

@testable import Platform

/// What the focused element answers, made up. The real answers are checked in the app (`--self-test fields`).
@Suite struct FocusedFieldTests {
    private func isNone(_ role: String?, editable: Bool = false, inEditor: Bool = false) -> Bool {
        FocusedField.isCertainlyNoTextField(role: role, canEdit: editable, hasEditableAncestor: inEditor)
    }

    @Test(arguments: [
        "AXWebArea", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXScrollArea", "AXImage", "AXButton", "AXRow", "AXCell",
    ])
    func aPlaceNobodyTypesIntoCounts(role: String) {
        #expect(isNone(role))
        // A spreadsheet cell or a page that is being edited reports the same role.
        #expect(!isNone(role, editable: true))
        #expect(!isNone(role, inEditor: true))
    }

    /// Text fields, and the containers that apps with poor accessibility report while typing works.
    @Test(arguments: ["AXTextField", "AXTextArea", "AXComboBox", "AXGroup", "AXWindow", "AXApplication", "AXUnknown"])
    func everythingElseIsUnsure(role: String) {
        #expect(!isNone(role))
    }

    @Test func noRoleIsUnsure() {
        #expect(!isNone(nil))
    }
}
