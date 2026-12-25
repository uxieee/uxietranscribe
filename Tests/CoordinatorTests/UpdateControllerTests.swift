import Contracts
import Coordinator
import Foundation
import Testing

@MainActor private final class World {
    var answer: String? = "v1.1"
    var isOn = true
    var isRecording = false
    var refused = false
    var delay = Duration.zero
    var asked = 0
    var now = ContinuousClock.now
    var opened = 0
    let model = AppModel()
    var found: String? { model.newVersion }
    lazy var updates = UpdateController(
        model: model, current: "1.0",
        newest: { [unowned self] in
            asked += 1
            if refused { return Data() }
            guard let answer else { throw URLError(.notConnectedToInternet) }
            return Data(#"{"tag_name":"\#(answer)"}"#.utf8)
        },
        isOn: { [unowned self] in isOn }, isRecording: { [unowned self] in isRecording },
        open: { [unowned self] in opened += 1 }, after: delay, now: { [unowned self] in now })

    func later(_ time: Duration) async {
        now = now.advanced(by: time)
        await updates.tick()
    }
}

@MainActor struct UpdateControllerTests {
    @Test(arguments: [("v1.1", "1.1"), ("1.10", "1.10"), ("v2", "2"), ("v1.0.1", "1.0.1")])
    func aHigherVersionIsSaid(tag: String, said: String) async {
        let world = World()
        world.answer = tag
        await world.updates.tick()
        #expect(world.found == said)
    }

    @Test(arguments: ["v1.0", "1.0.0", "v0.9", "nightly", ""])
    func theSameALowerOrAnUnreadableVersionShowsNothing(tag: String) async {
        let world = World()
        world.answer = tag
        await world.updates.tick()
        #expect(world.found == nil)
    }

    @Test func versionsAreComparedByNumber() {
        #expect(UpdateController.isNewer("1.10", than: "1.9"))
        // 1.0 is told about 1.1, and 1.1 not about itself or what came before.
        #expect(UpdateController.isNewer("1.1", than: "1.0"))
        #expect(!UpdateController.isNewer("1.1", than: "1.1"))
        #expect(!UpdateController.isNewer("1.0", than: "1.1"))
        #expect(!UpdateController.isNewer("1.9", than: "1.10"))
    }

    @Test func aFailureShowsNothingAndKeepsWhatWasFound() async {
        let world = World()
        world.answer = nil
        await world.updates.tick()
        #expect(world.found == nil)
        world.answer = "v1.1"
        await world.later(.seconds(86_400))
        world.answer = nil
        await world.later(.seconds(86_400))
        #expect(world.found == "1.1")
    }

    @Test func itAsksOnceADay() async {
        let world = World()
        await world.updates.tick()
        await world.later(.seconds(86_399))
        #expect(world.asked == 1)
        await world.later(.seconds(1))
        #expect(world.asked == 2)
    }

    @Test func afterAFailureItLooksAgainInAnHour() async {
        let world = World()
        world.answer = nil
        await world.updates.tick()
        await world.later(.seconds(3_599))
        #expect(world.asked == 1)
        await world.later(.seconds(1))
        #expect(world.asked == 2)
        world.answer = "v1.1"
        await world.later(.seconds(3_600))
        #expect(world.found == "1.1")
        // It got through, so the next time is a day later again.
        await world.later(.seconds(3_600))
        #expect(world.asked == 3)
    }

    @Test func anAnswerWithNothingInItWaitsADay() async {
        let world = World()
        world.refused = true
        await world.updates.tick()
        await world.later(.seconds(3_600))
        #expect(world.asked == 1)
        #expect(world.found == nil)
        await world.later(.seconds(82_800))
        #expect(world.asked == 2)
    }

    @Test func itWaitsALittleAfterOpening() async {
        let world = World()
        world.delay = .seconds(20)
        await world.updates.tick()
        await world.later(.seconds(19))
        #expect(world.asked == 0)
        await world.later(.seconds(1))
        #expect(world.asked == 1)
    }

    @Test func itNeverAsksDuringARecording() async {
        let world = World()
        world.isRecording = true
        await world.updates.tick()
        #expect(world.asked == 0)
        world.isRecording = false
        await world.later(.seconds(60))
        #expect(world.asked == 1)
    }

    @Test func switchedOffItAsksNothingAndShowsNothing() async {
        let world = World()
        world.isOn = false
        await world.updates.tick()
        #expect(world.asked == 0)
        world.isOn = true
        await world.updates.tick()
        world.isOn = false
        await world.later(.seconds(86_400))
        #expect(world.asked == 1)
        #expect(world.found == nil)
    }

    @Test func downloadOnlyOpensTheReleasePage() async {
        let world = World()
        await world.updates.tick()
        #expect(world.opened == 0)
        world.model.openNewVersion()
        #expect(world.opened == 1)
        #expect(world.asked == 1)
        #expect(world.found == "1.1")
    }
}
