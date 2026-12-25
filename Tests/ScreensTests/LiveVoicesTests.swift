import CoreGraphics
import Testing

@testable import Screens

/// The two voices while a meeting records, `docs/mockup-9.html#meet:rec`.
@MainActor @Suite(.timeLimit(.minutes(5))) struct LiveVoicesTests {
    @Test func fiftyEightBarsOverTheWholeRow() {
        let bars = LiveVoices.bars(Array(repeating: 1, count: 58), width: 364, height: 32)
        #expect(bars.count == 58)
        #expect(bars.allSatisfy { $0.width == 3 && $0.height == 32 })
        #expect(bars.first?.minX == 0)
        // 58 bars with 57 gaps between them.
        #expect(bars.last?.maxX == 345)
    }

    @Test func theNewestIsAtTheRightWithSilenceInFront() {
        let bars = LiveVoices.bars([1, 0.5], width: 364, height: 32)
        #expect(bars.count == 58)
        #expect(bars.dropLast(2).allSatisfy { $0.height == 3 })
        #expect(bars.suffix(2).map(\.height) == [32, 16])
    }

    @Test func theyMoveCloserInANarrowWindow() {
        let bars = LiveVoices.bars([], width: 230, height: 32)
        #expect(bars.count == 58)
        #expect((bars.last?.maxX ?? 999) <= 230)
    }
}
