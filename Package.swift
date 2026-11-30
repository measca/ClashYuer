// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ClashYuer",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ClashYuer", targets: ["ClashYuer"]),
        .executable(name: "ClashYuerHelper", targets: ["ClashYuerHelper"]),
    ],
    targets: [
        .target(
            name: "CYaml",
            cSettings: [
                .define("YAML_DECLARE_STATIC"),
                .define("NDEBUG", .when(configuration: .release)),
            ]),
        .target(name: "ClashYuerHelperProtocol"),
        .target(
            name: "ClashYuerHelperCore",
            dependencies: ["ClashYuerHelperProtocol"]),
        .executableTarget(
            name: "ClashYuerHelper",
            dependencies: ["ClashYuerHelperCore", "ClashYuerHelperProtocol"]),
        .target(
            name: "ClashYuerKit",
            dependencies: [
                "CYaml",
                "ClashYuerHelperProtocol",
            ],
            resources: [.process("Resources")]),
        .executableTarget(
            name: "ClashYuer",
            dependencies: ["ClashYuerKit"]),
        .testTarget(
            name: "ClashYuerTests",
            dependencies: ["ClashYuerKit", "ClashYuerHelperProtocol", "ClashYuerHelperCore"],
            resources: [.copy("Fixtures")]),
    ]
)
