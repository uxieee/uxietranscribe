import Contracts
import Foundation
import Observation
import Storage
import SwiftUI

/// What the History page needs from `Store`.
protocol HistoryStore: DictationStore {
    func delete(_ id: UUID) throws
    func deleteAllText() throws
}

extension Store: HistoryStore {}

@MainActor @Observable final class HistoryModel {
    static let cannotOpen = "History can't be opened."
    static let notDeleted = "That couldn't be deleted. Please try again."
    /// The text has left History, but another program is reading the file, so its bytes are still there.
    static let notErasedYet = "Deleted. The last traces will be erased from the disk soon."

    private(set) var items: [Dictation] = []
    private(set) var message: String?
    /// The text shown in full.
    private(set) var expanded: UUID?
    var asksToDeleteAll = false
    @ObservationIgnored private let store: (any HistoryStore)?
    @ObservationIgnored private let app: AppModel

    init(store: (any HistoryStore)?, app: AppModel) {
        self.store = store
        self.app = app
    }

    /// The page was opened, so what an earlier deletion said no longer matters.
    func open() {
        message = nil
        expanded = nil
        asksToDeleteAll = false
        load()
    }

    /// Keeps a deletion's message, because deleting loads the list again.
    func load() {
        do {
            guard let store else { return message = Self.cannotOpen }
            items = try store.recent(Store.keptTexts)
            // A text that is gone is no longer open.
            if !items.contains(where: { $0.id == expanded }) { expanded = nil }
            if message == Self.cannotOpen { message = nil }
            // The menu bar panel shows these too.
            app.recent = items
        } catch {
            message = Self.cannotOpen
        }
    }

    func toggle(_ id: UUID) { expanded = expanded == id ? nil : id }

    /// "Delete all" deletes only after the question.
    func askToDeleteAll() { asksToDeleteAll = true }

    func delete(_ dictation: Dictation) {
        remove({ try $0.delete(dictation.id) }, isGone: { !$0.contains { $0.id == dictation.id } })
    }

    func deleteAll() {
        remove({ try $0.deleteAllText() }, isGone: \.isEmpty)
    }

    /// A deletion can throw after the text has already gone, so the list is always read again.
    private func remove(_ delete: (any HistoryStore) throws -> Void, isGone: ([Dictation]) -> Bool) {
        guard let store else { return }
        message = nil
        do {
            try delete(store)
            load()
        } catch {
            load()
            if message == nil { message = isGone(items) ? Self.notErasedYet : Self.notDeleted }
        }
    }
}

/// What stands before a text: its time today, else "Yesterday" or its date.
enum HistoryStamp {
    static func text(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(style.hour().minute()) }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        if let yesterday, calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        style = style.day().month(.abbreviated)
        return date.formatted(style)
    }
}

/// The first page: how to dictate, the two other things to start, and the last texts. The statistics are on request.
struct HomePage: View {
    static let kept = "Older texts are removed. Dictation audio is never saved."
    /// The card's share of the window: the texts, and the statistics, which open wider.
    static let textsShare: CGFloat = 768.0 / 1080
    static let statsShare: CGFloat = 922.0 / 1080

    let model: AppModel
    let history: HistoryModel
    let settings: SettingsStore
    let store: Store?
    var pages = Page.built
    var open: (Page) -> Void = { _ in }
    var library = Library()
    var meetings = MeetingActions()
    @State private var copier = Copier()
    @State var showsStats = false
    @State private var showsKept = false
    @State private var isOverKept = false
    @State private var waveIsOpen = false
    /// Where the texts' card ends, from the page's top: the logo shows only when there is room under it.
    @State private var cardEnd: CGFloat = .infinity
    /// The room the logo needs under the card: a gap, itself and what is under it.
    static let logoRoom: CGFloat = 64
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What else can be started from here, besides dictating.
    static func actions(_ pages: Set<Page>) -> [Page] { [Page.meetings, .files].filter(pages.contains) }

    static func dictateParts(_ settings: AppSettings) -> (verb: String, key: String, rest: String) {
        (settings.mode == .hold ? "Hold" : "Press", ShortcutName.text(settings.shortcut), "and talk")
    }

    static func dictateText(_ settings: AppSettings) -> String {
        let parts = dictateParts(settings)
        return "\(parts.verb) \(parts.key) \(parts.rest)"
    }

    static func duration(_ seconds: Double) -> String {
        seconds < 3_600
            ? "\(Int(seconds / 60)) min" : "\(Int((seconds / 3_600).rounded()).formatted()) h"
    }

    var body: some View {
        GeometryReader { space in
            // A low window gets a smaller top, so the texts keep their room.
            let compact = space.size.height < 600
            ScrollView {
                Group {
                    ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                    if !showsStats {
                        hero(compact: compact)
                            // The card always starts at the same height, as in the mockup.
                            .frame(height: compact ? nil : 262, alignment: .top)
                            .padding(.bottom, compact ? 14 : 18)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: -40)))
                    }
                    Group {
                        if showsStats { statistics } else { texts(compact: compact) }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .frame(width: (space.size.width * (showsStats ? Self.statsShare : Self.textsShare)).rounded())
                    // The texts' card grows with an opened text; the statistics fill the window.
                    // The logo stands below it, at the bottom of the window.
                    .frame(minHeight: showsStats || compact ? nil : 288, alignment: .top)
                    .frame(height: showsStats ? max(420, space.size.height - 42) : nil)
                    .card()
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("page")).maxY } action: { cardEnd = $0 }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, showsStats ? 18 : 0)
                    .padding(.bottom, showsStats ? 24 : 14)
                    // Room for the card's shadow.
                    .frame(minHeight: space.size.height, alignment: .top)
                    // It takes no room of its own, so the page never scrolls for it. It goes while a whole text
                    // is open, and where the card leaves it no room.
                    .overlay(alignment: .bottom) {
                        if !showsStats {
                            Brand()
                                .padding(.bottom, 14)
                                .opacity(history.expanded == nil && space.size.height - cardEnd >= Self.logoRoom ? 1 : 0)
                                .animation(Motion.when(reduceMotion, Motion.press), value: history.expanded == nil)
                        }
                    }
                    .coordinateSpace(.named("page"))
                    .id(reduceMotion && showsStats)
                    .transition(.opacity)
                    }
                }
                .thinScrollBars()
            }
            .animation(Motion.when(reduceMotion, Motion.stats), value: showsStats)
        }
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .onAppear {
            history.open()
            loadStats()
        }
        // A new dictation shows up while the page is open.
        .onChange(of: model.recent.map(\.id)) { history.load() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            history.load()
            loadStats()
        }
    }

    private func loadStats() {
        if let report = try? store?.report(now: Date()) { model.stats = report }
    }

    // MARK: The top

    private func hero(compact: Bool) -> some View {
        VStack(spacing: 0) {
            title(size: compact ? 30 : 40).padding(.top, compact ? 4 : 26)
            talkBar(height: compact ? 46 : 64).padding(.top, compact ? 12 : 22)
            HStack(spacing: 10) {
                ForEach(Self.actions(pages), id: \.self) { action($0) }
            }
            .padding(.top, compact ? 12 : 20)
        }
        .padding(.horizontal, 20)
    }

    /// "Press fn and talk", the key drawn as a key. A long key name takes a second line.
    private func title(size: CGFloat) -> some View {
        let parts = Self.dictateParts(settings.value)
        // The shadow is the key's own, not its letters'.
        let key = Text(parts.key)
            .font(.system(size: (size * 0.62).rounded(), weight: .medium))
            .padding(.horizontal, size * 0.35)
            .padding(.vertical, size * 0.22)
            .background {
                RoundedRectangle(cornerRadius: size * 0.3).fill(Color.page)
                    .shadow(color: .black.opacity(0.1), radius: 1, y: 2)
            }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                Text(parts.verb)
                key
                Text(parts.rest)
            }
            VStack(spacing: 4) {
                HStack(spacing: 12) {
                    Text(parts.verb)
                    key
                }
                Text(parts.rest)
            }
        }
        .font(.system(size: size, weight: .semibold))
        .tracking(-0.8)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.dictateText(settings.value))
        .accessibilityAddTraits(.isHeader)
    }

    /// A picture of a voice. It opens from the middle once, and then rests.
    private func talkBar(height: CGFloat) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<48, id: \.self) { i in
                let level = abs(sin(Double(i) * 0.62) * sin(Double(i) * 0.071 + 0.1))
                Capsule().fill(.white)
                    .frame(width: 3, height: (height * 0.62 * (0.14 + 0.86 * level)).rounded())
                    .scaleEffect(y: waveIsOpen || reduceMotion ? 1 : 0.12)
                    .animation(reduceMotion ? nil : Motion.wave.delay(Double(abs(i - 24)) * 0.011), value: waveIsOpen)
            }
        }
        .frame(width: 430, height: height)
        .background { Capsule().fill(Color.ink).shadow(color: .black.opacity(0.3), radius: 9, y: 7) }
        .onAppear { waveIsOpen = true }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func action(_ page: Page) -> some View {
        if page == .files {
            Button { open(page) } label: { Label("Transcribe a file", systemImage: "doc") }
                .buttonStyle(.appOnSky)
                .help("Video or audio")
        } else if library.live?.isRecording == true {
            Button { meetings.stop() } label: {
                HStack(spacing: 8) {
                    Circle().fill(.white).frame(width: 9, height: 9)
                    Text("Stop meeting")
                    Text(MeetingText.time(library.live?.elapsed ?? 0)).monospacedDigit()
                }
            }
            .buttonStyle(AppButtonStyle(kind: .stop))
            .help("Recording now")
        } else {
            Button { meetings.start() } label: { Label("Record meeting", systemImage: "person.2") }
                .buttonStyle(.appOnSky)
                .help("Your mic and the Mac's sound")
        }
    }

    // MARK: Texts

    /// A low window gets shorter rows, so five texts fit without scrolling.
    private func texts(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Last \(Store.keptTexts) texts").sectionTitle()
                Button { showsKept = true } label: {
                    Image(systemName: "info.circle").foregroundStyle(Color.sub).frame(width: 26, height: 26)
                        .hoverFill(in: Circle())
                }
                .buttonStyle(.bare)
                .onHover { isOverKept = $0 }
                .accessibilityLabel("What is kept")
                .accessibilityHint(Self.kept)
                .overlay(alignment: .topLeading) {
                    if showsKept || isOverKept {
                        Text(Self.kept)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background {
                                RoundedRectangle(cornerRadius: 10).fill(Color.ink)
                                    .shadow(color: .black.opacity(0.4), radius: 6, y: 6)
                            }
                            .fixedSize()
                            .offset(x: -6, y: 32)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .animation(Motion.when(reduceMotion, Motion.press), value: showsKept || isOverKept)
                .modifier(ClosesByItself(isShown: $showsKept))
                Spacer()
                if !history.items.isEmpty {
                    Button("Delete all") { history.askToDeleteAll() }.buttonStyle(.appQuiet)
                }
                Button { showsStats = true } label: { HStack(spacing: 7) {
                        BarsMark()
                        Text("See stats")
                    } }
                    .buttonStyle(.app)
            }
            .frame(height: 34)
            .padding(.bottom, 5)
            .zIndex(1)
            if let message = history.message {
                MessageLine(text: message).padding(.bottom, 8)
            }
            if history.items.isEmpty {
                if history.message != HistoryModel.cannotOpen {
                    VStack(spacing: 8) {
                        Text("Nothing here yet").sectionTitle()
                        Text(PanelView.emptyText).foregroundStyle(Color.sub)
                    }
                    .frame(maxWidth: .infinity, minHeight: 215)
                }
            } else {
                    VStack(spacing: 0) {
                        ForEach(history.items, id: \.id) {
                            row($0, first: $0.id == history.items.first?.id, height: compact ? 39 : 43)
                        }
                    }
            }
        }
    }

    /// Room for "Yesterday" only when a text on show needs it.
    private var stampWidth: CGFloat {
        history.items.allSatisfy { Calendar.current.isDateInToday($0.createdAt) } ? 40 : 68
    }

    /// One line; a click opens the whole text.
    private func row(_ dictation: Dictation, first: Bool, height: CGFloat) -> some View {
        let isOpen = history.expanded == dictation.id
        let stamp = HistoryStamp.text(dictation.createdAt, now: Date(), calendar: .current, locale: .current)
        let clock = dictation.createdAt.formatted(.dateTime.hour().minute())
        let isToday = Calendar.current.isDateInToday(dictation.createdAt)
        // Opened, a text of another day says its time too.
        let time = Text(isOpen && !isToday ? "\(stamp), \(clock)" : stamp)
            .font(.number(13, .regular))
            .foregroundStyle(Color.sub)
        return Group {
            if isOpen {
                VStack(alignment: .leading, spacing: 5) {
                    SelectableText(text: dictation.text, onDelete: { history.delete(dictation) })
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 4) {
                        Button { history.toggle(dictation.id) } label: {
                            time.frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                                .hoverFill(in: RoundedRectangle(cornerRadius: 7), spill: CGSize(width: 6, height: 4))
                        }
                        .buttonStyle(.bare)
                        .accessibilityHint("Shows one line")
                        Button { history.delete(dictation) } label: { Label("Delete", systemImage: "trash") }
                            .buttonStyle(.appQuiet)
                        CopyButton(dictation: dictation, copier: copier)
                    }
                }
                .padding(.vertical, 9)
            } else {
                HStack(spacing: 16) {
                    Button { history.toggle(dictation.id) } label: {
                        HStack(spacing: 16) {
                            time.lineLimit(1).frame(width: stampWidth, alignment: .leading)
                            Text(dictation.text).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.bare)
                    .accessibilityHint("Shows the whole text")
                    CopyButton(dictation: dictation, copier: copier)
                }
                .frame(minHeight: height)
                // The whole row, which a click opens.
                .hoverFill(.rowHover, in: RoundedRectangle(cornerRadius: 11), spill: CGSize(width: 8, height: 0))
            }
        }
        .overlay(alignment: .top) { if !first { Color.line.frame(height: 1) } }
        .contextMenu { Button("Delete") { history.delete(dictation) } }
    }

    // MARK: Statistics

    private var statistics: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Your words").sectionTitle()
                Spacer()
                Button { showsStats = false } label: { Label("Back to texts", systemImage: "chevron.left") }
                    .buttonStyle(.app)
            }
            .frame(height: 34)
            if let stats = model.stats {
                StatsView(stats: stats)
            } else {
                MessageLine(text: "Statistics can't be opened.").padding(.top, 10)
                Spacer()
            }
        }
    }
}

/// Today's words, the week, and five numbers.
private struct StatsView: View {
    let stats: StatsReport
    @State private var isUp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(stats.wordsToday.formatted()).font(.number(54)).tracking(-2).lineLimit(1).minimumScaleFactor(0.5)
                Text("words today").foregroundStyle(Color.sub)
            }
            .accessibilityElement(children: .combine)
            DayChart(days: stats.lastSevenDays.map { ($0.day, $0.words) }, isUp: isUp)
                .padding(.top, 6)
                .padding(.bottom, 16)
            Color.line.frame(height: 1)
            // Two rows when a narrow window can't hold five side by side.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 0) { ForEach(0..<5, id: \.self) { fact($0) } }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 0) { ForEach(0..<3, id: \.self) { fact($0) } }
                    HStack(alignment: .top, spacing: 0) { ForEach(3..<5, id: \.self) { fact($0) } }
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 4)
        }
        .onAppear { isUp = true }
    }

    private var facts: [(number: String, label: String)] {
        [
            (stats.wordsThisWeek.formatted(), "this week"), (stats.wordsTotal.formatted(), "in total"),
            (stats.wordsPerMinute.formatted(), "words per minute"), (HomePage.duration(stats.secondsTotal), "spoken"),
            (HomePage.duration(stats.secondsSaved), "typing saved (est.)"),
        ]
    }

    @ViewBuilder private func fact(_ index: Int) -> some View {
        let fact = facts[index]
        VStack(alignment: .leading, spacing: 1) {
            Text(fact.number).font(.number(20))
            Text(fact.label).foregroundStyle(Color.sub)
        }
        .fixedSize()
        .padding(.leading, index == 0 ? 0 : 20)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) { if index > 0 { Color.line.frame(width: 1) } }
        .help(index == 4 ? "Time saved compares speaking with typing at 40 words per minute." : "")
        .accessibilityElement(children: .combine)
    }
}
