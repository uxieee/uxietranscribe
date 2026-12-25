// swift-tools-version: 6.2
import Foundation
import PackageDescription

// UXIE_LANE=mac|engine|storage|screens builds one part only: its modules, their tests and what they depend on.
// Without it, everything is built.
// The app itself needs every module, so it is only in the full build.
let fluidAudio: Target.Dependency = .product(name: "FluidAudio", package: "FluidAudio")

let contracts = Target.target(name: "Contracts")
let speech = Target.target(name: "Speech", dependencies: ["Contracts", fluidAudio])
let textRules = Target.target(name: "TextRules")
let storage = Target.target(name: "Storage", dependencies: ["Contracts"])
let platform = Target.target(name: "Platform", dependencies: ["Contracts"])
let coordinator = Target.target(name: "Coordinator", dependencies: ["Contracts", "Platform", "TextRules"])
let screens = Target.target(name: "Screens", dependencies: ["Contracts", "Storage", "Speech"])
let app = Target.executableTarget(
    name: "uxietranscribe",
    dependencies: [
        "Contracts", "Speech", "TextRules", "Storage", "Platform", "Coordinator", "Screens", fluidAudio,
    ])

let speechTests = Target.testTarget(name: "SpeechTests", dependencies: ["Speech", "Contracts"])
let textRulesTests = Target.testTarget(name: "TextRulesTests", dependencies: ["TextRules"])
let storageTests = Target.testTarget(name: "StorageTests", dependencies: ["Storage", "Contracts"])
let platformTests = Target.testTarget(name: "PlatformTests", dependencies: ["Platform", "Contracts"])
let coordinatorTests = Target.testTarget(
    name: "CoordinatorTests", dependencies: ["Coordinator", "Contracts", "Platform", "TextRules"])
let screensTests = Target.testTarget(
    name: "ScreensTests", dependencies: ["Screens", "Contracts", "Storage", "Speech"])

let targets: [Target]
switch ProcessInfo.processInfo.environment["UXIE_LANE"] {
case "mac":
    targets = [contracts, textRules, platform, coordinator, platformTests, coordinatorTests]
case "engine":
    targets = [contracts, speech, textRules, speechTests, textRulesTests]
case "storage":
    targets = [contracts, storage, storageTests]
case "screens":
    targets = [contracts, speech, storage, screens, storageTests, screensTests]
case nil, "":
    targets = [
        contracts, speech, textRules, storage, platform, coordinator, screens, app,
        speechTests, textRulesTests, storageTests, platformTests, coordinatorTests, screensTests,
    ]
case let lane?:
    fatalError("UXIE_LANE must be mac, engine, storage or screens, not \(lane)")
}

let package = Package(
    name: "uxietranscribe",
    platforms: [.macOS("27.0")],
    dependencies: [
        // Listed for every part, so Package.resolved is the same however it is built.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["Diarizer"])
    ],
    targets: targets
)
