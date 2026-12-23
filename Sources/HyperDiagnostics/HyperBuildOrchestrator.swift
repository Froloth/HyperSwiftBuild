// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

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
    /// so external tools (SweetPad, `xcodebuild.nvim`, Fastlane, Tuist, xkode, SourceKit) parse native output verbatim.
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
        let maxSizeGB = options.maxStorageGBOverride ?? resolvedCfg.maxSizeGB.map { String($0) }
        let l3Dir = options.l3DirOverride ?? resolvedCfg.l3Dir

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
                    assignedJobs: lease.assignedJobs,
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
        if let afterStats = try? await fetchStats(client: client), let beforeStats {
            let dKVHits = max(0, afterStats.kvHits - beforeStats.kvHits)
            let dKVMisses = max(0, afterStats.kvMisses - beforeStats.kvMisses)
            let dCASHits = max(0, afterStats.casHits - beforeStats.casHits)
            let dBytes = max(0, afterStats.bytesServedFromCache - beforeStats.bytesServedFromCache)
            let directL1 = (dKVHits + dKVMisses == 0) && plan.persistDerivedCaches && exitStatus == 0
            casDelta = BuildCASTelemetryDelta(
                actionHits: dKVHits,
                actionMisses: dKVMisses,
                casObjectsServed: dCASHits,
                bytesServedFromCache: dBytes,
                directL1MmapHit: directL1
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
                if cas.directL1MmapHit {
                    print(String(
                        format: "[hyperbuild] Finished in %.2fs (exit %d) | L1 Plugin CAS: direct mmap hit (0 L2 misses) | L2 objects served: %d (%@)",
                        seconds,
                        exitStatus,
                        cas.casObjectsServed,
                        formatBytes(cas.bytesServedFromCache)
                    ))
                } else {
                    print(String(
                        format: "[hyperbuild] Finished in %.2fs (exit %d) | Action Cache: %d hits / %d misses (%.1f%%) | CAS objects served: %d (%@)",
                        seconds,
                        exitStatus,
                        cas.actionHits,
                        cas.actionMisses,
                        cas.hitRatePercent,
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

    public static func prepareToolWrapperScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        shimBinaryName: String,
        wrapperBasename: String
    ) -> String? {
        let selfURL = URL(fileURLWithPath: resolveExecutablePath(hyperbuildBinaryPath)).resolvingSymlinksInPath()
        let shimURL = selfURL.deletingLastPathComponent().appendingPathComponent(shimBinaryName)
        guard FileManager.default.isExecutableFile(atPath: shimURL.path) else {
            return nil
        }
        let wrapperBinDir = URL(fileURLWithPath: socketPath)
            .deletingLastPathComponent()
            .appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperBinDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperBinDir.appendingPathComponent(wrapperBasename)
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(socketPath)"
        exec "\(shimURL.path)" "$@"
        """
        do {
            try script.write(to: wrapperURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperURL.path)
            return wrapperURL.path
        } catch {
            return nil
        }
    }

    public static func prepareCompilerLauncherScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        wrapperBasename: String,
        modeFlags: [String]
    ) -> String? {
        let resolvedBin = resolveExecutablePath(hyperbuildBinaryPath)
        guard FileManager.default.isExecutableFile(atPath: resolvedBin) else { return nil }
        let homeURL = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let wrapperDir = homeURL.appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperDir.appendingPathComponent(wrapperBasename)
        let flagsJoined = modeFlags.map { "\"\($0)\"" }.joined(separator: " ")
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(socketPath)"
        export HYPERBUILD_HOME="\(homeURL.path)"
        exec "\(resolvedBin)" compile-launcher \(flagsJoined) -- "$@"
        """
        do {
            try script.write(to: wrapperURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperURL.path)
            return wrapperURL.path
        } catch {
            return nil
        }
    }

    public static func prepareSwiftCompilerLauncherScript(
        socketPath: String,
        hyperbuildBinaryPath: String,
        adaptiveThreads: Bool,
        distributed: Bool
    ) -> String? {
        let resolvedBin = resolveExecutablePath(hyperbuildBinaryPath)
        guard FileManager.default.isExecutableFile(atPath: resolvedBin) else { return nil }
        let realSwiftc = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
        let swiftCompiler = FileManager.default.isExecutableFile(atPath: realSwiftc) ? realSwiftc : "/usr/bin/swiftc"
        var flags: [String] = []
        if adaptiveThreads { flags.append("--adaptive-threads") }
        if distributed { flags.append("--distributed") }
        let homeURL = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let wrapperDir = homeURL.appendingPathComponent("tool-shims", isDirectory: true)
        try? FileManager.default.createDirectory(at: wrapperDir, withIntermediateDirectories: true)
        let wrapperURL = wrapperDir.appendingPathComponent("hyperbuild-swiftc-launcher")
        let flagsJoined = flags.map { "\"\($0)\"" }.joined(separator: " ")
        let script = """
        #!/bin/sh
        export HYPERBUILD_CAS_SOCKET="\(socketPath)"
        export HYPERBUILD_HOME="\(homeURL.path)"
        exec "\(resolvedBin)" compile-launcher \(flagsJoined) -- "\(swiftCompiler)" "$@"
        """
        do {
            try script.write(to: wrapperURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapperURL.path)
            return wrapperURL.path
        } catch {
            return nil
        }
    }

    public static func generateIDEXCConfigContent(
        socketPath: String,
        hyperbuildBinaryPath: String
    ) -> String {
        let l1HomeURL = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let casDir = l1HomeURL.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
        let sdkExpDir = l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true)
        let statDir = l1HomeURL.appendingPathComponent("sdk-stat-caches", isDirectory: true)
        for dir in [casDir, sdkExpDir, statDir, statDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let actoolLine: String = if let actoolWrapper = prepareToolWrapperScript(
            socketPath: socketPath,
            hyperbuildBinaryPath: hyperbuildBinaryPath,
            shimBinaryName: "hyperbuild-actool",
            wrapperBasename: "actool"
        ) {
            "ASSETCATALOG_EXEC = \(actoolWrapper)"
        } else {
            "// ASSETCATALOG_EXEC shim not found alongside hyperbuild binary"
        }

        let ibtoolLine: String = if let ibtoolWrapper = prepareToolWrapperScript(
            socketPath: socketPath,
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
        COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES = YES
        COMPILATION_CACHE_CAS_PATH = \(casDir.path)
        COMPILATION_CACHE_KEEP_CAS_DIRECTORY = YES
        COMPILATION_CACHE_REMOTE_SERVICE_PATH = \(socketPath)
        SDK_EXPLICIT_MODULES_OUTPUT_PATH = \(sdkExpDir.path)
        SDK_STAT_CACHE_DIR = \(statDir.path)
        SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION = YES
        SWIFT_USE_PARALLEL_WMO_TARGETS = YES
        SWIFT_EAGER_MODULE_EMISSION_IN_WMO = YES
        SWIFT_VALIDATE_CLANG_MODULES_ONCE_PER_BUILD_SESSION = YES
        SWIFT_ENABLE_COMPILE_CACHE = YES
        CLANG_ENABLE_COMPILE_CACHE = YES
        SWIFT_USE_INTEGRATED_DRIVER = YES
        SWIFT_ENABLE_EXPLICIT_MODULES = YES
        SWIFT_ENABLE_PREFIX_MAPPING = YES
        SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = YES
        CLANG_ENABLE_PREFIX_MAPPING = YES
        CLANG_ENABLE_PROJECT_PREFIX_MAPPING = YES
        SWIFT_OTHER_PREFIX_MAPPINGS = $(inherited) $(OBJROOT)=/^objroot $(SYMROOT)=/^symroot $(DERIVED_DATA_DIR)=/^dd $(PROJECT_DIR)=/^ws $(SRCROOT)=/^ws
        CLANG_OTHER_PREFIX_MAPPINGS = $(inherited) $(OBJROOT)=/^objroot $(SYMROOT)=/^symroot $(DERIVED_DATA_DIR)=/^dd $(PROJECT_DIR)=/^ws $(SRCROOT)=/^ws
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

    private static func runXcodebuildProcess(
        xcodeArgs: [String],
        assignedJobs: Int,
        plan: ProfileSettingsPlan,
        options: HyperBuildRequestOptions,
        streamToConsole: Bool,
        collector: HyperDiagnosticsCollector
    ) throws -> Int32 {
        var normalizedXcodeArgs = xcodeArgs
        for pathFlag in ["-derivedDataPath", "-workspace", "-project"] {
            if let flagIdx = normalizedXcodeArgs.firstIndex(of: pathFlag), flagIdx + 1 < normalizedXcodeArgs.count {
                let rawPath = normalizedXcodeArgs[flagIdx + 1]
                let absPath = rawPath.hasPrefix("/")
                    ? rawPath
                    : options.workingDirectory.appendingPathComponent(rawPath).path
                if pathFlag == "-derivedDataPath" {
                    try? FileManager.default.createDirectory(atPath: absPath, withIntermediateDirectories: true)
                }
                let resolvedPath = URL(fileURLWithPath: absPath).resolvingSymlinksInPath().path
                normalizedXcodeArgs[flagIdx + 1] = resolvedPath
            }
        }

        var finalArgs: [String] = []
        let userSpecifiedJobs = normalizedXcodeArgs.contains("-jobs")
        let userSpecifiedParallelTargets = normalizedXcodeArgs.contains("-parallelizeTargets")

        finalArgs.append(contentsOf: normalizedXcodeArgs)
        if !userSpecifiedJobs {
            finalArgs.append(contentsOf: ["-jobs", "\(assignedJobs)"])
        }
        if !userSpecifiedParallelTargets {
            finalArgs.append("-parallelizeTargets")
        }
        finalArgs.append("-IDEPackageEnablePrebuilts=YES")

        let l1HomeURL = URL(fileURLWithPath: options.socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let persistentPluginCASDir = l1HomeURL.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
        let persistentSDKExplicitDir = l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true)
        let persistentStatCacheRootDir = l1HomeURL.appendingPathComponent("sdk-stat-caches", isDirectory: true)
        let persistentStatSubdir = persistentStatCacheRootDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)

        if plan.persistDerivedCaches {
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

        var injectedSettings: [String] = [
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "COMPILATION_CACHE_ENABLE_PLUGIN=YES",
            "COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES",
            "COMPILATION_CACHE_REMOTE_SERVICE_PATH=\(options.socketPath)",
            "SWIFT_ENABLE_COMPILE_CACHE=YES",
            "CLANG_ENABLE_COMPILE_CACHE=YES",
            "SWIFT_USE_INTEGRATED_DRIVER=YES",
            "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES"
        ]
        if plan.forceWholeModule {
            injectedSettings.append("SWIFT_COMPILATION_MODE=wholemodule")
        }
        if plan.enableParallelWMO {
            injectedSettings.append("SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION=YES")
            injectedSettings.append("SWIFT_USE_PARALLEL_WMO_TARGETS=YES")
        }
        if plan.eagerModuleEmissionInWMO {
            injectedSettings.append("SWIFT_EAGER_MODULE_EMISSION_IN_WMO=YES")
        }
        if plan.validateClangModulesOnce {
            injectedSettings.append("SWIFT_VALIDATE_CLANG_MODULES_ONCE_PER_BUILD_SESSION=YES")
        }
        if plan.fuseBuildPhases {
            injectedSettings.append("FUSE_BUILD_PHASES=YES")
        }
        if plan.fuseBuildScriptPhases {
            injectedSettings.append("FUSE_BUILD_SCRIPT_PHASES=YES")
        }
        if plan.eagerLinking {
            injectedSettings.append("EAGER_LINKING=YES")
        }
        if plan.skipLinkerDeduplication {
            injectedSettings.append("LD_DONT_RUN_DEDUPLICATION=YES")
        }
        if plan.skipDsymGeneration {
            injectedSettings.append("DEBUG_INFORMATION_FORMAT=dwarf")
            injectedSettings.append("DWARF_DSYM_FILE_SHOULD_ACCOMPANY_PRODUCT=NO")
        }
        if plan.skipAppIntentsMetadata {
            injectedSettings.append("LM_SKIP_METADATA_EXTRACTION=YES")
        }
        if plan.persistDerivedCaches {
            let persistentModuleCacheDir = l1HomeURL.appendingPathComponent("clang-module-cache.noindex", isDirectory: true)
            try? FileManager.default.createDirectory(at: persistentModuleCacheDir, withIntermediateDirectories: true)
            injectedSettings.append(contentsOf: [
                "COMPILATION_CACHE_CAS_PATH=\(persistentPluginCASDir.path)",
                "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
                "SDK_EXPLICIT_MODULES_OUTPUT_PATH=\(persistentSDKExplicitDir.path)",
                "SDK_STAT_CACHE_DIR=\(persistentStatCacheRootDir.path)",
                "MODULE_CACHE_DIR=\(persistentModuleCacheDir.path)"
            ])
        }
        if options.forceExplicitClang {
            injectedSettings.append("CLANG_ENABLE_EXPLICIT_MODULES=YES")
        }
        if plan.disableIndexStore {
            injectedSettings.append("COMPILER_INDEX_STORE_ENABLE=NO")
        }
        if plan.distributedCompile,
           let clangLauncher = prepareCompilerLauncherScript(
               socketPath: options.socketPath,
               hyperbuildBinaryPath: options.hyperbuildBinaryPath,
               wrapperBasename: "hyperbuild-cc-launcher",
               modeFlags: ["--distributed"]
           ) {
            injectedSettings.append("C_COMPILER_LAUNCHER=\(clangLauncher)")
            injectedSettings.append("CLANG_ENABLE_EXPLICIT_MODULES_WITH_COMPILER_LAUNCHER=YES")
        }
        if (plan.adaptiveWMOThreads || plan.distributedCompile),
           let swiftLauncher = prepareSwiftCompilerLauncherScript(
               socketPath: options.socketPath,
               hyperbuildBinaryPath: options.hyperbuildBinaryPath,
               adaptiveThreads: plan.adaptiveWMOThreads,
               distributed: plan.distributedCompile
           ) {
            injectedSettings.append("SWIFT_EXEC=\(swiftLauncher)")
        }
        if plan.enableActoolCache,
           let actoolWrapper = prepareToolWrapperScript(
               socketPath: options.socketPath,
               hyperbuildBinaryPath: options.hyperbuildBinaryPath,
               shimBinaryName: "hyperbuild-actool",
               wrapperBasename: "actool"
           ) {
            injectedSettings.append("ASSETCATALOG_EXEC=\(actoolWrapper)")
        }
        if plan.enableIbtoolCache,
           let ibtoolWrapper = prepareToolWrapperScript(
               socketPath: options.socketPath,
               hyperbuildBinaryPath: options.hyperbuildBinaryPath,
               shimBinaryName: "hyperbuild-ibtool",
               wrapperBasename: "ibtool"
           ) {
            injectedSettings.append("IBC_EXEC=\(ibtoolWrapper)")
        }

        var extraPrefixMappings: [String] = [
            "$(OBJROOT)=/^objroot",
            "$(SYMROOT)=/^symroot",
            "$(DERIVED_DATA_DIR)=/^dd",
            "$(MODULE_CACHE_DIR)=/^modcache"
        ]
        if let ddRoot = extractOptionValue("-derivedDataPath", in: normalizedXcodeArgs) {
            let resolvedDD = URL(fileURLWithPath: ddRoot).resolvingSymlinksInPath().path
            extraPrefixMappings.append("\(resolvedDD)=/^dd")
            let stdDD = URL(fileURLWithPath: ddRoot).standardizedFileURL.path
            if stdDD != resolvedDD {
                extraPrefixMappings.append("\(stdDD)=/^dd")
            }
        }
        let wsRoot = inferWorkspaceRoot(from: normalizedXcodeArgs, fallbackDir: options.workingDirectory)
        let resolvedWS = URL(fileURLWithPath: wsRoot).resolvingSymlinksInPath().path
        extraPrefixMappings.append("\(resolvedWS)=/^ws")
        let stdWS = URL(fileURLWithPath: wsRoot).standardizedFileURL.path
        if stdWS != resolvedWS {
            extraPrefixMappings.append("\(stdWS)=/^ws")
        }

        let joinedMappings = extraPrefixMappings.joined(separator: " ")
        injectedSettings.append("SWIFT_OTHER_PREFIX_MAPPINGS=\(joinedMappings)")
        injectedSettings.append("CLANG_OTHER_PREFIX_MAPPINGS=\(joinedMappings)")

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
        if !plan.persistDerivedCaches, let ddPath = buildDerivedDataPath {
            seedSDKStatCaches(from: persistentStatSubdir, intoDerivedData: URL(fileURLWithPath: ddPath))
        }

        let cacheSessionBin = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/cache-build-session"
        let executablePath: String
        let processArgs: [String]
        if options.useSharedScanner && FileManager.default.isExecutableFile(atPath: cacheSessionBin) {
            executablePath = cacheSessionBin
            processArgs = ["/usr/bin/xcrun", "xcodebuild"] + finalArgs
        } else {
            executablePath = "/usr/bin/xcrun"
            processArgs = ["xcodebuild"] + finalArgs
        }

        var env = ProcessInfo.processInfo.environment
        env["HYPERBUILD_SHIM_BYPASS"] = "1"
        env["HYPERBUILD_CAS_SOCKET"] = options.socketPath

        let exitStatus = try runMonitoredProcess(
            executablePath: executablePath,
            arguments: processArgs,
            environment: env,
            workingDirectory: options.workingDirectory,
            streamToConsole: streamToConsole,
            collector: collector
        )

        if !plan.persistDerivedCaches, let ddPath = buildDerivedDataPath, exitStatus == 0 {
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
