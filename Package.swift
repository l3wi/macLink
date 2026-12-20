// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "macLink",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MacLinkCore", targets: ["MacLinkCore"]),
        .executable(name: "maclink", targets: ["maclink"]),
        .executable(name: "MacLinkApp", targets: ["MacLinkApp"])
    ],
    targets: [
        .target(
            name: "MacLinkCore",
            exclude: ["Shaders/Codec4Kernel.metal"],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("IOSurface"),
                .linkedFramework("Metal"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .executableTarget(
            name: "maclink",
            dependencies: ["MacLinkCore"]
        ),
        .executableTarget(
            name: "MacLinkApp",
            dependencies: ["MacLinkCore"],
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        .testTarget(
            name: "MacLinkCoreTests",
            dependencies: ["MacLinkCore"]
        )
    ]
)
