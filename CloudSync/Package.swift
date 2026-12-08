// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "WiltedCloudKit",
    platforms: [.macOS(.v14), .iOS(.v26)],
    products: [
        .library(name: "WiltedCloudKit", targets: ["WiltedCloudKit"]),
        .library(name: "WiltedCloudKitLibrary", targets: ["WiltedCloudKitLibrary"]),
        .library(name: "WiltedCloudKitTestSupport", targets: ["WiltedCloudKitTestSupport"]),
    ],
    dependencies: [
        .package(path: "../WiltedKit"),
    ],
    targets: [
        .target(name: "WiltedCloudKit", dependencies: [
            .product(name: "WiltedDomain", package: "WiltedKit"),
        ]),
        .target(name: "WiltedCloudKitLibrary", dependencies: [
            "WiltedCloudKit",
            .product(name: "WiltedLibrary", package: "WiltedKit"),
            .product(name: "WiltedDomain", package: "WiltedKit"),
        ]),
        .target(name: "WiltedCloudKitTestSupport", dependencies: [
            "WiltedCloudKit",
            "WiltedCloudKitLibrary",
            .product(name: "WiltedLibrary", package: "WiltedKit"),
            .product(name: "WiltedDomain", package: "WiltedKit"),
        ]),
        .testTarget(name: "WiltedCloudKitTests", dependencies: ["WiltedCloudKit"]),
        .testTarget(name: "WiltedCloudKitLibraryTests", dependencies: [
            "WiltedCloudKit",
            "WiltedCloudKitLibrary",
            "WiltedCloudKitTestSupport",
            .product(name: "WiltedLibrary", package: "WiltedKit"),
            .product(name: "WiltedDomain", package: "WiltedKit"),
        ]),
    ]
)
