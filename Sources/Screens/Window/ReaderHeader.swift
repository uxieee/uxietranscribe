import SwiftUI

/// The top of the card: a title, one line about it, and what can be done with it, in words.
struct ReaderHeader<Tools: View>: View {
    let title: String
    let detail: String
    /// The name being typed in the title's place, or nil while it is only shown.
    var typed: Binding<String>?
    var keep: @MainActor () -> Void = {}
    var giveUp: @MainActor () -> Void = {}
    @ViewBuilder let tools: () -> Tools

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                // The field lies over the title, which keeps its place: nothing under it moves as renaming starts.
                Text(title).font(.system(size: 25, weight: .semibold)).tracking(-0.5).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(typed == nil ? 1 : 0)
                    .accessibilityHidden(typed != nil)
                    .overlay(alignment: .leading) {
                        if let typed { TitleField(name: typed, keep: keep, giveUp: giveUp) }
                    }
                Text(detail).monospacedDigit().foregroundStyle(Color.sub)
            }
            // Room for a title before the tools get their words.
            .frame(minWidth: typed == nil ? 230 : nil, maxWidth: .infinity, alignment: .leading)
            // No room for them beside the field, and nothing to do with the name half typed.
            if typed == nil {
                // As the card narrows, the lesser tools become icons, then all but the one that keeps its word.
                ViewThatFits(in: .horizontal) {
                    row
                    row.environment(\.toolsAreIcons, true)
                    row.environment(\.toolsAreIcons, true).environment(\.toolsKeepOneWord, true)
                }
                // They get the room first; the title keeps its own least width.
                .layoutPriority(1)
            }
        }
        .padding(EdgeInsets(top: 26, leading: 34, bottom: 0, trailing: 24))
    }

    private var row: some View { HStack(spacing: 2) { tools() }.fixedSize() }
}

extension EnvironmentValues {
    /// The card is too narrow for every tool's words.
    @Entry var toolsAreIcons = false
    /// Narrower still: only a tool that keeps its word to the end has one.
    @Entry var toolsKeepOneWord = false
}

/// Return and the tick keep the name, Esc and the cross don't.
private struct TitleField: View {
    @Binding var name: String
    let keep, giveUp: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 25, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .background(Color.page, in: .rect(cornerRadius: 11))
                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.ring, lineWidth: 2) }
                // As in the mockup, with its words where the title's were.
                .frame(maxWidth: 330)
                .padding(.leading, -12)
                .takesKeyboard()
                .onSubmit { keep() }
                .onExitCommand { giveUp() }
            RoundIconButton(icon: "checkmark", name: "Keep", fill: .voice, ink: .onVoice, action: keep)
            RoundIconButton(icon: "xmark", name: "Cancel", fill: .softFill, ink: .ink, action: giveUp)
        }
    }
}

/// A round button that is only an icon.
struct RoundIconButton: View {
    let icon: String
    let name: String
    let fill: Color
    let ink: Color
    var size: CGFloat = 34
    var iconSize: CGFloat = 14
    let action: @MainActor () -> Void

    var body: some View {
        Button { action() } label: {
            Image(systemName: icon).font(.system(size: iconSize, weight: .medium)).foregroundStyle(ink)
                .frame(width: size, height: size)
                .hoverFill(fill == .voice ? .voiceActive : .softActive, resting: fill, in: Circle())
                .contentShape(.circle)
        }
        .buttonStyle(.bare)
        .accessibilityLabel(name)
    }
}

/// An icon and a word. The icon gets the same room whatever its shape, so the words beside each other stand level.
struct ToolLabel: View {
    let words: String
    let icon: String
    /// The icon takes its own width, so a fill round the two has the same room on both sides.
    var hugs = false
    /// Gives up its word first. Copy and Save keep theirs.
    var isLesser = false
    /// Gives up its word last of all: an icon nobody knows yet needs it.
    var keepsItsWord = false
    @Environment(\.toolsAreIcons) private var isNarrow
    @Environment(\.toolsKeepOneWord) private var isNarrower

    var body: some View {
        if (isLesser && isNarrow) || (!keepsItsWord && isNarrower) {
            Image(systemName: icon).frame(width: 16, height: 16).accessibilityLabel(words)
        } else {
            HStack(spacing: 7) {
                Image(systemName: icon).frame(width: hugs ? nil : 16, height: 16).accessibilityHidden(true)
                Text(words)
            }
        }
    }
}

/// With the times or without: on the page, and in what Copy and Save write.
struct TimesSwitch: View {
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: { ToolLabel(words: "Times", icon: "clock", isLesser: true) }
            .buttonStyle(AppButtonStyle(kind: isOn ? .on : .quiet))
            .help(isOn ? "Hide the times" : "Show the times")
            .accessibilityLabel("Times")
            .accessibilityValue(isOn ? "On" : "Off")
            .accessibilityAddTraits(.isToggle)
    }
}

/// How far something has got, in ink.
struct ProgressBar: View {
    let part: Double

    var body: some View {
        Capsule().fill(Color.line)
            .frame(height: 6)
            .overlay(alignment: .leading) {
                GeometryReader { space in Capsule().fill(Color.voice).frame(width: space.size.width * min(1, max(0, part))) }
            }
            .accessibilityElement()
            .accessibilityLabel("\(Int((part * 100).rounded()))% done")
    }
}
