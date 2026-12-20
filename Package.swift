// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Wingsuit",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "WingsuitApp", targets: ["WingsuitApp"]),
        .library(name: "WingsuitCore", targets: ["WingsuitCore"]),
        .library(name: "WingsuitSensors", targets: ["WingsuitSensors"]),
        .library(name: "WingsuitArbitration", targets: ["WingsuitArbitration"]),
        .library(name: "WingsuitActuators", targets: ["WingsuitActuators"]),
        .library(name: "WingsuitRouting", targets: ["WingsuitRouting"]),
        .library(name: "WingsuitKernel", targets: ["WingsuitKernel"]),
        .library(name: "WingsuitEngines", targets: ["WingsuitEngines"]),
        .library(name: "WingsuitUI", targets: ["WingsuitUI"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.0.0")
    ],
    targets: [
        .target(
            name: "WingsuitCore",
            dependencies: [
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources/Core"
        ),
        .target(
            name: "WingsuitSensors",
            dependencies: ["WingsuitCore"],
            path: "Sources/Sensors"
        ),
        .target(
            name: "WingsuitArbitration",
            dependencies: ["WingsuitCore"],
            path: "Sources/Arbitration"
        ),
        .target(
            name: "WingsuitActuators",
            dependencies: ["WingsuitCore", "WingsuitArbitration", "WingsuitSensors"],
            path: "Sources/Actuators"
        ),
        .target(
            name: "WingsuitRouting",
            dependencies: ["WingsuitCore", "WingsuitSensors", "WingsuitArbitration", "WingsuitActuators"],
            path: "Sources/Routing"
        ),
        .target(
            name: "WingsuitKernel",
            dependencies: ["WingsuitCore", "WingsuitSensors", "WingsuitArbitration", "WingsuitActuators"],
            path: "Sources/Kernel"
        ),
        .target(
            name: "WingsuitEngines",
            dependencies: ["WingsuitCore", "WingsuitKernel", "WingsuitRouting", "WingsuitActuators"],
            path: "Sources/Engines"
        ),
        .target(
            name: "WingsuitUI",
            dependencies: ["WingsuitCore", "WingsuitSensors", "WingsuitArbitration", "WingsuitActuators", "WingsuitRouting"],
            path: "Sources/UI"
        ),
        .executableTarget(
            name: "WingsuitApp",
            dependencies: [
                "WingsuitCore",
                "WingsuitSensors",
                "WingsuitArbitration",
                "WingsuitActuators",
                "WingsuitRouting",
                "WingsuitKernel",
                "WingsuitEngines",
                "WingsuitUI"
            ],
            path: "Sources/WingsuitApp"
        ),
        .testTarget(
            name: "WingsuitTests",
            dependencies: [
                "WingsuitCore",
                "WingsuitSensors",
                "WingsuitArbitration",
                "WingsuitActuators",
                "WingsuitRouting",
                "WingsuitKernel",
                "WingsuitEngines"
            ],
            path: "Tests/WingsuitTests"
        )
    ]
)
