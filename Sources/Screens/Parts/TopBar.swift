import AppKit
import Contracts
import Speech
import Storage
import SwiftUI

/// The bar at the top of the window: the pages in the middle, the model in use and Settings on the right.
struct TopBar: View {
    static let height: CGFloat = 64

    let place: Place
    let pages: Set<Page>
    let models: ModelsModel
    let settings: SettingsStore
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func items(_ pages: Set<Page>) -> [Page] { [.home, .meetings, .files].filter(pages.contains) }

    /// What the model's button says: its name, and while it can't be used, why.
    static func model(_ name: String, _ status: ModelStatus?) -> String {
        switch status {
        case .ready, nil: name
        case .preparing: "Preparing"
        case .downloading(let part): "Downloading, \(Int((part * 100).rounded()))%"
        case .absent: "Not downloaded yet"
        // Its own sentence: a download can fail, and so can loading.
        case .failed(let sentence): sentence
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            group { ForEach(Self.items(pages), id: \.self) { item($0) } }
            HStack {
                Spacer()
                group { right }
            }
            .padding(.trailing, 14)
            // In full screen macOS takes the three buttons away, and their bar goes with them.
            if !place.isFullScreen { ButtonsBar().frame(maxWidth: .infinity, alignment: .leading) }
        }
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: Self.height, alignment: .top)
        .font(.system(size: 14, weight: .medium))
        .animation(Motion.when(reduceMotion, Motion.page), value: place.page)
        .task { await models.watch() }
    }

    private func group(@ViewBuilder _ items: () -> some View) -> some View {
        HStack(spacing: 0, content: items)
            .padding(3)
            .background { BarShape() }
    }

    private func item(_ page: Page) -> some View {
        Button { place.page = page } label: {
            Text(page.title).padding(.horizontal, 17).frame(height: 33)
        }
        .buttonStyle(BarItemStyle(isOpen: place.page == page, marker: marker))
        .accessibilityAddTraits(place.page == page ? .isSelected : [])
    }

    @ViewBuilder private var right: some View {
        let name = ModelCatalog.all.first { $0.id == settings.value.model }?.name ?? ""
        let status = models.statuses[settings.value.model]
        if pages.contains(.models) {
            Button { place.page = .models } label: {
                HStack(spacing: 7) {
                    Image(systemName: "cpu")
                    // Two lines for a sentence, so the button never reaches the pages in the middle.
                    Text(Self.model(name, status)).lineLimit(2).multilineTextAlignment(.leading)
                        .frame(maxWidth: 190).fixedSize(horizontal: true, vertical: false)
                }
                .font(.system(size: Self.model(name, status).count > 24 ? 11 : 14, weight: .medium))
                .padding(.horizontal, 12).frame(height: 33)
            }
            .buttonStyle(BarItemStyle(isOpen: place.page == .models, marker: marker))
            .accessibilityLabel("Models. \(name), \(status == .ready ? "Ready on this Mac" : Self.model(name, status))")
            .help(status == .ready ? "Ready on this Mac" : Self.model(name, status))
        }
        if pages.contains(.settings) {
            Button { place.page = .settings } label: {
                SettingsMark().padding(.horizontal, 12).frame(height: 33)
            }
            .buttonStyle(BarItemStyle(isOpen: place.page == .settings, marker: marker))
            .accessibilityLabel("Settings")
        }
    }
}

/// What a bar on the sky lies on.
private struct BarShape: View {
    var body: some View { Capsule().fill(Color.bar).shadow(color: .black.opacity(0.14), radius: 6, y: 3) }
}

/// The bar macOS's three window buttons stand on. It goes where the bars start: 12 points from the top.
struct ButtonsBar: View {
    var body: some View {
        BarShape()
            .frame(width: NSWindow.buttonsBar.width, height: NSWindow.buttonsBar.height)
            .padding(.leading, NSWindow.buttonsBar.minX)
            // The title bar above it takes the clicks and the drags.
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// White under the open page; the white slides from one to the next.
struct BarItemStyle: ButtonStyle {
    let isOpen: Bool
    let marker: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                Chosen(isOn: isOpen, id: "open", marker: marker, shape: Capsule(), colour: .page)
            }
            // The open one is white already.
            .hoverFill(.tabHover, words: (isOpen ? .ink : .onSky, .ink), isOn: !isOpen)
            .contentShape(.capsule)
            .clickable()
    }
}
