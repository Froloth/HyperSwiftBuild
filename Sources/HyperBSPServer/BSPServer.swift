// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol
import HyperHostGovernor
import HyperProjectConfig

/// Native Swift Build Server Protocol (BSP v2.1) server for `sourcekit-lsp` (VS Code, Cursor, Zed, Neovim, Helix).
/// Unifies editor code intelligence (`Index.noindex/DataStore`, persistent SDK Explicit Modules, CAS flags)
/// with `hyperbuild` and accelerates `buildTarget/prepare` via `SignatureCutoffScanner` early-cutoff.
public final class HyperBSPServer: @unchecked Sendable {
    public struct TargetMetadata: Sendable, Equatable {
        public var name: String
        public var uri: String
        public var directoryURL: URL
        public var isTest: Bool
        public var dependencies: [String]
        public var sourceFiles: [URL]
        public var compilerArguments: [String]
    }

    private var workspaceRoot: URL
    private let homeDirectory: URL
    private var targetsByURI: [String: TargetMetadata] = [:]
    private var preparedSignatureHashes: [String: String] = [:]
    private var shutdownRequested = false

    public init(
        workspaceRoot: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        homeDirectory: URL = HyperPaths.homeDirectory
    ) {
        self.workspaceRoot = workspaceRoot.standardizedFileURL
        self.homeDirectory = homeDirectory
    }

    /// Runs the `Content-Length` framed JSON-RPC 2.0 loop over `stdin` / `stdout`.
    public func runStdioLoop() {
        while true {
            guard let messageData = Self.readContentLengthMessage(from: FileHandle.standardInput) else {
                break
            }
            guard let responseData = handleMessageData(messageData) else {
                if shutdownRequested {
                    break
                }
                continue
            }
            Self.writeContentLengthMessage(responseData, to: FileHandle.standardOutput)
        }
    }

    /// Processes a single JSON-RPC request/notification payload and returns an encoded JSON-RPC response (or `nil` for notifications).
    public func handleMessageData(_ data: Data) -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = json["method"] as? String else {
            return nil
        }

        let requestID = json["id"]
        let params = (json["params"] as? [String: Any]) ?? [:]

        switch method {
        case "build/initialize":
            if let rootURI = params["rootUri"] as? String,
               let url = URL(string: rootURI), url.isFileURL {
                self.workspaceRoot = url.standardizedFileURL
            }
            discoverWorkspaceTargets()
            let lspStateDir = workspaceRoot.appendingPathComponent(".hyperbuild-lsp", isDirectory: true)
            let indexStoreDir = lspStateDir.appendingPathComponent("IndexStore", isDirectory: true)
            let indexDBDir = lspStateDir.appendingPathComponent("IndexDatabase", isDirectory: true)
            try? FileManager.default.createDirectory(at: indexStoreDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: indexDBDir, withIntermediateDirectories: true)

            let result: [String: Any] = [
                "displayName": "HyperSwiftBuild BSP",
                "version": "0.5.0",
                "bspVersion": "2.1.0",
                "capabilities": [
                    "compileProvider": [
                        "languageIds": ["swift", "objective-c", "objective-cpp", "c", "cpp"]
                    ],
                    "testProvider": [
                        "languageIds": ["swift", "objective-c"]
                    ],
                    "outputPathsProvider": false
                ],
                "dataKind": "sourceKit",
                "data": [
                    "indexDatabasePath": indexDBDir.path,
                    "indexStorePath": indexStoreDir.path,
                    "outputPathsProvider": false,
                    "prepareProvider": true,
                    "sourceKitOptionsProvider": true
                ]
            ]
            return encodeResult(id: requestID, result: result)

        case "build/initialized":
            return nil

        case "workspace/waitForBuildSystemUpdates":
            return encodeResult(id: requestID, result: NSNull())

        case "workspace/buildTargets":
            if targetsByURI.isEmpty {
                discoverWorkspaceTargets()
            }
            let targetsPayload: [[String: Any]] = targetsByURI.values
                .sorted { $0.name < $1.name }
                .map { tgt in
                    [
                        "id": ["uri": tgt.uri],
                        "displayName": tgt.name,
                        "baseDirectory": tgt.directoryURL.absoluteString,
                        "tags": [tgt.isTest ? "test" : "library"],
                        "capabilities": [
                            "canCompile": true,
                            "canTest": tgt.isTest,
                            "canRun": false,
                            "canDebug": false
                        ],
                        "languageIds": ["swift", "objective-c", "objective-cpp", "c", "cpp"],
                        "dependencies": tgt.dependencies.map { ["uri": $0] }
                    ]
                }
            return encodeResult(id: requestID, result: ["targets": targetsPayload])

        case "buildTarget/sources":
            if targetsByURI.isEmpty {
                discoverWorkspaceTargets()
            }
            let reqTargets = (params["targets"] as? [[String: Any]]) ?? []
            var items: [[String: Any]] = []
            for entry in reqTargets {
                guard let uri = entry["uri"] as? String,
                      let tgt = targetsByURI[uri] else { continue }
                let sources: [[String: Any]] = if tgt.sourceFiles.isEmpty {
                    [[
                        "uri": tgt.directoryURL.absoluteString,
                        "kind": 2,
                        "generated": false
                    ]]
                } else {
                    tgt.sourceFiles.map { fileURL in
                        [
                            "uri": fileURL.absoluteString,
                            "kind": 1,
                            "generated": false
                        ]
                    }
                }
                items.append([
                    "target": ["uri": uri],
                    "sources": sources
                ])
            }
            return encodeResult(id: requestID, result: ["items": items])

        case "textDocument/sourceKitOptions":
            if targetsByURI.isEmpty {
                discoverWorkspaceTargets()
            }
            let textDoc = params["textDocument"] as? [String: Any]
            let fileURI = textDoc?["uri"] as? String
            let fileURL = fileURI.flatMap { URL(string: $0) }
            let targetObj = params["target"] as? [String: Any]
            let targetURI = targetObj?["uri"] as? String

            let args = resolveCompilerArguments(forFileURL: fileURL, targetURI: targetURI)
            let result: [String: Any] = [
                "compilerArguments": args,
                "workingDirectory": workspaceRoot.path
            ]
            return encodeResult(id: requestID, result: result)

        case "buildTarget/prepare", "buildTarget/compile":
            if targetsByURI.isEmpty {
                discoverWorkspaceTargets()
            }
            let reqTargets = (params["targets"] as? [[String: Any]]) ?? []
            var cutoffSkipped = 0
            var preparedCount = 0

            for entry in reqTargets {
                guard let uri = entry["uri"] as? String,
                      let tgt = targetsByURI[uri] else { continue }
                if let scan = try? SignatureCutoffScanner.scan(path: tgt.directoryURL) {
                    if preparedSignatureHashes[uri] == scan.apiSignatureHashHex {
                        cutoffSkipped += 1
                        continue
                    }
                    preparedSignatureHashes[uri] = scan.apiSignatureHashHex
                }
                preparedCount += 1
            }

            let result: [String: Any] = [
                "statusCode": 1, // BSP StatusCode.ok = 1
                "dataKind": "hyperbuild-prepare",
                "data": [
                    "preparedTargets": preparedCount,
                    "earlyCutoffSkippedTargets": cutoffSkipped
                ]
            ]
            return encodeResult(id: requestID, result: result)

        case "build/shutdown":
            shutdownRequested = true
            return encodeResult(id: requestID, result: NSNull())

        case "build/exit":
            shutdownRequested = true
            return nil

        default:
            if requestID != nil {
                return encodeError(id: requestID, code: -32601, message: "Method not supported by HyperBSPServer: \(method)")
            }
            return nil
        }
    }

    // MARK: - Workspace Target & Compiler Option Resolution

    public func discoverWorkspaceTargets() {
        targetsByURI.removeAll()
        let fm = FileManager.default
        let sdkPath = Self.resolveDefaultSDKPath()
        let indexStorePath = workspaceRoot.appendingPathComponent(".hyperbuild-lsp/IndexStore").path
        let persistentSDKExplicitDir = homeDirectory.appendingPathComponent("sdk-explicit-modules.noindex").path
        let persistentCASDir = homeDirectory.appendingPathComponent("llvm-cas.noindex").path
        try? fm.createDirectory(atPath: persistentSDKExplicitDir, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: persistentCASDir, withIntermediateDirectories: true)

        // 1. Check SwiftPM `Sources/` and `Tests/` layout or `swift package dump-package`
        let sourcesDir = workspaceRoot.appendingPathComponent("Sources", isDirectory: true)
        let testsDir = workspaceRoot.appendingPathComponent("Tests", isDirectory: true)

        if fm.fileExists(atPath: workspaceRoot.appendingPathComponent("Package.swift").path) {
            if let dumped = Self.dumpSwiftPackageTargets(in: workspaceRoot), !dumped.isEmpty {
                for item in dumped {
                    let uri = Self.targetURI(forName: item.name)
                    let dirURL = workspaceRoot.appendingPathComponent(item.relativePath, isDirectory: true)
                    let files = Self.collectSourceFiles(in: dirURL)
                    let swiftFiles = files.filter { $0.pathExtension == "swift" }.map(\.path)
                    var flags: [String] = [
                        "-module-name", item.name,
                        "-sdk", sdkPath,
                        "-index-store-path", indexStorePath,
                        "-I", workspaceRoot.appendingPathComponent(".build/debug/Modules").path,
                        "-F", workspaceRoot.appendingPathComponent(".build/debug").path
                    ]
                    flags.append(contentsOf: swiftFiles)
                    let depURIs = item.dependencies.map { Self.targetURI(forName: $0) }
                    targetsByURI[uri] = TargetMetadata(
                        name: item.name,
                        uri: uri,
                        directoryURL: dirURL,
                        isTest: item.isTest,
                        dependencies: depURIs,
                        sourceFiles: files,
                        compilerArguments: flags
                    )
                }
                return
            }
        }

        // 2. Xcode project / workspace or conventional directory scan fallback
        if let xcodeTargets = Self.extractXcodeBuildSettingsTargets(in: workspaceRoot, indexStorePath: indexStorePath),
           !xcodeTargets.isEmpty {
            for t in xcodeTargets {
                targetsByURI[t.uri] = t
            }
            return
        }

        // 3. Fast filesystem fallback scanning Sources/* and Tests/*
        for (parentDir, isTest) in [(sourcesDir, false), (testsDir, true)] where fm.fileExists(atPath: parentDir.path) {
            let subdirs = (try? fm.contentsOfDirectory(at: parentDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for sub in subdirs {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let name = sub.lastPathComponent
                let uri = Self.targetURI(forName: name)
                let files = Self.collectSourceFiles(in: sub)
                var flags = ["-module-name", name, "-sdk", sdkPath, "-index-store-path", indexStorePath]
                flags.append(contentsOf: files.filter { $0.pathExtension == "swift" }.map(\.path))
                targetsByURI[uri] = TargetMetadata(
                    name: name,
                    uri: uri,
                    directoryURL: sub,
                    isTest: isTest,
                    dependencies: [],
                    sourceFiles: files,
                    compilerArguments: flags
                )
            }
        }

        if targetsByURI.isEmpty {
            let fallbackName = workspaceRoot.lastPathComponent
            let uri = Self.targetURI(forName: fallbackName)
            let files = Self.collectSourceFiles(in: workspaceRoot)
            var flags = ["-module-name", fallbackName, "-sdk", sdkPath, "-index-store-path", indexStorePath]
            flags.append(contentsOf: files.filter { $0.pathExtension == "swift" }.map(\.path))
            targetsByURI[uri] = TargetMetadata(
                name: fallbackName,
                uri: uri,
                directoryURL: workspaceRoot,
                isTest: false,
                dependencies: [],
                sourceFiles: files,
                compilerArguments: flags
            )
        }
    }

    private func resolveCompilerArguments(forFileURL fileURL: URL?, targetURI: String?) -> [String] {
        if let targetURI, let tgt = targetsByURI[targetURI] {
            return specializeCompilerArguments(baseArgs: tgt.compilerArguments, fileURL: fileURL)
        }
        if let fileURL {
            let stdPath = fileURL.standardizedFileURL.path
            if let matched = targetsByURI.values.first(where: { stdPath.hasPrefix($0.directoryURL.standardizedFileURL.path + "/") }) {
                return specializeCompilerArguments(baseArgs: matched.compilerArguments, fileURL: fileURL)
            }
        }
        if let first = targetsByURI.values.first {
            return specializeCompilerArguments(baseArgs: first.compilerArguments, fileURL: fileURL)
        }
        return fileURL.map { [$0.path] } ?? []
    }

    private func specializeCompilerArguments(baseArgs: [String], fileURL: URL?) -> [String] {
        guard let fileURL else { return baseArgs }
        let ext = fileURL.pathExtension.lowercased()
        if ["c", "m", "mm", "cpp", "cc", "cxx"].contains(ext) {
            let sdkIdx = baseArgs.firstIndex(of: "-sdk")
            let sdkVal = (sdkIdx != nil && sdkIdx! + 1 < baseArgs.count) ? baseArgs[sdkIdx! + 1] : Self.resolveDefaultSDKPath()
            let idxStoreIdx = baseArgs.firstIndex(of: "-index-store-path")
            var cArgs = ["-isysroot", sdkVal]
            if let idxStoreIdx, idxStoreIdx + 1 < baseArgs.count {
                cArgs.append(contentsOf: ["-index-store-path", baseArgs[idxStoreIdx + 1]])
            }
            cArgs.append(contentsOf: ["-c", fileURL.path])
            return cArgs
        }
        if !baseArgs.contains(fileURL.path) {
            return baseArgs + [fileURL.path]
        }
        return baseArgs
    }

    public static func targetURI(forName name: String) -> String {
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
        return "hyperbuild://target/\(encoded)"
    }

    // MARK: - Discovery Helpers

    private struct DumpedSPMTarget {
        var name: String
        var relativePath: String
        var isTest: Bool
        var dependencies: [String]
    }

    private static func dumpSwiftPackageTargets(in root: URL) -> [DumpedSPMTarget]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        proc.arguments = ["swift", "package", "dump-package"]
        proc.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let targets = obj["targets"] as? [[String: Any]] else {
                return nil
            }
            return targets.compactMap { dict in
                guard let name = dict["name"] as? String else { return nil }
                let type = (dict["type"] as? String) ?? "regular"
                let isTest = (type == "test")
                let relPath = (dict["path"] as? String) ?? (isTest ? "Tests/\(name)" : "Sources/\(name)")
                let rawDeps = (dict["dependencies"] as? [[String: Any]]) ?? []
                let deps: [String] = rawDeps.compactMap { dep in
                    if let byName = dep["byName"] as? [Any?], let first = byName.first as? String {
                        return first
                    }
                    if let targetArr = dep["target"] as? [Any?], let first = targetArr.first as? String {
                        return first
                    }
                    return nil
                }
                return DumpedSPMTarget(name: name, relativePath: relPath, isTest: isTest, dependencies: deps)
            }
        } catch {
            return nil
        }
    }

    private static func extractXcodeBuildSettingsTargets(in root: URL, indexStorePath: String) -> [TargetMetadata]? {
        guard let detected = WorkspaceDiscovery.detectContainer(in: root),
              detected.kind == .xcworkspace || detected.kind == .xcodeproj else {
            return nil
        }
        let cfg = HyperResolvedConfig.load(startingAt: root)
        var cmdArgs = ["xcodebuild"]
        if detected.kind == .xcworkspace {
            cmdArgs.append(contentsOf: ["-workspace", detected.path.path])
        } else {
            cmdArgs.append(contentsOf: ["-project", detected.path.path])
        }
        if let scheme = cfg.defaultScheme ?? WorkspaceDiscovery.inspect(directory: root)?.schemes.first {
            cmdArgs.append(contentsOf: ["-scheme", scheme])
        }
        cmdArgs.append(contentsOf: ["-showBuildSettings", "-json"])

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        proc.arguments = cmdArgs
        proc.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                return nil
            }
            var results: [TargetMetadata] = []
            for entry in arr {
                guard let targetName = entry["target"] as? String,
                      let settings = entry["buildSettings"] as? [String: Any] else { continue }
                let srcRoot = (settings["SRCROOT"] as? String) ?? root.path
                let sdkRoot = (settings["SDKROOT"] as? String) ?? resolveDefaultSDKPath()
                let moduleName = (settings["PRODUCT_MODULE_NAME"] as? String) ?? targetName.replacingOccurrences(of: "-", with: "_")
                let arch = ((settings["ARCHS"] as? String)?.split(separator: " ").first).map(String.init) ?? "arm64"
                let platform = (settings["PLATFORM_NAME"] as? String) ?? "macosx"
                let deployTarget: String
                let triple: String
                if platform.contains("iphonesimulator") {
                    deployTarget = (settings["IPHONEOS_DEPLOYMENT_TARGET"] as? String) ?? "18.0"
                    triple = "\(arch)-apple-ios\(deployTarget)-simulator"
                } else if platform.contains("iphoneos") {
                    deployTarget = (settings["IPHONEOS_DEPLOYMENT_TARGET"] as? String) ?? "18.0"
                    triple = "\(arch)-apple-ios\(deployTarget)"
                } else {
                    deployTarget = (settings["MACOSX_DEPLOYMENT_TARGET"] as? String) ?? "15.0"
                    triple = "\(arch)-apple-macosx\(deployTarget)"
                }

                let targetDir = URL(fileURLWithPath: srcRoot, isDirectory: true)
                let files = collectSourceFiles(in: targetDir)
                var flags = [
                    "-module-name", moduleName,
                    "-target", triple,
                    "-sdk", sdkRoot,
                    "-index-store-path", indexStorePath
                ]
                if let builtProductsDir = settings["BUILT_PRODUCTS_DIR"] as? String {
                    flags.append(contentsOf: ["-F", builtProductsDir, "-I", builtProductsDir])
                }
                flags.append(contentsOf: files.filter { $0.pathExtension == "swift" }.map(\.path))
                let isTest = ((settings["WRAPPER_EXTENSION"] as? String) == "xctest")
                let uri = targetURI(forName: targetName)
                results.append(TargetMetadata(
                    name: targetName,
                    uri: uri,
                    directoryURL: targetDir,
                    isTest: isTest,
                    dependencies: [],
                    sourceFiles: files,
                    compilerArguments: flags
                ))
            }
            return results
        } catch {
            return nil
        }
    }

    private static func collectSourceFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        let exts: Set<String> = ["swift", "m", "mm", "c", "cpp", "cc", "h", "hpp"]
        var collected: [URL] = []
        while let item = enumerator.nextObject() as? URL {
            let path = item.path
            if path.contains("/.build/") || path.contains("/DerivedData/") {
                continue
            }
            if exts.contains(item.pathExtension.lowercased()),
               let vals = try? item.resourceValues(forKeys: [.isRegularFileKey]),
               vals.isRegularFile == true {
                collected.append(item.standardizedFileURL)
            }
        }
        collected.sort { $0.path < $1.path }
        return collected
    }

    private static func resolveDefaultSDKPath() -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        proc.arguments = ["--show-sdk-path"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let str = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !str.isEmpty {
                return str
            }
        }
        return "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    }

    // MARK: - JSON-RPC 2.0 Content-Length Framing

    public static func readContentLengthMessage(from handle: FileHandle) -> Data? {
        var headerBuffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        while true {
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else {
                return nil
            }
            headerBuffer.append(byte)
            if headerBuffer.count >= 4 && headerBuffer.suffix(4) == delimiter {
                break
            }
            if headerBuffer.count > 8192 {
                return nil
            }
        }

        let headerStr = String(decoding: headerBuffer, as: UTF8.self)
        var contentLength: Int?
        for line in headerStr.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                contentLength = Int(val)
            }
        }
        guard let length = contentLength, length > 0 else {
            return nil
        }

        var body = Data()
        body.reserveCapacity(length)
        while body.count < length {
            let remaining = length - body.count
            guard let chunk = try? handle.read(upToCount: remaining), !chunk.isEmpty else {
                return nil
            }
            body.append(chunk)
        }
        return body
    }

    public static func writeContentLengthMessage(_ payload: Data, to handle: FileHandle) {
        let header = Data("Content-Length: \(payload.count)\r\n\r\n".utf8)
        handle.write(header)
        handle.write(payload)
    }

    private func encodeResult(id: Any?, result: Any) -> Data? {
        guard let id else { return nil }
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    private func encodeError(id: Any?, code: Int, message: String) -> Data? {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": [
                "code": code,
                "message": message
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }
}
