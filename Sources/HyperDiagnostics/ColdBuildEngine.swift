// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Darwin
import Foundation
import HyperCASProtocol
import HyperHostGovernor
import HyperProjectConfig
import HyperStorageEngine

// MARK: - 1. Toolchain, Apple SDK & External Dependency Pre-Warming (`hyperbuild warmup`)

public struct WarmupOptions: Sendable {
    public var workingDirectory: URL
    public var socketPath: String
    public var hyperbuildBinaryPath: String
    public var platforms: [String] // e.g. ["macosx", "iphonesimulator"]
    public var sdkOnly: Bool
    public var resolveDependencies: Bool
    public var quiet: Bool

    public init(
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        socketPath: String = HyperPaths.defaultSocketPath,
        hyperbuildBinaryPath: String = CommandLine.arguments.first ?? "/usr/local/bin/hyperbuild",
        platforms: [String] = [],
        sdkOnly: Bool = false,
        resolveDependencies: Bool = true,
        quiet: Bool = false
    ) {
        self.workingDirectory = workingDirectory
        self.socketPath = socketPath
        self.hyperbuildBinaryPath = hyperbuildBinaryPath
        self.platforms = platforms
        self.sdkOnly = sdkOnly
        self.resolveDependencies = resolveDependencies
        self.quiet = quiet
    }
}

public struct WarmupExecutionReport: Codable, Sendable, Equatable {
    public var warmedPlatforms: [String]
    public var sdkStatCacheFilesCount: Int
    public var sdkExplicitModuleFilesCount: Int
    public var clangModuleCacheFilesCount: Int
    public var newCASObjectsPopulated: Int
    public var totalCASStoredBytes: Int64
    public var resolvedExternalDependencies: Bool
    public var durationSeconds: Double

    public init(
        warmedPlatforms: [String],
        sdkStatCacheFilesCount: Int,
        sdkExplicitModuleFilesCount: Int,
        clangModuleCacheFilesCount: Int,
        newCASObjectsPopulated: Int,
        totalCASStoredBytes: Int64,
        resolvedExternalDependencies: Bool,
        durationSeconds: Double
    ) {
        self.warmedPlatforms = warmedPlatforms
        self.sdkStatCacheFilesCount = sdkStatCacheFilesCount
        self.sdkExplicitModuleFilesCount = sdkExplicitModuleFilesCount
        self.clangModuleCacheFilesCount = clangModuleCacheFilesCount
        self.newCASObjectsPopulated = newCASObjectsPopulated
        self.totalCASStoredBytes = totalCASStoredBytes
        self.resolvedExternalDependencies = resolvedExternalDependencies
        self.durationSeconds = durationSeconds
    }
}

public enum HyperToolchainWarmup {
    public static func execute(_ options: WarmupOptions) async throws -> WarmupExecutionReport {
        let start = ContinuousClock.now
        let cfg = HyperResolvedConfig.load(startingAt: options.workingDirectory)
        let cacheMode: CacheSyncMode = cfg.remoteHub != nil && cfg.cacheMode == .localOnly ? .readOnly : cfg.cacheMode

        try await HyperBuildOrchestrator.ensureDaemonRunning(
            socketPath: options.socketPath,
            hyperbuildBinaryPath: options.hyperbuildBinaryPath,
            remoteHubArg: cfg.remoteHub,
            remoteToken: cfg.bearerToken,
            maxStorageGBArg: cfg.maxSizeGB.map { String($0) },
            l3DirArg: cfg.l3Dir,
            cacheMode: cacheMode
        )

        let beforeStats = try? await HyperBuildOrchestrator.fetchStats(endpoint: .unixSocket(options.socketPath))
        let targetPlatforms = resolveTargetPlatforms(options: options)

        var succeededPlatforms: [String] = []
        for platform in targetPlatforms {
            if !options.quiet {
                print("[hyperbuild:warmup] Pre-warming Apple SDK explicit modules & stat caches for '\(platform)'...")
            }
            if try await warmupAppleSDKPlatform(platform: platform, options: options) {
                succeededPlatforms.append(platform)
            }
        }

        var didResolveDeps = false
        if !options.sdkOnly && options.resolveDependencies {
            didResolveDeps = resolveProjectExternalDependencies(workingDirectory: options.workingDirectory, quiet: options.quiet)
        }

        // Flush L0 write-behind queue so all pre-warmed artifacts are anchored on disk
        let client = HyperGRPCClient(endpoint: .unixSocket(options.socketPath))
        _ = try? await client.unaryCall(path: HyperGRPCPath.controlFlush, requestProtobuf: Data(), timeoutSeconds: 15)
        let afterStats = try? await HyperBuildOrchestrator.fetchStats(client: client)
        await client.shutdown()

        let l1Home = URL(fileURLWithPath: options.socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let statCount = countFilesRecursively(in: l1Home.appendingPathComponent("sdk-stat-caches", isDirectory: true))
        let explicitCount = countFilesRecursively(in: l1Home.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true))
        let clangModCount = countFilesRecursively(in: l1Home.appendingPathComponent("clang-module-cache.noindex", isDirectory: true))

        let newCAS = max(0, (afterStats?.casPuts ?? 0) - (beforeStats?.casPuts ?? 0))
        let totalBytes = afterStats?.bytesStoredUnique ?? 0

        let elapsed = ContinuousClock.now - start
        let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        if !options.quiet {
            print(String(
                format: "[hyperbuild:warmup] Completed in %.2fs | Platforms: %@ | SDK stat caches: %d | Explicit modules: %d | CAS objects seeded: +%d (%@ total)",
                secs,
                succeededPlatforms.joined(separator: ", "),
                statCount,
                explicitCount,
                newCAS,
                HyperBuildOrchestrator.formatBytes(totalBytes)
            ))
        }

        return WarmupExecutionReport(
            warmedPlatforms: succeededPlatforms,
            sdkStatCacheFilesCount: statCount,
            sdkExplicitModuleFilesCount: explicitCount,
            clangModuleCacheFilesCount: clangModCount,
            newCASObjectsPopulated: newCAS,
            totalCASStoredBytes: totalBytes,
            resolvedExternalDependencies: didResolveDeps,
            durationSeconds: secs
        )
    }

    private static func resolveTargetPlatforms(options: WarmupOptions) -> [String] {
        if !options.platforms.isEmpty {
            return options.platforms
        }
        if let container = WorkspaceDiscovery.detectContainer(in: options.workingDirectory) {
            switch container.kind {
            case .xcworkspace, .xcodeproj:
                // Warm both macOS host tools/macros and iOS Simulator SDK if available
                if isSDKAvailable("iphonesimulator") {
                    return ["macosx", "iphonesimulator"]
                }
                return ["macosx"]
            case .swiftPackage:
                return ["macosx"]
            }
        }
        return ["macosx"]
    }

    private static func isSDKAvailable(_ sdk: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["--sdk", sdk, "--show-sdk-path"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private static func warmupAppleSDKPlatform(platform: String, options: WarmupOptions) async throws -> Bool {
        guard isSDKAvailable(platform) else { return false }

        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: "/private/tmp/hb-warmup-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let ddDir = tempDir.appendingPathComponent("dd", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Create a minimal Xcode project bundle (.xcodeproj/project.pbxproj) with Swift + Clang SDK umbrella imports
        // so SWBBuildService populates SDKStatCaches, SDK_EXPLICIT_MODULES_OUTPUT_PATH, MODULE_CACHE_DIR, and LLVM CAS!
        let projDir = tempDir.appendingPathComponent("SDKWarmup.xcodeproj", isDirectory: true)
        let srcDir = tempDir.appendingPathComponent("Sources", isDirectory: true)
        try fm.createDirectory(at: projDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let isIOS = platform.contains("iphone")
        let uiImport = isIOS ? "import UIKit" : "import AppKit"
        let sdkRoot = isIOS ? "iphoneos" : "macosx"
        let destination = (platform == "iphonesimulator")
            ? "generic/platform=iOS Simulator"
            : (platform == "iphoneos" ? "generic/platform=iOS" : "platform=macOS,arch=arm64")

        let swiftSource = """
        import Foundation
        import Combine
        import CoreGraphics
        import Security
        import OSLog
        import UniformTypeIdentifiers
        import SwiftUI
        \(uiImport)

        public struct HyperSDKWarmupSeed {
            public static func ping() -> String {
                Logger(subsystem: "hyperbuild", category: "warmup").debug("seed")
                return UUID().uuidString
            }
        }
        """
        try swiftSource.write(to: srcDir.appendingPathComponent("WarmupSeed.swift"), atomically: true, encoding: .utf8)

        let objcSource = """
        #import <Foundation/Foundation.h>
        #import <CoreGraphics/CoreGraphics.h>
        #import <Security/Security.h>

        NSString *HyperClangWarmupPing(void) {
            return [[NSUUID UUID] UUIDString];
        }
        """
        try objcSource.write(to: srcDir.appendingPathComponent("ClangSeed.m"), atomically: true, encoding: .utf8)

        let deployKey = isIOS ? "IPHONEOS_DEPLOYMENT_TARGET = 17.0;" : "MACOSX_DEPLOYMENT_TARGET = 15.0;"
        let pbxproj = generateMinimalStaticLibPbxproj(sdkRoot: sdkRoot, deploymentSetting: deployKey)
        try pbxproj.write(to: projDir.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)

        let schemesDir = projDir.appendingPathComponent("xcshareddata/xcschemes", isDirectory: true)
        try fm.createDirectory(at: schemesDir, withIntermediateDirectories: true)
        let xcscheme = generateMinimalSharedScheme()
        try xcscheme.write(to: schemesDir.appendingPathComponent("SDKWarmup.xcscheme"), atomically: true, encoding: .utf8)

        let req = HyperBuildRequestOptions(
            action: "build",
            socketPath: options.socketPath,
            workingDirectory: tempDir,
            requestedProfile: .fast,
            outputFormat: .json,
            forceExplicitClang: true,
            fastColdOverride: true,
            passthroughArgs: [
                "-project", projDir.path,
                "-scheme", "SDKWarmup",
                "-configuration", "Release",
                "-destination", destination,
                "-derivedDataPath", ddDir.path,
                "CODE_SIGNING_ALLOWED=NO",
                "build"
            ],
            hyperbuildBinaryPath: options.hyperbuildBinaryPath,
            quietSubprocessOutput: true
        )
        let report = try await HyperBuildOrchestrator.execute(req)
        return report.succeeded
    }

    private static func resolveProjectExternalDependencies(workingDirectory: URL, quiet: Bool) -> Bool {
        guard let container = WorkspaceDiscovery.detectContainer(in: workingDirectory) else {
            return false
        }
        let proc = Process()
        proc.currentDirectoryURL = workingDirectory
        if quiet {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }
        switch container.kind {
        case .xcworkspace:
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = ["xcodebuild", "-workspace", container.path.path, "-resolvePackageDependencies"]
        case .xcodeproj:
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = ["xcodebuild", "-project", container.path.path, "-resolvePackageDependencies"]
        case .swiftPackage:
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = ["swift", "package", "resolve"]
        }
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func countFilesRecursively(in dir: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return 0
        }
        var count = 0
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                count += 1
            }
        }
        return count
    }

    private static func generateMinimalStaticLibPbxproj(sdkRoot: String, deploymentSetting: String) -> String {
        """
        // !$*UTF8*$!
        {
            archiveVersion = 1;
            classes = {};
            objectVersion = 56;
            objects = {
                100000000000000000000001 = {isa = PBXBuildFile; fileRef = 100000000000000000000002; };
                100000000000000000000011 = {isa = PBXBuildFile; fileRef = 100000000000000000000012; };
                100000000000000000000002 = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = Sources/WarmupSeed.swift; sourceTree = "<group>"; };
                100000000000000000000012 = {isa = PBXFileReference; lastKnownFileType = sourcecode.c.objc; path = Sources/ClangSeed.m; sourceTree = "<group>"; };
                100000000000000000000003 = {isa = PBXFileReference; explicitFileType = archive.ar; includeInIndex = 0; path = libSDKWarmup.a; sourceTree = BUILT_PRODUCTS_DIR; };
                100000000000000000000004 = {
                    isa = PBXGroup;
                    children = (100000000000000000000002, 100000000000000000000012, 100000000000000000000003);
                    sourceTree = "<group>";
                };
                100000000000000000000005 = {
                    isa = PBXSourcesBuildPhase;
                    buildActionMask = 2147483647;
                    files = (100000000000000000000001, 100000000000000000000011);
                    runOnlyForDeploymentPostprocessing = 0;
                };
                100000000000000000000006 = {
                    isa = PBXNativeTarget;
                    buildConfigurationList = 100000000000000000000007;
                    buildPhases = (100000000000000000000005);
                    buildRules = ();
                    dependencies = ();
                    name = SDKWarmup;
                    productName = SDKWarmup;
                    productReference = 100000000000000000000003;
                    productType = "com.apple.product-type.library.static";
                };
                100000000000000000000008 = {
                    isa = XCBuildConfiguration;
                    buildSettings = {
                        CLANG_ENABLE_MODULES = YES;
                        PRODUCT_NAME = "$(TARGET_NAME)";
                        SDKROOT = \(sdkRoot);
                        SWIFT_VERSION = 6.0;
                        \(deploymentSetting)
                    };
                    name = Release;
                };
                100000000000000000000007 = {
                    isa = XCConfigurationList;
                    buildConfigurations = (100000000000000000000008);
                    defaultConfigurationIsVisible = 0;
                    defaultConfigurationName = Release;
                };
                100000000000000000000009 = {
                    isa = PBXProject;
                    buildConfigurationList = 100000000000000000000007;
                    compatibilityVersion = "Xcode 15.0";
                    mainGroup = 100000000000000000000004;
                    projectDirPath = "";
                    projectRoot = "";
                    targets = (100000000000000000000006);
                };
            };
            rootObject = 100000000000000000000009;
        }
        """
    }

    private static func generateMinimalSharedScheme() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme LastUpgradeVersion = "1600" version = "1.7">
           <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
              <BuildActionEntries>
                 <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
                    <BuildableReference
                       BuildableIdentifier = "primary"
                       BlueprintIdentifier = "100000000000000000000006"
                       BuildableName = "libSDKWarmup.a"
                       BlueprintName = "SDKWarmup"
                       ReferencedContainer = "container:SDKWarmup.xcodeproj">
                    </BuildableReference>
                 </BuildActionEntry>
              </BuildActionEntries>
           </BuildAction>
        </Scheme>
        """
    }
}

// MARK: - 2. Content-Addressed Run-Script Phase Memoizer (`hyperbuild script-cache`)

public struct ScriptCacheManifest: Codable, Sendable, Equatable {
    public var phaseName: String
    public var stdoutText: String
    public var stderrText: String
    public var outputFiles: [String: Data] // declared output index key -> CASDataID.id

    public init(phaseName: String, stdoutText: String, stderrText: String, outputFiles: [String: Data]) {
        self.phaseName = phaseName
        self.stdoutText = stdoutText
        self.stderrText = stderrText
        self.outputFiles = outputFiles
    }
}

public enum HyperScriptMemoizer {
    public struct ExecutionOutcome: Sendable, Equatable {
        public var exitCode: Int32
        public var cacheHit: Bool
        public var actionKeyHex: String
    }

    /// Executes or replays a deterministic Run Script phase (`SwiftLint`, `SwiftGen`, `Mockolo`, `Protobuf`, etc.)
    /// backed by `TieredCASStore` + APFS zero-copy output materialization.
    /// Automatically ingests Xcode's `SCRIPT_INPUT_FILE_*` and `SCRIPT_OUTPUT_FILE_*` environment variables when present!
    public static func runMemoized(
        phaseName: String,
        declaredInputs: [String],
        declaredOutputs: [String],
        command: [String],
        socketPath: String = HyperPaths.defaultSocketPath,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> ExecutionOutcome {
        guard !command.isEmpty else {
            throw NSError(domain: "HyperScriptMemoizer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing command to execute"])
        }

        let allInputs = mergeXcodeScriptPaths(explicit: declaredInputs, prefix: "SCRIPT_INPUT_FILE", env: environment)
        let allOutputs = mergeXcodeScriptPaths(explicit: declaredOutputs, prefix: "SCRIPT_OUTPUT_FILE", env: environment)

        let actionKey = try computeScriptActionKey(
            phaseName: phaseName,
            command: command,
            inputs: allInputs,
            outputsCount: allOutputs.count,
            workingDirectory: workingDirectory
        )
        let keyHex = actionKey.map { String(format: "%02x", $0) }.joined()

        guard FileManager.default.fileExists(atPath: socketPath) else {
            let code = try runDirectCommand(command: command, workingDirectory: workingDirectory, environment: environment)
            return ExecutionOutcome(exitCode: code, cacheHit: false, actionKeyHex: keyHex)
        }

        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))

        // 1. Query KeyValueDB for memoized script result
        if let kvRaw = try? await client.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        ),
           let kvResp = try? KVGetValueResponse.decodeProto(kvRaw),
           kvResp.outcome == .success,
           case .value(let kvVal) = kvResp.contents,
           let manifestRaw = kvVal.entries["script_manifest"],
           let manifest = try? JSONDecoder().decode(ScriptCacheManifest.self, from: manifestRaw) {
            if try await materializeOutputs(manifest: manifest, outputs: allOutputs, workingDirectory: workingDirectory, client: client) {
                if !manifest.stdoutText.isEmpty {
                    FileHandle.standardOutput.write(Data(manifest.stdoutText.utf8))
                }
                if !manifest.stderrText.isEmpty {
                    FileHandle.standardError.write(Data(manifest.stderrText.utf8))
                }
                await client.shutdown()
                return ExecutionOutcome(exitCode: 0, cacheHit: true, actionKeyHex: keyHex)
            }
        }

        // 2. Cache Miss: run command once, stream/capture output, and persist artifacts into CAS on exit 0
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = command
        proc.currentDirectoryURL = workingDirectory
        proc.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        if !outData.isEmpty { FileHandle.standardOutput.write(outData) }
        if !errData.isEmpty { FileHandle.standardError.write(errData) }

        let code = proc.terminationStatus
        if code == 0 {
            var storedOutputs: [String: Data] = [:]
            for (idx, rawOut) in allOutputs.enumerated() {
                let outURL = resolveURL(rawOut, base: workingDirectory)
                if FileManager.default.fileExists(atPath: outURL.path) {
                    let saveReq = CASSaveRequest(data: CASBlob(blob: CASBytes(contents: .filePath(outURL.path))))
                    if let respRaw = try? await client.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: saveReq.encodeProto()),
                       let resp = try? CASSaveResponse.decodeProto(respRaw),
                       case .casID(let id) = resp.contents {
                        storedOutputs["out_\(idx)"] = id.id
                    }
                }
            }

            // Ensure every declared output existed before committing manifest
            if storedOutputs.count == allOutputs.count {
                let manifest = ScriptCacheManifest(
                    phaseName: phaseName,
                    stdoutText: String(decoding: outData, as: UTF8.self),
                    stderrText: String(decoding: errData, as: UTF8.self),
                    outputFiles: storedOutputs
                )
                if let encoded = try? JSONEncoder().encode(manifest) {
                    let putReq = KVPutValueRequest(key: actionKey, value: KVValue(entries: ["script_manifest": encoded]))
                    _ = try? await client.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: putReq.encodeProto())
                }
            }
        }

        await client.shutdown()
        return ExecutionOutcome(exitCode: code, cacheHit: false, actionKeyHex: keyHex)
    }

    private static func materializeOutputs(
        manifest: ScriptCacheManifest,
        outputs: [String],
        workingDirectory: URL,
        client: HyperGRPCClient
    ) async throws -> Bool {
        guard manifest.outputFiles.count == outputs.count else { return false }
        let fm = FileManager.default
        for (idx, rawOut) in outputs.enumerated() {
            guard let idBytes = manifest.outputFiles["out_\(idx)"] else { return false }
            let loadReq = CASLoadRequest(casID: CASDataID(id: idBytes), writeToDisk: true)
            let respRaw = try await client.unaryCall(path: HyperGRPCPath.casLoad, requestProtobuf: loadReq.encodeProto())
            let resp = try CASLoadResponse.decodeProto(respRaw)
            guard resp.outcome == .success, case .data(let blob) = resp.contents else { return false }

            let dstURL = resolveURL(rawOut, base: workingDirectory)
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }

            switch blob.blob.contents {
            case .filePath(let stagedPath):
                if Darwin.clonefile(stagedPath, dstURL.path, 0) != 0 {
                    try fm.copyItem(atPath: stagedPath, toPath: dstURL.path)
                }
                try? fm.removeItem(atPath: stagedPath)
            case .data(let inlineData):
                try inlineData.write(to: dstURL, options: .atomic)
            case .none:
                return false
            }
        }
        return true
    }

    private static func mergeXcodeScriptPaths(explicit: [String], prefix: String, env: [String: String]) -> [String] {
        var result = explicit
        if let countStr = env["\(prefix)_COUNT"], let count = Int(countStr), count > 0 {
            for i in 0 ..< count {
                if let p = env["\(prefix)_\(i)"], !p.isEmpty {
                    result.append(p)
                }
            }
        }
        if let listCountStr = env["\(prefix)_LIST_COUNT"], let listCount = Int(listCountStr), listCount > 0 {
            for i in 0 ..< listCount {
                if let listPath = env["\(prefix)_LIST_\(i)"],
                   let content = try? String(contentsOfFile: listPath, encoding: .utf8) {
                    for line in content.components(separatedBy: .newlines) {
                        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                            result.append(trimmed)
                        }
                    }
                }
            }
        }
        return result
    }

    private static func computeScriptActionKey(
        phaseName: String,
        command: [String],
        inputs: [String],
        outputsCount: Int,
        workingDirectory: URL
    ) throws -> Data {
        var hasher = SHA256()
        hasher.update(data: Data("hb-script-v1:\(phaseName):out=\(outputsCount):".utf8))
        for tok in command {
            let normalized = tok.replacingOccurrences(of: workingDirectory.standardizedFileURL.path, with: "/^ws")
            hasher.update(data: Data("\(normalized)\0".utf8))
        }

        let fm = FileManager.default
        for rawInput in inputs.sorted() {
            let inputURL = resolveURL(rawInput, base: workingDirectory)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: inputURL.path, isDirectory: &isDir) {
                if isDir.boolValue {
                    let files = collectSortedFiles(under: inputURL)
                    for f in files {
                        let rel = f.path.replacingOccurrences(of: inputURL.path, with: "")
                        hasher.update(data: Data("F:\(rel):".utf8))
                        if let mapped = try? Data(contentsOf: f, options: .mappedIfSafe) {
                            let d = SHA256.hash(data: mapped)
                            hasher.update(data: Data(d))
                        }
                    }
                } else {
                    hasher.update(data: Data("S:\(inputURL.lastPathComponent):".utf8))
                    if let mapped = try? Data(contentsOf: inputURL, options: .mappedIfSafe) {
                        let d = SHA256.hash(data: mapped)
                        hasher.update(data: Data(d))
                    }
                }
            } else {
                hasher.update(data: Data("MISSING:\(inputURL.lastPathComponent)\0".utf8))
            }
        }
        return Data(hasher.finalize())
    }

    private static func collectSortedFiles(under root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let u as URL in enumerator {
            if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                urls.append(u)
            }
        }
        return urls.sorted { $0.path < $1.path }
    }

    private static func resolveURL(_ raw: String, base: URL) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        return base.appendingPathComponent(raw).standardizedFileURL
    }

    private static func runDirectCommand(command: [String], workingDirectory: URL, environment: [String: String]) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = command
        proc.currentDirectoryURL = workingDirectory
        proc.environment = environment
        proc.standardOutput = FileHandle.standardOutput
        proc.standardError = FileHandle.standardError
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }
}
