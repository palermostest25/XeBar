// swift-tools-version:5.10
import PackageDescription

var products: [Product] = [
    .library(name: "XeBarCore", targets: ["XeBarCore"]),
    .executable(name: "catalogtool", targets: ["catalogtool"]),
]

var targets: [Target] = [
    // Platform-neutral logic. Builds and tests on Linux as well as macOS.
    .target(
        name: "XeBarCore",
        dependencies: [
            .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
        ],
        resources: [.copy("Resources/catalog.signed.json")]
    ),
    .executableTarget(name: "catalogtool", dependencies: ["XeBarCore"]),
    .testTarget(name: "XeBarCoreTests", dependencies: ["XeBarCore"], resources: [.copy("Fixtures")]),
]

#if os(macOS)
products += [
    .executable(name: "XeBar", targets: ["XeBar"]),
    .executable(name: "XeBarHelper", targets: ["XeBarHelper"]),
]
targets += [
    .target(name: "XeBarSystem", dependencies: ["XeBarCore"]),
    .target(name: "XeBarUI", dependencies: ["XeBarCore", "XeBarSystem"]),
    .executableTarget(name: "XeBar", dependencies: ["XeBarCore", "XeBarSystem", "XeBarUI"]),
    .executableTarget(name: "XeBarHelper", dependencies: ["XeBarCore", "XeBarSystem"]),
    .testTarget(name: "XeBarMacTests", dependencies: ["XeBarCore", "XeBarSystem", "XeBarUI"]),
]
#endif

let package = Package(
    name: "XeBar",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ],
    targets: targets
)
