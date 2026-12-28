// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WayFindr",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "WayFindrKit",
            targets: ["WayFindrKit"]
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
            name: "WayFindrKit",
            dependencies: [
                .product(name: "MapLibre", package: "maplibre-gl-native-distribution")
            ],
            path: "Sources",
            exclude: ["WayFindrApp.swift"]
        )
    ]
)
