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

public struct HyperBuildRequestOptions: Sendable {
    public var action: String // "build" or "test"
    public var socketPath: String
    public var workingDirectory: URL
    public var requestedProfile: BuildProfile
    public var outputFormat: OutputFormat
    public var remoteHubOverride: String?
    public var remoteTokenOverride: String?
    public var maxStorageGBOverride: String?
    public var l3DirOverride: String?
    public var cacheModeOverride: CacheSyncMode?
    public var useSharedScanner: Bool
    public var forceExplicitClang: Bool
    public var fastColdOverride: Bool?
    public var adaptiveWMOThreadsOverride: Bool?
    public var distributedCompileOverride: Bool?
    public var explicitDisableIndexStore: Bool?
    public var explicitEnableWholeModule: Bool?
    public var enableActoolCacheOverride: Bool?
    public var enableIbtoolCacheOverride: Bool?
    public var persistDerivedCachesOverride: Bool?
    public var onlyTesting: [String]
    public var skipTesting: [String]
    public var passthroughArgs: [String]
    public var hyperbuildBinaryPath: String
    public var quietSubprocessOutput: Bool

    public init(
        action: String = "build",
        socketPath: String = HyperPaths.defaultSocketPath,
        workingDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        requestedProfile: BuildProfile = .auto,
        outputFormat: OutputFormat = .human,
        remoteHubOverride: String? = nil,
        remoteTokenOverride: String? = nil,
        maxStorageGBOverride: String? = nil,
        l3DirOverride: String? = nil,
        cacheModeOverride: CacheSyncMode? = nil,
        useSharedScanner: Bool = true,
        forceExplicitClang: Bool = false,
        fastColdOverride: Bool? = nil,
        adaptiveWMOThreadsOverride: Bool? = nil,
        distributedCompileOverride: Bool? = nil,
        explicitDisableIndexStore: Bool? = nil,
        explicitEnableWholeModule: Bool? = nil,
        enableActoolCacheOverride: Bool? = nil,
        enableIbtoolCacheOverride: Bool? = nil,
        persistDerivedCachesOverride: Bool? = nil,
        onlyTesting: [String] = [],
        skipTesting: [String] = [],
        passthroughArgs: [String] = [],
        hyperbuildBinaryPath: String = CommandLine.arguments.first ?? "/usr/local/bin/hyperbuild",
        quietSubprocessOutput: Bool = false
    ) {
        self.action = action
        self.socketPath = socketPath
        self.workingDirectory = workingDirectory
        self.requestedProfile = requestedProfile
        self.outputFormat = outputFormat
        self.remoteHubOverride = remoteHubOverride
        self.remoteTokenOverride = remoteTokenOverride
        self.maxStorageGBOverride = maxStorageGBArgSanitized(maxStorageGBOverride)
        self.l3DirOverride = l3DirOverride
        self.cacheModeOverride = cacheModeOverride
        self.useSharedScanner = useSharedScanner
        self.forceExplicitClang = forceExplicitClang
        self.fastColdOverride = fastColdOverride
        self.adaptiveWMOThreadsOverride = adaptiveWMOThreadsOverride
        self.distributedCompileOverride = distributedCompileOverride
        self.explicitDisableIndexStore = explicitDisableIndexStore
        self.explicitEnableWholeModule = explicitEnableWholeModule
        self.enableActoolCacheOverride = enableActoolCacheOverride
        self.enableIbtoolCacheOverride = enableIbtoolCacheOverride
        self.persistDerivedCachesOverride = persistDerivedCachesOverride
        self.onlyTesting = onlyTesting
        self.skipTesting = skipTesting
        self.passthroughArgs = passthroughArgs
        self.hyperbuildBinaryPath = hyperbuildBinaryPath
        self.quietSubprocessOutput = quietSubprocessOutput
    }
}

private func maxStorageGBArgSanitized(_ v: String?) -> String? { v }

/// Shared build & test execution orchestrator powering `hyperbuild build`, `hyperbuild test`,
/// transparent `xcodebuild` PATH shims, and `hyperbuild mcp` agent tools.
public enum HyperBuildOrchestrator {
    /// Complete set of `xcodebuild` metadata/export query flags that must immediately bypass compilation wrappers
    /// so external tools (SweetPad, `xcodebuild.nvim`, Fastlane, Tuist, xcbeautify, SourceKit) parse native output verbatim.
    public static let passthroughOnlyFlags: Set<String> = [
        "-exportArchive",
        "-exportNotarizedApp",
        "-list",
        "-showBuildSettings",
        "-showBuildSettingsForIndex",
        "-showdestinations",
        "-version",
        "-usage",
        "-help",
        "-checkFirstLaunchStatus",
        "-resolvePackageDependencies",
        "-create-xcframework",
        "-find",
        "-find-executable",
        "-find-library",
        "-sdk"
    ]

    public static func isMetadataPassthroughInvocation(_ args: [String]) -> Bool {
        if args.count == 1 && args[0] == "-sdk" {
            return true
        }
        let nonSdkFlags = passthroughOnlyFlags.subtracting(["-sdk"])
        return !nonSdkFlags.isDisjoint(with: args)
    }

    public static func runPassthroughXcodebuild(args: [String], workingDirectory: URL) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["xcodebuild"] + args
        p.currentDirectoryURL = workingDirectory
        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        p.environment = env
        p.standardOutput = FileHandle.standardOutput
        p.standardError = FileHandle.standardError
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    public static func execute(_ options: HyperBuildRequestOptions) async throws -> BuildExecutionReport {
        let resolvedCfg = HyperResolvedConfig.load(startingAt: options.workingDirectory)
        let remoteHub = options.remoteHubOverride ?? resolvedCfg.remoteHub
        let remoteToken = options.remoteTokenOverride ?? resolvedCfg.bearerToken
        let cacheMode: CacheSyncMode = options.cacheModeOverride
            ?? (remoteHub != nil && resolvedCfg.cacheMode == .localOnly ? .readOnly : resolvedCfg.cacheMode)
        let effectiveMaxGB: Double? = {
            if let raw = options.maxStorageGBOverride, let parsed = Double(raw) {
                return parsed > 0 ? parsed : nil
            }
            if let cfgMax = resolvedCfg.maxSizeGB {
                return cfgMax > 0 ? cfgMax : nil
            }
            return HyperResolvedConfig.defaultLocalMaxSizeGB
        }()
        let maxSizeGB = effectiveMaxGB.map { String($0) }
        let l3Dir = options.l3DirOverride ?? resolvedCfg.l3Dir
        let useRemoteCASService = (cacheMode != .localOnly) || (remoteHub != nil) || (l3Dir != nil)

        let profile = options.requestedProfile.resolved(
            xcodeArgs: options.passthroughArgs,
            configuredDefault: resolvedCfg.defaultProfile
        )
        var plan = ProfileSettingsPlan.make(for: profile, config: resolvedCfg)
        if let fastCold = options.fastColdOverride {
            if fastCold {
                plan.applyFastColdOverrides()
            } else {
                plan.fastColdVerification = false
                plan.skipDsymGeneration = false
                plan.skipAppIntentsMetadata = false
                plan.eagerLinking = false
            }
        }
        if let adaptive = options.adaptiveWMOThreadsOverride { plan.adaptiveWMOThreads = adaptive }
        if let dist = options.distributedCompileOverride { plan.distributedCompile = dist }
        if let dIdx = options.explicitDisableIndexStore { plan.disableIndexStore = dIdx }
        if let eWMO = options.explicitEnableWholeModule {
            plan.forceWholeModule = eWMO
            if !eWMO { plan.enableParallelWMO = false }
        }
        if let ac = options.enableActoolCacheOverride { plan.enableActoolCache = ac }
        if let ib = options.enableIbtoolCacheOverride { plan.enableIbtoolCache = ib }
        if let pd = options.persistDerivedCachesOverride { plan.persistDerivedCaches = pd }

        try await ensureDaemonRunning(
            socketPath: options.socketPath,
            hyperbuildBinaryPath: options.hyperbuildBinaryPath,
            remoteHubArg: remoteHub,
            remoteToken: remoteToken,
            maxStorageGBArg: maxSizeGB,
            l3DirArg: l3Dir,
            cacheMode: cacheMode,
            rbeWorkers: resolvedCfg.rbeWorkers
        )

        let client = HyperGRPCClient(endpoint: .unixSocket(options.socketPath))
        let beforeStats = try? await fetchStats(client: client)

        // Determine whether we are executing an Xcode build or a pure SwiftPM package build
        let executionTarget = resolveExecutionTarget(options: options, config: resolvedCfg)
        let projectLabel = executionTarget.projectLabel

        let physicalCores = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let requestedCap: Int? = plan.reserveInteractiveCores > 0
            ? max(2, physicalCores - plan.reserveInteractiveCores)
            : nil

        let leaseReqData = try JSONEncoder().encode(SlotLeaseRequest(
            projectLabel: projectLabel,
            requestedMaxJobs: requestedCap
        ))
        let leaseRespData = try await client.unaryCall(path: HyperGRPCPath.controlAcquireSlot, requestProtobuf: leaseReqData)
        let lease = try JSONDecoder().decode(SlotLeaseResponse.self, from: leaseRespData)

        let streamRawToConsole = (options.outputFormat == .human && !options.quietSubprocessOutput)
        if streamRawToConsole {
            print("[hyperbuild] Profile: \(profile.rawValue) | Slot leased: -jobs \(lease.assignedJobs) (active builds: \(lease.activeConcurrentBuilds)) | socket: \(options.socketPath)")
        }

        let ndjsonHandler: (@Sendable (String) -> Void)?
        if options.outputFormat == .ndjson && !options.quietSubprocessOutput {
            ndjsonHandler = { (line: String) in
                Swift.print(line)
            }
        } else {
            ndjsonHandler = nil
        }
        let collector = HyperDiagnosticsCollector(
            workspaceRoot: executionTarget.workspaceRoot,
            onNDJSONEvent: ndjsonHandler
        )

        let startClock = ContinuousClock.now
        let exitStatus: Int32

        do {
            switch executionTarget.mode {
            case .swiftPM(let subcommand, let spmExtraArgs):
                exitStatus = try runSwiftPMProcess(
                    subcommand: subcommand,
                    extraArgs: spmExtraArgs,
                    assignedJobs: lease.assignedJobs,
                    socketPath: options.socketPath,
                    workingDirectory: options.workingDirectory,
                    streamToConsole: streamRawToConsole,
                    collector: collector
                )

            case .xcodebuild(let rawXcodeArgs):
                exitStatus = try runXcodebuildProcess(
                    xcodeArgs: rawXcodeArgs,
                    projectLabel: projectLabel,
                    assignedJobs: lease.assignedJobs,
                    activeConcurrentBuilds: lease.activeConcurrentBuilds,
                    useRemoteCASService: useRemoteCASService,
                    plan: plan,
                    options: options,
                    streamToConsole: streamRawToConsole,
                    collector: collector
                )
            }
        } catch {
            if let releaseData = try? JSONEncoder().encode(SlotReleaseRequest(leaseID: lease.leaseID)) {
                _ = try? await client.unaryCall(path: HyperGRPCPath.controlReleaseSlot, requestProtobuf: releaseData)
            }
            await client.shutdown()
            throw error
        }

        if let releaseData = try? JSONEncoder().encode(SlotReleaseRequest(leaseID: lease.leaseID)) {
            _ = try? await client.unaryCall(path: HyperGRPCPath.controlReleaseSlot, requestProtobuf: releaseData)
        }

        let elapsed = ContinuousClock.now - startClock
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        var casDelta: BuildCASTelemetryDelta?
        let compStats = collector.compilerCacheStats
        if let afterStats = try? await fetchStats(client: client), let beforeStats {
            let dKVHits = max(0, afterStats.kvHits - beforeStats.kvHits)
            let dKVMisses = max(0, afterStats.kvMisses - beforeStats.kvMisses)
            let dCASHits = max(0, afterStats.casHits - beforeStats.casHits)
            let dBytes = max(0, afterStats.bytesServedFromCache - beforeStats.bytesServedFromCache)

            let totalHits: Int
            let totalMisses: Int
            let resHits: Int
            let resMisses: Int

            if !useRemoteCASService && plan.persistDerivedCaches {
                // Local-only mode: compiler CAS runs directly via in-process L1 mmap (`llvm-cas.noindex`),
                // while daemon KV queries come strictly from resource shims (`actool`, `ibtool`, `script-cache`).
                resHits = dKVHits
                resMisses = dKVMisses
                totalHits = compStats.hits + resHits
                totalMisses = compStats.misses + resMisses
            } else if compStats.hits + compStats.misses > 0 {
                // Remote Hub / L3 mode: compiler stdout `Cache hit` / `Cache miss` covers both L1 and L2 compiler outcomes.
                resHits = 0
                resMisses = 0
                totalHits = max(compStats.hits, dKVHits)
                totalMisses = compStats.misses
            } else {
                resHits = dKVHits
                resMisses = dKVMisses
                totalHits = dKVHits
                totalMisses = dKVMisses
            }

            let isIncrementalUpToDate = (totalHits + totalMisses == 0) && exitStatus == 0
            casDelta = BuildCASTelemetryDelta(
                actionHits: totalHits,
                actionMisses: totalMisses,
                compilerHits: compStats.hits,
                compilerMisses: compStats.misses,
                resourceHits: resHits,
                resourceMisses: resMisses,
                casObjectsServed: dCASHits,
                bytesServedFromCache: dBytes,
                directL1MmapHit: isIncrementalUpToDate
            )
        } else if compStats.hits + compStats.misses > 0 {
            casDelta = BuildCASTelemetryDelta(
                actionHits: compStats.hits,
                actionMisses: compStats.misses,
                compilerHits: compStats.hits,
                compilerMisses: compStats.misses
            )
        }

        await client.shutdown()

        let report = collector.finalizeReport(
            exitCode: exitStatus,
            action: options.action,
            projectLabel: projectLabel,
            profile: profile,
            assignedJobs: lease.assignedJobs,
            durationSeconds: seconds,
            casTelemetry: casDelta
        )

        if streamRawToConsole {
            if let cas = casDelta {
                if cas.directL1MmapHit && (cas.actionHits + cas.actionMisses == 0) {
                    print(String(
                        format: "[hyperbuild] Finished in %.2fs (exit %d) | Incremental build up-to-date (0 recompiles)",
                        seconds,
                        exitStatus
                    ))
                } else {
                    print(String(
                        format: "[hyperbuild] Finished in %.2fs (exit %d) | Cache: %d hits / %d misses (%.1f%%) [Compiler: %d/%d, Resources: %d/%d] | L2 served: %d (%@)",
                        seconds,
                        exitStatus,
                        cas.actionHits,
                        cas.actionMisses,
                        cas.hitRatePercent,
                        cas.compilerHits,
                        cas.compilerHits + cas.compilerMisses,
                        cas.resourceHits,
                        cas.resourceHits + cas.resourceMisses,
                        cas.casObjectsServed,
                        formatBytes(cas.bytesServedFromCache)
                    ))
                }
            } else {
                print(String(format: "[hyperbuild] Finished in %.2fs (exit %d)", seconds, exitStatus))
            }
        }

        return report
    }

    // MARK: - Daemon Lifecycle & Tool Shims

    public static func ensureDaemonRunning(
        socketPath: String,
        hyperbuildBinaryPath: String,
        remoteHubArg: String? = nil,
        remoteToken: String? = nil,
        maxStorageGBArg: String? = nil,
        l3DirArg: String? = nil,
        cacheMode: CacheSyncMode = .localOnly,
        rbeWorkers: [String] = []
    ) async throws {
        if FileManager.default.fileExists(atPath: socketPath) {
            if (try? await fetchStats(endpoint: .unixSocket(socketPath))) != nil {
                return
            }
        }

        let logDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("daemon.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: logURL)
        try logHandle.seekToEnd()

        var daemonArgs = ["daemon", "--socket", socketPath, "--mode", cacheMode.rawValue]
        if let remoteHubArg, !remoteHubArg.isEmpty {
            daemonArgs.append(contentsOf: ["--remote-hub", remoteHubArg])
        }
        if let remoteToken, !remoteToken.isEmpty {
            daemonArgs.append(contentsOf: ["--token", remoteToken])
        }
        if let maxStorageGBArg, !maxStorageGBArg.isEmpty {
            daemonArgs.append(contentsOf: ["--max-size-gb", maxStorageGBArg])
        }
        if let l3DirArg, !l3DirArg.isEmpty {
            daemonArgs.append(contentsOf: ["--l3-dir", l3DirArg])
        }
        for worker in rbeWorkers where !worker.isEmpty {
            daemonArgs.append(contentsOf: ["--rbe-worker", worker])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolveExecutablePath(hyperbuildBinaryPath))
        proc.arguments = daemonArgs
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        try proc.run()

        for _ in 0 ..< 250 {
            try await Task.sleep(for: .milliseconds(100))
            if FileManager.default.fileExists(atPath: socketPath),
               (try? await fetchStats(endpoint: .unixSocket(socketPath))) != nil {
                return
            }
        }
        throw NSError(
            domain: "HyperBuildOrchestrator",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for hyperbuild daemon on \(socketPath)"]
        )
    }

    private static func writeTextFileIfChanged(_ content: String, to url: URL) -> String? {
        let fm = FileManager.default
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           existing == content {
            return canonicalPathPair(for: url.path).realPath
        }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
            return canonicalPathPair(for: url.path).realPath
        } catch {
            return nil
        }
    }

    private static func sanitizeIdentifierSlug(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let trimmed = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? "default" : trimmed
    }

    /// Returns true strictly when `xcodeArgs` explicitly targets a non-macOS Apple platform
    /// (iOS, iPadOS, tvOS, watchOS, visionOS) and does not target macOS or Mac Catalyst.
    /// Used to safely pin `BUILD_DIR[sdk=macosx*]` for host-built Swift Macro plugin executables
    /// without redirecting native macOS project build products.
    public static func isExplicitNonMacOSAppleDestination(_ xcodeArgs: [String]) -> Bool {
        var destinations: [String] = []
        var sdks: [String] = []
        var idx = 0
        while idx < xcodeArgs.count {
            let arg = xcodeArgs[idx]
            if arg == "-destination", idx + 1 < xcodeArgs.count {
                destinations.append(xcodeArgs[idx + 1].lowercased())
                idx += 2
                continue
            } else if arg.hasPrefix("-destination=") {
                destinations.append(String(arg.dropFirst("-destination=".count)).lowercased())
            } else if arg == "-sdk", idx + 1 < xcodeArgs.count {
                sdks.append(xcodeArgs[idx + 1].lowercased())
                idx += 2
                continue
            }
            idx += 1
        }

        for sdk in sdks {
            if sdk.hasPrefix("macosx") {
                return false
            }
        }
        for dest in destinations {
            if dest.contains("platform=macos") || dest.contains("platform=os x") || dest.contains("mac catalyst") {
                return false
            }
        }

        for sdk in sdks {
            if sdk.hasPrefix("iphone") || sdk.hasPrefix("appletv") || sdk.hasPrefix("watch") || sdk.hasPrefix("xr") {
                return true
            }
        }
        let nonMacTokens = [
            "platform=ios",
            "platform=tvos",
            "platform=watchos",
            "platform=visionos",
            "platform=xros",
            "iphonesimulator",
            "iphoneos",
            "appletvsimulator",
            "appletvos",
            "watchsimulator",
            "watchos",
            "xrsimulator",
            "xros"
        ]
        for dest in destinations {
            if nonMacTokens.contains(where: { dest.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func writeExecutableIfChanged(_ content: String, to url: URL) -> String? {
        let fm = FileManager.default
        if let existing = try? String(contentsOf: url, encoding: .utf8),
           existing == content,
           fm.isExecutableFile(atPath: url.path) {
            return canonicalPathPair(for: url.path).realPath
        }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return canonicalPathPair(for: url.path).realPath
        } catch {
            return nil
        }
    }

    public static func prepareToolWrapperScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        shimBinaryName: String,
        wrapperBasename: String
    ) -> String? {
        let realBin = canonicalPathPair(for: resolveExecutablePath(hyperbuildBinaryPath)).realPath
        let selfURL = URL(fileURLWithPath: realBin)
        let shimURL = selfURL.deletingLastPathComponent().appendingPathComponent(shimBinaryName)
        guard FileManager.default.isExecutableFile(atPath: shimURL.path) else {
            return nil
        }
        let realSock = canonicalPathPair(for: socketPath).realPath
        let wrapperBinDir = URL(fileURLWithPath: realSock)
            .deletingLastPathComponent()
            .appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperBinDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperBinDir.appendingPathComponent(wrapperBasename)
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(realSock)"
        exec "\(shimURL.path)" "$@"
        """
        return writeExecutableIfChanged(script, to: wrapperURL)
    }

    public static func prepareCompilerLauncherScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        wrapperBasename: String,
        modeFlags: [String]
    ) -> String? {
        let resolvedBin = canonicalPathPair(for: resolveExecutablePath(hyperbuildBinaryPath)).realPath
        guard FileManager.default.isExecutableFile(atPath: resolvedBin) else { return nil }
        let realSock = canonicalPathPair(for: socketPath).realPath
        let homeURL = URL(fileURLWithPath: realSock).deletingLastPathComponent()
        let wrapperDir = homeURL.appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperDir.appendingPathComponent(wrapperBasename)
        let flagsJoined = modeFlags.map { "\"\($0)\"" }.joined(separator: " ")
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(realSock)"
        export HYPERBUILD_HOME="\(homeURL.path)"
        exec "\(resolvedBin)" compile-launcher \(flagsJoined) -- "$@"
        """
        return writeExecutableIfChanged(script, to: wrapperURL)
    }

    public static func prepareSwiftCompilerLauncherScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        adaptiveThreads: Bool,
        distributed: Bool
    ) -> String? {
        let resolvedBin = canonicalPathPair(for: resolveExecutablePath(hyperbuildBinaryPath)).realPath
        guard FileManager.default.isExecutableFile(atPath: resolvedBin) else { return nil }
        let realSwiftc = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        let swiftCompiler = FileManager.default.isExecutableFile(atPath: realSwiftc) ? realSwiftc : "/usr/bin/swiftc"
        var flags: [String] = []
        if adaptiveThreads { flags.append("--adaptive-threads") }
        if distributed { flags.append("--distributed") }
        let realSock = canonicalPathPair(for: socketPath).realPath
        let homeURL = URL(fileURLWithPath: realSock).deletingLastPathComponent()
        let wrapperDir = homeURL.appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperDir.appendingPathComponent("hyperbuild-swiftc-launcher")
        let flagsJoined = flags.map { "\"\($0)\"" }.joined(separator: " ")
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(realSock)"
        export HYPERBUILD_HOME="\(homeURL.path)"
        exec "\(resolvedBin)" compile-launcher \(flagsJoined) -- "\(swiftCompiler)" "$@"
        """
        return writeExecutableIfChanged(script, to: wrapperURL)
    }

    public static func generateIDEXCConfigContent(
        socketPath: String,
        hyperbuildBinaryPath: String,
        includeRemoteService: Bool? = nil
    ) -> String {
        let realSock = canonicalPathPair(for: socketPath).realPath
        let l1HomeURL = URL(fileURLWithPath: realSock).deletingLastPathComponent()
        let casDir = l1HomeURL.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
        let sdkExpDir = l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true)
        let statDir = l1HomeURL.appendingPathComponent("sdk-stat-caches", isDirectory: true)
        for dir in [casDir, sdkExpDir, statDir, statDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let resolvedCfg = HyperResolvedConfig.load()
        let wantRemoteService = includeRemoteService
            ?? ((resolvedCfg.cacheMode != .localOnly) || (resolvedCfg.remoteHub != nil) || (resolvedCfg.l3Dir != nil))

        let remoteServiceLines: String = if wantRemoteService {
            """
            COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES = YES
            COMPILATION_CACHE_REMOTE_SERVICE_PATH = \(socketPath)
            """
        } else {
            "// Local-only CAS mode: direct L1 mmap without duplicate L2 compiler uploads"
        }

        let actoolLine: String = if let actoolWrapper = prepareToolWrapperScript(
            socketPath: realSock,
            hyperbuildBinaryPath: hyperbuildBinaryPath,
            shimBinaryName: "hyperbuild-actool",
            wrapperBasename: "actool"
        ) {
            "ASSETCATALOG_EXEC = \(actoolWrapper)"
        } else {
            "// ASSETCATALOG_EXEC shim not found alongside hyperbuild binary"
        }

        let ibtoolLine: String = if let ibtoolWrapper = prepareToolWrapperScript(
            socketPath: realSock,
            hyperbuildBinaryPath: hyperbuildBinaryPath,
            shimBinaryName: "hyperbuild-ibtool",
            wrapperBasename: "ibtool"
        ) {
            "IBC_EXEC = \(ibtoolWrapper)"
        } else {
            "// IBC_EXEC shim not found alongside hyperbuild binary"
        }

        // IDE-safe profile: preserves COMPILER_INDEX_STORE_ENABLE (code jump / refactoring / LSP),
        // preserves Debug single-file incremental compilation & SwiftUI Previews, while accelerating
        // all Release/WMO targets and sharing 100% L1/L2/Remote Hub CAS artifacts via dynamic prefix mappings!
        return """
        // HyperSwiftBuild IDE & Editor Integration (.xcconfig)
        // Profile: ide (IndexStore, LLDB Debug Incremental & SwiftUI Previews safe)
        COMPILATION_CACHE_ENABLE_CACHING = YES
        COMPILATION_CACHE_ENABLE_PLUGIN = YES
        COMPILATION_CACHE_CAS_PATH = \(casDir.path)
        COMPILATION_CACHE_KEEP_CAS_DIRECTORY = YES
        \(remoteServiceLines)
        SDK_EXPLICIT_MODULES_OUTPUT_PATH = \(sdkExpDir.path)
        SDK_STAT_CACHE_DIR = \(statDir.path)
        SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION = YES
        SWIFT_VALIDATE_CLANG_MODULES_ONCE_PER_BUILD_SESSION = YES
        SWIFT_ENABLE_COMPILE_CACHE = YES
        CLANG_ENABLE_COMPILE_CACHE = YES
        SWIFT_USE_INTEGRATED_DRIVER = YES
        SWIFT_ENABLE_EXPLICIT_MODULES = YES
        SWIFT_ENABLE_PREFIX_MAPPING = YES
        SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = YES
        CLANG_ENABLE_PREFIX_MAPPING = YES
        CLANG_ENABLE_PROJECT_PREFIX_MAPPING = YES
        SWIFT_OTHER_PREFIX_MAPPINGS = $(inherited) $(OBJROOT)=/^objroot $(SYMROOT)=/^symroot $(PROJECT_DIR)=/^ws $(SRCROOT)=/^ws
        CLANG_OTHER_PREFIX_MAPPINGS = $(inherited) $(OBJROOT)=/^objroot $(SYMROOT)=/^symroot $(PROJECT_DIR)=/^ws $(SRCROOT)=/^ws
        \(actoolLine)
        \(ibtoolLine)
        """
    }

    // MARK: - Internal Execution Helpers

    private enum ExecutionMode {
        case xcodebuild([String])
        case swiftPM(subcommand: String, extraArgs: [String])
    }

    private struct ResolvedExecutionTarget {
        var mode: ExecutionMode
        var projectLabel: String
        var workspaceRoot: String
    }

    private static func resolveExecutionTarget(
        options: HyperBuildRequestOptions,
        config: HyperResolvedConfig
    ) -> ResolvedExecutionTarget {
        var args = options.passthroughArgs
        let explicitXcodeFlags = ["-workspace", "-project", "-scheme", "-target", "-alltargets"]
        let hasExplicitXcodeFlag = args.contains(where: { explicitXcodeFlags.contains($0) })

        if !hasExplicitXcodeFlag {
            // Check .hyperbuild.toml or auto-discover container in workingDirectory
            if let cfgWS = config.workspace {
                args.insert(contentsOf: ["-workspace", cfgWS], at: 0)
            } else if let cfgProj = config.project {
                args.insert(contentsOf: ["-project", cfgProj], at: 0)
            } else if let discovered = WorkspaceDiscovery.detectContainer(in: options.workingDirectory) {
                switch discovered.kind {
                case .xcworkspace:
                    args.insert(contentsOf: ["-workspace", discovered.path.path], at: 0)
                case .xcodeproj:
                    args.insert(contentsOf: ["-project", discovered.path.path], at: 0)
                case .swiftPackage:
                    // Native SwiftPM route!
                    var spmArgs = args
                    if options.action == "test" {
                        for filter in options.onlyTesting {
                            spmArgs.append(contentsOf: ["--filter", filter])
                        }
                        for skip in options.skipTesting {
                            spmArgs.append(contentsOf: ["--skip", skip])
                        }
                    }
                    let label = options.workingDirectory.standardizedFileURL.lastPathComponent
                    return ResolvedExecutionTarget(
                        mode: .swiftPM(subcommand: options.action == "test" ? "test" : "build", extraArgs: spmArgs),
                        projectLabel: label,
                        workspaceRoot: options.workingDirectory.standardizedFileURL.path
                    )
                }
            }

            if !args.contains("-scheme"), let defaultScheme = config.defaultScheme {
                args.append(contentsOf: ["-scheme", defaultScheme])
            } else if !args.contains("-scheme"),
                      let summary = WorkspaceDiscovery.inspect(directory: options.workingDirectory),
                      let firstScheme = summary.schemes.first {
                args.append(contentsOf: ["-scheme", firstScheme])
            }

            if !args.contains("-destination"), let defaultDest = config.defaultDestination {
                args.append(contentsOf: ["-destination", defaultDest])
            }
        }

        if options.action == "test" {
            for t in options.onlyTesting {
                args.append("-only-testing:\(t)")
            }
            for s in options.skipTesting {
                args.append("-skip-testing:\(s)")
            }
            let actionVerbs: Set<String> = ["test", "test-without-building", "build-for-testing"]
            if actionVerbs.isDisjoint(with: args) {
                args.append("test")
            }
        } else if args.isEmpty || (args.allSatisfy { $0.hasPrefix("-") || $0.contains("=") } && !args.contains("build") && !args.contains("archive") && !args.contains("test")) {
            // Ensure an action verb is present if only flags were auto-populated
            if options.passthroughArgs.isEmpty {
                args.append("build")
            }
        }

        let label = inferProjectLabel(from: args, fallbackDir: options.workingDirectory)
        let wsRoot = inferWorkspaceRoot(from: args, fallbackDir: options.workingDirectory)
        return ResolvedExecutionTarget(mode: .xcodebuild(args), projectLabel: label, workspaceRoot: wsRoot)
    }

    private static func runSwiftPMProcess(
        subcommand: String,
        extraArgs: [String],
        assignedJobs: Int,
        socketPath: String,
        workingDirectory: URL,
        streamToConsole: Bool,
        collector: HyperDiagnosticsCollector
    ) throws -> Int32 {
        var finalArgs = ["swift", subcommand]
        if !extraArgs.contains("-j") && !extraArgs.contains("--jobs") {
            finalArgs.append(contentsOf: ["-j", "\(assignedJobs)"])
        }
        finalArgs.append(contentsOf: extraArgs)

        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        env["HYPERBUILD_CAS_SOCKET"] = socketPath

        return try runMonitoredProcess(
            executablePath: "/usr/bin/xcrun",
            arguments: finalArgs,
            environment: env,
            workingDirectory: workingDirectory,
            streamToConsole: streamToConsole,
            collector: collector
        )
    }

    private struct DerivedDataSessionMarker: Codable, Equatable {
        var managed: Bool
        var forceWholeModule: Bool
        var disableIndexStore: Bool
        var useRemoteCASService: Bool
        var hostMacroBuildDir: String?
    }

    private static func runXcodebuildProcess(
        xcodeArgs: [String],
        projectLabel: String,
        assignedJobs: Int,
        activeConcurrentBuilds: Int,
        useRemoteCASService: Bool,
        plan: ProfileSettingsPlan,
        options: HyperBuildRequestOptions,
        streamToConsole: Bool,
        collector: HyperDiagnosticsCollector
    ) throws -> Int32 {
        var normalizedXcodeArgs = xcodeArgs
        var originalDerivedDataVariants: [String] = []
        for pathFlag in ["-derivedDataPath", "-workspace", "-project", "-clonedSourcePackagesDirPath"] {
            if let flagIdx = normalizedXcodeArgs.firstIndex(of: pathFlag), flagIdx + 1 < normalizedXcodeArgs.count {
                let rawPath = normalizedXcodeArgs[flagIdx + 1]
                let absPath = rawPath.hasPrefix("/")
                    ? rawPath
                    : options.workingDirectory.appendingPathComponent(rawPath).path
                let pair = canonicalPathPair(for: absPath, createDirectory: pathFlag == "-derivedDataPath")
                if pathFlag == "-derivedDataPath" {
                    originalDerivedDataVariants = pair.allVariants
                }
                normalizedXcodeArgs[flagIdx + 1] = pair.realPath
            }
        }

        let effectiveDD = resolveEffectiveDerivedDataPaths(
            normalizedXcodeArgs: normalizedXcodeArgs,
            explicitVariants: originalDerivedDataVariants,
            workingDirectory: options.workingDirectory
        )

        let isExplicitCleanAction = normalizedXcodeArgs.contains("clean")
        let buildDBPath = URL(fileURLWithPath: effectiveDD.realPath)
            .appendingPathComponent("Build/Intermediates.noindex/XCBuildData/build.db").path
        let markerURL = URL(fileURLWithPath: effectiveDD.realPath)
            .appendingPathComponent(".hyperbuild-session.json")
        let hasExistingBuildDB = !isExplicitCleanAction && FileManager.default.fileExists(atPath: buildDBPath)
        let existingMarker: DerivedDataSessionMarker? = {
            guard let data = try? Data(contentsOf: markerURL) else { return nil }
            return try? JSONDecoder().decode(DerivedDataSessionMarker.self, from: data)
        }()

        // Preserve existing unmanaged plain-Xcode `DerivedData` on auto-profile incremental builds so we never
        // invalidate 300+ already-built targets by flipping compilation/explicit-module flags mid-session.
        let preserveUnmanagedIncremental = hasExistingBuildDB
            && existingMarker == nil
            && options.requestedProfile == .auto
            && options.explicitEnableWholeModule == nil
            && options.fastColdOverride == nil

        var effectivePlan = plan
        if hasExistingBuildDB, let existingMarker, options.requestedProfile == .auto {
            if options.explicitEnableWholeModule == nil {
                effectivePlan.forceWholeModule = existingMarker.forceWholeModule
            }
            if options.explicitDisableIndexStore == nil {
                effectivePlan.disableIndexStore = existingMarker.disableIndexStore
            }
        }

        var finalArgs: [String] = []
        let userSpecifiedJobs = normalizedXcodeArgs.contains("-jobs")
        let userSpecifiedParallelTargets = normalizedXcodeArgs.contains("-parallelizeTargets")

        finalArgs.append(contentsOf: normalizedXcodeArgs)
        // On warm single-tenant incremental builds (`hasExistingBuildDB`), let SWBBuildService use its native
        // I/O-balanced scheduler for Run Script phases unless concurrent builds require Governor throttling.
        if !userSpecifiedJobs && (!hasExistingBuildDB || activeConcurrentBuilds > 1) {
            finalArgs.append(contentsOf: ["-jobs", "\(assignedJobs)"])
        }
        if !userSpecifiedParallelTargets {
            finalArgs.append("-parallelizeTargets")
        }
        finalArgs.append("-IDEPackageEnablePrebuilts=YES")

        let realSocketPath = canonicalPathPair(for: options.socketPath).realPath
        let l1HomeURL = URL(fileURLWithPath: realSocketPath).deletingLastPathComponent()
        let persistentPluginCASDir = l1HomeURL.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
        let persistentSDKExplicitDir = l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true)
        let persistentStatCacheRootDir = l1HomeURL.appendingPathComponent("sdk-stat-caches", isDirectory: true)
        let persistentStatSubdir = persistentStatCacheRootDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)

        if effectivePlan.persistDerivedCaches {
            for dir in [persistentPluginCASDir, persistentSDKExplicitDir, persistentStatCacheRootDir, persistentStatSubdir] {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let flatFiles = try? FileManager.default.contentsOfDirectory(at: persistentStatCacheRootDir, includingPropertiesForKeys: nil) {
                for src in flatFiles where src.pathExtension == "sdkstatcache" {
                    let dst = persistentStatSubdir.appendingPathComponent(src.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        if Darwin.clonefile(src.path, dst.path, 0) != 0 {
                            try? FileManager.default.copyItem(at: src, to: dst)
                        }
                    }
                }
            }
        }

        let effectiveUseRemoteService: Bool = {
            if hasExistingBuildDB, let existingMarker {
                return existingMarker.useRemoteCASService
            }
            return useRemoteCASService || !effectivePlan.persistDerivedCaches
        }()

        let projectSlug = sanitizeIdentifierSlug(projectLabel)
        let effectiveHostMacroBuildDir: String? = {
            if preserveUnmanagedIncremental {
                return nil
            }
            if hasExistingBuildDB, let existingMarker {
                return existingMarker.hostMacroBuildDir
            }
            guard effectivePlan.persistDerivedCaches,
                  activeConcurrentBuilds <= 1,
                  isExplicitNonMacOSAppleDestination(normalizedXcodeArgs) else {
                return nil
            }
            let hostDirURL = l1HomeURL
                .appendingPathComponent("host-macro-products.noindex", isDirectory: true)
                .appendingPathComponent(projectSlug, isDirectory: true)
            return canonicalPathPair(for: hostDirURL.path, createDirectory: true).realPath
        }()

        var injectedSettings: [String] = []
        if !preserveUnmanagedIncremental {
            injectedSettings.append(contentsOf: [
                "COMPILATION_CACHE_ENABLE_CACHING=YES",
                "COMPILATION_CACHE_ENABLE_PLUGIN=YES",
                "SWIFT_ENABLE_COMPILE_CACHE=YES",
                "CLANG_ENABLE_COMPILE_CACHE=YES",
                "SWIFT_USE_INTEGRATED_DRIVER=YES",
                "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
                "SWIFT_ENABLE_PREFIX_MAPPING=YES",
                "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                "CLANG_ENABLE_PREFIX_MAPPING=YES",
                "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES"
            ])
            if effectiveUseRemoteService {
                injectedSettings.append("COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES")
                injectedSettings.append("COMPILATION_CACHE_REMOTE_SERVICE_PATH=\(realSocketPath)")
            }
            if effectivePlan.forceWholeModule {
                injectedSettings.append("SWIFT_COMPILATION_MODE=wholemodule")
            }
            if effectivePlan.enableParallelWMO {
                injectedSettings.append("SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION=YES")
            }
            // Note: Do NOT inject SWIFT_USE_PARALLEL_WMO_TARGETS or SWIFT_EAGER_MODULE_EMISSION_IN_WMO alongside
            // SWIFT_ENABLE_EXPLICIT_MODULES=YES: SWBBuildService already pipelines SwiftEmitModule separately in
            // explicit-module mode, whereas those legacy WMO target flags drop inter-target SwiftEmitModule barriers
            // and cause downstream umbrella targets to scan before upstream .swiftmodule artifacts exist.
            if effectivePlan.validateClangModulesOnce {
                injectedSettings.append("SWIFT_VALIDATE_CLANG_MODULES_ONCE_PER_BUILD_SESSION=YES")
            }
            if effectivePlan.fuseBuildPhases {
                injectedSettings.append("FUSE_BUILD_PHASES=YES")
            }
            if effectivePlan.fuseBuildScriptPhases {
                injectedSettings.append("FUSE_BUILD_SCRIPT_PHASES=YES")
            }
            if effectivePlan.eagerLinking {
                injectedSettings.append("EAGER_LINKING=YES")
            }
            if effectivePlan.skipLinkerDeduplication {
                injectedSettings.append("LD_DONT_RUN_DEDUPLICATION=YES")
            }
            if effectivePlan.skipDsymGeneration {
                injectedSettings.append("DEBUG_INFORMATION_FORMAT=dwarf")
                injectedSettings.append("DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO")
            }
            if effectivePlan.skipAppIntentsMetadata {
                injectedSettings.append("LM_SKIP_METADATA_EXTRACTION=YES")
            }
            if effectivePlan.persistDerivedCaches {
                injectedSettings.append(contentsOf: [
                    "COMPILATION_CACHE_CAS_PATH=\(persistentPluginCASDir.path)",
                    "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
                    "SDK_EXPLICIT_MODULES_OUTPUT_PATH=\(persistentSDKExplicitDir.path)",
                    "SDK_STAT_CACHE_DIR=\(persistentStatCacheRootDir.path)"
                ])
            }
            if options.forceExplicitClang {
                injectedSettings.append("CLANG_ENABLE_EXPLICIT_MODULES=YES")
            }
            if effectivePlan.disableIndexStore {
                injectedSettings.append("COMPILER_INDEX_STORE_ENABLE=NO")
            }
            if effectivePlan.distributedCompile,
               let clangLauncher = prepareCompilerLauncherScript(
                   socketPath: realSocketPath,
                   hyperbuildBinaryPath: options.hyperbuildBinaryPath,
                   wrapperBasename: "hyperbuild-cc-launcher",
                   modeFlags: ["--distributed"]
               ) {
                injectedSettings.append("C_COMPILER_LAUNCHER=\(clangLauncher)")
                injectedSettings.append("CLANG_ENABLE_EXPLICIT_MODULES_WITH_COMPILER_LAUNCHER=YES")
            }
            if (effectivePlan.adaptiveWMOThreads || effectivePlan.distributedCompile),
               let swiftLauncher = prepareSwiftCompilerLauncherScript(
                   socketPath: realSocketPath,
                   hyperbuildBinaryPath: options.hyperbuildBinaryPath,
                   adaptiveThreads: effectivePlan.adaptiveWMOThreads,
                   distributed: effectivePlan.distributedCompile
               ) {
                injectedSettings.append("SWIFT_EXEC=\(swiftLauncher)")
            }
            if effectivePlan.enableActoolCache,
               let actoolWrapper = prepareToolWrapperScript(
                   socketPath: realSocketPath,
                   hyperbuildBinaryPath: options.hyperbuildBinaryPath,
                   shimBinaryName: "hyperbuild-actool",
                   wrapperBasename: "actool"
               ) {
                injectedSettings.append("ASSETCATALOG_EXEC=\(actoolWrapper)")
            }
            if effectivePlan.enableIbtoolCache,
               let ibtoolWrapper = prepareToolWrapperScript(
                   socketPath: realSocketPath,
                   hyperbuildBinaryPath: options.hyperbuildBinaryPath,
                   shimBinaryName: "hyperbuild-ibtool",
                   wrapperBasename: "ibtool"
               ) {
                injectedSettings.append("IBC_EXEC=\(ibtoolWrapper)")
            }

            // Dual POSIX realpath + symlink prefix mappings (`/^objroot`, `/^symroot`, `/^dd`, `/^ws`).
            // Never emit `$(DERIVED_DATA_DIR)=/^dd` (non-existent Xcode build variable that expands to empty `=/^dd`).
            var extraPrefixMappings: [String] = [
                "$(OBJROOT)=/^objroot",
                "$(SYMROOT)=/^symroot"
            ]
            var seenMappings: Set<String> = Set(extraPrefixMappings)
            for ddVariant in effectiveDD.allVariants where !ddVariant.isEmpty {
                let entry = "\(ddVariant)=/^dd"
                if seenMappings.insert(entry).inserted {
                    extraPrefixMappings.append(entry)
                }
            }
            let wsRoot = inferWorkspaceRoot(from: normalizedXcodeArgs, fallbackDir: options.workingDirectory)
            let wsPair = canonicalPathPair(for: wsRoot)
            for wsVariant in wsPair.allVariants where !wsVariant.isEmpty {
                let entry = "\(wsVariant)=/^ws"
                if seenMappings.insert(entry).inserted {
                    extraPrefixMappings.append(entry)
                }
            }
            if let hostMacroDir = effectiveHostMacroBuildDir {
                for hostVariant in canonicalPathPair(for: hostMacroDir).allVariants where !hostVariant.isEmpty {
                    let entry = "\(hostVariant)=/^host_products"
                    if seenMappings.insert(entry).inserted {
                        extraPrefixMappings.append(entry)
                    }
                }
            }

            let joinedMappings = extraPrefixMappings.joined(separator: " ")
            injectedSettings.append("SWIFT_OTHER_PREFIX_MAPPINGS=\(joinedMappings)")
            injectedSettings.append("CLANG_OTHER_PREFIX_MAPPINGS=\(joinedMappings)")
        }

        let userKeys = Set(xcodeArgs.compactMap { arg -> String? in
            guard let eq = arg.firstIndex(of: "="), !arg.hasPrefix("-") else { return nil }
            return String(arg[..<eq])
        })
        for setting in injectedSettings {
            let key = String(setting.split(separator: "=", maxSplits: 1).first ?? "")
            if !userKeys.contains(key) {
                finalArgs.append(setting)
            }
        }

        let buildDerivedDataPath = extractOptionValue("-derivedDataPath", in: normalizedXcodeArgs)
        if !effectivePlan.persistDerivedCaches, let ddPath = buildDerivedDataPath {
            seedSDKStatCaches(from: persistentStatSubdir, intoDerivedData: URL(fileURLWithPath: ddPath))
        }

        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        env["HYPERBUILD_CAS_SOCKET"] = realSocketPath

        // Pin `BUILD_DIR[sdk=macosx*]` via idempotent `.xcconfig` when building non-macOS targets so
        // SWBCore's hardcoded `-Xfrontend -load-plugin-executable -Xfrontend <path>` for host-built Swift
        // Macro plugins stays invariant across different `-derivedDataPath` directories (`100.0%` CAS hit).
        if let hostMacroDir = effectiveHostMacroBuildDir {
            let shimsDir = l1HomeURL.appendingPathComponent("tool-shims", isDirectory: true)
            if let xcIdx = finalArgs.firstIndex(of: "-xcconfig"), xcIdx + 1 < finalArgs.count {
                let rawUserXC = finalArgs[xcIdx + 1]
                let absUserXC = rawUserXC.hasPrefix("/")
                    ? rawUserXC
                    : options.workingDirectory.appendingPathComponent(rawUserXC).path
                let realUserXC = canonicalPathPair(for: absUserXC).realPath
                let wrapperURL = shimsDir.appendingPathComponent("host-macro-\(projectSlug)-cli.xcconfig")
                let content = """
                #include "\(realUserXC)"
                BUILD_DIR[sdk=macosx*] = \(hostMacroDir)
                """
                if let written = writeTextFileIfChanged(content, to: wrapperURL) {
                    finalArgs[xcIdx + 1] = written
                }
            } else {
                let wrapperURL = shimsDir.appendingPathComponent("host-macro-\(projectSlug).xcconfig")
                let wrapperRealCandidate = canonicalPathPair(for: wrapperURL.path).realPath
                var lines: [String] = []
                if let existingEnvXC = env["XCODE_XCCONFIG_FILE"],
                   !existingEnvXC.isEmpty,
                   canonicalPathPair(for: existingEnvXC).realPath != wrapperRealCandidate {
                    let absEnvXC = existingEnvXC.hasPrefix("/")
                        ? existingEnvXC
                        : options.workingDirectory.appendingPathComponent(existingEnvXC).path
                    lines.append("#include? \"\(canonicalPathPair(for: absEnvXC).realPath)\"")
                }
                lines.append("BUILD_DIR[sdk=macosx*] = \(hostMacroDir)")
                let content = lines.joined(separator: "\n") + "\n"
                if let written = writeTextFileIfChanged(content, to: wrapperURL) {
                    env["XCODE_XCCONFIG_FILE"] = written
                }
            }
        }

        let cacheSessionBin = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/cache-build-session"
        let executablePath: String
        let processArgs: [String]
        // Use Apple's `cache-build-session` shared stat/dependency scanner on clean builds for ~2x faster
        // cold header/module scanning, and bypass it automatically on warm incremental builds (`hasExistingBuildDB`)
        // so `LLVM_CACHE_BUILD_SESSION_ID` never invalidates `ProcessInfoPlistFile` across incremental runs.
        if options.useSharedScanner && !hasExistingBuildDB && FileManager.default.isExecutableFile(atPath: cacheSessionBin) {
            executablePath = cacheSessionBin
            processArgs = ["/usr/bin/xcrun", "xcodebuild"] + finalArgs
        } else {
            executablePath = "/usr/bin/xcrun"
            processArgs = ["xcodebuild"] + finalArgs
        }

        let exitStatus = try runMonitoredProcess(
            executablePath: executablePath,
            arguments: processArgs,
            environment: env,
            workingDirectory: options.workingDirectory,
            streamToConsole: streamToConsole,
            collector: collector
        )

        if !preserveUnmanagedIncremental && exitStatus == 0 {
            let newMarker = DerivedDataSessionMarker(
                managed: true,
                forceWholeModule: effectivePlan.forceWholeModule,
                disableIndexStore: effectivePlan.disableIndexStore,
                useRemoteCASService: effectiveUseRemoteService,
                hostMacroBuildDir: effectiveHostMacroBuildDir
            )
            if let encoded = try? JSONEncoder().encode(newMarker) {
                try? FileManager.default.createDirectory(
                    at: markerURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? encoded.write(to: markerURL, options: .atomic)
            }
        }

        if !effectivePlan.persistDerivedCaches, let ddPath = buildDerivedDataPath, exitStatus == 0 {
            harvestSDKStatCaches(fromDerivedData: URL(fileURLWithPath: ddPath), into: persistentStatSubdir)
        }
        return exitStatus
    }

    private static func runMonitoredProcess(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL,
        streamToConsole: Bool,
        collector: HyperDiagnosticsCollector
    ) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory

        // Fast zero-pipe path when human output is active and structured report isn't needed?
        // Even in human mode, piping through a thread-safe reader keeps 100% live streaming while populating BuildExecutionReport!
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let streamState = LockedStreamBuffers(collector: collector)

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if streamToConsole {
                FileHandle.standardOutput.write(data)
            }
            streamState.appendStdout(String(decoding: data, as: UTF8.self))
        }

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            if streamToConsole {
                FileHandle.standardError.write(data)
            }
            streamState.appendStderr(String(decoding: data, as: UTF8.self))
        }

        try process.run()
        process.waitUntilExit()

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        let remOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !remOut.isEmpty {
            if streamToConsole { FileHandle.standardOutput.write(remOut) }
            streamState.appendStdout(String(decoding: remOut, as: UTF8.self))
        }
        let remErr = errPipe.fileHandleForReading.readDataToEndOfFile()
        if !remErr.isEmpty {
            if streamToConsole { FileHandle.standardError.write(remErr) }
            streamState.appendStderr(String(decoding: remErr, as: UTF8.self))
        }

        streamState.flushAll()

        return process.terminationStatus
    }

    private final class LockedStreamBuffers: @unchecked Sendable {
        private let lock = NSLock()
        private let collector: HyperDiagnosticsCollector
        private var outPartial = ""
        private var errPartial = ""

        init(collector: HyperDiagnosticsCollector) {
            self.collector = collector
        }

        func appendStdout(_ text: String) {
            lock.lock()
            collector.consumeChunk(text, partialBuffer: &outPartial)
            lock.unlock()
        }

        func appendStderr(_ text: String) {
            lock.lock()
            collector.consumeChunk(text, partialBuffer: &errPartial)
            lock.unlock()
        }

        func flushAll() {
            lock.lock()
            collector.flushRemaining(&outPartial)
            collector.flushRemaining(&errPartial)
            lock.unlock()
        }
    }

    public static func fetchStats(endpoint: HyperGRPCClient.Endpoint, bearerToken: String? = nil) async throws -> DaemonTelemetrySnapshot {
        let client = HyperGRPCClient(endpoint: endpoint, bearerToken: bearerToken)
        defer {
            Task { await client.shutdown() }
        }
        return try await fetchStats(client: client)
    }

    public static func fetchStats(client: HyperGRPCClient) async throws -> DaemonTelemetrySnapshot {
        let raw = try await client.unaryCall(path: HyperGRPCPath.controlStats, requestProtobuf: Data(), timeoutSeconds: 3)
        return try JSONDecoder().decode(DaemonTelemetrySnapshot.self, from: raw)
    }

    public static func resolveExecutablePath(_ raw: String) -> String {
        if raw.contains("/") {
            return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        }
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin")
            .split(separator: ":")
        let shimsPath = HyperPaths.shimsDirectory.resolvingSymlinksInPath().path
        for dir in pathDirs {
            let dirStr = String(dir)
            if URL(fileURLWithPath: dirStr).resolvingSymlinksInPath().path == shimsPath {
                continue
            }
            let candidate = URL(fileURLWithPath: dirStr).appendingPathComponent(raw).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return raw
    }

    /// True POSIX `Darwin.realpath(3)` resolver returning BOTH the physical kernel path (`/private/tmp/...`,
    /// `/private/var/...`) AND any distinct symlink/standardized spelling (`/tmp/...`, `/var/...`).
    /// Avoids Foundation `URL.resolvingSymlinksInPath()` stripping `/private`, which broke Clang VFS/module-map prefix maps.
    public static func canonicalPathPair(
        for rawPath: String,
        createDirectory: Bool = false
    ) -> (realPath: String, allVariants: [String]) {
        let stdPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        if createDirectory {
            try? FileManager.default.createDirectory(atPath: stdPath, withIntermediateDirectories: true)
        }

        let realPath = posixRealPath(stdPath)
        var variants: [String] = []
        var seen: Set<String> = []
        let candidates: [String] = {
            var list = [realPath, stdPath, URL(fileURLWithPath: stdPath).resolvingSymlinksInPath().path]
            if realPath.hasPrefix("/private/tmp/") {
                list.append(String(realPath.dropFirst("/private".count)))
            } else if realPath == "/private/tmp" {
                list.append("/tmp")
            }
            if realPath.hasPrefix("/private/var/") {
                list.append(String(realPath.dropFirst("/private".count)))
            } else if realPath == "/private/var" {
                list.append("/var")
            }
            return list
        }()

        for c in candidates where !c.isEmpty {
            if seen.insert(c).inserted {
                variants.append(c)
            }
        }
        return (realPath, variants)
    }

    private static func posixRealPath(_ stdPath: String) -> String {
        if let resolvedPtr = Darwin.realpath(stdPath, nil) {
            defer { Darwin.free(resolvedPtr) }
            return String(cString: resolvedPtr)
        }
        // Walk up to deepest existing ancestor so non-existent leaf directories under `/tmp` still resolve `/private/tmp`!
        var probeURL = URL(fileURLWithPath: stdPath)
        var tailComponents: [String] = []
        for _ in 0 ..< 64 {
            let parent = probeURL.deletingLastPathComponent()
            if parent.path == probeURL.path { break }
            tailComponents.append(probeURL.lastPathComponent)
            probeURL = parent
            if let resolvedPtr = Darwin.realpath(probeURL.path, nil) {
                defer { Darwin.free(resolvedPtr) }
                var base = URL(fileURLWithPath: String(cString: resolvedPtr))
                for comp in tailComponents.reversed() {
                    base.appendPathComponent(comp)
                }
                return base.path
            }
        }
        return stdPath
    }

    /// Computes Xcode's exact deterministic 28-character `DVTFilePath` DerivedData folder hash (`<SanitizedName>-<28chars>`)
    /// so `SWIFT_OTHER_PREFIX_MAPPINGS` and `CLANG_OTHER_PREFIX_MAPPINGS` wash DerivedData paths to `/^dd` even when
    /// `-derivedDataPath` is omitted on the command line.
    public static func xcodeDerivedDataHash(forCanonicalContainerPath containerPath: String) -> String {
        let digest = Array(Insecure.MD5.hash(data: Data(containerPath.utf8)))
        guard digest.count == 16 else { return "" }

        var v1: UInt64 = 0
        for i in 0 ..< 8 { v1 = (v1 << 8) | UInt64(digest[i]) }
        var v2: UInt64 = 0
        for i in 8 ..< 16 { v2 = (v2 << 8) | UInt64(digest[i]) }

        let aScalar = UInt8(ascii: "a")
        var part1 = [UInt8](repeating: aScalar, count: 14)
        for i in stride(from: 13, through: 0, by: -1) {
            part1[i] = aScalar + UInt8(v1 % 26)
            v1 /= 26
        }
        var part2 = [UInt8](repeating: aScalar, count: 14)
        for i in stride(from: 13, through: 0, by: -1) {
            part2[i] = aScalar + UInt8(v2 % 26)
            v2 /= 26
        }
        return String(decoding: part1 + part2, as: UTF8.self)
    }

    public static func resolveEffectiveDerivedDataPaths(
        normalizedXcodeArgs: [String],
        explicitVariants: [String] = [],
        workingDirectory: URL
    ) -> (realPath: String, allVariants: [String]) {
        if let explicitDD = extractOptionValue("-derivedDataPath", in: normalizedXcodeArgs) {
            let pair = canonicalPathPair(for: explicitDD)
            var merged = pair.allVariants
            for v in explicitVariants where !merged.contains(v) {
                merged.append(v)
            }
            return (pair.realPath, merged)
        }

        let baseDDDir: URL = {
            if let custom = UserDefaults(suiteName: "com.apple.dt.Xcode")?.string(forKey: "IDECustomDerivedDataLocation"),
               !custom.isEmpty {
                let expanded = (custom as NSString).expandingTildeInPath
                if expanded.hasPrefix("/") {
                    return URL(fileURLWithPath: expanded, isDirectory: true)
                }
            }
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        }()

        let containerPath: String? = extractOptionValue("-workspace", in: normalizedXcodeArgs)
            ?? extractOptionValue("-project", in: normalizedXcodeArgs)

        if let containerPath {
            let realContainer = canonicalPathPair(for: containerPath).realPath
            let rawName = URL(fileURLWithPath: realContainer).deletingPathExtension().lastPathComponent
            let sanitizedPrefix = String(rawName.map { ch -> Character in
                (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_")) ? ch : "_"
            })
            let hash28 = xcodeDerivedDataHash(forCanonicalContainerPath: realContainer)
            let computedFolder = baseDDDir.appendingPathComponent("\(sanitizedPrefix)-\(hash28)", isDirectory: true)
            return canonicalPathPair(for: computedFolder.path)
        }

        return canonicalPathPair(for: baseDDDir.path)
    }

    private static func extractOptionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func inferProjectLabel(from args: [String], fallbackDir: URL) -> String {
        if let ws = extractOptionValue("-workspace", in: args) {
            return URL(fileURLWithPath: ws).lastPathComponent
        }
        if let proj = extractOptionValue("-project", in: args) {
            return URL(fileURLWithPath: proj).lastPathComponent
        }
        if let scheme = extractOptionValue("-scheme", in: args) {
            return scheme
        }
        return fallbackDir.standardizedFileURL.lastPathComponent
    }

    private static func inferWorkspaceRoot(from args: [String], fallbackDir: URL) -> String {
        if let ws = extractOptionValue("-workspace", in: args) {
            return URL(fileURLWithPath: ws).standardizedFileURL.deletingLastPathComponent().path
        }
        if let proj = extractOptionValue("-project", in: args) {
            return URL(fileURLWithPath: proj).standardizedFileURL.deletingLastPathComponent().path
        }
        return fallbackDir.standardizedFileURL.path
    }

    private static func seedSDKStatCaches(from poolDir: URL, intoDerivedData ddURL: URL) {
        let fm = FileManager.default
        guard let cachedFiles = try? fm.contentsOfDirectory(at: poolDir, includingPropertiesForKeys: nil),
              !cachedFiles.isEmpty else { return }
        let targetDir = ddURL.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        for src in cachedFiles where src.pathExtension == "sdkstatcache" {
            let dst = targetDir.appendingPathComponent(src.lastPathComponent)
            if !fm.fileExists(atPath: dst.path) {
                if Darwin.clonefile(src.path, dst.path, 0) != 0 {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }
    }

    private static func harvestSDKStatCaches(fromDerivedData ddURL: URL, into poolDir: URL) {
        let fm = FileManager.default
        let srcDir = ddURL.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)
        guard let produced = try? fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil),
              !produced.isEmpty else { return }
        try? fm.createDirectory(at: poolDir, withIntermediateDirectories: true)
        for src in produced where src.pathExtension == "sdkstatcache" {
            let dst = poolDir.appendingPathComponent(src.lastPathComponent)
            if !fm.fileExists(atPath: dst.path) {
                if Darwin.clonefile(src.path, dst.path, 0) != 0 {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var val = Double(bytes)
        var u = 0
        while val >= 1024.0 && u + 1 < units.count {
            val /= 1024.0
            u += 1
        }
        return u == 0 ? "\(bytes) B" : String(format: "%.2f %@", val, units[u])
    }
}
