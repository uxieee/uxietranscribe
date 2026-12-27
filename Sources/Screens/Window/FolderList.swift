import AppKit
import CoreTransferable
import Storage
import SwiftUI
import UniformTypeIdentifiers

/// The lines of a page's list: "New folder", the folders with what is in them, then what is in none.
struct FolderList<Row: View>: View {
    let folders: FoldersModel
    /// This page's items, newest first.
    let items: [UUID]
    /// The other page's, and what one of them is called.
    let others: [UUID]
    let word: String
    @ViewBuilder let row: (UUID) -> Row

    var body: some View {
        if folders.isAvailable { NewFolderPlace(folders: folders) }
        ForEach(folders.entries(items, others: others, word: word), id: \.key) { entry in
            switch entry {
            case .folder(let folder, let count):
                if folders.naming == .renaming(folder.id) {
                    // Lower than the row it stands in for, so it is clear of the white row that may lie under it.
                    FolderName(folders: folders, height: 30).padding(.vertical, 3)
                } else {
                    FolderRow(folders: folders, folder: folder, count: count)
                }
            case .item(let id, let indented):
                row(id).modifier(Draggable(folders: folders, item: id, preview: { row(id) }))
                    .padding(.leading, indented ? 18 : 0)
            case .nothing:
                Text("Nothing in here yet.").font(.system(size: 12.5)).foregroundStyle(Color.onSky)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 46).padding(.vertical, 7)
            case .line:
                Color.ink.opacity(0.1).frame(height: 1).padding(.horizontal, 13).padding(.vertical, 6)
            }
        }
    }
}

private extension FoldersModel.Entry {
    var key: String {
        switch self {
        case .folder(let folder, _): "folder \(folder.id)"
        case .item(let id, _): "item \(id)"
        case .nothing(let id): "nothing \(id)"
        case .line: "line"
        }
    }
}

/// The room a row keeps for a folder's arrow and icon, so that "New folder" stands level with the folders.
private enum FolderRoom {
    static let arrow: CGFloat = 10
    static let icon: CGFloat = 18
    static let gap: CGFloat = 7
    static let edge: CGFloat = 11
}

/// What a dragged row carries: the app's own mark and nothing else, so no other app can read it.
struct DraggedItem: Codable, Transferable {
    static let type = UTType(exportedAs: "com.xanderroque.uxietranscribe.item")
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
    }
}

/// A list with folders in it: it goes to its top when a new folder's name is asked for, which may be out of sight.
struct FolderScroll<Content: View>: View {
    let folders: FoldersModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Above what scrolls, so it is seen wherever the list stands. A name's own message is under its field.
            if folders.naming == nil, let problem = folders.problem {
                MessageLine(text: problem, icon: "exclamationmark.circle").padding(.horizontal, 11)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    Group { content().id("list") }
                        .thinScrollBars()
                }
                .onChange(of: folders.naming) { _, naming in
                    if naming == .new { proxy.scrollTo("list", anchor: .top) }
                }
            }
        }
    }
}

/// A row that can be dragged onto a folder.
private struct Draggable<Preview: View>: ViewModifier {
    let folders: FoldersModel
    let item: UUID
    @ViewBuilder let preview: () -> Preview

    func body(content: Content) -> some View {
        if folders.folders.isEmpty {
            content
        } else {
            content
                .draggable(DraggedItem(id: item)) {
                    preview().frame(width: 196).background(Color.page, in: .rect(cornerRadius: 11))
                        .foregroundStyle(Color.ink).environment(\.colorScheme, .light)
                }
                .dragConfiguration(
                    DragConfiguration(
                        operationsWithinApp: .init(allowCopy: false, allowMove: true),
                        operationsOutsideApp: .init(allowCopy: false)))
                .onDragSessionUpdated { session in
                    switch session.phase {
                    case .initial, .active: folders.dragging = item
                    case .ending, .ended, .dataTransferCompleted: folders.dragging = nil
                    @unknown default: break
                    }
                }
                .opacity(folders.dragging == item ? 0.4 : 1)
                // A row that leaves the page mid-drag hears no more of it.
                .onDisappear { if folders.dragging == item { folders.dragging = nil } }
        }
    }
}

/// "New folder", and the field for a new folder's name in its place: the same room, so nothing under them moves.
/// The button stays where it is while it can't be seen, so it still knows the pointer is on it when it comes back.
private struct NewFolderPlace: View {
    let folders: FoldersModel

    var body: some View {
        let isNaming = folders.naming == .new
        ZStack(alignment: .top) {
            NewFolderRow { folders.startNew() }
                .opacity(isNaming ? 0 : 1)
                .disabled(isNaming)
                .accessibilityHidden(isNaming)
            if isNaming {
                FolderName(folders: folders).padding(.top, 1).padding(.bottom, 6)
            }
        }
    }
}

/// A light capsule of its own on the sky, second to "Add files" and "Record meeting" above it.
private struct NewFolderRow: View {
    let make: () -> Void

    var body: some View {
        Button(action: make) {
            HStack(spacing: FolderRoom.gap) {
                Image(systemName: "folder.badge.plus")
                Text("New folder")
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(Color.ink)
            .frame(maxWidth: .infinity).frame(height: 30)
            .hoverFill(.skyButtonHover, resting: .skyButton)
            .contentShape(.capsule)
            // The keyboard's ring lies just inside: the list scrolls, and cuts off what reaches out of it.
            .contentShape(.focusEffect, Capsule().inset(by: 3))
        }
        .buttonStyle(.bare)
        .padding(.horizontal, 3)
        .padding(.top, 1)
        // As far from the list's first row as from the button above.
        .padding(.bottom, 12)
    }
}

private struct FolderRow: View {
    let folders: FoldersModel
    let folder: Folder
    let count: String
    @State private var anchor = NSView()
    /// A row it can take is over it.
    @State private var isLit = false

    var body: some View {
        Button { folders.toggle(folder.id) } label: {
            HStack(spacing: FolderRoom.gap) {
                Image(systemName: folder.isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.onSky)
                    .frame(width: FolderRoom.arrow)
                Image(systemName: "folder").foregroundStyle(Color.onSky).frame(width: FolderRoom.icon)
                Text(folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                Text(count).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(Color.onSky).lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, FolderRoom.edge).frame(height: 36)
            .hoverFill(.skyRowHover, in: RoundedRectangle(cornerRadius: 11))
            .background(isLit ? Color.skyRowHover : .clear, in: .rect(cornerRadius: 11))
            .overlay { if isLit { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.ring, lineWidth: 2) } }
            .contentShape(.rect)
        }
        .buttonStyle(.bare)
        // A name cut off with dots is whole under a resting pointer.
        .help(folder.name)
        .overlay(
            FolderDrop(
                dragging: { folders.dragging }, takes: { folders.folder(of: $0) != folder.id },
                drop: {
                    // The drop ends the drag: into a closed folder the row is gone before it could say so.
                    folders.dragging = nil
                    folders.put($0, in: folder.id)
                }, note: { folders.note($0) }, ended: { folders.dragging = nil }, lit: { isLit = $0 }))
        .background(PopMenuAnchor(view: anchor))
        .overlay(RightClick { view in PopMenu(menu).open(under: view) })
        // The same by keyboard: the menu's key, and Delete.
        .onKeyPress(keys: [.return], phases: .down) { press in
            guard press.modifiers.contains(.control) else { return .ignored }
            PopMenu(menu).open(under: anchor)
            return .handled
        }
        // The Mac's Delete key sends U+007F, which SwiftUI's `.delete` is not.
        .onKeyPress(keys: [.delete, .deleteForward, "\u{7F}"]) { _ in
            folders.deleting = folder.id
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(folder.name)
        .accessibilityValue("\(folder.isOpen ? "open" : "closed"), \(count.isEmpty ? "empty" : count)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { folders.toggle(folder.id) }
        .accessibilityAction(named: "Rename folder") { folders.startRenaming(folder) }
        .accessibilityAction(named: "Delete folder") { folders.deleting = folder.id }
    }

    private var menu: NSMenu { folders.menu(for: folder) }
}

extension FoldersModel {
    /// What a right click on a folder offers.
    func menu(for folder: Folder) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(actionItem("Rename folder", "pencil") { [weak self] in self?.startRenaming(folder) })
        let delete = actionItem("Delete folder", "trash") { [weak self] in self?.deleting = folder.id }
        delete.identifier = .destructive
        menu.addItem(delete)
        return menu
    }
}

/// A name being typed in the list: Return keeps it, Esc or nothing makes none. It is a folder's row in white, with
/// the icon and the name where a folder's own stand.
private struct FolderName: View {
    @Bindable var folders: FoldersModel
    var height: CGFloat = 36

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: FolderRoom.gap) {
                Color.clear.frame(width: FolderRoom.arrow, height: 1)
                Image(systemName: "folder").frame(width: FolderRoom.icon).accessibilityHidden(true)
                // VoiceOver is given the hint as the field's name, and no label beside it.
                TextField("", text: $folders.typed, prompt: Text("Folder name").foregroundStyle(Color.sub))
                    .textFieldStyle(.plain)
                    .fontWeight(.medium)
            }
            .foregroundStyle(Color.ink)
            .padding(.horizontal, FolderRoom.edge)
            .frame(height: height)
            .background(Color.page, in: .rect(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.ring, lineWidth: 2) }
            .takesKeyboard()
            .onSubmit { folders.keepName() }
            .onExitCommand { folders.cancelName() }
            if let problem = folders.problem {
                Text(problem).font(.system(size: 12.5)).foregroundStyle(Color.errorOnSky)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, FolderRoom.edge)
            }
        }
    }
}

/// Takes a dragged row let go on a folder, and lets every click through. AppKit's own drop target, registered for
/// the row's mark alone: SwiftUI's take only what macOS knows to be data, which a type of the app's own that is
/// declared nowhere isn't, and offer a copy, which a row that can only be moved refuses.
private struct FolderDrop: NSViewRepresentable {
    let dragging: @MainActor () -> UUID?
    let takes: @MainActor (UUID) -> Bool
    let drop: @MainActor (UUID) -> Void
    let note: @MainActor (String) -> Void
    /// A drag that was over this folder has ended, wherever it was let go.
    let ended: @MainActor () -> Void
    let lit: @MainActor (Bool) -> Void

    final class Target: NSView {
        var row: FolderDrop?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Which row is being let go, and how that was told. Only what carries the app's own type, from the app
        /// itself, while a drag of a row is under way. The row's own mark says which it is; where that can't be read,
        /// it is the one being dragged.
        private func item(_ sender: any NSDraggingInfo) -> (id: UUID, way: String)? {
            let type = NSPasteboard.PasteboardType(DraggedItem.type.identifier)
            guard let row, sender.draggingSource != nil, let dragged = row.dragging(),
                sender.draggingPasteboard.types?.contains(type) == true
            else { return nil }
            let mark = sender.draggingPasteboard.data(forType: type)
                .flatMap { try? JSONDecoder().decode(DraggedItem.self, from: $0) }?.id
            let id = mark ?? dragged
            return row.takes(id) ? (id, mark == nil ? "own drag" : "mark read") : nil
        }

        private func over(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let can = item(sender) != nil
            row?.lit(can)
            return can ? .move : []
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { over(sender) }
        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { over(sender) }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { row?.lit(false) }
        override func draggingEnded(_ sender: any NSDraggingInfo) {
            row?.lit(false)
            row?.ended()
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            row?.lit(false)
            guard let found = item(sender) else { return false }
            row?.note(found.way)
            row?.drop(found.id)
            return true
        }
    }

    func makeNSView(context: Context) -> Target {
        let view = Target()
        // An NSView reaches past its own edges unless told not to: each would take the drops of the whole list.
        view.clipsToBounds = true
        view.registerForDraggedTypes([.init(DraggedItem.type.identifier)])
        return view
    }

    func updateNSView(_ view: Target, context: Context) { view.row = self }
}

/// Takes right clicks and lets every other event through to what lies under it.
private struct RightClick: NSViewRepresentable {
    let clicked: @MainActor (NSView) -> Void

    final class Catcher: NSView {
        var clicked: (@MainActor (NSView) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            let event = NSApp.currentEvent
            let isMenuClick = event?.type == .rightMouseDown
                || event?.type == .leftMouseDown && event?.modifierFlags.contains(.control) == true
            return isMenuClick ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) { open(at: event) }
        override func mouseDown(with event: NSEvent) { open(at: event) }

        /// The menu opens at the pointer: under a small view put there.
        private func open(at event: NSEvent) {
            let place = convert(event.locationInWindow, from: nil)
            let spot = NSView(frame: NSRect(x: place.x, y: place.y, width: 1, height: 1))
            addSubview(spot)
            clicked?(spot)
            spot.removeFromSuperview()
        }
    }

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.clicked = clicked }
}
