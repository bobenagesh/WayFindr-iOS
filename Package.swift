// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Marg",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "MargKit",
            targets: ["MargKit"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/maplibre/maplibre-gl-native-distribution",
            from: "6.0.0"
        )
    ],
    targets: [
        .target(
            name: "MargKit",
            dependencies: [
                .product(name: "MapLibre", package: "maplibre-gl-native-distribution")
            ],
            path: "Sources/Marg",
            exclude: [
                "App/MargApp.swift"
            ]
        ),
        .testTarget(
            name: "MargKitTests",
            dependencies: ["MargKit"],
            path: "Tests/MargKitTests"
        )
    ]
)
