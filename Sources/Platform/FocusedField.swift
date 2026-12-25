import AppKit
import ApplicationServices

/// What the app needs to know about the place it is about to paste into.
public struct FocusedField: Equatable, Sendable {
    /// A password field, or secure input is on: nothing is put in front of the text, and one left on the clipboard is
    /// concealed. It is pasted into like any other place.
    public let isSecure: Bool
    public let characterBefore: Character?
    /// Its role is known and nothing in it can be edited. When unsure, false.
    public let isCertainlyNoTextField: Bool

    public init(isSecure: Bool, characterBefore: Character?, isCertainlyNoTextField: Bool = false) {
        self.isSecure = isSecure
        self.characterBefore = characterBefore
        self.isCertainlyNoTextField = isCertainlyNoTextField
    }

    /// Roles that are never typed into. Containers that apps with poor accessibility report while typing works, such
    /// as a group or a window, are left out: those are unsure.
    private static let notTyped: Set<String> = [
        "AXWebArea", "AXList", "AXOutline", "AXTable", "AXBrowser", "AXScrollArea", "AXImage", "AXButton", "AXRow", "AXCell",
    ]

    /// Asks the app in front, for at most 50 ms in total.
    @MainActor public static func current() -> FocusedField {
        let secureInput = Permissions.secureInputActive()
        let deadline = ContinuousClock.now + .milliseconds(50)
        guard let field: AXUIElement = read(kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide(), by: deadline)
        else { return FocusedField(isSecure: secureInput, characterBefore: nil) }

        let subrole: String? = read(kAXSubroleAttribute, of: field, by: deadline)
        let isSecure = secureInput || subrole == kAXSecureTextFieldSubrole
        let role: String? = read(kAXRoleAttribute, of: field, by: deadline)
        // Only a role that is never typed into is worth the further questions.
        var isNone = false
        if let role, notTyped.contains(role) {
            let ancestor: AXUIElement? = read("AXEditableAncestor", of: field, by: deadline)
            isNone = isCertainlyNoTextField(
                role: role, canEdit: canEdit(field, by: deadline), hasEditableAncestor: ancestor != nil)
        }
        // What stands before the cursor isn't asked for where it is secret.
        return FocusedField(
            isSecure: isSecure, characterBefore: isSecure ? nil : characterBefore(in: field, by: deadline),
            isCertainlyNoTextField: isNone)
    }

    /// Its role is known and nothing in it can be edited.
    static func isCertainlyNoTextField(role: String?, canEdit: Bool, hasEditableAncestor: Bool) -> Bool {
        role.map(notTyped.contains) == true && !canEdit && !hasEditableAncestor
    }

    /// Anything that can't be asked counts as editable.
    private static func canEdit(_ field: AXUIElement, by deadline: ContinuousClock.Instant) -> Bool {
        for attribute in [kAXValueAttribute, kAXSelectedTextAttribute] {
            guard limit(field, to: deadline) else { return true }
            var isSettable = DarwinBoolean(false)
            let answer = AXUIElementIsAttributeSettable(field, attribute as CFString, &isSettable)
            if answer == .attributeUnsupported || answer == .noValue { continue }
            if answer != .success || isSettable.boolValue { return true }
        }
        return false
    }

    private static func characterBefore(in field: AXUIElement, by deadline: ContinuousClock.Instant) -> Character? {
        guard let selection: AXValue = read(kAXSelectedTextRangeAttribute, of: field, by: deadline) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selection, .cfRange, &range), range.location > 0 else { return nil }
        var before = CFRange(location: range.location - 1, length: 1)
        guard let parameter = AXValueCreate(.cfRange, &before), limit(field, to: deadline) else { return nil }
        var value: CFTypeRef?
        guard
            AXUIElementCopyParameterizedAttributeValue(
                field, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value) == .success
        else { return nil }
        return (value as? String)?.last
    }

    private static func read<T>(_ attribute: String, of element: AXUIElement, by deadline: ContinuousClock.Instant) -> T? {
        guard limit(element, to: deadline) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value else { return nil }
        // `as?` always succeeds for these CoreFoundation types, so check the type itself.
        if T.self == AXUIElement.self, CFGetTypeID(value) != AXUIElementGetTypeID() { return nil }
        if T.self == AXValue.self, CFGetTypeID(value) != AXValueGetTypeID() { return nil }
        return value as? T
    }

    /// Gives the next question only the time that is left.
    private static func limit(_ element: AXUIElement, to deadline: ContinuousClock.Instant) -> Bool {
        let left = ContinuousClock.now.duration(to: deadline) / .seconds(1)
        guard left > 0 else { return false }
        return AXUIElementSetMessagingTimeout(element, Float(left)) == .success
    }
}
