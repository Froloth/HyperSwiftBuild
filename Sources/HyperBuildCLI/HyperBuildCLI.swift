// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASDaemon
import HyperCASProtocol
import HyperHostGovernor
import HyperStorageEngine

public enum HyperBuildVersion {
    public static let current = "0.3.0"
}

@main
struct HyperBuildCLI {
    static var defaultHomeDirectory: URL {
        if let envHome = ProcessInfo.processInfo.environment["HYPERBUILD_HOME"], !envHome.isEmpty {
            return URL(fileURLWithPath: envHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hyperbuild", isDirectory: true)
    }

    static var defaultSocketPath: String {
        defaultHomeDirectory.appendingPathComponent("cas.sock").path
    }

    static var defaultStorageDir: URL {
        defaultHomeDirectory.appendingPathComponent("cas-store", isDirectory: true)
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcommand = args.first else {
            printUsage()
            return
        }

        do {
            switch subcommand {
            case "daemon":
                try await runDaemonCommand(Array(args.dropFirst()))
            case "status":
                try await runStatusCommand(Array(args.dropFirst()))
            case "stop":
                runStopCommand()
            case "build":
                let code = try await runBuildCommand(Array(args.dropFirst()))
                if code != 0 {
                    Darwin.exit(code)
                }
            case "clone-workspace":
                try runCloneWorkspaceCommand(Array(args.dropFirst()))
            case "gc":
                try await runGCCommand(Array(args.dropFirst()))
            case "signature-hash":
                try runSignatureHashCommand(Array(args.dropFirst()))
            case "xcode-config":
                runXcodeConfigCommand(Array(args.dropFirst()))
            case "version", "--version", "-v":
                print("hyperbuild \(HyperBuildVersion.current) (arm64-apple-macosx, LLVM CAS v1 + DistributedCluster)")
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

    // MARK: - `hyperbuild daemon`

    private static func runDaemonCommand(_ args: [String]) async throws {
        var socketPath = defaultSocketPath
        var explicitStorageDir: URL?
        var tcpHost: String?
        var tcpPort: Int?
        var remoteHubHost: String?
        var remoteHubPort: Int?
        var cacheMode: CacheSyncMode = .localOnly
        var clusterHost: String?
        var clusterPort: Int?
        var clusterSeeds: [(host: String, port: Int)] = []
        var readToken = ProcessInfo.processInfo.environment["HYPERBUILD_READ_TOKEN"]
        var writeToken = ProcessInfo.processInfo.environment["HYPERBUILD_WRITE_TOKEN"]
        var remoteToken = ProcessInfo.processInfo.environment["HYPERBUILD_TOKEN"]
        var maxStorageBytes: Int64?
        var l3ArchiveDir: URL?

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
            case "--read-token":
                i += 1; if i < args.count { readToken = args[i] }
            case "--write-token":
                i += 1; if i < args.count { writeToken = args[i] }
            case "--token":
                i += 1; if i < args.count { remoteToken = args[i] }
            case "--max-size-gb":
                i += 1
                if i < args.count, let gb = Double(args[i]), gb > 0 {
                    maxStorageBytes = Int64(gb * 1024.0 * 1024.0 * 1024.0)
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

    // MARK: - `hyperbuild status`

    private static func runStatusCommand(_ args: [String]) async throws {
        var socketPath = defaultSocketPath
        var tcpEndpoint: (String, Int)?
        var bearerToken = ProcessInfo.processInfo.environment["HYPERBUILD_TOKEN"]
        var jsonOutput = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                i += 1; if i < args.count { socketPath = args[i] }
            case "--hub":
                i += 1; if i < args.count { tcpEndpoint = parseHostPort(args[i]) }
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

        let snap = try await fetchStats(endpoint: endpoint, bearerToken: bearerToken)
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
        print("Bytes Served (Cache)  : \(formatBytes(snap.bytesServedFromCache))")
        if let maxBytes = snap.maxStorageBytes {
            print("Unique CAS Storage    : \(formatBytes(snap.bytesStoredUnique)) / \(formatBytes(maxBytes)) quota (Dedup saved: \(formatBytes(snap.bytesDeduplicatedSaved)))")
        } else {
            print("Unique CAS Storage    : \(formatBytes(snap.bytesStoredUnique)) (Dedup saved: \(formatBytes(snap.bytesDeduplicatedSaved)))")
        }
        if snap.evictedBlobsTotal > 0 {
            print("LRU Evictions         : \(snap.evictedBlobsTotal) blobs freed (\(formatBytes(snap.evictedBytesTotal)))")
        }
        if let l3 = snap.l3ArchivePath {
            print("L3 Persistent Archive : \(l3)")
        }
        print("Remote Token RBAC     : \(snap.authEnabled ? "enabled" : "disabled")")
        print("APFS Zero-Copy Clones : \(snap.zeroCopyCloneHits)")
        print("Host Governor         : \(snap.activeConcurrentBuilds) active builds | \(snap.totalPhysicalCores) physical cores | \(snap.availableMemoryMB) MB avail | thermal: \(snap.thermalState)")
    }

    private static func runStopCommand() {
        let pidFile = defaultHomeDirectory.appendingPathComponent("daemon.pid")
        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr) {
            _ = Darwin.kill(pid, SIGTERM)
            try? FileManager.default.removeItem(at: pidFile)
            try? FileManager.default.removeItem(atPath: defaultSocketPath)
            print("[hyperbuild] Sent SIGTERM to daemon PID \(pid).")
        } else {
            print("[hyperbuild] No running daemon PID file found at \(pidFile.path).")
        }
    }

    // MARK: - `hyperbuild build`

    private static func runBuildCommand(_ args: [String]) async throws -> Int32 {
        var socketPath = defaultSocketPath
        var remoteHubArg: String?
        var remoteToken = ProcessInfo.processInfo.environment["HYPERBUILD_TOKEN"]
        var maxStorageGBArg: String?
        var l3DirArg: String?
        var cacheMode: CacheSyncMode = .localOnly
        var useSharedScanner = true
        var forceExplicitClang = false
        var disableIndexStore = true
        var enableActoolCache = true
        var enableIbtoolCache = true
        var persistDerivedCaches = true
        var enableWholeModule = true
        var xcodeArgs: [String] = []

        var idx = 0
        var passthrough = false
        while idx < args.count {
            let arg = args[idx]
            if passthrough {
                xcodeArgs.append(arg)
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
                    if cacheMode == .localOnly { cacheMode = .readWrite }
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
            case "--no-shared-scanner":
                useSharedScanner = false
            case "--no-explicit-clang-modules":
                forceExplicitClang = false
            case "--force-explicit-clang-modules":
                forceExplicitClang = true
            case "--keep-index-store":
                disableIndexStore = false
            case "--no-actool-cache":
                enableActoolCache = false
            case "--no-ibtool-cache":
                enableIbtoolCache = false
            case "--isolated-derived-caches":
                persistDerivedCaches = false
            case "--preserve-compilation-mode":
                enableWholeModule = false
            default:
                xcodeArgs.append(arg)
            }
            idx += 1
        }

        // Fast pass-through for non-compilation xcodebuild invocations (e.g., xkode's -exportArchive, -list, -showBuildSettings)
        let passthroughOnlyFlags: Set<String> = [
            "-exportArchive", "-exportNotarizedApp", "-list", "-showBuildSettings", "-showdestinations", "-version"
        ]
        if !passthroughOnlyFlags.isDisjoint(with: xcodeArgs) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["xcodebuild"] + xcodeArgs
            p.standardOutput = FileHandle.standardOutput
            p.standardError = FileHandle.standardError
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }

        try await ensureDaemonRunning(
            socketPath: socketPath,
            remoteHubArg: remoteHubArg,
            remoteToken: remoteToken,
            maxStorageGBArg: maxStorageGBArg,
            l3DirArg: l3DirArg,
            cacheMode: cacheMode
        )

        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))

        let beforeStats = try? await fetchStats(client: client)

        // Acquire dynamic multi-tenant concurrency slot budget from HostResourceGovernor
        let projectLabel = inferProjectLabel(from: xcodeArgs)
        let leaseReqData = try JSONEncoder().encode(SlotLeaseRequest(projectLabel: projectLabel))
        let leaseRespData = try await client.unaryCall(path: HyperGRPCPath.controlAcquireSlot, requestProtobuf: leaseReqData)
        let lease = try JSONDecoder().decode(SlotLeaseResponse.self, from: leaseRespData)

        // Canonicalize path arguments (-derivedDataPath, -workspace, -project) via realpath/resolvingSymlinksInPath()
        // creating -derivedDataPath directory first if needed so non-existent leaf paths under /tmp or /var resolve to /private/...!
        var normalizedXcodeArgs = xcodeArgs
        for pathFlag in ["-derivedDataPath", "-workspace", "-project"] {
            if let flagIdx = normalizedXcodeArgs.firstIndex(of: pathFlag), flagIdx + 1 < normalizedXcodeArgs.count {
                let rawPath = normalizedXcodeArgs[flagIdx + 1]
                if pathFlag == "-derivedDataPath" {
                    try? FileManager.default.createDirectory(atPath: rawPath, withIntermediateDirectories: true)
                }
                let resolvedPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
                normalizedXcodeArgs[flagIdx + 1] = resolvedPath
            }
        }

        // Assemble optimized command line without modifying user project files (Zero-Migration)
        var finalArgs: [String] = []
        let userSpecifiedJobs = normalizedXcodeArgs.contains("-jobs")
        let userSpecifiedParallelTargets = normalizedXcodeArgs.contains("-parallelizeTargets")

        finalArgs.append(contentsOf: normalizedXcodeArgs)
        if !userSpecifiedJobs {
            finalArgs.append(contentsOf: ["-jobs", "\(lease.assignedJobs)"])
        }
        if !userSpecifiedParallelTargets {
            finalArgs.append("-parallelizeTargets")
        }

        // Enable SwiftSyntax prebuilts for zero-cost host macros
        finalArgs.append("-IDEPackageEnablePrebuilts=YES")

        let l1HomeURL = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let persistentPluginCASDir = l1HomeURL.appendingPathComponent("llvm-cas.noindex", isDirectory: true)
        let persistentSDKExplicitDir = l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex", isDirectory: true)
        let persistentStatCacheRootDir = l1HomeURL.appendingPathComponent("sdk-stat-caches", isDirectory: true)

        if persistDerivedCaches {
            for dir in [persistentPluginCASDir, persistentSDKExplicitDir, persistentStatCacheRootDir] {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            // Migrate any v0.2.0 flat *.sdkstatcache files into SDKStatCaches.noindex/
            let statSubdir = persistentStatCacheRootDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)
            try? FileManager.default.createDirectory(at: statSubdir, withIntermediateDirectories: true)
            if let flatFiles = try? FileManager.default.contentsOfDirectory(at: persistentStatCacheRootDir, includingPropertiesForKeys: nil) {
                for src in flatFiles where src.pathExtension == "sdkstatcache" {
                    let dst = statSubdir.appendingPathComponent(src.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: dst.path) {
                        if Darwin.clonefile(src.path, dst.path, 0) != 0 {
                            try? FileManager.default.copyItem(at: src, to: dst)
                        }
                    }
                }
            }
        }

        // Inject Xcode 27.3 verified LLVM CAS, persistent L1 mmap CAS & SDK Explicit Module paths outside DerivedData,
        // parallel Whole-Module compilation graph optimization (eliminating single-threaded SwiftDriverJobDiscovery bottlenecks),
        // remote gRPC socket sync, Explicit Modules, and Machine-Independent Prefix Mapping
        var injectedSettings: [String] = [
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "COMPILATION_CACHE_ENABLE_PLUGIN=YES",
            "COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES=YES",
            "COMPILATION_CACHE_REMOTE_SERVICE_PATH=\(socketPath)",
            "SWIFT_ENABLE_COMPILE_CACHE=YES",
            "CLANG_ENABLE_COMPILE_CACHE=YES",
            "SWIFT_USE_INTEGRATED_DRIVER=YES",
            "SWIFT_ENABLE_EXPLICIT_MODULES=YES",
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES"
        ]
        if enableWholeModule {
            injectedSettings.append(contentsOf: [
                "SWIFT_COMPILATION_MODE=wholemodule",
                "SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION=YES"
            ])
        }
        if persistDerivedCaches {
            injectedSettings.append(contentsOf: [
                "COMPILATION_CACHE_CAS_PATH=\(persistentPluginCASDir.path)",
                "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
                "SDK_EXPLICIT_MODULES_OUTPUT_PATH=\(persistentSDKExplicitDir.path)",
                "SDK_STAT_CACHE_DIR=\(persistentStatCacheRootDir.path)"
            ])
        }
        // Note: Xcode 27+ already defaults CLANG_ENABLE_EXPLICIT_MODULES=YES while respecting per-target opt-outs for legacy non-modular C/Obj-C++ targets.
        if forceExplicitClang {
            injectedSettings.append("CLANG_ENABLE_EXPLICIT_MODULES=YES")
        }
        if disableIndexStore {
            injectedSettings.append("COMPILER_INDEX_STORE_ENABLE=NO")
        }
        if enableActoolCache, let actoolWrapper = prepareToolWrapperScript(socketPath: socketPath, shimBinaryName: "hyperbuild-actool", wrapperBasename: "actool") {
            injectedSettings.append("ASSETCATALOG_EXEC=\(actoolWrapper)")
        }
        if enableIbtoolCache, let ibtoolWrapper = prepareToolWrapperScript(socketPath: socketPath, shimBinaryName: "hyperbuild-ibtool", wrapperBasename: "ibtool") {
            injectedSettings.append("IBC_EXEC=\(ibtoolWrapper)")
        }

        // Canonicalize OBJROOT, SYMROOT, DERIVED_DATA_DIR, and workspace root for BOTH Swift and Clang
        // so multi-package workspaces and Obj-C/C targets achieve 100% cache hit rates across different DerivedData & Runner paths.
        var extraPrefixMappings: [String] = [
            "$(OBJROOT)=/^objroot",
            "$(SYMROOT)=/^symroot",
            "$(DERIVED_DATA_DIR)=/^dd"
        ]
        if let ddRoot = extractOptionValue("-derivedDataPath", in: normalizedXcodeArgs) {
            let resolvedDD = URL(fileURLWithPath: ddRoot).resolvingSymlinksInPath().path
            extraPrefixMappings.append("\(resolvedDD)=/^dd")
            let stdDD = URL(fileURLWithPath: ddRoot).standardizedFileURL.path
            if stdDD != resolvedDD {
                extraPrefixMappings.append("\(stdDD)=/^dd")
            }
        }
        if let wsRoot = inferWorkspaceRoot(from: normalizedXcodeArgs) {
            let resolvedWS = URL(fileURLWithPath: wsRoot).resolvingSymlinksInPath().path
            extraPrefixMappings.append("\(resolvedWS)=/^ws")
            let stdWS = URL(fileURLWithPath: wsRoot).standardizedFileURL.path
            if stdWS != resolvedWS {
                extraPrefixMappings.append("\(stdWS)=/^ws")
            }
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

        // Seed SDKStatCaches.noindex from HyperSwiftBuild's persistent L1 stat-cache pool via APFS zero-copy clonefile(2)
        // so fresh DerivedData builds skip 1.5s-3.0s of redundant Apple SDK VFS stat scanning!
        let persistentStatCacheDir = persistentStatCacheRootDir.appendingPathComponent("SDKStatCaches.noindex", isDirectory: true)
        let buildDerivedDataPath = extractOptionValue("-derivedDataPath", in: normalizedXcodeArgs)
        if !persistDerivedCaches, let ddPath = buildDerivedDataPath {
            seedSDKStatCaches(from: persistentStatCacheDir, intoDerivedData: URL(fileURLWithPath: ddPath))
        }

        print("[hyperbuild] Slot leased: -jobs \(lease.assignedJobs) (active concurrent builds on host: \(lease.activeConcurrentBuilds)) | socket: \(socketPath)")

        let startClock = ContinuousClock.now
        let process = Process()
        let cacheSessionBin = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/cache-build-session"
        if useSharedScanner && FileManager.default.isExecutableFile(atPath: cacheSessionBin) {
            process.executableURL = URL(fileURLWithPath: cacheSessionBin)
            process.arguments = ["/usr/bin/xcrun", "xcodebuild"] + finalArgs
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["xcodebuild"] + finalArgs
        }

        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        let exitStatus: Int32
        do {
            try process.run()
            process.waitUntilExit()
            exitStatus = process.terminationStatus
        } catch {
            if let releaseData = try? JSONEncoder().encode(SlotReleaseRequest(leaseID: lease.leaseID)) {
                _ = try? await client.unaryCall(path: HyperGRPCPath.controlReleaseSlot, requestProtobuf: releaseData)
            }
            await client.shutdown()
            throw error
        }

        if !persistDerivedCaches, let ddPath = buildDerivedDataPath, exitStatus == 0 {
            harvestSDKStatCaches(fromDerivedData: URL(fileURLWithPath: ddPath), into: persistentStatCacheDir)
        }

        if let releaseData = try? JSONEncoder().encode(SlotReleaseRequest(leaseID: lease.leaseID)) {
            _ = try? await client.unaryCall(path: HyperGRPCPath.controlReleaseSlot, requestProtobuf: releaseData)
        }

        let elapsed = ContinuousClock.now - startClock
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        if let afterStats = try? await fetchStats(client: client), let beforeStats {
            let dKVHits = afterStats.kvHits - beforeStats.kvHits
            let dKVMisses = afterStats.kvMisses - beforeStats.kvMisses
            let dCASHits = afterStats.casHits - beforeStats.casHits
            let dBytes = afterStats.bytesServedFromCache - beforeStats.bytesServedFromCache
            let dTotal = dKVHits + dKVMisses
            if dTotal == 0 && persistDerivedCaches {
                print(String(
                    format: "[hyperbuild] Finished in %.2fs (exit %d) | L1 Plugin CAS: direct mmap hit (0 L2 misses) | L2 objects served: %d (%@)",
                    seconds,
                    exitStatus,
                    dCASHits,
                    formatBytes(dBytes)
                ))
            } else {
                let hitPct = dTotal > 0 ? (Double(dKVHits) / Double(dTotal) * 100.0) : 0.0
                print(String(
                    format: "[hyperbuild] Finished in %.2fs (exit %d) | Action Cache: %d hits / %d misses (%.1f%%) | CAS objects served: %d (%@)",
                    seconds,
                    exitStatus,
                    dKVHits,
                    dKVMisses,
                    hitPct,
                    dCASHits,
                    formatBytes(dBytes)
                ))
            }
        } else {
            print(String(format: "[hyperbuild] Finished in %.2fs (exit %d)", seconds, exitStatus))
        }

        await client.shutdown()
        return exitStatus
    }

    // MARK: - `hyperbuild clone-workspace`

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

    // MARK: - `hyperbuild gc` & `hyperbuild signature-hash`

    private static func runGCCommand(_ args: [String]) async throws {
        var socketPath = defaultSocketPath
        var tcpEndpoint: (String, Int)?
        var bearerToken = ProcessInfo.processInfo.environment["HYPERBUILD_TOKEN"]
        var targetMaxBytes: Int64?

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
            format: "[hyperbuild] LRU GC complete: evicted %d blobs (%@ freed), remaining L1 storage: %@",
            resp.evictedBlobs,
            formatBytes(resp.bytesFreed),
            formatBytes(resp.remainingBytes)
        ))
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

    // MARK: - Daemon Auto-Bootstrap & Helpers

    private static func ensureDaemonRunning(
        socketPath: String,
        remoteHubArg: String?,
        remoteToken: String?,
        maxStorageGBArg: String?,
        l3DirArg: String?,
        cacheMode: CacheSyncMode
    ) async throws {
        if FileManager.default.fileExists(atPath: socketPath) {
            if (try? await fetchStats(endpoint: .unixSocket(socketPath))) != nil {
                return
            }
        }

        let selfBinary = CommandLine.arguments[0]
        let logDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("daemon.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        let logHandle = try FileHandle(forWritingTo: logURL)
        try logHandle.seekToEnd()

        var daemonArgs = ["daemon", "--socket", socketPath, "--mode", cacheMode.rawValue]
        if let remoteHubArg {
            daemonArgs.append(contentsOf: ["--remote-hub", remoteHubArg])
        }
        if let remoteToken, !remoteToken.isEmpty {
            daemonArgs.append(contentsOf: ["--token", remoteToken])
        }
        if let maxStorageGBArg {
            daemonArgs.append(contentsOf: ["--max-size-gb", maxStorageGBArg])
        }
        if let l3DirArg {
            daemonArgs.append(contentsOf: ["--l3-dir", l3DirArg])
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: selfBinary)
        proc.arguments = daemonArgs
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        try proc.run()

        // Poll up to 25 seconds for Unix socket readiness (large pre-populated L1 CAS stores scan 100k+ entries on startup)
        for _ in 0 ..< 250 {
            try await Task.sleep(for: .milliseconds(100))
            if FileManager.default.fileExists(atPath: socketPath),
               (try? await fetchStats(endpoint: .unixSocket(socketPath))) != nil {
                return
            }
        }
        throw NSError(
            domain: "HyperBuildCLI",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for hyperbuild daemon on \(socketPath)"]
        )
    }

    private static func fetchStats(endpoint: HyperGRPCClient.Endpoint, bearerToken: String? = nil) async throws -> DaemonTelemetrySnapshot {
        let client = HyperGRPCClient(endpoint: endpoint, bearerToken: bearerToken)
        defer {
            Task { await client.shutdown() }
        }
        return try await fetchStats(client: client)
    }

    private static func fetchStats(client: HyperGRPCClient) async throws -> DaemonTelemetrySnapshot {
        let raw = try await client.unaryCall(path: HyperGRPCPath.controlStats, requestProtobuf: Data(), timeoutSeconds: 3)
        return try JSONDecoder().decode(DaemonTelemetrySnapshot.self, from: raw)
    }

    private static func parseHostPort(_ raw: String) -> (String, Int)? {
        guard let colon = raw.lastIndex(of: ":") else { return nil }
        let host = String(raw[..<colon])
        guard let port = Int(raw[raw.index(after: colon)...]), !host.isEmpty, port >= 0 else {
            return nil
        }
        return (host, port)
    }

    private static func extractOptionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func inferProjectLabel(from args: [String]) -> String {
        if let ws = extractOptionValue("-workspace", in: args) {
            return URL(fileURLWithPath: ws).lastPathComponent
        }
        if let proj = extractOptionValue("-project", in: args) {
            return URL(fileURLWithPath: proj).lastPathComponent
        }
        if let scheme = extractOptionValue("-scheme", in: args) {
            return scheme
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).lastPathComponent
    }

    private static func inferWorkspaceRoot(from args: [String]) -> String? {
        if let ws = extractOptionValue("-workspace", in: args) {
            return URL(fileURLWithPath: ws).standardizedFileURL.deletingLastPathComponent().path
        }
        if let proj = extractOptionValue("-project", in: args) {
            return URL(fileURLWithPath: proj).standardizedFileURL.deletingLastPathComponent().path
        }
        return FileManager.default.currentDirectoryPath
    }

    private static func prepareToolWrapperScript(
        socketPath: String,
        shimBinaryName: String,
        wrapperBasename: String
    ) -> String? {
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let shimURL = selfURL.deletingLastPathComponent().appendingPathComponent(shimBinaryName)
        guard FileManager.default.isExecutableFile(atPath: shimURL.path) else {
            return nil
        }
        // IMPORTANT: SWBBuildService keys the `--version` XML dictionary by `com.apple.<executable-basename>.version`,
        // so the wrapper executable MUST keep the exact basename (`actool` or `ibtool`)!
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

    private static func formatBytes(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var val = Double(bytes)
        var u = 0
        while val >= 1024.0 && u + 1 < units.count {
            val /= 1024.0
            u += 1
        }
        return u == 0 ? "\(bytes) B" : String(format: "%.2f %@", val, units[u])
    }

    private static func runXcodeConfigCommand(_ args: [String]) {
        var socketPath = defaultSocketPath
        var i = 0
        while i < args.count {
            if args[i] == "--socket", i + 1 < args.count {
                socketPath = args[i + 1]
                i += 2
            } else {
                i += 1
            }
        }
        let l1HomeURL = URL(fileURLWithPath: socketPath).resolvingSymlinksInPath().deletingLastPathComponent()
        let actoolWrapper = prepareToolWrapperScript(socketPath: socketPath, shimBinaryName: "hyperbuild-actool", wrapperBasename: "actool") ?? "actool"
        let ibtoolWrapper = prepareToolWrapperScript(socketPath: socketPath, shimBinaryName: "hyperbuild-ibtool", wrapperBasename: "ibtool") ?? "ibtool"
        print("""
        // HyperSwiftBuild Xcode IDE Integration (.xcconfig)
        // Generated by hyperbuild \(HyperBuildVersion.current)
        COMPILATION_CACHE_ENABLE_CACHING = YES
        COMPILATION_CACHE_ENABLE_PLUGIN = YES
        COMPILATION_CACHE_ENABLE_DETACHED_KEY_QUERIES = YES
        COMPILATION_CACHE_CAS_PATH = \(l1HomeURL.appendingPathComponent("llvm-cas.noindex").path)
        COMPILATION_CACHE_KEEP_CAS_DIRECTORY = YES
        COMPILATION_CACHE_REMOTE_SERVICE_PATH = \(socketPath)
        SDK_EXPLICIT_MODULES_OUTPUT_PATH = \(l1HomeURL.appendingPathComponent("sdk-explicit-modules.noindex").path)
        SDK_STAT_CACHE_DIR = \(l1HomeURL.appendingPathComponent("sdk-stat-caches").path)
        SWIFT_COMPILATION_MODE = wholemodule
        SWIFT_USE_PARALLEL_WHOLE_MODULE_OPTIMIZATION = YES
        SWIFT_ENABLE_COMPILE_CACHE = YES
        CLANG_ENABLE_COMPILE_CACHE = YES
        SWIFT_USE_INTEGRATED_DRIVER = YES
        SWIFT_ENABLE_EXPLICIT_MODULES = YES
        SWIFT_ENABLE_PREFIX_MAPPING = YES
        SWIFT_ENABLE_PROJECT_PREFIX_MAPPING = YES
        CLANG_ENABLE_PREFIX_MAPPING = YES
        CLANG_ENABLE_PROJECT_PREFIX_MAPPING = YES
        ASSETCATALOG_EXEC = \(actoolWrapper)
        IBC_EXEC = \(ibtoolWrapper)
        """)
    }

    private static func printUsage() {
        print("""
        HyperSwiftBuild \(HyperBuildVersion.current) - Distributed & LLVM CAS Accelerated Xcode Build System

        USAGE:
          hyperbuild build [options] [--] <xcodebuild-arguments...>
          hyperbuild daemon [--socket <path>] [--tcp-bind <host:port>] [--remote-hub <host:port>] [--mode local-only|read-only|read-write] [--read-token <tok>] [--write-token <tok>] [--token <tok>] [--max-size-gb <GB>] [--l3-dir <path>] [--cluster-bind <host:port>] [--cluster-seed <host:port>]
          hyperbuild status [--socket <path> | --hub <host:port>] [--token <tok>] [--json]
          hyperbuild gc [--socket <path> | --hub <host:port>] [--token <tok>] [--max-size-gb <GB>]
          hyperbuild signature-hash <file-or-dir> [--json]
          hyperbuild xcode-config [--socket <path>]
          hyperbuild clone-workspace <source-dir> <dest-dir>
          hyperbuild stop
          hyperbuild version
        """)
    }
}
