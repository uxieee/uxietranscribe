import Contracts
import Observation
import Speech
import Storage
import SwiftUI

/// What a model's row says and offers.
enum ModelRow {
    enum Action: Hashable { case download, cancel, retry, use, delete }

    /// A failure's first sentence. What to do is on the button beside it.
    static func failure(_ sentence: String) -> String {
        sentence.components(separatedBy: ". ").first?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? sentence
    }

    /// The model in use never has Delete.
    static func actions(_ status: ModelStatus, inUse: Bool) -> [Action] {
        switch status {
        case .absent: [.download]
        case .downloading, .preparing: [.cancel]
        case .failed: [.retry]
        case .ready: inUse ? [] : [.use, .delete]
        }
    }

    static func statusText(_ status: ModelStatus, inUse: Bool) -> String? {
        switch status {
        case .downloading: "Downloading"
        case .preparing: "Getting ready"
        case .ready: inUse ? "In use" : nil
        case .absent, .failed: nil
        }
    }

    /// The published share of wrong words, where there is one that compares with the others'.
    static func errors(_ info: ModelInfo) -> String {
        info.cleanErrorPercent.map { "\($0.formatted(.number.precision(.fractionLength(2))))%" } ?? "Not given"
    }

    /// The line under a model's name.
    static func detail(_ info: ModelInfo, speed: Double?) -> String {
        let errors = info.cleanErrorPercent == nil ? "" : " \(Self.errors(info)) errors,"
        let pace = speed == nil ? "Speed not tried yet" : "\(speedText(speed)) real time"
        return "\(info.note)\(errors) \(info.downloadMB) MB. \(pace)."
    }

    /// Times real time.
    static func speedText(_ speed: Double?) -> String {
        guard let speed else { return "Not tried yet" }
        return speed < 10
            ? "\(speed.formatted(.number.precision(.fractionLength(1))))x" : "\(Int(speed.rounded()).formatted())x"
    }
}

@MainActor @Observable final class ModelsModel {
    var statuses: [ModelID: ModelStatus] = [:]
    var speeds: [ModelID: Double] = [:]
    var message: String?
    @ObservationIgnored private let store: ModelStore?
    @ObservationIgnored private let settings: SettingsStore

    /// `store` is nil only in the gallery.
    init(store: ModelStore?, settings: SettingsStore) {
        self.store = store
        self.settings = settings
    }

    /// Follows every model until the page closes.
    func watch() async {
        guard let store else { return }
        message = nil
        for id in ModelID.allCases { speeds[id] = await store.speed(id) }
        for await (id, status) in await store.updates() { statuses[id] = status }
    }

    func perform(_ action: ModelRow.Action, on id: ModelID) {
        message = nil
        switch action {
        case .use:
            settings.value.model = id
        case .download, .retry:
            // It carries on when the page closes. Failures arrive as a status.
            Task { [store] in try? await store?.download(id) }
        case .cancel:
            Task { [store] in await store?.cancel(id) }
        case .delete:
            Task { [weak self, store, settings] in
                do {
                    try await store?.delete(id, inUse: settings.value.model)
                } catch {
                    self?.message =
                        (error as? ModelStoreError)?.errorDescription ?? "That couldn't be deleted. Please try again."
                }
            }
        }
    }
}

struct ModelsPage: View {
    let models: ModelsModel
    let settings: SettingsStore
    var pages = Page.built

    /// The arrow into a tray, as on "Save".
    static let downloadSymbol = "square.and.arrow.down"

    /// What the model in use does, naming only what is built.
    static func subtitle(_ pages: Set<Page>) -> String {
        let jobs = ["dictation"] + (pages.contains(.files) ? ["files"] : []) + (pages.contains(.meetings) ? ["meetings"] : [])
        guard jobs.count > 1 else { return "Suggested for this Mac. They run on this Mac only." }
        return "They run on this Mac only. The one in use does \(jobs.dropLast().joined(separator: ", ")) and \(jobs[jobs.count - 1])."
    }

    /// Under the list.
    static let footnote = "Every model here writes English. Errors are published results. Speed is measured on this Mac."

    /// "137 of 360 MB".
    static func downloaded(_ part: Double, of total: Int) -> String { "\(Int((part * Double(total)).rounded())) of \(total) MB" }

    var body: some View {
        let chosen = ModelCatalog.all.first { $0.id == settings.value.model }
        let others = ModelCatalog.all.filter { $0.id != settings.value.model }
        VStack(alignment: .leading, spacing: 0) {
            Text("Models").pageTitle().accessibilityAddTraits(.isHeader)
            Text(Self.subtitle(pages)).foregroundStyle(Color.onSky).padding(.top, 4).padding(.bottom, 18)
            if let message = models.message {
                MessageLine(text: message).padding(.horizontal, 18).padding(.vertical, 8).card().padding(.bottom, 12)
            }
            if let chosen {
                row(chosen, isChosen: true)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .foregroundStyle(.white)
                    .background {
                        RoundedRectangle(cornerRadius: 22).fill(Color.ink)
                            .shadow(color: .black.opacity(0.25), radius: 10, y: 8)
                    }
                    .padding(.bottom, 16)
            }
            VStack(spacing: 0) {
                ForEach(Array(others.enumerated()), id: \.element.id) { index, info in
                    row(info, isChosen: false)
                        .frame(minHeight: 92)
                        .overlay(alignment: .top) { if index > 0 { Color.line.frame(height: 1) } }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 4)
            .card()
            Text(Self.footnote)
                .font(.system(size: 13))
                .foregroundStyle(Color.onSky)
                .padding(EdgeInsets(top: 14, leading: 4, bottom: 0, trailing: 4))
        }
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .frame(maxWidth: 860, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(EdgeInsets(top: 14, leading: 24, bottom: 24, trailing: 24))
        .task { await models.watch() }
    }

    private func row(_ info: ModelInfo, isChosen: Bool) -> some View {
        let status = models.statuses[info.id] ?? .absent
        let pale: Color = isChosen ? Color(red: 0xC2 / 255, green: 0xD0 / 255, blue: 0xE6 / 255) : .sub
        let speed = models.speeds[info.id]
        func fact(_ value: String, _ label: String) -> some View {
            VStack(alignment: .leading, spacing: 1) {
                Text(value).font(.number(19)).lineLimit(1).minimumScaleFactor(0.7)
                Text(label).foregroundStyle(pale)
            }
            .frame(width: 84, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        return HStack(spacing: isChosen ? 20 : 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text(info.name).font(.system(size: isChosen ? 23 : 15, weight: .semibold)).lineLimit(2)
                Text(info.note).foregroundStyle(pale).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            fact(ModelRow.errors(info), "errors")
            fact("\(info.downloadMB) MB", "size")
            fact(speed == nil ? "Not tried" : ModelRow.speedText(speed), speed == nil ? "speed" : "real time")
            state(info, status, isChosen: isChosen, pale: pale)
                .frame(width: 230, alignment: .trailing)
        }
    }

    /// Stops the getting ready. Quiet on the ink card too: no white button there.
    @ViewBuilder private func cross(_ info: ModelInfo, pale: Color, onInk: Bool) -> some View {
        Group {
            if onInk {
                Button { models.perform(.cancel, on: info.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 14, weight: .medium)).foregroundStyle(pale)
                        .frame(width: 34, height: 34).hoverFill(Color.onVoice.opacity(0.15), in: Circle()).contentShape(.circle)
                }
                .buttonStyle(.bare)
            } else {
                Button { models.perform(.cancel, on: info.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.appQuiet)
            }
        }
        .accessibilityLabel("Cancel")
    }

    /// What the model is doing, and what can be done with it.
    @ViewBuilder private func state(_ info: ModelInfo, _ status: ModelStatus, isChosen: Bool, pale: Color) -> some View {
        let words: AppButtonStyle = isChosen ? .appOnSky : .app
        switch status {
        case .absent:
            Button { models.perform(.download, on: info.id) } label: { Label("Download", systemImage: Self.downloadSymbol) }
                .buttonStyle(words)
                .fixedSize()
        case .downloading(let part):
            HStack(spacing: 12) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("Downloading").fontWeight(.medium)
                    Text(Self.downloaded(part, of: info.downloadMB)).font(.number(13, .regular)).foregroundStyle(pale)
                }
                Button { models.perform(.cancel, on: info.id) } label: {
                    Ring(part: part, onInk: isChosen)
                        .hoverFill(
                            isChosen ? Color.onVoice.opacity(0.15) : .softFill, in: Circle(),
                            spill: CGSize(width: 5, height: 5))
                }
                    .buttonStyle(.bare)
                    .accessibilityLabel("Cancel the download of \(info.name), \(Int((part * 100).rounded()))% done")
            }
        case .preparing:
            HStack(spacing: 10) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("Getting ready").fontWeight(.medium)
                    Text("A few minutes").font(.system(size: 13)).foregroundStyle(pale)
                }
                Spinner(colour: isChosen ? .white : .ink)
                cross(info, pale: pale, onInk: isChosen)
            }
        case .failed(let sentence):
            HStack(spacing: 10) {
                Text(ModelRow.failure(sentence)).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.trailing)
                    .foregroundStyle(isChosen ? .white : .error)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { models.perform(.retry, on: info.id) }.buttonStyle(words).fixedSize()
            }
        case .ready:
            if isChosen {
                Label("In use", systemImage: "checkmark").fontWeight(.medium)
            } else {
                HStack(spacing: 8) {
                    Button("Delete") { models.perform(.delete, on: info.id) }.buttonStyle(.appQuiet)
                    Button("Use") { models.perform(.use, on: info.id) }.buttonStyle(.appMain)
                }
                .fixedSize()
            }
        }
    }
}

/// A download's progress round its stop button.
private struct Ring: View {
    let part: Double
    let onInk: Bool

    var body: some View {
        ZStack {
            Circle().strokeBorder(onInk ? Color.white.opacity(0.25) : .line, lineWidth: 3)
            Circle().inset(by: 1.5).trim(from: 0, to: part)
                .stroke(onInk ? Color.white : .ink, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            RoundedRectangle(cornerRadius: 3).fill(onInk ? Color.white : .ink).frame(width: 10, height: 10)
        }
        .frame(width: 34, height: 34)
        .contentShape(.circle)
    }
}
