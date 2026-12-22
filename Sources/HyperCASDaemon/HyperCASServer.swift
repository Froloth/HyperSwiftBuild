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
        self.readToken = readToken
        self.writeToken = writeToken
        self.remoteBearerToken = remoteBearerToken
        self.maxStorageBytes = maxStorageBytes
        self.l3ArchiveDirectory = l3ArchiveDirectory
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

        self.store = try TieredCASStore(
            rootDirectory: config.storageDirectory,
            cacheMode: config.cacheMode,
            remoteClient: remoteClient,
            maxStorageBytes: config.maxStorageBytes,
            l3ArchiveDirectory: config.l3ArchiveDirectory
        )
        self.governor = try HostResourceGovernor(baseDirectory: config.storageDirectory)
        self.mesh = await HyperClusterMesh(
            bindHost: config.clusterBindHost,
            bindPort: config.clusterBindPort,
            seedEndpoints: config.clusterSeeds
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
        let readTok = config.readToken
        let writeTok = config.writeToken

        let unixBootstrap = makeBootstrap(
            store: storeRef,
            mesh: meshRef,
            governor: govRef,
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
        if let tcpChannel {
            try? await tcpChannel.close().get()
        }
        if let unixChannel {
            try? await unixChannel.close().get()
        }
        try? FileManager.default.removeItem(atPath: config.unixSocketPath)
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
                            isLocalUnixSocket: isLocalUnixSocket,
                            readToken: readToken,
                            writeToken: writeToken
                        )
                    )
                }.map { _ in () }
            }
    }
}

private final class GRPCStreamServerHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTP2Frame.FramePayload
    typealias OutboundOut = HTTP2Frame.FramePayload

    private let store: TieredCASStore
    private let mesh: HyperClusterMesh
    private let governor: HostResourceGovernor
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
        isLocalUnixSocket: Bool,
        readToken: String?,
        writeToken: String?
    ) {
        self.store = store
        self.mesh = mesh
        self.governor = governor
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
            let snap = await store.metricsSnapshot(
                singleflightCoalescedWaits: coalesced,
                activeConcurrentBuilds: activeBuilds,
                totalPhysicalCores: hw.totalPhysicalCores,
                availableMemoryMB: hw.availableMemoryMB,
                thermalState: hw.thermalDescription,
                clusterMemberCount: members,
                authEnabled: authEnabled
            )
            return try JSONEncoder().encode(snap)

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
