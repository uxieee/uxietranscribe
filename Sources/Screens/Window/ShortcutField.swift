import AppKit
import Contracts
import Observation
import SwiftUI

/// Decides which key presses can be the shortcut. `flags` are `CGEventFlags` or `NSEvent` modifier bits: the same numbers.
struct ShortcutCapture {
    enum Result: Equatable { case accepted(Shortcut), refused(ShortcutRefusal), cancelled }

    /// A modifier that went down on its own. It counts once it is let go.
    private var alone: UInt16?

    mutating func flagsChanged(_ key: UInt16, flags: UInt64) -> Result? {
        guard let own = ShortcutKeys.modifiers[key]?.flag else { return nil }
        if flags & own == 0 {
            defer { alone = nil }
            return alone == key ? .accepted(.modifier(keyCode: key)) : nil
        }
        let others = flags & ShortcutKeys.allModifiers & ~own
        alone = others == 0 && alone == nil ? key : nil
        return nil
    }

    mutating func keyDown(_ key: UInt16, flags: UInt64) -> Result {
        alone = nil
        let modifiers = flags & ShortcutKeys.combinable
        if key == ShortcutKeys.escape { return modifiers == 0 ? .cancelled : .refused(.escIsTaken) }
        if key == ShortcutKeys.v, modifiers == ShortcutKeys.command { return .refused(.pasteIsTaken) }
        if modifiers & ~ShortcutKeys.shift != 0 { return .accepted(.combo(keyCode: key, modifiers: modifiers)) }
        if modifiers == 0, ShortcutKeys.functionKeys.contains(key) { return .accepted(.key(keyCode: key)) }
        return .refused(.needsModifier(ShortcutName.name(key)))
    }
}

/// Why a key can't be the shortcut.
enum ShortcutRefusal: Equatable {
    case needsModifier(String), pasteIsTaken, escIsTaken

    /// A word, or a key drawn as a key, with the comma that follows it.
    enum Part: Equatable {
        case word(String)
        case key(String, then: String = "")
    }

    var parts: [Part] {
        switch self {
        case .needsModifier(let key):
            [.word("Hold"), .key("control", then: ","), .key("option"), .word("or"), .key("command"), .word("with"), .key(key)]
        case .pasteIsTaken: [.key("command"), .key("V")] + Self.words("is used for pasting.")
        case .escIsTaken: [.key("esc")] + Self.words("is used for stopping.")
        }
    }

    /// As VoiceOver says it.
    var sentence: String {
        let said = parts.map {
            switch $0 {
            case .word(let word): word
            case .key(let key, let then): key + then
            }
        }.joined(separator: " ")
        let whole = said.hasSuffix(".") ? said : said + "."
        return whole.prefix(1).uppercased() + whole.dropFirst()
    }

    /// Each word by itself, so a long answer can break anywhere.
    private static func words(_ text: String) -> [Part] { text.split(separator: " ").map { .word(String($0)) } }
}

/// An answer in ink, its keys drawn as small key caps. It takes as many lines as its room asks for.
struct ShortcutAnswer: View {
    let refusal: ShortcutRefusal

    var body: some View {
        Lines(spacing: 4, between: 4) {
            ForEach(Array(refusal.parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .word(let word): Text(word).frame(height: 21)
                case .key(let key, let then):
                    HStack(spacing: 0) {
                        cap(key)
                        Text(then)
                    }
                }
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Color.ink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(refusal.sentence)
    }

    private func cap(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 6)
            .frame(minWidth: 21, minHeight: 21)
            .background {
                RoundedRectangle(cornerRadius: 6).fill(Color.page).shadow(color: .black.opacity(0.1), radius: 1, y: 1)
            }
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.line) }
    }

    /// Words one after another, broken into lines, each line ending at the right.
    private struct Lines: Layout {
        let spacing: CGFloat
        let between: CGFloat

        private func lines(_ subviews: Subviews, in width: CGFloat) -> [(items: [(Int, CGSize)], size: CGSize)] {
            var lines: [(items: [(Int, CGSize)], size: CGSize)] = []
            for (index, view) in subviews.enumerated() {
                let size = view.sizeThatFits(.unspecified)
                if let last = lines.indices.last, lines[last].size.width + spacing + size.width <= width {
                    lines[last].items.append((index, size))
                    lines[last].size.width += spacing + size.width
                    lines[last].size.height = max(lines[last].size.height, size.height)
                } else {
                    lines.append(([(index, size)], size))
                }
            }
            return lines
        }

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let lines = lines(subviews, in: proposal.width ?? .infinity)
            return CGSize(
                width: lines.map(\.size.width).max() ?? 0,
                height: lines.map(\.size.height).reduce(0, +) + between * CGFloat(max(0, lines.count - 1)))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            var y = bounds.minY
            for line in lines(subviews, in: bounds.width) {
                var x = bounds.maxX - line.size.width
                for (index, size) in line.items {
                    subviews[index].place(
                        at: CGPoint(x: x, y: y + (line.size.height - size.height) / 2), proposal: .unspecified)
                    x += size.width + spacing
                }
                y += line.size.height + between
            }
        }
    }
}

enum ShortcutKeys {
    static let shift: UInt64 = 0x20000
    static let control: UInt64 = 0x40000
    static let option: UInt64 = 0x80000
    static let command: UInt64 = 0x100000
    static let fn: UInt64 = 0x800000
    static let combinable = shift | control | option | command
    static let allModifiers = combinable | fn

    static let escape: UInt16 = 53
    static let v: UInt16 = 9
    /// F1 to F20, in order.
    static let functionKeys: [UInt16] = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]
    static let modifiers: [UInt16: (name: String, flag: UInt64)] = [
        63: ("fn", fn), 58: ("left Option", option), 61: ("right Option", option),
        59: ("left Control", control), 62: ("right Control", control), 55: ("left Command", command),
        54: ("right Command", command), 56: ("left Shift", shift), 60: ("right Shift", shift),
    ]
    static let named: [UInt16: String] = [
        49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 117: "Forward Delete", 76: "Enter", 115: "Home",
        119: "End", 116: "Page Up", 121: "Page Down", 123: "Left", 124: "Right", 125: "Down", 126: "Up",
    ]
}

enum ShortcutName {
    static func text(_ shortcut: Shortcut) -> String {
        switch shortcut {
        case .modifier(let key): ShortcutKeys.modifiers[key]?.name ?? "Key \(key)"
        case .key(let key): name(key)
        case .combo(let key, let modifiers):
            ([
                (ShortcutKeys.control, "Control"), (ShortcutKeys.option, "Option"), (ShortcutKeys.shift, "Shift"),
                (ShortcutKeys.command, "Command"),
            ].filter { modifiers & $0.0 != 0 }.map(\.1) + [name(key)]).joined(separator: "+")
        }
    }

    static func name(_ key: UInt16) -> String {
        if let index = ShortcutKeys.functionKeys.firstIndex(of: key) { return "F\(index + 1)" }
        if let name = ShortcutKeys.named[key] { return name }
        // What the key types on the current keyboard layout.
        let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)
        let typed = event.flatMap(NSEvent.init(cgEvent:))?.charactersIgnoringModifiers?.uppercased() ?? ""
        return typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Key \(key)" : typed
    }
}

/// Listens for the new shortcut while Settings asks for one. Only sees keys pressed in this app's own window.
@MainActor @Observable final class ShortcutRecorder {
    private(set) var isCapturing = false
    private(set) var message: ShortcutRefusal?
    @ObservationIgnored private var capture = ShortcutCapture()
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var onDone: (Shortcut) -> Void = { _ in }
    @ObservationIgnored private let onCapturing: (Bool) -> Void

    init(onCapturing: @escaping (Bool) -> Void) { self.onCapturing = onCapturing }

    func start(_ onDone: @escaping (Shortcut) -> Void) {
        stop()
        self.onDone = onDone
        capture = ShortcutCapture()
        isCapturing = true
        onCapturing(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            let isKey = event.type == .keyDown
            let (key, flags) = (event.keyCode, UInt64(event.modifierFlags.rawValue))
            MainActor.assumeIsolated { self?.handle(key, flags, isKey: isKey) }
            return nil
        }
    }

    func stop() {
        message = nil
        guard isCapturing else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isCapturing = false
        onCapturing(false)
    }

    func handle(_ key: UInt16, _ flags: UInt64, isKey: Bool) {
        switch isKey ? capture.keyDown(key, flags: flags) : capture.flagsChanged(key, flags: flags) {
        case nil: break
        case .cancelled: stop()
        case .refused(let reason): message = reason
        case .accepted(let shortcut):
            stop()
            onDone(shortcut)
        }
    }
}

struct ShortcutField: View {
    @Binding var shortcut: Shortcut
    let recorder: ShortcutRecorder

    var body: some View {
        HStack(spacing: 14) {
            // Beside the field, where the eyes are.
            if let refusal = recorder.message {
                ShortcutAnswer(refusal: refusal).frame(maxWidth: 320, alignment: .trailing)
            }
            field
        }
        // The answer gets its room before the setting's name does, which is short.
        .layoutPriority(recorder.message == nil ? 0 : 1)
        .onDisappear { recorder.stop() }
        // Clicking away or closing the window gives up, so the real shortcut works again.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in recorder.stop() }
    }

    private var field: some View {
        HStack(spacing: 10) {
            Text(recorder.isCapturing ? "Press a key" : ShortcutName.text(shortcut))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(recorder.isCapturing ? Color.sub : .ink)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.page, in: .rect(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(recorder.isCapturing ? Color.ring : .line, lineWidth: recorder.isCapturing ? 2.5 : 1)
                }
            Button(recorder.isCapturing ? "Cancel" : "Change") {
                if recorder.isCapturing { recorder.stop() } else { recorder.start { shortcut = $0 } }
            }
            .buttonStyle(.app)
        }
        .fixedSize()
    }
}
