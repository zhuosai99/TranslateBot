// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TranslateBot",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "TranslateBotCore",
            targets: ["TranslateBotCore"]
        ),
        .library(
            name: "TranslateBotUI",
            targets: ["TranslateBotUI"]
        ),
        .executable(
            name: "TranslateBotApp",
            targets: ["TranslateBotApp"]
        )
    ],
    targets: [
        .target(
            name: "TranslateBotCore",
            path: "Sources/TranslateBotCore"
        ),
        .target(
            name: "TranslateBotUI",
            dependencies: ["TranslateBotCore"],
            path: "Sources/TranslateBotUI",
            resources: [
                .process("Resources")
            ]
        ),
        .executableTarget(
            name: "TranslateBotApp",
            dependencies: ["TranslateBotCore", "TranslateBotUI"],
            path: "Sources/TranslateBotApp"
        ),
        .testTarget(
            name: "TranslateBotCoreTests",
            dependencies: ["TranslateBotCore"],
            path: "Tests/TranslateBotCoreTests"
        )
    ]
)
