import Contracts
import SwiftUI

/// Under a speaker's name: a field, the people already known, and whether it is for every line or this one.
struct NameField: View {
    @Bindable var model: SpeakersModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Name", text: $model.typed)
                .textFieldStyle(.roundedBorder)
                .takesKeyboard()
                .onSubmit { model.apply(onlyThisLine: false) }
                .onExitCommand { model.stopNaming() }
                .padding(.bottom, 4)
            if !model.people.isEmpty {
                // A long list scrolls; a short one takes only its own height.
                ViewThatFits(in: .vertical) {
                    known
                    ScrollView { Group { known }.thinScrollBars() }
                }
                .frame(maxHeight: 180)
                Color.line.frame(height: 1).padding(.vertical, 4)
            }
            choice("Change on every line") { model.apply(onlyThisLine: false) }
            choice("Change only this line") { model.apply(onlyThisLine: true) }
        }
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .padding(10)
        .frame(width: 250)
        .background(Color.page)
    }

    private var known: some View {
        VStack(spacing: 0) {
            ForEach(model.people) { person in
                Button { model.pick(person) } label: {
                    HStack {
                        Text(person.name).lineLimit(1)
                        Spacer()
                        if model.picked == person.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 30)
                    .hoverFill(
                        .menuHover, resting: model.picked == person.id ? .menuHover : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(.rect)
                }
                .buttonStyle(.bare)
                .accessibilityAddTraits(model.picked == person.id ? .isSelected : [])
            }
        }
    }

    private var isEmpty: Bool { model.typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func choice(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.medium).padding(.horizontal, 6).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .hoverFill(.menuHover, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(.rect)
                // As pale as our other buttons while switched off.
                .opacity(isEmpty ? 0.45 : 1)
        }
        .buttonStyle(.bare)
        .disabled(isEmpty)
    }
}

/// A speaker's name in a transcript, as a button with the field under it.
struct SpeakerNameButton: View {
    let name: String
    let colour: Color
    let known: SpeakerName?
    let line: SpeakersModel.Naming
    let speakers: SpeakersModel
    /// Its line is the one being played, which is tinted.
    var isMarked = false

    var body: some View {
        Button { speakers.startNaming(line, as: known) } label: {
            // The whole column answers; the fill hugs the name.
            Pointed { isPointed in
                Text(name).fontWeight(.semibold).foregroundStyle(colour)
                    .underline(known?.isGuess == true, pattern: .dash)
                    .lineLimit(1)
                    .background {
                        RoundedRectangle(cornerRadius: 7).fill(isPointed ? Color.softFill(onMarked: isMarked) : .clear)
                            .padding(.horizontal, -6).padding(.vertical, -3)
                    }
                    .frame(width: 78, alignment: .leading)
                    .contentShape(.rect)
            }
        }
        .buttonStyle(.bare)
        .help(known.map { $0.isGuess ? "Is this \($0.name)?" : "Change the name" } ?? "Name this speaker")
        .accessibilityHint("Names this speaker")
        .popover(
            isPresented: Binding { speakers.naming == line } set: { if !$0 { speakers.stopNaming() } }, arrowEdge: .bottom
        ) {
            // Light, like the window it opens over.
            NameField(model: speakers).environment(\.colorScheme, .light).presentationBackground(Color.page)
        }
    }
}

/// One click says a guess was right, for every line of that speaker.
struct ConfirmGuess: View {
    let guess: SpeakerName
    let line: SpeakersModel.Naming
    let speakers: SpeakersModel

    var body: some View {
        Button { speakers.confirm(guess, speaker: line.speaker, in: line.recording) } label: {
            Label("Yes, this is \(guess.name)", systemImage: "checkmark")
        }
        .buttonStyle(.app)
    }
}
