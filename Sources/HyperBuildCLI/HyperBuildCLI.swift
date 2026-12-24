// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperBSPServer
import HyperCASDaemon
import HyperCASProtocol
import HyperDiagnostics
import HyperHostGovernor
import HyperMCPServer
import HyperProjectConfig
import HyperStorageEngine

public enum HyperBuildVersion {
    public static let current = "0.5.2"
}

@main
struct HyperBuildCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            return
        }

        let selfBin = CommandLine.arguments.first ?? "/usr/local/bin/hyperbuild"

        do {
            switch subcommand {
            case "daemon":
                try await runDaemonCommand(Array(args.dropFirst()))
            case "status":
                try await runStatusCommand(Array(args.dropFirst()))
            case "stop":
                runStopCommand()
            case "build":
                let code = try await runBuildOrTestCommand(action: "build", args: Array(args.dropFirst()), selfBin: selfBin)
                if code != 0 {
                    Darwin.exit(code)
                }
            case "test":
                let code = try await runBuildOrTestCommand(action: "test", args: Array(args.dropFirst()), selfBin: selfBin)
                if code != 0 {
                    Darwin.exit(code)
                }
            case "init":
                try IntegrationSetupManager.runInit(args: Array(args.dropFirst()), hyperbuildBin: selfBin)
            case "auth":
                try IntegrationSetupManager.runAuthCommand(args: Array(args.dropFirst()))
            case "xcode":
                try await IntegrationSetupManager.runXcodeCommand(args: Array(args.dropFirst()), hyperbuildBin: selfBin)
            case "xcode-config":
                runXcodeConfigCommand(Array(args.dropFirst()), selfBin: selfBin)
            case "shim":
                try IntegrationSetupManager.runShimCommand(args: Array(args.dropFirst()), hyperbuildBin: selfBin)
            case "agent":
                try IntegrationSetupManager.runAgentCommand(args: Array(args.dropFirst()), hyperbuildBin: selfBin)
            case "bsp":
                let server = HyperBSPServer()
                server.runStdioLoop()
            case "mcp":
                let server = HyperMCPServer(
                    defaultSocketPath: HyperPaths.defaultSocketPath,
                    hyperbuildBinaryPath: selfBin
                )
                await server.runStdioLoop()
            case "discover":
                try runDiscoverCommand(Array(args.dropFirst()))
            case "warmup":
                try await runWarmupCommand(Array(args.dropFirst()), selfBin: selfBin)
            case "script-cache":
                let code = try await runScriptCacheCommand(Array(args.dropFirst()))
                if code != 0 {
                    Darwin.exit(code)
                }
            case "compile-launcher":
                let code = await runCompileLauncherCommand(Array(args.dropFirst()))
                if code != 0 {
                    Darwin.exit(code)
                }
            case "flush":
                try await runFlushCommand(Array(args.dropFirst()))
            case "clone-workspace":
                try runCloneWorkspaceCommand(Array(args.dropFirst()))
            case "gc":
                try await runGCCommand(Array(args.dropFirst()))
            case "signature-hash":
                try runSignatureHashCommand(Array(args.dropFirst()))
            case "version", "--version", "-v":
                print("hyperbuild \(HyperBuildVersion.current) (arm64-apple-macosx, LLVM CAS v1 + BSP + MCP + DistributedCluster)")
                print(HyperBuildAttribution.copyrightNotice)
            case "help", "--help", "-h":
                printUsage()
            default:
                fputs("Unknown subcommand '\(subcommand)'.\n", stderr)
                printUsage()
                Darwin.exit(1)
            }
        } catch {
            fputs("[hyperbuild] Error: \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }
    }

    // MARK: - `hyperbuild build` & `hyperbuild test`

    private static func runBuildOrTestCommand(
        action: String,
        args: [String],
        selfBin: String
    ) async throws -> Int32 {
        var socketPath = HyperPaths.defaultSocketPath
        var remoteHubArg: String?
        var remoteToken: String?
        var maxStorageGBArg: String?
        var l3DirArg: String?
        var cacheMode: CacheSyncMode?
        var requestedProfile: BuildProfile = .auto
        var explicitFormat: OutputFormat?
        var isShimXcodebuild = false
        var useSharedScanner = true
        var forceExplicitClang = false
        var fastColdOverride: Bool?
        var adaptiveWMOOverride: Bool?
        var distributedCompileOverride: Bool?
        var explicitDisableIndexStore: Bool?
        var explicitEnableWholeModule: Bool?
        var enableActoolCache: Bool?
        var enableIbtoolCache: Bool?
        var persistDerivedCaches: Bool?
        var onlyTesting: [String] = []
        var skipTesting: [String] = []
        var passthroughArgs: [String] = []

        var idx = 0
        var passthrough = false
        while idx < args.count {
            let arg = args[idx]
            if passthrough {
                passthroughArgs.append(arg)
                idx += 1
                continue
            }
            switch arg {
            case "--":
                passthrough = true
            case "--socket":
                idx += 1; if idx < args.count { socketPath = args[idx] }
            case "--remote-hub":
                idx += 1
                if idx < args.count {
                    remoteHubArg = args[idx]
                    if cacheMode == nil { cacheMode = .readWrite }
                }
            case "--token":
                idx += 1; if idx < args.count { remoteToken = args[idx] }
            case "--max-size-gb":
                idx += 1; if idx < args.count { maxStorageGBArg = args[idx] }
            case "--l3-dir":
                idx += 1; if idx < args.count { l3DirArg = args[idx] }
            case "--mode":
                idx += 1
                if idx < args.count, let m = CacheSyncMode(rawValue: args[idx]) {
                    cacheMode = m
                }
            case "--profile":
                idx += 1
                if idx < args.count, let p = BuildProfile(rawValue: args[idx]) {
                    requestedProfile = p
                }
            case "--format":
                idx += 1
                if idx < args.count, let f = OutputFormat(rawValue: args[idx]) {
                    explicitFormat = f
                }
            case "--only", "--only-testing":
                idx += 1; if idx < args.count { onlyTesting.append(args[idx]) }
            case "--skip", "--skip-testing":
                idx += 1; if idx < args.count { skipTesting.append(args[idx]) }
            case "--shim-xcodebuild":
                isShimXcodebuild = true
            case "--shared-scanner":
                useSharedScanner = true
            case "--no-shared-scanner":
                useSharedScanner = false
            case "--no-explicit-clang-modules":
                forceExplicitClang = false
            case "--force-explicit-clang-modules":
                forceExplicitClang = true
            case "--fast-cold":
                fastColdOverride = true
            case "--no-fast-cold":
                fastColdOverride = false
            case "--adaptive-threads":
                adaptiveWMOOverride = true
            case "--no-adaptive-threads":
                adaptiveWMOOverride = false
            case "--distributed-compile":
                distributedCompileOverride = true
            case "--no-distributed-compile":
                distributedCompileOverride = false
            case "--keep-index-store":
                explicitDisableIndexStore = false
            case "--disable-index-store":
                explicitDisableIndexStore = true
            case "--no-actool-cache":
                enableActoolCache = false
            case "--no-ibtool-cache":
                enableIbtoolCache = false
            case "--isolated-derived-caches":
                persistDerivedCaches = false
            case "--preserve-compilation-mode":
                explicitEnableWholeModule = false
            case "--whole-module":
                explicitEnableWholeModule = true
            default:
                passthroughArgs.append(arg)
            }
            idx += 1
        }

        let workingDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

        // Transparent passthrough for metadata/export xcodebuild invocations (`-list`, `-showBuildSettings`, `-exportArchive`, etc.)
        if HyperBuildOrchestrator.isMetadataPassthroughInvocation(passthroughArgs) {
            return try HyperBuildOrchestrator.runPassthroughXcodebuild(
                args: passthroughArgs,
                workingDirectory: workingDir
            )
        }

        // Resolve output format: keep `human` for transparent xcodebuild shims (SweetPad, xcbeautify, xcodebuild.nvim)
        // unless HYPERBUILD_FORMAT or --format was explicitly requested.
        let resolvedFormat: OutputFormat = {
            if let explicitFormat {
                return explicitFormat
            }
            if let envFmt = ProcessInfo.processInfo.environment["HYPERBUILD_FORMAT"],
               let parsed = OutputFormat(rawValue: envFmt) {
                return parsed
            }
            if isShimXcodebuild {
                return .human
            }
            return .human
        }()

        // When invoked as `xcodebuild ... test` via shim, set action = "test"
        let resolvedAction = (isShimXcodebuild && passthroughArgs.contains("test")) ? "test" : action

        let opts = HyperBuildRequestOptions(
            action: resolvedAction,
            socketPath: socketPath,
            workingDirectory: workingDir,
            requestedProfile: requestedProfile,
            outputFormat: resolvedFormat,
            remoteHubOverride: remoteHubArg,
            remoteTokenOverride: remoteToken,
            maxStorageGBOverride: maxStorageGBArg,
            l3DirOverride: l3DirArg,
            cacheModeOverride: cacheMode,
            useSharedScanner: useSharedScanner,
            forceExplicitClang: forceExplicitClang,
            fastColdOverride: fastColdOverride,
            adaptiveWMOThreadsOverride: adaptiveWMOOverride,
            distributedCompileOverride: distributedCompileOverride,
            explicitDisableIndexStore: explicitDisableIndexStore,
            explicitEnableWholeModule: explicitEnableWholeModule,
            enableActoolCacheOverride: enableActoolCache,
            enableIbtoolCacheOverride: enableIbtoolCache,
            persistDerivedCachesOverride: persistDerivedCaches,
            onlyTesting: onlyTesting,
            skipTesting: skipTesting,
            passthroughArgs: passthroughArgs,
            hyperbuildBinaryPath: selfBin,
            quietSubprocessOutput: resolvedFormat != .human
        )

        let report = try await HyperBuildOrchestrator.execute(opts)
        if resolvedFormat != .human && resolvedFormat != .ndjson {
            let formatted = try HyperDiagnosticsRenderer.render(report: report, format: resolvedFormat)
            print(formatted)
        }
        return report.exitCode
    }

    // MARK: - `hyperbuild daemon`

    private static func runDaemonCommand(_ args: [String]) async throws {
        let cfg = HyperResolvedConfig.load()
        var socketPath = HyperPaths.defaultSocketPath
        var explicitStorageDir: URL?
        var tcpHost: String?
        var tcpPort: Int?
        var remoteHubHost: String?
        var remoteHubPort: Int?
        var cacheMode: CacheSyncMode = cfg.cacheMode
        var clusterHost: String?
        var clusterPort: Int?
        var clusterSeeds: [(host: String, port: Int)] = []
        var rbeWorkers: [(host: String, port: Int)] = cfg.rbeWorkers.compactMap { parseHostPort($0) }
        var readToken = ProcessInfo.processInfo.environment["HYPERBUILD_READ_TOKEN"]
        var writeToken = ProcessInfo.processInfo.environment["HYPERBUILD_WRITE_TOKEN"]
        var remoteToken = cfg.bearerToken
        let resolvedMaxGB: Double? = {
            if let cfgMax = cfg.maxSizeGB {
                return cfgMax > 0 ? cfgMax : nil
            }
            return HyperResolvedConfig.defaultLocalMaxSizeGB
        }()
        var maxStorageBytes: Int64? = resolvedMaxGB.map { Int64($0 * 1024.0 * 1024.0 * 1024.0) }
        var l3ArchiveDir: URL? = cfg.l3Dir.map { URL(fileURLWithPath: $0, isDirectory: true) }

        if let cfgHub = cfg.remoteHub, let (h, p) = parseHostPort(cfgHub) {
            remoteHubHost = h
            remoteHubPort = p
            if cacheMode == .localOnly {
                cacheMode = .readOnly
            }
        }

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--storage":
                i += 1; if i < args.count { explicitStorageDir = URL(fileURLWithPath: args[i], isDirectory: true) }
            case "--tcp-bind":
                i += 1
                if i < args.count, let (h, p) = parseHostPort(args[i]) {
                    tcpHost = h; tcpPort = p
                }
            case "--remote-hub":
                i += 1
                if i < args.count, let (h, p) = parseHostPort(args[i]) {
                    remoteHubHost = h; remoteHubPort = p
                    if cacheMode == .localOnly { cacheMode = .readWrite }
                }
            case "--mode":
                i += 1
                if i < args.count, let parsed = CacheSyncMode(rawValue: args[i]) {
                    cacheMode = parsed
                }
            case "--cluster-bind":
                i += 1
                if i < args.count, let (h, p) = parseHostPort(args[i]) {
                    clusterHost = h; clusterPort = p
                }
            case "--cluster-seed":
                i += 1
                if i < args.count, let (h, p) = parseHostPort(args[i]) {
                    clusterSeeds.append((h, p))
                }
            case "--rbe-worker":
                i += 1
                if i < args.count, let (h, p) = parseHostPort(args[i]) {
                    rbeWorkers.append((h, p))
                }
            case "--read-token":
                i += 1; if i < args.count { readToken = args[i] }
            case "--write-token":
                i += 1; if i < args.count { writeToken = args[i] }
            case "--token":
                i += 1; if i < args.count { remoteToken = args[i] }
            case "--max-size-gb":
                i += 1
                if i < args.count, let gb = Double(args[i]) {
                    maxStorageBytes = gb > 0 ? Int64(gb * 1024.0 * 1024.0 * 1024.0) : nil
                }
            case "--l3-dir":
                i += 1
                if i < args.count {
                    l3ArchiveDir = URL(fileURLWithPath: args[i], isDirectory: true)
                }
            default:
                break
            }
            i += 1
        }

        let storageDir = explicitStorageDir ?? URL(fileURLWithPath: socketPath)
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("cas-store", isDirectory: true)

        let config = HyperCASServerConfig(
            unixSocketPath: socketPath,
            tcpBindHost: tcpHost,
            tcpBindPort: tcpPort,
            storageDirectory: storageDir,
            cacheMode: cacheMode,
            remoteHubHost: remoteHubHost,
            remoteHubPort: remoteHubPort,
            clusterBindHost: clusterHost,
            clusterBindPort: clusterPort,
            clusterSeeds: clusterSeeds,
            rbeWorkers: rbeWorkers,
            readToken: readToken,
            writeToken: writeToken,
            remoteBearerToken: remoteToken,
            maxStorageBytes: maxStorageBytes,
            l3ArchiveDirectory: l3ArchiveDir
        )

        let server = try await HyperCASServer(config: config)
        try await server.start()

        let pidFile = URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("daemon.pid")
        try? "\(ProcessInfo.processInfo.processIdentifier)".write(to: pidFile, atomically: true, encoding: .utf8)

        print("[hyperbuildd] Active on unix://\(socketPath)")
        if let tcpHost, let actualPort = server.boundTCPPort {
            print("[hyperbuildd] Remote Hub gRPC listening on \(tcpHost):\(actualPort)")
        }
        if let remoteHubHost, let remoteHubPort {
            print("[hyperbuildd] Connected to Remote Hub \(remoteHubHost):\(remoteHubPort) (mode: \(cacheMode.rawValue))")
        }

        try await server.waitUntilClosed()
    }

    // MARK: - `hyperbuild status`, `discover`, `stop`, `gc`, `signature-hash`, `xcode-config`

    private static func runStatusCommand(_ args: [String]) async throws {
        let cfg = HyperResolvedConfig.load()
        var socketPath = HyperPaths.defaultSocketPath
        var tcpEndpoint: (String, Int)?
        var bearerToken = cfg.bearerToken
        var jsonOutput = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--hub":
                i += 1
                if i < args.count {
                    tcpEndpoint = parseHostPort(args[i])
                    if bearerToken == nil {
                        bearerToken = HyperTokenStore.retrieveToken(forHub: args[i])
                    }
                }
            case "--token":
                i += 1; if i < args.count { bearerToken = args[i] }
            case "--json":
                jsonOutput = true
            default:
                break
            }
            i += 1
        }

        let endpoint: HyperGRPCClient.Endpoint = if let (h, p) = tcpEndpoint {
            .tcp(host: h, port: p)
        } else {
            .unixSocket(socketPath)
        }

        let snap = try await HyperBuildOrchestrator.fetchStats(endpoint: endpoint, bearerToken: bearerToken)
        if jsonOutput {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(snap)
            print(String(decoding: data, as: UTF8.self))
            return
        }

        let kvTotal = snap.kvHits + snap.kvMisses
        let kvHitPct = kvTotal > 0 ? (Double(snap.kvHits) / Double(kvTotal) * 100.0) : 0.0
        let casTotal = snap.casHits + snap.casMisses
        let casHitPct = casTotal > 0 ? (Double(snap.casHits) / Double(casTotal) * 100.0) : 0.0

        print("=== HyperSwiftBuild Daemon Telemetry ===")
        print("Endpoint              : \(endpoint.description)")
        print("Cache Sync Mode       : \(snap.cacheMode.rawValue)")
        if let hub = snap.remoteHubEndpoint {
            print("Upstream Remote Hub   : \(hub) (hits: \(snap.remoteHits), puts: \(snap.remotePuts))")
        }
        print("Cluster Mesh Nodes    : \(snap.clusterMemberCount) (Singleflight coalesced waits: \(snap.singleflightCoalescedWaits))")
        print(String(format: "Action Cache (KV)     : %d hits / %d misses (%.1f%% hit rate), %d puts", snap.kvHits, snap.kvMisses, kvHitPct, snap.kvPuts))
        print(String(format: "Artifact Store (CAS)  : %d hits / %d misses (%.1f%% hit rate), %d puts", snap.casHits, snap.casMisses, casHitPct, snap.casPuts))
        print("Bytes Served (Cache)  : \(HyperBuildOrchestrator.formatBytes(snap.bytesServedFromCache))")
        if let maxBytes = snap.maxStorageBytes {
            print("L2 Daemon CAS Storage : \(HyperBuildOrchestrator.formatBytes(snap.bytesStoredUnique)) / \(HyperBuildOrchestrator.formatBytes(maxBytes)) quota (Dedup saved: \(HyperBuildOrchestrator.formatBytes(snap.bytesDeduplicatedSaved)))")
        } else {
            print("L2 Daemon CAS Storage : \(HyperBuildOrchestrator.formatBytes(snap.bytesStoredUnique)) (Dedup saved: \(HyperBuildOrchestrator.formatBytes(snap.bytesDeduplicatedSaved)))")
        }
        if tcpEndpoint == nil {
            let homeDir = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
            let l1CASBytes = directoryAllocatedBytes(at: homeDir.appendingPathComponent("llvm-cas.noindex", isDirectory: true))
            let sdkModBytes = directoryAllocatedBytes(at: homeDir.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true))
            print("L1 Toolchain CAS      : \(HyperBuildOrchestrator.formatBytes(l1CASBytes)) (SDK Explicit Modules: \(HyperBuildOrchestrator.formatBytes(sdkModBytes)))")
        }
        if snap.evictedBlobsTotal > 0 {
            print("LRU Evictions         : \(snap.evictedBlobsTotal) blobs freed (\(HyperBuildOrchestrator.formatBytes(snap.evictedBytesTotal)))")
        }
        if let l3 = snap.l3ArchivePath {
            print("L3 Persistent Archive : \(l3)")
        }
        print("Remote Token RBAC     : \(snap.authEnabled ? "enabled" : "disabled")")
        print("APFS Zero-Copy Clones : \(snap.zeroCopyCloneHits)")
        print("L0 Write-Behind Queue : \(snap.writeBehindPendingOps) pending / \(snap.writeBehindFlushedOps) flushed")
        if snap.distributedCompileJobs > 0 {
            print("Distributed RBE Jobs  : \(snap.distributedCompileJobs) compiled")
        }
        print("Host Governor         : \(snap.activeConcurrentBuilds) active builds | \(snap.totalPhysicalCores) physical cores | \(snap.availableMemoryMB) MB avail | thermal: \(snap.thermalState)")
    }

    private static func runWarmupCommand(_ args: [String], selfBin: String) async throws {
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var socketPath = HyperPaths.defaultSocketPath
        var platforms: [String] = []
        var sdkOnly = false
        var jsonOut = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--dir":
                i += 1; if i < args.count { dir = URL(fileURLWithPath: args[i], isDirectory: true) }
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--platforms":
                i += 1
                if i < args.count {
                    platforms = args[i].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                }
            case "--sdk-only":
                sdkOnly = true
            case "--json":
                jsonOut = true
            default:
                break
            }
            i += 1
        }

        let opts = WarmupOptions(
            workingDirectory: dir,
            socketPath: socketPath,
            hyperbuildBinaryPath: selfBin,
            platforms: platforms,
            sdkOnly: sdkOnly,
            resolveDependencies: !sdkOnly,
            quiet: jsonOut
        )
        let report = try await HyperToolchainWarmup.execute(opts)
        if jsonOut {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(report)
            print(String(decoding: data, as: UTF8.self))
        }
    }

    private static func runScriptCacheCommand(_ args: [String]) async throws -> Int32 {
        var phaseName = ProcessInfo.processInfo.environment["TARGET_NAME"] ?? "RunScript"
        var socketPath = HyperPaths.defaultSocketPath
        var inputs: [String] = []
        var outputs: [String] = []
        var command: [String] = []
        var inCommand = false

        var i = 0
        while i < args.count {
            if inCommand {
                command.append(args[i])
                i += 1
                continue
            }
            switch args[i] {
            case "--":
                inCommand = true
            case "--name":
                i += 1; if i < args.count { phaseName = args[i] }
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--input":
                i += 1; if i < args.count { inputs.append(args[i]) }
            case "--output":
                i += 1; if i < args.count { outputs.append(args[i]) }
            default:
                command.append(contentsOf: args[i...])
                inCommand = true
                i = args.count
                continue
            }
            i += 1
        }

        let outcome = try await HyperScriptMemoizer.runMemoized(
            phaseName: phaseName,
            declaredInputs: inputs,
            declaredOutputs: outputs,
            command: command,
            socketPath: socketPath
        )
        return outcome.exitCode
    }

    private static func runCompileLauncherCommand(_ args: [String]) async -> Int32 {
        var socketPath = ProcessInfo.processInfo.environment["HYPERBUILD_CAS_SOCKET"] ?? HyperPaths.defaultSocketPath
        var adaptive = false
        var distributed = false
        var compilerAndArgs: [String] = []
        var inCompiler = false

        var i = 0
        while i < args.count {
            if inCompiler {
                compilerAndArgs.append(args[i])
                i += 1
                continue
            }
            switch args[i] {
            case "--":
                inCompiler = true
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--adaptive-threads":
                adaptive = true
            case "--distributed":
                distributed = true
            default:
                compilerAndArgs.append(contentsOf: args[i...])
                inCompiler = true
                i = args.count
                continue
            }
            i += 1
        }

        guard let compiler = compilerAndArgs.first else {
            fputs("[hyperbuild:compile-launcher] Missing compiler executable.\n", stderr)
            return 2
        }

        let slotURL = URL(fileURLWithPath: socketPath)
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("adaptive-cores.slot")

        let opts = DistributedCompileLauncher.Options(
            socketPath: socketPath,
            slotFileURL: slotURL,
            adaptiveThreads: adaptive,
            distributed: distributed,
            compilerPath: compiler,
            compilerArgs: Array(compilerAndArgs.dropFirst())
        )
        return await DistributedCompileLauncher.execute(opts)
    }

    private static func runFlushCommand(_ args: [String]) async throws {
        var socketPath = HyperPaths.defaultSocketPath
        var i = 0
        while i < args.count {
            if args[i] == "--socket", i + 1 < args.count {
                socketPath = args[i + 1]
                i += 2
            } else {
                i += 1
            }
        }
        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))
        let raw = try await client.unaryCall(path: HyperGRPCPath.controlFlush, requestProtobuf: Data(), timeoutSeconds: 60)
        let resp = try JSONDecoder().decode(FlushWriteBehindResponse.self, from: raw)
        await client.shutdown()
        print("[hyperbuild] Flushed L0 write-behind store buffer: \(resp.drainedOperations) operations drained in \(resp.durationMilliseconds) ms.")
    }

    private static func runDiscoverCommand(_ args: [String]) throws {
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var includeSims = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--dir":
                i += 1; if i < args.count { dir = URL(fileURLWithPath: args[i], isDirectory: true) }
            case "--simulators":
                includeSims = true
            default:
                break
            }
            i += 1
        }
        guard let summary = WorkspaceDiscovery.inspect(directory: dir, includeSimulators: includeSims) else {
            throw NSError(
                domain: "HyperBuildCLI",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "No .xcworkspace, .xcodeproj, or Package.swift found in \(dir.path)"]
            )
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(summary)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func runStopCommand() {
        let pidFile = HyperPaths.homeDirectory.appendingPathComponent("daemon.pid")
        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr) {
            _ = Darwin.kill(pid, SIGTERM)
            try? FileManager.default.removeItem(at: pidFile)
            try? FileManager.default.removeItem(atPath: HyperPaths.defaultSocketPath)
            print("[hyperbuild] Sent SIGTERM to daemon PID \(pid).")
        } else {
            print("[hyperbuild] No running daemon PID file found at \(pidFile.path).")
        }
    }

    private static func runCloneWorkspaceCommand(_ args: [String]) throws {
        guard args.count >= 2 else {
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild clone-workspace <source-dir> <dest-dir>"]
            )
        }
        let src = URL(fileURLWithPath: args[0]).standardizedFileURL
        let dst = URL(fileURLWithPath: args[1]).standardizedFileURL
        let start = ContinuousClock.now
        try APFSWorkspaceCloner.cloneDirectoryZeroCopy(from: src, to: dst)
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        print(String(format: "[hyperbuild] APFS zero-copy CoW clone created at %@ in %.2f ms", dst.path, ms))
    }

    private static func directoryAllocatedBytes(at rootURL: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
               vals.isRegularFile == true {
                total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
            }
        }
        return total
    }

    private static func runGCCommand(_ args: [String]) async throws {
        let cfg = HyperResolvedConfig.load()
        var socketPath = HyperPaths.defaultSocketPath
        var tcpEndpoint: (String, Int)?
        var bearerToken = cfg.bearerToken
        var targetMaxBytes: Int64?
        var resetL1ToolchainCAS = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--hub":
                i += 1; if i < args.count { tcpEndpoint = parseHostPort(args[i]) }
            case "--token":
                i += 1; if i < args.count { bearerToken = args[i] }
            case "--max-size-gb":
                i += 1
                if i < args.count, let gb = Double(args[i]), gb >= 0 {
                    targetMaxBytes = Int64(gb * 1024.0 * 1024.0 * 1024.0)
                }
            case "--reset-l1", "--all":
                resetL1ToolchainCAS = true
            default:
                break
            }
            i += 1
        }

        let endpoint: HyperGRPCClient.Endpoint = if let (h, p) = tcpEndpoint {
            .tcp(host: h, port: p)
        } else {
            .unixSocket(socketPath)
        }

        let client = HyperGRPCClient(endpoint: endpoint, bearerToken: bearerToken)
        let reqData: Data
        if let targetMaxBytes {
            reqData = try JSONEncoder().encode(GCRequest(targetMaxBytes: targetMaxBytes))
        } else {
            reqData = Data()
        }
        let respRaw = try await client.unaryCall(path: HyperGRPCPath.controlRunGC, requestProtobuf: reqData, timeoutSeconds: 30)
        let resp = try JSONDecoder().decode(GCResponse.self, from: respRaw)
        await client.shutdown()

        print(String(
            format: "[hyperbuild] L2 LRU GC complete: evicted %d blobs (%@ freed), remaining L2 storage: %@",
            resp.evictedBlobs,
            HyperBuildOrchestrator.formatBytes(resp.bytesFreed),
            HyperBuildOrchestrator.formatBytes(resp.remainingBytes)
        ))

        if resetL1ToolchainCAS && tcpEndpoint == nil {
            let homeDir = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
            let l1CASDir = homeDir.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
            let beforeBytes = directoryAllocatedBytes(at: l1CASDir)
            try? FileManager.default.removeItem(at: l1CASDir)
            try? FileManager.default.createDirectory(at: l1CASDir, withIntermediateDirectories: true)
            print("[hyperbuild] Reset L1 Toolchain CAS (\(l1CASDir.path)): \(HyperBuildOrchestrator.formatBytes(beforeBytes)) freed.")
        }
    }

    private static func runSignatureHashCommand(_ args: [String]) throws {
        var targetPath: String?
        var jsonOutput = false
        for arg in args {
            if arg == "--json" {
                jsonOutput = true
            } else if targetPath == nil {
                targetPath = arg
            }
        }
        guard let targetPath else {
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild signature-hash <file-or-dir> [--json]"]
            )
        }
        let summary = try SignatureCutoffScanner.scan(path: URL(fileURLWithPath: targetPath))
        if jsonOutput {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(summary)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("=== HyperSwiftBuild Swift Signature Early-Cutoff Scan ===")
            print("Target Path          : \(summary.targetPath)")
            print("Swift Files Scanned  : \(summary.swiftFileCount)")
            print("API Signature SHA256 : \(summary.apiSignatureHashHex)")
            print("Full Source SHA256   : \(summary.fullSourceHashHex)")
            print(String(format: "Scan Time            : %.2f ms", summary.scanDurationMilliseconds))
        }
    }

    private static func runXcodeConfigCommand(_ args: [String], selfBin: String) {
        var socketPath = HyperPaths.defaultSocketPath
        var i = 0
        while i < args.count {
            if args[i] == "--socket", i + 1 < args.count {
                socketPath = args[i + 1]
                i += 2
            } else {
                i += 1
            }
        }
        print(HyperBuildOrchestrator.generateIDEXCConfigContent(socketPath: socketPath, hyperbuildBinaryPath: selfBin))
    }

    private static func parseHostPort(_ raw: String) -> (String, Int)? {
        guard let colon = raw.lastIndex(of: ":") else { return nil }
        let host = String(raw[..<colon])
        guard let port = Int(raw[raw.index(after: colon)...]), !host.isEmpty, port >= 0 else {
            return nil
        }
        return (host, port)
    }

    private static func printUsage() {
        print("""
        HyperSwiftBuild \(HyperBuildVersion.current) - Multi-IDE, Editor & AI Agent Accelerated Apple Build Engine

        BUILD & TEST:
          hyperbuild build [--profile auto|ci|fast|ide|agent|preview] [--fast-cold] [--adaptive-threads] [--distributed-compile] [--format human|agent|json|ndjson|sarif] [--] [args...]
          hyperbuild test  [--profile auto|agent|ide|ci|fast] [--fast-cold] [--format human|agent|json] [--only <Target/Suite>] [--] [args...]

        COLD-BUILD ACCELERATION & PRE-WARMING:
          hyperbuild warmup [--dir <path>] [--platforms macosx,iphonesimulator] [--sdk-only] [--json]
          hyperbuild script-cache [--name <phase>] [--input <path>]... [--output <path>]... -- <command...>
          hyperbuild compile-launcher [--adaptive-threads] [--distributed] -- <compiler> <args...>
          hyperbuild flush [--socket <path>]

        IDE, EDITOR & AI AGENT INTEGRATIONS:
          hyperbuild init [--bsp] [--vscode] [--zed] [--xcode] [--all] [--hub <host:port>]
          hyperbuild xcode <setup|open|status|uninstall> [--mode xcconfig|global|proxy]
          hyperbuild bsp                                           # Native Build Server Protocol (sourcekit-lsp)
          hyperbuild mcp                                           # Model Context Protocol stdio server for AI Agents
          hyperbuild shim <install|uninstall|status|path>          # Transparent xcodebuild shim (SweetPad, Neovim, Fastlane, Tuist)
          hyperbuild agent <setup|rewrite-hook> [--claude] [--global]
          hyperbuild auth <login|status|logout> [--hub <host:port>] [--token <tok>]
          hyperbuild discover [--dir <path>] [--simulators]

        DAEMON & CLUSTER OPERATIONS:
          hyperbuild daemon [--socket <path>] [--tcp-bind <host:port>] [--remote-hub <host:port>] [--rbe-worker <host:port>] [--mode local-only|read-only|read-write] [--max-size-gb <GB>] [--l3-dir <path>]
          hyperbuild status [--socket <path> | --hub <host:port>] [--token <tok>] [--json]
          hyperbuild gc [--socket <path> | --hub <host:port>] [--max-size-gb <GB>]
          hyperbuild signature-hash <file-or-dir> [--json]
          hyperbuild clone-workspace <source-dir> <dest-dir>
          hyperbuild xcode-config [--socket <path>]
          hyperbuild stop
          hyperbuild version
        """)
    }
}
