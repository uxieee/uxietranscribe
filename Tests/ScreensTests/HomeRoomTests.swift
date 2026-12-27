import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// Home's page fits its window: the logo goes when there is no room for it, and nothing scrolls for its sake.
@MainActor struct HomeRoomTests {
    /// The window less its bar: the size the design is drawn at, and the narrowest.
    @Test(arguments: [(1_080.0, 636.0, 5), (820.0, 496.0, 0), (820.0, 496.0, 5), (1_080.0, 636.0, 0)])
    func homeNeedNotScroll(width: Double, height: Double, texts: Int) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = AppModel()
        let made = (0..<texts).map { PagesTests.text("Made-up text number \($0).") }
        let history = HistoryModel(store: PagesTests.FakeStore(made, .none), app: model)
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: width, height: height)
        defer { drawn.close() }
        try await drawn.read(until: "texts")
        try await drawn.settle()
        let scroll = try #require(drawn.find(NSScrollView.self).first)
        let page = try #require(scroll.documentView).frame.height
        #expect(page <= scroll.contentView.bounds.height + 0.5, "\(page) in \(scroll.contentView.bounds.height)")
    }

    /// The logo steps aside while a text is open, so it takes no room then: the page needn't scroll for it.
    @Test func anOpenTextThatFitsWithoutTheLogoDoesNotScroll() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = AppModel()
        let made = [PagesTests.text(String(repeating: "A made-up sentence that goes on. ", count: 5))]
            + (1..<5).map { PagesTests.text("Made-up text number \($0).") }
        let history = HistoryModel(store: PagesTests.FakeStore(made, .none), app: model)
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 1_080, height: 636)
        defer { drawn.close() }
        try await drawn.read(until: "Last 5 texts")
        history.toggle(made[0].id)
        try await drawn.read(until: "Delete")
        try await drawn.settle()
        let scroll = try #require(drawn.find(NSScrollView.self).first)
        let page = try #require(scroll.documentView).frame.height
        #expect(page <= scroll.contentView.bounds.height + 0.5, "\(page) in \(scroll.contentView.bounds.height)")
    }
}
