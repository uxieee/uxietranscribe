import Foundation
import Testing

@testable import Screens

/// T53 point 14: the icons are the ones `docs/mockup-9.html` draws.
@Suite struct IconLookTests {
    /// Each of these is another picture than the mockup's: two sheets for two rounded squares, a sheet with a plus
    /// for a plain one, three sliders for two, outlined bars for filled ones.
    @Test(arguments: ["\"doc.on.doc\"", "\"doc.badge.plus\"", "\"slider.horizontal.3\"", "\"chart.bar\""])
    func noIconThatDiffers(name: String) throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains(name), "\(file.lastPathComponent)")
        }
    }
}
