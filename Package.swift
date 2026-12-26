// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TrayNook",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "TrayNook", targets: ["TrayNook"])],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
    ],
    targets: [
        .target(name: "InventoryIdentityCore"),
        .executableTarget(
            name: "TrayNook",
            dependencies: ["InventoryIdentityCore", .product(name: "Sparkle", package: "Sparkle")],
            resources: [.process("Resources")],
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "TrayNookTests",
            dependencies: ["TrayNook", "InventoryIdentityCore"]
        ),
        .testTarget(
            name: "InventoryIdentityCoreTests",
            dependencies: ["InventoryIdentityCore"]
        ),
    ]
)
