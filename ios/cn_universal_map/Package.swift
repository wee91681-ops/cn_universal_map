// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "cn_universal_map",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        // 注意：Flutter SwiftPM 集成器要求动态产物库名将下划线替换为连字符（兼容 CFBundleIdentifier 规范）
        .library(name: "cn-universal-map", targets: ["cn_universal_map"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "cn_universal_map",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            linkerSettings: [
                .linkedFramework("MapKit"),
                .linkedFramework("AVFoundation")
            ]
        )
    ]
)
