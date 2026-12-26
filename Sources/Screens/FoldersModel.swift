import AppKit
import Contracts
import Foundation
import os
import Observation
import Storage

/// What a page's reader shows.
enum ListChoice: Equatable {
    /// The newest one seen.
    case newest
    case item(UUID)
    /// Nothing, until one arrives that isn't among these.
    case nothing(besides: Set<UUID>)
}

/// The folders, shared by Meetings and Files. An item is a meeting's or a file's id.
@MainActor @Observable final class FoldersModel {
    /// Whose name is being typed.
    enum Naming: Equatable { case new, renaming(UUID) }

    /// A line of a page's list, under "New folder".
    enum Entry: Equatable {
        case folder(Folder, count: String)
        case item(UUID, indented: Bool)
        /// An open folder with nothing in it on either page.
        case nothing(UUID)
        /// Between the folders and what is in none.
        case line
    }

    static let nameTaken = "You already have a folder with this name."
    static let notSaved = "That couldn't be saved. Please try again."
    static let notMoved = "That couldn't be moved. Please try again."
    static let notDeleted = "The folder couldn't be deleted. Please try again."

    @ObservationIgnored private let store: Store?
    /// By name.
    private(set) var folders: [Folder] = []
    /// Which folder an item is in.
    private(set) var placed: [UUID: UUID] = [:]
    private(set) var naming: Naming?
    var typed = "" {
        didSet { if typed != oldValue { problem = nil } }
    }
    private(set) var problem: String?
    /// The folder whose removal is being asked about.
    var deleting: UUID?
    /// The item being dragged.
    var dragging: UUID?
    /// Which way a dropped row was told apart, for the log: never which row or folder it was.
    @ObservationIgnored var note: (String) -> Void = { way in
        Logger(subsystem: "com.xanderroque.uxietranscribe", category: "folders").notice("drop: \(way, privacy: .public)")
    }
    /// What closes each other place where a name is being typed.
    @ObservationIgnored var closeNames: [@MainActor () -> Void] = []

    /// Only one name is typed at a time: before another field opens, the rest close as a click elsewhere closes
    /// them, with nothing kept.
    func oneName() {
        cancelName()
        closeNames.forEach { $0() }
    }
    /// The pages keep what they show before items move from folder to folder or out of sight.
    @ObservationIgnored var willChange: [@MainActor () -> Void] = []
    /// The item that goes into the folder whose name is being typed.
    @ObservationIgnored private var movingIn: UUID?

    init(store: Store?) {
        self.store = store
        load()
    }

    /// False when the database couldn't be opened: there is nowhere to keep a folder.
    var isAvailable: Bool { store != nil }

    func load() {
        folders = ((try? store?.folders()) ?? []).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        placed = (try? store?.placements()) ?? [:]
    }

    // MARK: Names

    func startNew(for item: UUID? = nil) {
        oneName()
        (naming, typed, problem, movingIn) = (.new, "", nil, item)
    }

    func startRenaming(_ folder: Folder) {
        oneName()
        (naming, typed, problem, movingIn) = (.renaming(folder.id), folder.name, nil, nil)
    }

    func cancelName() {
        (naming, problem, movingIn) = (nil, nil, nil)
    }

    /// Return. Nothing typed makes no folder and changes none.
    func keepName() {
        guard let naming else { return }
        if typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return cancelName() }
        var folder = Folder(name: typed)
        if case .renaming(let id) = naming {
            guard var found = folders.first(where: { $0.id == id }) else { return cancelName() }
            found.name = typed
            folder = found
        }
        do {
            try store?.save(folder)
            let item = movingIn
            cancelName()
            load()
            if let item {
                put(item, in: folder.id)
                setOpen(folder.id, true)
            }
        } catch FolderError.nameTaken {
            problem = Self.nameTaken
        } catch {
            problem = Self.notSaved
        }
    }

    // MARK: Folders and what is in them

    func toggle(_ id: UUID) {
        keepShown()
        setOpen(id, nil)
    }

    private func keepShown() { willChange.forEach { $0() } }

    /// Nil turns it round.
    private func setOpen(_ id: UUID, _ open: Bool?) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        let now = open ?? !folders[i].isOpen
        guard folders[i].isOpen != now else { return }
        folders[i].isOpen = now
        // Not kept, it still opens and shuts for now.
        try? store?.save(folders[i])
    }

    /// The folder an item is in, when that folder is there.
    func folder(of item: UUID) -> UUID? {
        guard let folder = placed[item], folders.contains(where: { $0.id == folder }) else { return nil }
        return folder
    }

    func put(_ item: UUID, in folder: UUID?) {
        keepShown()
        problem = move(item, to: folder) ? nil : Self.notMoved
    }

    /// Whether it could be saved.
    @discardableResult private func move(_ item: UUID, to folder: UUID?) -> Bool {
        defer { load() }
        return (try? store?.put(item, in: folder)) != nil
    }

    /// What went wrong has been seen: something else was chosen. A name being typed keeps its own.
    func leaveProblem() { if naming == nil { problem = nil } }

    /// New items go where the one on show lies, and their folder opens so they are seen.
    func place(_ new: [UUID], beside shown: UUID?) {
        guard !new.isEmpty, let folder = shown.flatMap({ self.folder(of: $0) }) else { return }
        for item in new { move(item, to: folder) }
        setOpen(folder, true)
    }

    /// The question's answer. What was in the folder is in none.
    func delete() {
        guard let id = deleting else { return }
        deleting = nil
        keepShown()
        do {
            try store?.deleteFolder(id)
            problem = nil
        } catch {
            problem = Self.notDeleted
        }
        load()
    }

    /// What "Move to folder" offers: the folders, "No folder" for one that is in one, and a new folder.
    func moveMenu(for item: UUID) -> NSMenu {
        let current = folder(of: item)
        var choices: [(UUID?, String)] = folders.map { ($0.id, $0.name) }
        if current != nil { choices.append((nil, "No folder")) }
        let menu = PopMenu.choices(choices, chosen: current) { [weak self] folder in self?.put(item, in: folder) }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(actionItem("New folder", "folder.badge.plus") { [weak self] in self?.startNew(for: item) })
        return menu
    }

    private static func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }

    func question(about folder: Folder, meetings: [UUID], files: [UUID]) -> (title: String, detail: String) {
        let (m, f) = (meetings.count { placed[$0] == folder.id }, files.count { placed[$0] == folder.id })
        let parts = [m > 0 ? Self.count(m, "meeting") : nil, f > 0 ? Self.count(f, "file") : nil].compactMap(\.self)
        let detail = parts.isEmpty
            ? "Nothing is in it."
            : "\(parts.joined(separator: " and ")) \(m + f == 1 ? "stays" : "stay"), in no folder."
        return ("Delete the folder “\(folder.name)”?", detail)
    }

    // MARK: A page's list

    /// - Parameters:
    ///   - items: This page's, newest first.
    ///   - others: The other page's, and `word` what one of them is called.
    func entries(_ items: [UUID], others: [UUID], word: String) -> [Entry] {
        var entries: [Entry] = []
        for folder in folders {
            let mine = items.filter { placed[$0] == folder.id }
            let theirs = others.count { placed[$0] == folder.id }
            let count = !mine.isEmpty ? "\(mine.count)" : theirs > 0 ? Self.count(theirs, word) : ""
            entries.append(.folder(folder, count: count))
            guard folder.isOpen else { continue }
            entries += mine.map { .item($0, indented: true) }
            if mine.isEmpty && theirs == 0 { entries.append(.nothing(folder.id)) }
        }
        let loose = items.filter { folder(of: $0) == nil }
        if !folders.isEmpty && !loose.isEmpty { entries.append(.line) }
        return entries + loose.map { .item($0, indented: false) }
    }

    /// Not in a closed folder.
    func isVisible(_ item: UUID) -> Bool {
        guard let id = folder(of: item) else { return true }
        return folders.first { $0.id == id }?.isOpen != false
    }

    /// The one a page's reader shows. `items` are the page's, newest first.
    func pick<Item: Identifiable>(_ choice: ListChoice, from items: [Item]) -> Item? where Item.ID == UUID {
        let newest = { items.first { self.isVisible($0.id) } }
        return switch choice {
        case .newest: newest()
        case .item(let id): items.first { $0.id == id } ?? newest()
        case .nothing(let known): items.first { !known.contains($0.id) && isVisible($0.id) }
        }
    }

    /// What the reader turns to when the one it shows is deleted. One that stays after all, because the app
    /// couldn't remove it, is shown again.
    func choice(afterDeleting item: UUID, from items: [UUID]) -> ListChoice {
        next(after: item, in: items).map(ListChoice.item) ?? .nothing(besides: Set(items).subtracting([item]))
    }

    /// The items a page shows now, in the order given.
    func visible(_ items: [UUID]) -> [UUID] {
        let shut = Set(folders.filter { !$0.isOpen }.map(\.id))
        return items.filter { folder(of: $0).map { !shut.contains($0) } ?? true }
    }

    /// The one that takes a deleted item's place: the next one seen in the same folder, the one below first.
    func next(after item: UUID, in items: [UUID]) -> UUID? {
        let group = folder(of: item)
        let together = visible(items).filter { folder(of: $0) == group }
        guard let i = together.firstIndex(of: item) else { return nil }
        return i + 1 < together.count ? together[i + 1] : i > 0 ? together[i - 1] : nil
    }
}
