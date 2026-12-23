// swift-tools-version: 6.1
//
// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.
import PackageDescription

let package = Package(
    name: "HyperSwiftBuild",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "hyperbuild", targets: ["HyperBuildCLI"]),
        .executable(name: "hyperbuild-actool", targets: ["HyperActoolShim"]),
        .executable(name: "hyperbuild-ibtool", targets: ["HyperIbtoolShim"]),
        .executable(name: "hyperbuild-swb-service", targets: ["HyperSWBProxy"]),
        .library(name: "HyperCASProtocol", targets: ["HyperCASProtocol"]),
        .library(name: "HyperStorageEngine", targets: ["HyperStorageEngine"]),
        .library(name: "HyperDistributedMesh", targets: ["HyperDistributedMesh"]),
        .library(name: "HyperHostGovernor", targets: ["HyperHostGovernor"]),
        .library(name: "HyperCASDaemon", targets: ["HyperCASDaemon"]),
        .library(name: "HyperProjectConfig", targets: ["HyperProjectConfig"]),
        .library(name: "HyperDiagnostics", targets: ["HyperDiagnostics"]),
        .library(name: "HyperBSPServer", targets: ["HyperBSPServer"]),
        .library(name: "HyperMCPServer", targets: ["HyperMCPServer"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-distributed-actors.git", branch: "main"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.75.0"),
        .package(url: "https://github.com/apple/swift-nio-http2.git", from: "1.34.0")
    ],
    targets: [
        .target(
            name: "HyperCASProtocol",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio")
            ]
        ),
        .target(
            name: "HyperDistributedMesh",
            dependencies: [
                "HyperCASProtocol",
                .product(name: "DistributedCluster", package: "swift-distributed-actors")
            ]
        ),
        .target(
            name: "HyperHostGovernor",
            dependencies: [
                "HyperCASProtocol"
            ]
        ),
        .target(
            name: "HyperStorageEngine",
            dependencies: [
                "HyperCASProtocol",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2")
            ]
        ),
        .target(
            name: "HyperCASDaemon",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperDistributedMesh",
                "HyperHostGovernor",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOHTTP2", package: "swift-nio-http2"),
                .product(name: "NIOHPACK", package: "swift-nio-http2"),
                .product(name: "DistributedCluster", package: "swift-distributed-actors")
            ]
        ),
        .target(
            name: "HyperProjectConfig",
            dependencies: [
                "HyperCASProtocol"
            ]
        ),
        .target(
            name: "HyperDiagnostics",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperDistributedMesh",
                "HyperHostGovernor",
                "HyperProjectConfig"
            ]
        ),
        .target(
            name: "HyperBSPServer",
            dependencies: [
                "HyperCASProtocol",
                "HyperHostGovernor",
                "HyperProjectConfig"
            ]
        ),
        .target(
            name: "HyperMCPServer",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperHostGovernor",
                "HyperProjectConfig",
                "HyperDiagnostics"
            ]
        ),
        .executableTarget(
            name: "HyperActoolShim",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine"
            ]
        ),
        .executableTarget(
            name: "HyperIbtoolShim",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine"
            ]
        ),
        .executableTarget(
            name: "HyperSWBProxy",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperProjectConfig",
                "HyperDiagnostics"
            ]
        ),
        .executableTarget(
            name: "HyperBuildCLI",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperDistributedMesh",
                "HyperHostGovernor",
                "HyperCASDaemon",
                "HyperProjectConfig",
                "HyperDiagnostics",
                "HyperBSPServer",
                "HyperMCPServer"
            ]
        ),
        .testTarget(
            name: "HyperSwiftBuildTests",
            dependencies: [
                "HyperCASProtocol",
                "HyperStorageEngine",
                "HyperDistributedMesh",
                "HyperHostGovernor",
                "HyperCASDaemon",
                "HyperProjectConfig",
                "HyperDiagnostics",
                "HyperBSPServer",
                "HyperMCPServer",
                .product(name: "DistributedCluster", package: "swift-distributed-actors")
            ]
        )
    ]
)
