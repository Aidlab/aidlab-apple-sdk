// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Aidlab",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v9)
    ],
    products: [
        .library(
            name: "AidlabSDK",
            targets: ["AidlabSDK"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "AidlabCore",
            path: "AidlabCore.xcframework"
        ),
        .target(
            name: "AidlabSDK",
            dependencies: ["AidlabCore"],
            linkerSettings: [
                .linkedLibrary("c++")
            ]
        ),
        .testTarget(
            name: "AidlabTests",
            dependencies: ["AidlabSDK"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
