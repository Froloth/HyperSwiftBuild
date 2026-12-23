// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation
import HyperCASProtocol
import HyperDistributedMesh
import HyperHostGovernor
import HyperStorageEngine
import NIOConcurrencyHelpers
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix

public struct HyperCASServerConfig: Sendable {
    public var unixSocketPath: String
    public var tcpBindHost: String?
    public var tcpBindPort: Int?
    public var storageDirectory: URL
    public var cacheMode: CacheSyncMode
    public var remoteHubHost: String?
    public var remoteHubPort: Int?
    public var clusterBindHost: String?
    public var clusterBindPort: Int?
    public var clusterSeeds: [(host: String, port: Int)]
    public var rbeWorkers: [(host: String, port: Int)]
    public var readToken: String?
    public var writeToken: String?
    public var remoteBearerToken: String?
    public var maxStorageBytes: Int64?
    public var l3ArchiveDirectory: URL?

    public init(
        unixSocketPath: String,
        tcpBindHost: String? = nil,
        tcpBindPort: Int? = nil,
        storageDirectory: URL,
        cacheMode: CacheSyncMode = .localOnly,
        remoteHubHost: String? = nil,
        remoteHubPort: Int? = nil,
        clusterBindHost: String? = nil,
        clusterBindPort: Int? = nil,
        clusterSeeds: [(host: String, port: Int)] = [],
        rbeWorkers: [(host: String, port: Int)] = [],
        readToken: String? = nil,
        writeToken: String? = nil,
        remoteBearerToken: String? = nil,
        maxStorageBytes: Int64? = nil,
        l3ArchiveDirectory: URL? = nil
    ) {
        self.unixSocketPath = unixSocketPath
        self.tcpBindHost = tcpBindHost
        self.tcpBindPort = tcpBindPort
        self.storageDirectory = storageDirectory
        self.cacheMode = cacheMode
        self.remoteHubHost = remoteHubHost
        self.remoteHubPort = remoteHubPort
        self.clusterBindHost = clusterBindHost
        self.clusterBindPort = clusterBindPort
        self.clusterSeeds = clusterSeeds
        self.rbeWorkers = rbeWorkers
        self.readToken = readToken
        self.writeToken = writeToken
        self.remoteBearerToken = remoteBearerToken
        self.maxStorageBytes = maxStorageBytes
        self.l3ArchiveDirectory = l3ArchiveDirectory
    }
}

/// Least-in-flight load balancer across remote Mac Runner RBE peer nodes (`hyperbuild daemon --tcp-bind ...`).
public actor RBEWorkerPool {
    private struct PeerNode {
        let label: String
        let client: HyperGRPCClient
        var inFlight: Int = 0
        var completed: Int = 0
    }

    private var peers: [PeerNode]
    private var totalDispatchedJobs: Int = 0

    public init(endpoints: [(host: String, port: Int)], bearerToken: String?, group: EventLoopGroup) {
        self.peers = endpoints.map { ep in
            PeerNode(
                label: "\(ep.host):\(ep.port)",
                client: HyperGRPCClient(
                    endpoint: .tcp(host: ep.host, port: ep.port),
                    bearerToken: bearerToken,
                    group: group,
                    poolSize: 4
                )
            )
        }
    }

    public var hasPeers: Bool { !peers.isEmpty }

    public func completedJobCount() -> Int {
        totalDispatchedJobs
    }

    public func dispatch(spec: RemoteCompileSpec, localStore: TieredCASStore) async throws -> RemoteCompileResult? {
        guard !peers.isEmpty else { return nil }

        // Select peer node with lowest active in-flight compile count (tie-broken by completed count)
        var bestIdx = 0
        for idx in 1 ..< peers.count {
            if peers[idx].inFlight < peers[bestIdx].inFlight ||
               (peers[idx].inFlight == peers[bestIdx].inFlight && peers[idx].completed < peers[bestIdx].completed) {
                bestIdx = idx
            }
        }

        peers[bestIdx].inFlight += 1
        let peerClient = peers[bestIdx].client

        do {
            // Replicate any content-addressed input blobs not inlined in spec to the selected peer worker
            for (_, casID) in spec.inputCASObjects {
                let loadResp = await localStore.loadBlob(casID: casID, writeToDisk: false, allowZeroCopyFilePath: false)
                if loadResp.outcome == .success, case .data(let blob) = loadResp.contents {
                    let saveReq = CASSaveRequest(data: blob).encodeProto()
                    _ = try await peerClient.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: saveReq, timeoutSeconds: 30)
                }
            }

            let reqData = try JSONEncoder().encode(spec)
            let respData = try await peerClient.unaryCall(
                path: HyperGRPCPath.controlDistributedCompile,
                requestProtobuf: reqData,
                timeoutSeconds: 180
            )
            var result = try JSONDecoder().decode(RemoteCompileResult.self, from: respData)

            // Hydrate any non-inlined large output blobs from peer into localStore so local materialization is instant
            if result.exitCode == 0, var kv = result.outputKV {
                for (entryKey, entryVal) in kv.entries where entryKey.hasPrefix("cas:") {
                    let relPath = String(entryKey.dropFirst(4))
                    let targetCASID = CASDataID(id: entryVal)
                    let localCheck = await localStore.loadBlob(casID: targetCASID, writeToDisk: false, allowZeroCopyFilePath: false)
                    if localCheck.outcome != .success {
                        if let inlineData = kv.entries["blob:\(relPath)"] {
                            _ = await localStore.saveBlob(CASBlob(blob: CASBytes(contents: .data(inlineData))))
                        } else {
                            let peerLoadRaw = try await peerClient.unaryCall(
                                path: HyperGRPCPath.casLoad,
                                requestProtobuf: CASLoadRequest(casID: targetCASID, writeToDisk: false).encodeProto(),
                                timeoutSeconds: 30
                            )
                            let peerLoad = try CASLoadResponse.decodeProto(peerLoadRaw)
                            if peerLoad.outcome == .success, case .data(let remoteBlob) = peerLoad.contents {
                                _ = await localStore.saveBlob(remoteBlob)
                                if case .data(let raw) = remoteBlob.blob.contents, raw.count <= 524_288 {
                                    kv.entries["blob:\(relPath)"] = raw
                                }
                            }
                        }
                    }
                }
                result.outputKV = kv
                _ = await localStore.putValue(key: spec.actionKey, value: kv)
            }

            peers[bestIdx].inFlight = max(0, peers[bestIdx].inFlight - 1)
            peers[bestIdx].completed += 1
            totalDispatchedJobs += 1
            return result
        } catch {
            peers[bestIdx].inFlight = max(0, peers[bestIdx].inFlight - 1)
            throw error
        }
    }

    public func shutdown() async {
        for peer in peers {
            await peer.client.shutdown()
        }
    }
}

/// Real sandboxed Xcode toolchain execution engine for `RemoteCompileWorker` (RBE).
/// Materializes content-addressed `CASDataID` & inline inputs into an isolated `/private/tmp` sandbox,
/// invokes the whitelisted Apple toolchain compiler (`clang`, `clang++`, `swiftc`, `swift-frontend`),
/// and stores produced `.o` / `.swiftmodule` outputs back into `TieredCASStore`.
enum SandboxedToolchainCompileExecutor {
    private static let allowedCompilers: Set<String> = ["clang", "clang++", "swiftc", "swift-frontend"]

    static func make(store: TieredCASStore) -> RemoteCompileWorker.CompileExecutor {
        return { spec in
            guard allowedCompilers.contains(spec.compilerKind) else {
                return (
                    exitCode: 2,
                    outputKV: nil,
                    diagnostics: "[hyperbuild-rbe] Rejected non-whitelisted compiler '\(spec.compilerKind)'"
                )
            }

            let fm = FileManager.default
            let sandboxRoot = URL(fileURLWithPath: "/private/tmp/hb-rbe-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
            defer {
                try? fm.removeItem(at: sandboxRoot)
            }

            // 1. Materialize inline input blobs (1-RTT fast path for preprocessed TUs & small sources)
            for (relPath, data) in spec.inlineInputBlobs {
                guard let dstURL = safeSandboxURL(relativePath: relPath, sandboxRoot: sandboxRoot) else {
                    return (2, nil, "[hyperbuild-rbe] Invalid relative input path '\(relPath)'")
                }
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: dstURL)
            }

            // 2. Materialize content-addressed CAS input blobs via APFS zero-copy clonefile
            for (relPath, casID) in spec.inputCASObjects {
                guard let dstURL = safeSandboxURL(relativePath: relPath, sandboxRoot: sandboxRoot) else {
                    return (2, nil, "[hyperbuild-rbe] Invalid relative CAS input path '\(relPath)'")
                }
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let loaded = await store.loadBlob(casID: casID, writeToDisk: true, allowZeroCopyFilePath: true)
                guard loaded.outcome == .success, case .data(let blob) = loaded.contents else {
                    return (3, nil, "[hyperbuild-rbe] Missing input CAS blob \(casID.hexString) for '\(relPath)'")
                }
                switch blob.blob.contents {
                case .filePath(let stagedPath):
                    if Darwin.clonefile(stagedPath, dstURL.path, 0) != 0 {
                        try fm.copyItem(atPath: stagedPath, toPath: dstURL.path)
                    }
                    try? fm.removeItem(atPath: stagedPath)
                case .data(let raw):
                    try raw.write(to: dstURL)
                case .none:
                    try Data().write(to: dstURL)
                }
            }

            // 3. Ensure parent directories exist for all expected outputs
            for relOut in spec.expectedOutputs {
                if let outURL = safeSandboxURL(relativePath: relOut, sandboxRoot: sandboxRoot) {
                    try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
            }

            // 4. Resolve virtual `/^ws` and optional `/^sdk:<name>` placeholders in compiler arguments
            let rewrittenArgs = spec.compilerArguments.map { arg -> String in
                var s = arg.replacingOccurrences(of: "/^ws", with: sandboxRoot.path)
                if s.hasPrefix("/^sdk:") {
                    let sdkName = String(s.dropFirst(6))
                    if let localSDK = resolveLocalSDKPath(sdkName) {
                        s = localSDK
                    }
                }
                return s
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = [spec.compilerKind] + rewrittenArgs
            proc.currentDirectoryURL = sandboxRoot

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let exitCode = proc.terminationStatus
            let rawDiag = String(decoding: outData + errData, as: UTF8.self)
                .replacingOccurrences(of: sandboxRoot.path, with: "/^ws")

            guard exitCode == 0 else {
                return (exitCode, nil, rawDiag)
            }

            // 5. Ingest compiled outputs into TieredCASStore and attach <=512KB inline payloads for 1-RTT return
            var entries: [String: Data] = [:]
            for relOut in spec.expectedOutputs {
                guard let outURL = safeSandboxURL(relativePath: relOut, sandboxRoot: sandboxRoot),
                      fm.fileExists(atPath: outURL.path) else {
                    return (4, nil, "[hyperbuild-rbe] Expected compiler output '\(relOut)' was not produced.\n\(rawDiag)")
                }
                let saveResp = await store.saveBlob(CASBlob(blob: CASBytes(contents: .filePath(outURL.path))))
                guard case .casID(let id) = saveResp.contents else {
                    return (5, nil, "[hyperbuild-rbe] Failed to persist compiled output '\(relOut)' into CAS")
                }
                entries["cas:\(relOut)"] = id.id
                if let mapped = try? Data(contentsOf: outURL, options: .mappedIfSafe), mapped.count <= 524_288 {
                    entries["blob:\(relOut)"] = Data(mapped)
                }
            }

            let kv = KVValue(entries: entries)
            _ = await store.putValue(key: spec.actionKey, value: kv)
            return (0, kv, rawDiag)
        }
    }

    private static func safeSandboxURL(relativePath: String, sandboxRoot: URL) -> URL? {
        let cleaned = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty,
              !cleaned.contains(".."),
              !relativePath.hasPrefix("/") else {
            return nil
        }
        let candidate = sandboxRoot.appendingPathComponent(cleaned).standardizedFileURL
        let rootStd = sandboxRoot.standardizedFileURL.path
        guard candidate.path.hasPrefix(rootStd + "/") else { return nil }
        return candidate
    }

    private static func resolveLocalSDKPath(_ sdkName: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        p.arguments = ["--sdk", sdkName, "--show-sdk-path"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}

/// Dual-transport HTTP/2 gRPC server implementing Xcode's `CASDBService` & `KeyValueDB` contracts
/// plus HyperSwiftBuild's `ControlService`.
/// - Unix Domain Socket listener: serves local `xcodebuild` / Xcode IDE with APFS zero-copy file paths.
/// - Optional TCP listener: serves cross-network CI Runners and remote developers over WAN HTTP/2.
public final class HyperCASServer: @unchecked Sendable {
    public let config: HyperCASServerConfig
    public let store: TieredCASStore
    public let mesh: HyperClusterMesh
    public let governor: HostResourceGovernor
    public let rbePool: RBEWorkerPool

    private let group: EventLoopGroup
    private let remoteClient: HyperGRPCClient?
    private var unixChannel: Channel?
    private var tcpChannel: Channel?

    public var boundTCPPort: Int? {
        tcpChannel?.localAddress?.port
    }

    public init(config: HyperCASServerConfig) async throws {
        self.config = config
        let threads = max(4, min(12, ProcessInfo.processInfo.activeProcessorCount))
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: threads)

        if let rHost = config.remoteHubHost, let rPort = config.remoteHubPort {
            self.remoteClient = HyperGRPCClient(
                endpoint: .tcp(host: rHost, port: rPort),
                bearerToken: config.remoteBearerToken,
                group: group
            )
        } else {
            self.remoteClient = nil
        }

        let createdStore = try TieredCASStore(
            rootDirectory: config.storageDirectory,
            cacheMode: config.cacheMode,
            remoteClient: remoteClient,
            maxStorageBytes: config.maxStorageBytes,
            l3ArchiveDirectory: config.l3ArchiveDirectory
        )
        self.store = createdStore
        self.governor = try HostResourceGovernor(baseDirectory: config.storageDirectory)
        self.rbePool = RBEWorkerPool(
            endpoints: config.rbeWorkers,
            bearerToken: config.remoteBearerToken ?? config.writeToken,
            group: group
        )
        self.mesh = await HyperClusterMesh(
            bindHost: config.clusterBindHost,
            bindPort: config.clusterBindPort,
            seedEndpoints: config.clusterSeeds,
            compileExecutor: SandboxedToolchainCompileExecutor.make(store: createdStore)
        )
    }

    public func start() async throws {
        let fm = FileManager.default
        let sockURL = URL(fileURLWithPath: config.unixSocketPath)
        try fm.createDirectory(at: sockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: config.unixSocketPath) {
            try? fm.removeItem(atPath: config.unixSocketPath)
        }

        let storeRef = self.store
        let meshRef = self.mesh
        let govRef = self.governor
        let rbeRef = self.rbePool
        let readTok = config.readToken
        let writeTok = config.writeToken

        let unixBootstrap = makeBootstrap(
            store: storeRef,
            mesh: meshRef,
            governor: govRef,
            rbePool: rbeRef,
            isLocalUnixSocket: true,
            readToken: readTok,
            writeToken: writeTok
        )
        self.unixChannel = try await unixBootstrap.bind(unixDomainSocketPath: config.unixSocketPath).get()

        if let host = config.tcpBindHost, let port = config.tcpBindPort {
            let tcpBootstrap = makeBootstrap(
                store: storeRef,
                mesh: meshRef,
                governor: govRef,
                rbePool: rbeRef,
                isLocalUnixSocket: false,
                readToken: readTok,
                writeToken: writeTok
            )
            self.tcpChannel = try await tcpBootstrap.bind(host: host, port: port).get()
        }
    }

    public func waitUntilClosed() async throws {
        if let unixChannel {
            try await unixChannel.closeFuture.get()
        }
    }

    public func shutdown() async {
        _ = await store.flushPendingWrites()
        if let tcpChannel {
            try? await tcpChannel.close().get()
        }
        if let unixChannel {
            try? await unixChannel.close().get()
        }
        try? FileManager.default.removeItem(atPath: config.unixSocketPath)
        await rbePool.shutdown()
        await mesh.shutdown()
        if let remoteClient {
            await remoteClient.shutdown()
        }
        try? await group.shutdownGracefully()
    }

    private func makeBootstrap(
        store: TieredCASStore,
        mesh: HyperClusterMesh,
        governor: HostResourceGovernor,
        rbePool: RBEWorkerPool,
        isLocalUnixSocket: Bool,
        readToken: String?,
        writeToken: String?
    ) -> ServerBootstrap {
        ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.configureHTTP2Pipeline(
                    mode: .server,
                    targetWindowSize: 16 * 1024 * 1024
                ) { streamChannel in
                    streamChannel.pipeline.addHandler(
                        GRPCStreamServerHandler(
                            store: store,
                            mesh: mesh,
                            governor: governor,
                            rbePool: rbeRefCapture(rbePool),
                            isLocalUnixSocket: isLocalUnixSocket,
                            readToken: readToken,
                            writeToken: writeToken
                        )
                    )
                }.map { _ in () }
            }
    }
}

private func rbeRefCapture(_ pool: RBEWorkerPool) -> RBEWorkerPool { pool }

private final class GRPCStreamServerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    private let store: TieredCASStore
    private let mesh: HyperClusterMesh
    private let governor: HostResourceGovernor
    private let rbePool: RBEWorkerPool
    private let isLocalUnixSocket: Bool
    private let readToken: String?
    private let writeToken: String?

    private var requestPath: String = ""
    private var authorizationHeader: String?
    private var requestBody = Data()
    private var dispatched = false

    init(
        store: TieredCASStore,
        mesh: HyperClusterMesh,
        governor: HostResourceGovernor,
        rbePool: RBEWorkerPool,
        isLocalUnixSocket: Bool,
        readToken: String?,
        writeToken: String?
    ) {
        self.store = store
        self.mesh = mesh
        self.governor = governor
        self.rbePool = rbePool
        self.isLocalUnixSocket = isLocalUnixSocket
        self.readToken = readToken
        self.writeToken = writeToken
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame {
        case .headers(let hdrs):
            requestPath = hdrs.headers.first(name: ":path") ?? ""
            authorizationHeader = hdrs.headers.first(name: "authorization")
            if hdrs.endStream {
                dispatchRPC(context: context)
            }
        case .data(let body):
            if case .byteBuffer(var buf) = body.data, let bytes = buf.readBytes(length: buf.readableBytes) {
                requestBody.append(contentsOf: bytes)
            }
            if body.endStream {
                dispatchRPC(context: context)
            }
        default:
            break
        }
    }

    private func dispatchRPC(context: ChannelHandlerContext) {
        guard !dispatched else { return }
        dispatched = true

        let path = self.requestPath
        let authHdr = self.authorizationHeader
        let rawFrame = self.requestBody
        let store = self.store
        let mesh = self.mesh
        let governor = self.governor
        let rbePool = self.rbePool
        let isLocal = self.isLocalUnixSocket
        let readToken = self.readToken
        let writeToken = self.writeToken
        let channel = context.channel

        if !Self.authorizeRequest(
            path: path,
            authorizationHeader: authHdr,
            isLocalUnixSocket: isLocal,
            readToken: readToken,
            writeToken: writeToken
        ) {
            Self.writeGRPCError(
                channel: channel,
                status: 7,
                message: "Permission denied: valid Bearer token required for \(path)"
            )
            return
        }

        let authEnabled = (readToken != nil || writeToken != nil)

        Task {
            do {
                let protoPayload = rawFrame.isEmpty ? Data() : try GRPCFrameCodec.unpack(rawFrame)
                let responsePayload = try await Self.routeRPC(
                    path: path,
                    payload: protoPayload,
                    store: store,
                    mesh: mesh,
                    governor: governor,
                    rbePool: rbePool,
                    allowZeroCopyFilePath: isLocal,
                    authEnabled: authEnabled
                )
                let framed = GRPCFrameCodec.pack(responsePayload)
                channel.eventLoop.execute {
                    Self.writeGRPCSuccess(channel: channel, framedBody: framed)
                }
            } catch {
                let msg = error.localizedDescription
                channel.eventLoop.execute {
                    Self.writeGRPCError(channel: channel, status: 13, message: msg)
                }
            }
        }
    }

    private static func authorizeRequest(
        path: String,
        authorizationHeader: String?,
        isLocalUnixSocket: Bool,
        readToken: String?,
        writeToken: String?
    ) -> Bool {
        // Local Unix Domain Socket is gated by OS user permissions and invoked directly by Xcode's CAS plugin.
        if isLocalUnixSocket {
            return true
        }
        let cleanRead = (readToken?.isEmpty == false) ? readToken : nil
        let cleanWrite = (writeToken?.isEmpty == false) ? writeToken : nil
        if cleanRead == nil && cleanWrite == nil {
            return true
        }

        let presentedToken: String? = {
            guard let hdr = authorizationHeader?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            if hdr.lowercased().hasPrefix("bearer ") {
                let tok = String(hdr.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                return tok.isEmpty ? nil : tok
            }
            return nil
        }()

        let isWriteOperation: Bool
        switch path {
        case HyperGRPCPath.casPut,
             HyperGRPCPath.casSave,
             HyperGRPCPath.kvPutValue,
             HyperGRPCPath.controlRunGC,
             HyperGRPCPath.controlFlush,
             HyperGRPCPath.controlDistributedCompile,
             HyperGRPCPath.controlAcquireSlot,
             HyperGRPCPath.controlReleaseSlot:
            isWriteOperation = true
        default:
            isWriteOperation = false
        }

        if isWriteOperation {
            guard let cleanWrite, let presentedToken else {
                return false
            }
            return constantTimeEquals(presentedToken, cleanWrite)
        } else {
            // Read / telemetry operation
            guard let cleanRead else {
                // Only writeToken was configured: allow open read-only pulls inside trusted networks while blocking unauthenticated writes.
                return true
            }
            guard let presentedToken else {
                return false
            }
            if constantTimeEquals(presentedToken, cleanRead) {
                return true
            }
            if let cleanWrite, constantTimeEquals(presentedToken, cleanWrite) {
                return true
            }
            return false
        }
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0 ..< aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    private static func routeRPC(
        path: String,
        payload: Data,
        store: TieredCASStore,
        mesh: HyperClusterMesh,
        governor: HostResourceGovernor,
        rbePool: RBEWorkerPool,
        allowZeroCopyFilePath: Bool,
        authEnabled: Bool
    ) async throws -> Data {
        switch path {
        case HyperGRPCPath.kvGetValue:
            let req = try KVGetValueRequest.decodeProto(payload)
            let resp = await store.getValue(key: req.key)
            return resp.encodeProto()

        case HyperGRPCPath.kvPutValue:
            let req = try KVPutValueRequest.decodeProto(payload)
            let resp = await store.putValue(key: req.key, value: req.value)
            try? await mesh.localCoordinator.publishCompletion(actionKey: req.key, leaseID: nil, value: req.value)
            return resp.encodeProto()

        case HyperGRPCPath.casPut:
            let req = try CASPutRequest.decodeProto(payload)
            let resp = await store.putObject(req.data)
            return resp.encodeProto()

        case HyperGRPCPath.casGet:
            let req = try CASGetRequest.decodeProto(payload)
            let resp = await store.getObject(
                casID: req.casID,
                writeToDisk: req.writeToDisk,
                allowZeroCopyFilePath: allowZeroCopyFilePath
            )
            return resp.encodeProto()

        case HyperGRPCPath.casSave:
            let req = try CASSaveRequest.decodeProto(payload)
            let resp = await store.saveBlob(req.data)
            return resp.encodeProto()

        case HyperGRPCPath.casLoad:
            let req = try CASLoadRequest.decodeProto(payload)
            let resp = await store.loadBlob(
                casID: req.casID,
                writeToDisk: req.writeToDisk,
                allowZeroCopyFilePath: allowZeroCopyFilePath
            )
            return resp.encodeProto()

        case HyperGRPCPath.controlStats:
            let hw = MacHardwareTelemetry.sample()
            let activeBuilds = await governor.activeBuildCount()
            let coalesced = await mesh.coalescedWaitCount()
            let members = await mesh.memberCount()
            let localWorkerCaps = try? await mesh.localWorker.capabilities()
            let rbePeerJobs = await rbePool.completedJobCount()
            let totalDistJobs = (localWorkerCaps?.completedJobs ?? 0) + rbePeerJobs
            let snap = await store.metricsSnapshot(
                singleflightCoalescedWaits: coalesced,
                activeConcurrentBuilds: activeBuilds,
                totalPhysicalCores: hw.totalPhysicalCores,
                availableMemoryMB: hw.availableMemoryMB,
                thermalState: hw.thermalDescription,
                clusterMemberCount: members,
                authEnabled: authEnabled,
                distributedCompileJobs: totalDistJobs
            )
            return try JSONEncoder().encode(snap)

        case HyperGRPCPath.controlFlush:
            let resp = await store.flushPendingWrites()
            return try JSONEncoder().encode(resp)

        case HyperGRPCPath.controlDistributedCompile:
            let spec = try JSONDecoder().decode(RemoteCompileSpec.self, from: payload)

            // 1. Check Action Cache (L0/L1/L3/Remote Hub) first
            let cachedLookup = await store.getValue(key: spec.actionKey)
            if cachedLookup.outcome == .success, case .value(let cachedKV) = cachedLookup.contents {
                let hitResult = RemoteCompileResult(
                    actionKey: spec.actionKey,
                    exitCode: 0,
                    outputKV: cachedKV,
                    workerNodeID: "cas-cache-hit",
                    durationMilliseconds: 0
                )
                return try JSONEncoder().encode(hitResult)
            }

            // 2. Singleflight Stampede Coalescing across concurrent callers
            let hostID = ProcessInfo.processInfo.hostName
            let resolution = try await mesh.localCoordinator.acquireOrAwait(actionKey: spec.actionKey, requesterID: hostID)
            if case .cachedValue(let coalescedKV) = resolution {
                let coalescedResult = RemoteCompileResult(
                    actionKey: spec.actionKey,
                    exitCode: 0,
                    outputKV: coalescedKV,
                    workerNodeID: "singleflight-coalesced",
                    durationMilliseconds: 0
                )
                return try JSONEncoder().encode(coalescedResult)
            }
            let leaseID: UUID? = if case .executeCompile(let id) = resolution { id } else { nil }

            do {
                // 3. When invoked from local Unix socket and remote RBE peer Macs are configured, dispatch to least-loaded peer Mac!
                if allowZeroCopyFilePath, await rbePool.hasPeers {
                    if let remoteRes = try? await rbePool.dispatch(spec: spec, localStore: store) {
                        if remoteRes.exitCode == 0, let kv = remoteRes.outputKV {
                            try? await mesh.localCoordinator.publishCompletion(actionKey: spec.actionKey, leaseID: leaseID, value: kv)
                        } else if let leaseID {
                            try? await mesh.localCoordinator.abortLease(actionKey: spec.actionKey, leaseID: leaseID)
                        }
                        return try JSONEncoder().encode(remoteRes)
                    }
                }

                // 4. Execute on this node's SandboxedToolchainCompileExecutor
                let localRes = try await mesh.localWorker.executeCompile(spec)
                if localRes.exitCode == 0, let kv = localRes.outputKV {
                    try? await mesh.localCoordinator.publishCompletion(actionKey: spec.actionKey, leaseID: leaseID, value: kv)
                } else if let leaseID {
                    try? await mesh.localCoordinator.abortLease(actionKey: spec.actionKey, leaseID: leaseID)
                }
                return try JSONEncoder().encode(localRes)
            } catch {
                if let leaseID {
                    try? await mesh.localCoordinator.abortLease(actionKey: spec.actionKey, leaseID: leaseID)
                }
                throw error
            }

        case HyperGRPCPath.controlRunGC:
            let targetBytes: Int64
            if payload.isEmpty {
                targetBytes = store.maxStorageBytes ?? 0
            } else {
                let req = try JSONDecoder().decode(GCRequest.self, from: payload)
                targetBytes = req.targetMaxBytes
            }
            let resp = await store.runGarbageCollection(targetMaxBytes: targetBytes)
            return try JSONEncoder().encode(resp)

        case HyperGRPCPath.controlAcquireSlot:
            let req = try JSONDecoder().decode(SlotLeaseRequest.self, from: payload)
            let resp = await governor.acquireSlot(request: req)
            return try JSONEncoder().encode(resp)

        case HyperGRPCPath.controlReleaseSlot:
            let req = try JSONDecoder().decode(SlotReleaseRequest.self, from: payload)
            await governor.releaseSlot(leaseID: req.leaseID)
            return Data("{}".utf8)

        default:
            throw NSError(
                domain: "HyperGRPC",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Unimplemented gRPC method: \(path)"]
            )
        }
    }

    private static func writeGRPCSuccess(channel: Channel, framedBody: Data) {
        let headers = HPACKHeaders([
            (":status", "200"),
            ("content-type", "application/grpc"),
            ("server", HyperBuildAttribution.userAgent)
        ])
        channel.write(HTTP2Frame.FramePayload.headers(.init(headers: headers, endStream: false)), promise: nil)

        let maxChunk = 16_000
        var idx = framedBody.startIndex
        while idx < framedBody.endIndex {
            let nextIdx = min(idx + maxChunk, framedBody.endIndex)
            var buf = channel.allocator.buffer(capacity: nextIdx - idx)
            buf.writeBytes(framedBody[idx ..< nextIdx])
            channel.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(buf), endStream: false)), promise: nil)
            idx = nextIdx
        }

        let trailers = HPACKHeaders([
            ("grpc-status", "0")
        ])
        channel.writeAndFlush(HTTP2Frame.FramePayload.headers(.init(headers: trailers, endStream: true)), promise: nil)
    }

    private static func writeGRPCError(channel: Channel, status: Int, message: String) {
        let sanitized = message.replacingOccurrences(of: "\n", with: " ")
        let headers = HPACKHeaders([
            (":status", "200"),
            ("content-type", "application/grpc"),
            ("grpc-status", "\(status)"),
            ("grpc-message", sanitized)
        ])
        channel.writeAndFlush(HTTP2Frame.FramePayload.headers(.init(headers: headers, endStream: true)), promise: nil)
    }
}
