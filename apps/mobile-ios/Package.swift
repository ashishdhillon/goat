// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let vendoredXcframeworkPath = "Vendor/GoatClientCoreFFI.xcframework"
let vendoredSwiftBindingsDir = "Vendor/GoatClientCore"
let hasVendoredClientCoreFFI =
    FileManager.default.fileExists(atPath: packageDir.appendingPathComponent(vendoredXcframeworkPath).path)
    && FileManager.default.fileExists(atPath: packageDir.appendingPathComponent(vendoredSwiftBindingsDir).path)

var coreDependencies: [Target.Dependency] = [
    .product(name: "GoatPlatformCore", package: "GoatMobileKit"),
    .product(name: "GoatPenCore", package: "GoatMobileKit"),
    .product(name: "GoatThreadFeedCore", package: "GoatMobileKit"),
]
var extraTargets: [Target] = []

if hasVendoredClientCoreFFI {
    extraTargets.append(
        .binaryTarget(
            name: "GoatClientCoreFFI",
            path: vendoredXcframeworkPath
        )
    )
    extraTargets.append(
        .target(
            name: "GoatClientCore",
            dependencies: ["GoatClientCoreFFI"],
            path: vendoredSwiftBindingsDir,
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    )
    coreDependencies.append("GoatClientCore")
}

let package = Package(
    name: "GoatMobileiOS",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "GoatMobileiOSCore",
            targets: ["GoatMobileiOSCore"]
        ),
    ],
    dependencies: [
        .package(path: "../../native/ios/Packages/GoatMobileKit"),
    ],
    targets: extraTargets + [
        .target(
            name: "GoatMobileiOSCore",
            dependencies: coreDependencies,
            path: "Sources",
            exclude: [
                "AppEntry",
            ],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
        .testTarget(
            name: "GoatMobileiOSTests",
            dependencies: ["GoatMobileiOSCore"],
            path: "Tests/GoatMobileiOSTests",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ]
        ),
    ]
)
