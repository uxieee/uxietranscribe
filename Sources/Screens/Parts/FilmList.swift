import Contracts
import SwiftUI

/// What can be filmed: the screens, the open windows by app, and stopping. A window's title is the user's own words:
/// it is drawn here and said to VoiceOver, and goes nowhere else.
struct FilmList: View {
    let filmable: Filmable
    /// "Stop filming" is offered only while a meeting records.
    let canStop: Bool
    let choose: (FilmChoice) -> Void

    /// The screens and windows; with more than fit in this, they scroll.
    static let tallest: CGFloat = 360
    private static let rowHeight: CGFloat = 32
    private static let headingHeight: CGFloat = 26
    private static let dividerHeight: CGFloat = 11

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if height > Self.tallest {
                ScrollView { choices }.thinScrollBars().frame(height: Self.tallest)
            } else {
                choices
            }
            if canStop {
                divider
                row("Stop filming", said: "Stop filming", icon: "video.slash", choice: .stop)
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(Color.ink)
    }

    private var hasBoth: Bool { !filmable.screens.isEmpty && !filmable.apps.isEmpty }

    /// How tall the screens and windows are: every row has its own height.
    private var height: CGFloat {
        let rows = filmable.screens.count + filmable.apps.reduce(0) { $0 + $1.windows.count }
        return CGFloat(rows) * Self.rowHeight + CGFloat(filmable.apps.count) * Self.headingHeight
            + (hasBoth ? Self.dividerHeight : 0)
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(filmable.screens) { screen in
                row(
                    screen.name, said: screen.name, icon: screen.isBuiltIn ? "laptopcomputer" : "display",
                    choice: .screen(screen.id))
            }
            if hasBoth { divider }
            ForEach(filmable.apps) { app in
                Text(app.name)
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color.sub).lineLimit(1)
                    .padding(EdgeInsets(top: 4, leading: 12, bottom: 0, trailing: 12))
                    .frame(height: Self.headingHeight, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                ForEach(app.windows) { window in
                    let title = window.title.isEmpty ? "Untitled window" : window.title
                    row(title, said: "\(title), \(app.name)", choice: .window(window.id))
                }
            }
        }
    }

    private var divider: some View {
        Color.line.frame(height: 1).padding(.horizontal, 10).frame(height: Self.dividerHeight)
    }

    private func row(_ title: String, said: String, icon: String? = nil, choice: FilmChoice) -> some View {
        let isChosen = filmable.chosen == choice
        return Button { choose(choice) } label: {
            HStack(spacing: 9) {
                if let icon { Image(systemName: icon).frame(width: 18).accessibilityHidden(true) }
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if isChosen {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
                }
            }
            // A window stands under its app's name, past where a screen's icon would be.
            .padding(.leading, icon == nil ? 24 : 12)
            .padding(.trailing, 12)
            .frame(height: Self.rowHeight)
            .contentShape(.rect)
            .hoverFill(.menuHover, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.bare)
        .accessibilityLabel(said)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
