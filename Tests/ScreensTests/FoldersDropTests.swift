import AppKit
import Contracts
import Foundation
import Speech
import Storage
import Testing

@testable import Screens

/// A row let go on a folder, in the app's own window, off screen.
@MainActor @Suite struct FoldersDropTests {
    /// The drag as AppKit would hand it to the window: what a dragged row puts on the pasteboard, from a source that
    /// lets it be moved and nothing else.
    @MainActor private final class Drag: NSObject, @MainActor NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        let draggingDestinationWindow: NSWindow?
        let draggingLocation: NSPoint
        let draggingSourceOperationMask: NSDragOperation = .move
        var draggedImageLocation: NSPoint { draggingLocation }
        let draggedImage: NSImage? = nil
        /// nil for a drag that comes from another app.
        let draggingSource: Any?
        let draggingSequenceNumber = 1
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight: NSSpringLoadingHighlight = .none

        /// - Parameter carried: nil for a row whose mark can't be read from the pasteboard.
        init(_ carried: UUID?, at place: NSPoint, in window: NSWindow, from source: Any? = NSObject()) throws {
            (draggingDestinationWindow, draggingLocation, draggingSource) = (window, place, source)
            super.init()
            let type = NSPasteboard.PasteboardType(DraggedItem.type.identifier)
            draggingPasteboard.declareTypes([type], owner: nil)
            if let carried {
                draggingPasteboard.setData(try JSONEncoder().encode(DraggedItem(id: carried)), forType: type)
            }
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }

    /// The main window with a meeting and a file in no folder, and two folders, the first holding one of each.
    @MainActor private final class Shown {
        let main: MainWindow
        let folders: FoldersModel
        let meeting = Meeting(
            id: UUID(), name: "Website plan", startedAt: Date(), seconds: 60, hasVideo: false, missing: [],
            stopReason: .user, state: .done, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
        let file = FileText(id: UUID(), url: URL(filePath: "/Made Up/plan.mp3"), addedAt: Date(), state: .done, text: "Made up")
        private let data = FoldersModelTests.Scratch()
        private let clean: () -> Void

        init() throws {
            try FileManager.default.createDirectory(at: data.folder, withIntermediateDirectories: true)
            let store = try data.store()
            let (settings, clean) = try PagesTests.settings()
            self.clean = clean
            let library = Library()
            let held = Meeting(
                id: UUID(), name: "Kickoff call", startedAt: Date(), seconds: 60, hasVideo: false, missing: [],
                stopReason: .user, state: .done, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
            library.meetings = [meeting, held]
            library.files = [file]
            for meeting in library.meetings { try store.save(meeting) }
            try store.save(file)
            main = MainWindow(
                model: AppModel(), store: store, models: ModelStore(root: data.folder), settings: settings,
                microphones: { [] }, pages: Set(Page.allCases), library: library)
            folders = main.meetings.folders
            for name in ["Archive", "Reports"] {
                folders.startNew()
                folders.typed = name
                folders.keepName()
            }
            folders.put(held.id, in: folders.folders[0].id)
            // A titled window put far off the screen is moved back onto one as it comes to the front.
            main.window.styleMask = .borderless
            main.window.animationBehavior = .none
            main.window.setFrame(CGRect(x: -6_000, y: 200, width: 1_080, height: 700), display: true)
            main.window.orderFrontRegardless()
            #expect(!NSScreen.screens.contains { $0.frame.intersects(main.window.frame) }, "nobody sees it")
        }

        func close() {
            main.window.close()
            clean()
        }

        private var view: NSView { main.window.contentView! }

        func picture() throws -> NSBitmapImageRep { try picture(of: view.bounds) }

        /// What is drawn where that view lies.
        func picture(of part: NSView) throws -> NSBitmapImageRep { try picture(of: part.convert(part.bounds, to: view)) }

        /// Two pixels to a point, whatever screen the window is on or off: with one, small words are read wrong.
        private func picture(of box: NSRect) throws -> NSBitmapImageRep {
            view.layoutSubtreeIfNeeded()
            let image = try #require(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(box.width * 2), pixelsHigh: Int(box.height * 2),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image.size = box.size
            view.cacheDisplay(in: box, to: image)
            return image
        }

        /// The middle of those words in the list, in the window. Vision's boxes count from the bottom, as it does.
        func find(_ words: String) async throws -> NSPoint {
            var seen: [String] = []
            for _ in 0..<20 {
                let lines = try await TextReader.read(try #require(picture().cgImage))
                seen = lines.map(\.0)
                if let box = lines.first(where: {
                    $0.0.localizedCaseInsensitiveContains(words) && $0.1.minX * view.bounds.width < 280
                })?.1 {
                    return NSPoint(x: box.midX * view.bounds.width, y: box.midY * view.bounds.height)
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Missing(words: words, seen: seen)
        }

        struct Missing: Error { let words: String, seen: [String] }

        /// Until that part, or the whole window, has been drawn the same for a second. A set time is too short on a
        /// busy Mac, where what a window off the screen moves or fades is drawn late.
        func stands(_ part: NSView? = nil) async throws {
            func drawn() throws -> Data? {
                try picture(of: part ?? view).representation(using: .png, properties: [:])
            }
            let limit = ContinuousClock.now + .seconds(30)
            var last = try drawn()
            var since = ContinuousClock.now
            while ContinuousClock.now - since < .seconds(1), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(250))
                let now = try drawn()
                if now != last { (last, since) = (now, .now) }
            }
        }

        /// What lies under that place and asked for what the drag carries. AppKit offers it to no other.
        func target(_ drag: Drag) -> NSView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(view).last {
                !$0.registeredDraggedTypes.isEmpty && !$0.isHiddenOrHasHiddenAncestor
                    && $0.visibleRect.contains($0.convert(drag.draggingLocation, from: nil))
                    && drag.draggingPasteboard.canReadItem(
                        withDataConformingToTypes: $0.registeredDraggedTypes.map(\.rawValue))
            }
        }

        /// Lets go of a row at that place, as AppKit does: only where the source and the target agree on moving it.
        /// - Returns: whether it was taken.
        @discardableResult func drop(_ carried: UUID?, at place: NSPoint, from source: Any? = NSObject()) throws -> Bool {
            let drag = try Drag(carried, at: place, in: main.window, from: source)
            defer { drag.draggingPasteboard.releaseGlobally() }
            guard let target = target(drag) else { return false }
            var took = false
            if target.draggingEntered(drag).intersection(drag.draggingSourceOperationMask) != [],
                target.draggingUpdated(drag).intersection(drag.draggingSourceOperationMask) != [],
                target.prepareForDragOperation(drag)
            {
                took = target.performDragOperation(drag)
                target.concludeDragOperation(drag)
            } else {
                target.draggingExited(drag)
            }
            target.draggingEnded(drag)
            return took
        }
    }

    /// What a dragged row carries is offered inside the app and to no other: nothing to everyone, the app's own type
    /// to its own process.
    @Test func noOtherAppIsOfferedADraggedRow() {
        #expect(DraggedItem.exportedContentTypes(visibility: .all) == [])
        #expect(DraggedItem.exportedContentTypes(visibility: .ownProcess) == [DraggedItem.type])
    }

    @Test(arguments: [Page.meetings, Page.files]) func aRowLetGoOnAFolderGoesIntoIt(page: Page) async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = page
        let item = page == .meetings ? shown.meeting.id : shown.file.id
        let (a, b) = (shown.folders.folders[0].id, shown.folders.folders[1].id)

        // As the row's own drag says while it lasts.
        // Found first: the page forgets what was being dragged as it appears.
        let reports = try await shown.find("Reports")
        shown.folders.dragging = item
        try shown.drop(item, at: reports)
        await eventually { shown.folders.folder(of: item) == b }
        #expect(shown.folders.folder(of: item) == b)

        // And from there into the other one. The list has moved: find it again.
        try await shown.stands()
        let archive = try await shown.find("Archive")
        shown.folders.dragging = item
        try shown.drop(item, at: archive)
        await eventually { shown.folders.folder(of: item) == a }
        #expect(shown.folders.folder(of: item) == a)
    }

    /// Where the drag says nothing that can be read, the row the app itself says is dragged is the one. The log says
    /// which way was used, once for a drop, and nothing else.
    @Test(arguments: [false, true]) func theLogSaysHowTheDroppedRowWasTold(readable: Bool) async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        let place = try await shown.find("Reports")
        var said: [String] = []
        shown.folders.note = { said.append($0) }

        shown.folders.dragging = shown.meeting.id
        #expect(try shown.drop(readable ? shown.meeting.id : nil, at: place))
        #expect(shown.folders.folder(of: shown.meeting.id) == shown.folders.folders[1].id)
        #expect(said == [readable ? "mark read" : "own drag"])
    }

    /// Nothing moves without a drag of the app's own under way, and nothing that another app drags.
    @Test(arguments: [false, true]) func onlyTheAppsOwnDragMovesARow(readable: Bool) async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        let place = try await shown.find("Reports")
        let carried = readable ? shown.meeting.id : nil

        #expect(try !shown.drop(carried, at: place), "no drag of the app's own")
        // A mark left over from an earlier drag, and a drag from somewhere else.
        shown.folders.dragging = shown.meeting.id
        #expect(try !shown.drop(carried, at: place, from: nil))
        #expect(shown.folders.folder(of: shown.meeting.id) == nil)
    }

    /// What an earlier drag left is forgotten by the next press and when the page is left.
    @Test(arguments: ["press", "page"]) func aDragLeftOverIsForgotten(by what: String) async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        _ = try await shown.find("Reports")
        shown.folders.dragging = shown.meeting.id

        if what == "press" {
            // On the sky, where nothing is.
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                shown.main.window.sendEvent(
                    try #require(
                        NSEvent.mouseEvent(
                            with: type, location: NSPoint(x: 4, y: 4), modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: shown.main.window.windowNumber,
                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        } else {
            shown.main.place.page = .files
        }
        await eventually { shown.folders.dragging == nil }
        #expect(shown.folders.dragging == nil)
        shown.main.place.page = .meetings
        #expect(try !shown.drop(nil, at: try await shown.find("Reports")))
        #expect(shown.folders.folder(of: shown.meeting.id) == nil)
    }

    /// Only a folder that can take the row lights up and takes it.
    @Test func aFolderThatHoldsItAlreadyDoesNotTakeIt() async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        let (a, b) = (shown.folders.folders[0].id, shown.folders.folders[1].id)
        shown.folders.put(shown.meeting.id, in: b)
        try await shown.stands()

        shown.folders.dragging = shown.meeting.id
        func lights(at place: NSPoint, within wait: Duration) async throws -> Bool {
            let drag = try Drag(shown.meeting.id, at: place, in: shown.main.window)
            defer { drag.draggingPasteboard.releaseGlobally() }
            let target = try #require(shown.target(drag), "no folder asked for it")
            // The folder's own row and nothing else: the rest of the window may still be settling.
            func row() throws -> Data? { try shown.picture(of: target).representation(using: .png, properties: [:]) }
            try await shown.stands(target)
            let before = try row()
            _ = target.draggingEntered(drag)
            // A light that should come is waited for; where none should, a second is watched.
            var limit = ContinuousClock.now + wait
            var lit = false
            while !lit, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
                lit = try row() != before
            }
            target.draggingExited(drag)
            limit = ContinuousClock.now + .seconds(20)
            var after = try row()
            while after != before, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
                after = try row()
            }
            #expect(after == before, "the light goes out")
            return lit
        }

        let held = try await shown.find("Reports")
        #expect(try await !lights(at: held, within: .seconds(1)))
        #expect(try !shown.drop(shown.meeting.id, at: held))
        #expect(shown.folders.folder(of: shown.meeting.id) == b)
        let other = try await shown.find("Archive")
        // That drag is over: the next one says again which row it carries.
        shown.folders.dragging = shown.meeting.id
        #expect(try await lights(at: other, within: .seconds(20)))
        #expect(shown.folders.folder(of: shown.meeting.id) != a, "passing over moves nothing")
    }

    /// Into a closed folder the row leaves the page before its drag has ended, and into an open one it stays: either
    /// way the drop itself says the drag is over, so the row isn't left pale.
    @Test(arguments: [true, false]) func aRowDroppedIntoAFolderIsNotLeftPale(open: Bool) async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        let b = shown.folders.folders[1].id
        if !open { shown.folders.toggle(b) }
        try await shown.stands()
        let place = try await shown.find("Reports")

        // As the row's own drag says while it lasts.
        shown.folders.dragging = shown.meeting.id
        #expect(try shown.drop(shown.meeting.id, at: place))
        #expect(shown.folders.folder(of: shown.meeting.id) == b)
        #expect(shown.folders.dragging == nil)
    }

    /// Broken off after it was over a folder, which the row may no longer be there to hear.
    @Test func aDragBrokenOffOverAFolderLeavesNoRowPale() async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        let drag = try Drag(shown.meeting.id, at: try await shown.find("Reports"), in: shown.main.window)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let target = try #require(shown.target(drag))

        shown.folders.dragging = shown.meeting.id
        _ = target.draggingEntered(drag)
        target.draggingExited(drag)
        target.draggingEnded(drag)
        #expect(shown.folders.dragging == nil)
        #expect(shown.folders.folder(of: shown.meeting.id) == nil)
    }

    /// Its folder closes under the drag, so the row is gone and hears no more of it.
    @Test func aRowThatLeavesThePageMidDragIsNotLeftPale() async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        _ = try await shown.find("Kickoff call")
        let held = try #require(shown.main.meetings.library.meetings.last).id

        shown.folders.dragging = held
        shown.folders.toggle(shown.folders.folders[0].id)
        await eventually { shown.folders.dragging == nil }
        #expect(shown.folders.dragging == nil)
    }

    /// Let go anywhere else, nothing changes.
    @Test func aRowLetGoBesideTheFoldersStaysWhereItIs() async throws {
        let shown = try Shown()
        defer { shown.close() }
        shown.main.place.page = .meetings
        _ = try await shown.find("Reports")
        let before = shown.folders.placed

        for place in [NSPoint(x: 140, y: 60), NSPoint(x: 700, y: 350), try await shown.find("Website plan")] {
            #expect(try !shown.drop(shown.meeting.id, at: place))
        }
        #expect(shown.folders.placed == before)
    }
}
