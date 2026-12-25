// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Marfa",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [
        .library(name: "Marfa", targets: ["Marfa"]),
        .library(name: "MarfaTypes", targets: ["MarfaTypes"]),
        .library(name: "MarfaAPI", targets: ["MarfaAPI"]),
        .library(name: "MarfaTesting", targets: ["MarfaTesting"]),
        .library(name: "MarfaIcons", targets: ["MarfaIcons"]),
        .library(name: "MarfaBrandIcons", targets: ["MarfaBrandIcons"]),
        // macOS only: its sources build to nothing for iOS.
        .library(name: "MarfaInstall", targets: ["MarfaInstall"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-runtime", from: "1.11.0"),
        .package(url: "https://github.com/apple/swift-openapi-urlsession", from: "1.3.2"),
        .package(url: "https://github.com/apple/swift-http-types", from: "1.0.0"),
    ],
    targets: [
        // Not a product: the folder every test process puts its files in.
        .target(
            name: "MarfaTestSupport",
            path: "Tests/MarfaTestSupport",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .binaryTarget(name: "MarfaCoreFFI", url: "https://github.com/withmarfa/marfa-swift/releases/download/v0.0.174/MarfaCoreFFI.xcframework.zip", checksum: "ec928a70a00004daf0c2950ad4f14e08096912b8bf3726bcc64d0346fc0397c6"),
        // Swift 5, because the generated glue is not Swift 6 clean.
        .target(
            name: "MarfaCore",
            dependencies: ["MarfaCoreFFI"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // A static library carries no link directive of its own into the xcframework.
            linkerSettings: [.linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS]))]
        ),
        .target(
            name: "Marfa",
            dependencies: ["MarfaCore", "MarfaTypes"],
            resources: [.process("PrivacyInfo.xcprivacy")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaTesting",
            dependencies: ["Marfa", "MarfaCore", "MarfaAPI", "MarfaInstall"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaIcons",
            dependencies: ["Marfa"],
            resources: [.process("Lucide.xcassets")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaBrandIcons",
            dependencies: ["MarfaIcons"],
            resources: [.process("SimpleIcons.xcassets")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaInstall",
            dependencies: ["Marfa", "MarfaCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaTypes",
            dependencies: [.product(name: "OpenAPIRuntime", package: "swift-openapi-runtime")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MarfaAPI",
            dependencies: [
                "Marfa",
                "MarfaTypes",
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaTests",
            dependencies: ["Marfa", "MarfaAPI", "MarfaCore", "MarfaTesting", "MarfaTestSupport", "MarfaTypes"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaBehaviorTests",
            dependencies: ["Marfa", "MarfaTesting", "MarfaTestSupport"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaIconTests",
            dependencies: ["Marfa", "MarfaIcons"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaBrandIconTests",
            dependencies: ["Marfa", "MarfaIcons", "MarfaBrandIcons"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaImportTests",
            dependencies: ["Marfa"],
            swiftSettings: [.swiftLanguageMode(.v6), .enableUpcomingFeature("MemberImportVisibility")]
        ),
        .testTarget(
            name: "MarfaInstallTests",
            dependencies: ["Marfa", "MarfaInstall", "MarfaTestSupport"],
            exclude: ["Fixtures"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MarfaTypesTests",
            dependencies: ["MarfaTypes"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
