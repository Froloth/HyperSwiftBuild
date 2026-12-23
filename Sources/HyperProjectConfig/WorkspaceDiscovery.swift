// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation

public enum DiscoveredContainerKind: String, Sendable, Codable, Equatable {
    case xcworkspace
    case xcodeproj
    case swiftPackage
}

public struct WorkspaceDiscoverySummary: Sendable, Codable, Equatable {
    public var rootDirectory: String
    public var kind: DiscoveredContainerKind
    public var containerPath: String
    public var schemes: [String]
    public var targets: [String]
    public var availableSimulators: [String]

    public init(
        rootDirectory: String,
        kind: DiscoveredContainerKind,
        containerPath: String,
        schemes: [String] = [],
        targets: [String] = [],
        availableSimulators: [String] = []
    ) {
        self.rootDirectory = rootDirectory
        self.kind = kind
        self.containerPath = containerPath
        self.schemes = schemes
        self.targets = targets
        self.availableSimulators = availableSimulators
    }
}

/// Auto-discovers `.xcworkspace`, `.xcodeproj`, or pure `Package.swift` containers,
/// available schemes/targets, and simulator destinations for zero-config IDE, BSP, and MCP builds.
public enum WorkspaceDiscovery {
    public static func detectContainer(in directory: URL) -> (kind: DiscoveredContainerKind, path: URL)? {
        let fm = FileManager.default
        let resolvedDir = directory.standardizedFileURL
        let entries = (try? fm.contentsOfDirectory(at: resolvedDir, includingPropertiesForKeys: nil)) ?? []

        // 1. Prefer top-level .xcworkspace (excluding internal project.xcworkspace)
        let workspaces = entries
            .filter { $0.pathExtension == "xcworkspace" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let ws = workspaces.first {
            return (.xcworkspace, ws)
        }

        // 2. Top-level .xcodeproj
        let projects = entries
            .filter { $0.pathExtension == "xcodeproj" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let proj = projects.first {
            return (.xcodeproj, proj)
        }

        // 3. Pure SwiftPM Package.swift
        let pkgSwift = resolvedDir.appendingPathComponent("Package.swift")
        if fm.fileExists(atPath: pkgSwift.path) {
            return (.swiftPackage, pkgSwift)
        }

        return nil
    }

    public static func inspect(
        directory: URL,
        includeSimulators: Bool = false
    ) -> WorkspaceDiscoverySummary? {
        guard let (kind, containerURL) = detectContainer(in: directory) else {
            return nil
        }

        var schemes: [String] = []
        var targets: [String] = []

        switch kind {
        case .xcworkspace:
            let info = queryXcodeListJSON(arguments: ["-workspace", containerURL.path, "-list", "-json"], workingDir: directory)
            schemes = info.schemes
            targets = info.targets
        case .xcodeproj:
            let info = queryXcodeListJSON(arguments: ["-project", containerURL.path, "-list", "-json"], workingDir: directory)
            schemes = info.schemes
            targets = info.targets
        case .swiftPackage:
            let pkgInfo = querySwiftPackageDump(workingDir: directory)
            schemes = pkgInfo.products.isEmpty ? pkgInfo.targets : pkgInfo.products
            targets = pkgInfo.targets
        }

        let sims = includeSimulators ? queryAvailableSimulators() : []
        return WorkspaceDiscoverySummary(
            rootDirectory: directory.standardizedFileURL.path,
            kind: kind,
            containerPath: containerURL.path,
            schemes: schemes,
            targets: targets,
            availableSimulators: sims
        )
    }

    private static func queryXcodeListJSON(arguments: [String], workingDir: URL) -> (schemes: [String], targets: [String]) {
        guard let data = runCapture(
            executable: "/usr/bin/xcrun",
            arguments: ["xcodebuild"] + arguments,
            workingDir: workingDir
        ),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ([], [])
        }

        if let ws = root["workspace"] as? [String: Any] {
            let schemes = (ws["schemes"] as? [String]) ?? []
            return (schemes, [])
        }
        if let proj = root["project"] as? [String: Any] {
            let schemes = (proj["schemes"] as? [String]) ?? []
            let targets = (proj["targets"] as? [String]) ?? []
            return (schemes, targets)
        }
        return ([], [])
    }

    private static func querySwiftPackageDump(workingDir: URL) -> (name: String?, products: [String], targets: [String]) {
        guard let data = runCapture(
            executable: "/usr/bin/xcrun",
            arguments: ["swift", "package", "dump-package"],
            workingDir: workingDir
        ),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, [], [])
        }

        let pkgName = root["name"] as? String
        let products = ((root["products"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        let targets = ((root["targets"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
        return (pkgName, products, targets)
    }

    private static func queryAvailableSimulators() -> [String] {
        guard let data = runCapture(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "list", "devices", "available", "-j"],
            workingDir: URL(fileURLWithPath: "/")
        ),
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let devicesByRuntime = root["devices"] as? [String: [[String: Any]]] else {
            return []
        }

        var results: [String] = []
        for (runtime, devices) in devicesByRuntime.sorted(by: { $0.key > $1.key }) where runtime.contains("iOS") {
            let runtimeLabel = runtime.components(separatedBy: ".").last ?? runtime
            for dev in devices {
                guard (dev["isAvailable"] as? Bool) == true,
                      let name = dev["name"] as? String else { continue }
                let state = (dev["state"] as? String) ?? ""
                let suffix = state == "Booted" ? " [Booted]" : ""
                results.append("platform=iOS Simulator,name=\(name) (\(runtimeLabel))\(suffix)")
                if results.count >= 12 {
                    return results
                }
            }
        }
        return results
    }

    private static func runCapture(executable: String, arguments: [String], workingDir: URL) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.currentDirectoryURL = workingDir
        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        proc.environment = env
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 ? data : nil
        } catch {
            return nil
        }
    }
}
