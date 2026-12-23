// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Darwin
import Foundation
import HyperCASProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix

/// High-throughput pooled HTTP/2 unary gRPC client used for:
/// 1. Local Sidecar <-> Cross-Network Remote Cache Hub communication (TCP WAN).
/// 2. `hyperbuild` CLI / resource shims <-> Local Sidecar queries (Unix Domain Socket or TCP).
///
/// Maintains a pool of persistent HTTP/2 channels and multiplexes concurrent streams per connection,
/// eliminating per-RPC socket connect/close overhead and ephemeral TCP port exhaustion under 50k+ RPC bursts.
public final class HyperGRPCClient: @unchecked Sendable {
    public enum Endpoint: Sendable, Equatable {
        case unixSocket(String)
        case tcp(host: String, port: Int)

        public var description: String {
            switch self {
            case .unixSocket(let path): return "unix://\(path)"
            case .tcp(let host, let port): return "\(host):\(port)"
            }
        }
    }

    private struct PooledConnection: @unchecked Sendable {
        let channel: Channel
        let multiplexer: HTTP2StreamMultiplexer
    }

    private actor ConnectionSlot {
        private var active: PooledConnection?
        private var inFlight: Task<PooledConnection, Error>?

        func acquire(connect: @escaping @Sendable () async throws -> PooledConnection) async throws -> PooledConnection {
            if let conn = active, conn.channel.isActive {
                return conn
            }
            active = nil
            if let task = inFlight {
                return try await task.value
            }
            let task = Task {
                try await connect()
            }
            inFlight = task
            do {
                let conn = try await task.value
                active = conn
                inFlight = nil
                return conn
            } catch {
                inFlight = nil
                throw error
            }
        }

        func invalidateIfMatching(_ channel: Channel) {
            if active?.channel === channel {
                active = nil
            }
        }

        func takeConnectionForClose() -> Channel? {
            inFlight?.cancel()
            inFlight = nil
            let ch = active?.channel
            active = nil
            return ch
        }
    }

    private let group: EventLoopGroup
    private let ownsGroup: Bool
    public let endpoint: Endpoint
    private let bearerToken: String?
    private let slots: [ConnectionSlot]
    private let roundRobin = NIOLockedValueBox<UInt64>(0)

    public init(
        endpoint: Endpoint,
        bearerToken: String? = nil,
        group: EventLoopGroup? = nil,
        poolSize: Int = 4
    ) {
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        if let group {
            self.group = group
            self.ownsGroup = false
        } else {
            self.group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            self.ownsGroup = true
        }
        let count = max(1, poolSize)
        self.slots = (0 ..< count).map { _ in ConnectionSlot() }
    }

    public func shutdown() async {
        for slot in slots {
            if let ch = await slot.takeConnectionForClose() {
                try? await ch.close().get()
            }
        }
        if ownsGroup {
            try? await group.shutdownGracefully()
        }
    }

    private func openConnection() async throws -> PooledConnection {
        final class MuxHolder: @unchecked Sendable {
            let box = NIOLockedValueBox<HTTP2StreamMultiplexer?>(nil)
        }
        let muxHolder = MuxHolder()
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.configureHTTP2Pipeline(
                    mode: .client,
                    targetWindowSize: 16 * 1024 * 1024
                ) { streamChannel in
                    streamChannel.eventLoop.makeSucceededVoidFuture()
                }.map { mux in
                    muxHolder.box.withLockedValue { $0 = mux }
                }
            }

        let channel: Channel
        switch endpoint {
        case .unixSocket(let sockPath):
            channel = try await bootstrap.connect(unixDomainSocketPath: sockPath).get()
        case .tcp(let host, let port):
            channel = try await bootstrap.connect(host: host, port: port).get()
        }

        guard let multiplexer = muxHolder.box.withLockedValue({ $0 }) else {
            _ = try? await channel.close().get()
            throw ProtoWireError.invalidGRPCFrame
        }
        return PooledConnection(channel: channel, multiplexer: multiplexer)
    }

    public func unaryCall(path: String, requestProtobuf: Data, timeoutSeconds: Int64 = 15) async throws -> Data {
        let slotIdx = Int(roundRobin.withLockedValue { val -> UInt64 in
            let current = val
            val &+= 1
            return current
        } % UInt64(slots.count))
        let slot = slots[slotIdx]

        do {
            return try await executeOnSlot(slot, path: path, requestProtobuf: requestProtobuf, timeoutSeconds: timeoutSeconds)
        } catch {
            // Single transparent retry on stale HTTP/2 connection close/GOAWAY
            return try await executeOnSlot(slot, path: path, requestProtobuf: requestProtobuf, timeoutSeconds: timeoutSeconds)
        }
    }

    private func executeOnSlot(
        _ slot: ConnectionSlot,
        path: String,
        requestProtobuf: Data,
        timeoutSeconds: Int64
    ) async throws -> Data {
        let conn = try await slot.acquire { [self] in
            try await self.openConnection()
        }
        let channel = conn.channel

        let responsePromise = channel.eventLoop.makePromise(of: Data.self)
        let timeoutTask = channel.eventLoop.scheduleTask(in: .seconds(timeoutSeconds)) {
            responsePromise.fail(URLError(.timedOut))
        }
        defer { timeoutTask.cancel() }

        let authority: String
        switch endpoint {
        case .unixSocket: authority = "localhost"
        case .tcp(let host, let port): authority = "\(host):\(port)"
        }

        let framedPayload = GRPCFrameCodec.pack(requestProtobuf)

        let streamChannel: Channel
        do {
            streamChannel = try await conn.multiplexer.createStreamChannel { stream in
                stream.pipeline.addHandler(ClientUnaryResponseHandler(promise: responsePromise))
            }.get()
        } catch {
            await slot.invalidateIfMatching(channel)
            throw error
        }

        var headerPairs: [(String, String)] = [
            (":method", "POST"),
            (":scheme", "http"),
            (":path", path),
            (":authority", authority),
            ("content-type", "application/grpc"),
            ("user-agent", HyperBuildAttribution.userAgent),
            ("te", "trailers")
        ]
        if let bearerToken, !bearerToken.isEmpty {
            headerPairs.append(("authorization", "Bearer \(bearerToken)"))
        }
        let headers = HPACKHeaders(headerPairs)
        streamChannel.write(HTTP2Frame.FramePayload.headers(.init(headers: headers, endStream: false)), promise: nil)

        // Chunk large frames into 16KB HTTP/2 DATA frames so standard HTTP/2 SETTINGS_MAX_FRAME_SIZE is always respected.
        let maxChunk = 16_000
        var idx = framedPayload.startIndex
        if framedPayload.isEmpty {
            let emptyBuf = streamChannel.allocator.buffer(capacity: 0)
            streamChannel.writeAndFlush(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(emptyBuf), endStream: true)), promise: nil)
        } else {
            while idx < framedPayload.endIndex {
                let nextIdx = min(idx + maxChunk, framedPayload.endIndex)
                let isLast = (nextIdx == framedPayload.endIndex)
                var buf = streamChannel.allocator.buffer(capacity: nextIdx - idx)
                buf.writeBytes(framedPayload[idx ..< nextIdx])
                streamChannel.write(HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(buf), endStream: isLast)), promise: nil)
                idx = nextIdx
            }
            streamChannel.flush()
        }

        do {
            let rawResponseFrame = try await responsePromise.futureResult.get()
            return try GRPCFrameCodec.unpack(rawResponseFrame)
        } catch {
            if !channel.isActive {
                await slot.invalidateIfMatching(channel)
            }
            throw error
        }
    }
}

private final class ClientUnaryResponseHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTP2Frame.FramePayload

    private let promise: EventLoopPromise<Data>
    private var accumulated = Data()
    private var completed = false

    init(promise: EventLoopPromise<Data>) {
        self.promise = promise
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let payload = unwrapInboundIn(data)
        switch payload {
        case .headers(let hdrs):
            if let grpcStatus = hdrs.headers.first(name: "grpc-status"), grpcStatus != "0" {
                let msg = hdrs.headers.first(name: "grpc-message") ?? "gRPC error \(grpcStatus)"
                finish(.failure(NSError(domain: "HyperGRPC", code: Int(grpcStatus) ?? -1, userInfo: [NSLocalizedDescriptionKey: msg])))
                return
            }
            if hdrs.endStream {
                finish(.success(accumulated))
            }
        case .data(let body):
            if case .byteBuffer(var buf) = body.data, let bytes = buf.readBytes(length: buf.readableBytes) {
                accumulated.append(contentsOf: bytes)
            }
            if body.endStream {
                finish(.success(accumulated))
            }
        case .rstStream:
            finish(.failure(URLError(.networkConnectionLost)))
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            finish(.failure(URLError(.networkConnectionLost)))
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        guard !completed else { return }
        completed = true
        switch result {
        case .success(let d): promise.succeed(d)
        case .failure(let e): promise.fail(e)
        }
    }
}

/// High-concurrency L1 (NVMe + APFS `clonefile` zero-copy + fine-grained locked in-memory index)
/// + L2/L3 (Cross-Network Remote Hub & persistent NAS archive) CAS store.
///
/// All immutable content-addressed disk `mmap` reads, SHA-256 hashing, and 64-way sharded APFS `clonefile(2)`
/// staging execute outside the in-memory index lock so 16+ parallel compiler threads never serialize on I/O.
public final class TieredCASStore: @unchecked Sendable {
    private struct ObjectMeta: Codable, Sendable {
        var blobSHA256Hex: String
        var blobSize: Int
        var references: [Data]
    }

    private struct StoreState {
        var kvIndex: [Data: KVValue]
        var objectIndex: [Data: ObjectMeta]
        var knownBlobSizes: [String: Int]
        var blobAccessSeq: [String: UInt64]
        var nextAccessSeq: UInt64
        var nextStageSeq: UInt64

        // L0 In-Memory Write-Behind Store Buffer (eliminates synchronous NVMe/L3/WAN write stalls on 0%-cache cold builds)
        var hotPendingBlobs: [String: Data] = [:]
        var hotPendingBytes: Int = 0
        var writeBehindPendingOps: Int = 0
        var writeBehindFlushedOps: Int = 0

        // Live telemetry
        var kvHits: Int = 0
        var kvMisses: Int = 0
        var kvPuts: Int = 0
        var casHits: Int = 0
        var casMisses: Int = 0
        var casPuts: Int = 0
        var remoteHits: Int = 0
        var remotePuts: Int = 0
        var bytesServedFromCache: Int64 = 0
        var bytesStoredUnique: Int64 = 0
        var bytesDeduplicatedSaved: Int64 = 0
        var zeroCopyCloneHits: Int = 0
        var evictedBlobsTotal: Int = 0
        var evictedBytesTotal: Int64 = 0
    }

    private actor AsyncWriteBehindQueue {
        private var pendingDiskTasks: [UInt64: Task<Void, Never>] = [:]
        private var pendingRemoteBlobTasks: [UInt64: Task<Void, Never>] = [:]
        private var pendingRemoteKVTasks: [UInt64: Task<Void, Never>] = [:]
        private var nextSeq: UInt64 = 1

        func enqueueDisk(_ work: @escaping @Sendable () -> Void) {
            let id = nextSeq
            nextSeq &+= 1
            let t = Task.detached(priority: .utility) { [weak self] in
                work()
                await self?.completeDisk(id: id)
            }
            pendingDiskTasks[id] = t
        }

        func enqueueRemoteBlob(_ work: @escaping @Sendable () async -> Void) {
            let id = nextSeq
            nextSeq &+= 1
            let t = Task.detached(priority: .utility) { [weak self] in
                await work()
                await self?.completeRemoteBlob(id: id)
            }
            pendingRemoteBlobTasks[id] = t
        }

        func enqueueRemoteKV(_ work: @escaping @Sendable () async -> Void) {
            let id = nextSeq
            nextSeq &+= 1
            let t = Task.detached(priority: .utility) { [weak self] in
                await work()
                await self?.completeRemoteKV(id: id)
            }
            pendingRemoteKVTasks[id] = t
        }

        /// Release-Consistency Fence (`SFENCE`): ensures preceding remote blob uploads finish before a dependent remote KV commit becomes visible.
        func awaitRemoteBlobs() async {
            let snapshot = Array(pendingRemoteBlobTasks.values)
            for t in snapshot {
                await t.value
            }
        }

        func drainAll() async -> Int {
            var drained = 0
            while !pendingDiskTasks.isEmpty || !pendingRemoteBlobTasks.isEmpty || !pendingRemoteKVTasks.isEmpty {
                let dTasks = Array(pendingDiskTasks.values)
                let rbTasks = Array(pendingRemoteBlobTasks.values)
                let rkvTasks = Array(pendingRemoteKVTasks.values)
                drained += dTasks.count + rbTasks.count + rkvTasks.count
                for t in dTasks { await t.value }
                for t in rbTasks { await t.value }
                for t in rkvTasks { await t.value }
            }
            return drained
        }

        private func completeDisk(id: UInt64) {
            pendingDiskTasks.removeValue(forKey: id)
        }

        private func completeRemoteBlob(id: UInt64) {
            pendingRemoteBlobTasks.removeValue(forKey: id)
        }

        private func completeRemoteKV(id: UInt64) {
            pendingRemoteKVTasks.removeValue(forKey: id)
        }
    }

    private static let stagingShardCount = 64
    private static let maxHotStoreBufferBytes = 256 * 1024 * 1024

    public let rootDirectory: URL
    private let blobsDir: URL
    private let objectsDir: URL
    private let kvDir: URL
    private let stagingDir: URL
    private let stagingShardDirs: [URL]

    public let cacheMode: CacheSyncMode
    private let remoteClient: HyperGRPCClient?
    public let maxStorageBytes: Int64?
    public let l3ArchiveDirectory: URL?
    public let writeBehindEnabled: Bool
    public let asyncRemoteKVCommit: Bool

    private let state: NIOLockedValueBox<StoreState>
    private let gcLock = NIOLock()
    private let writeBehindQueue = AsyncWriteBehindQueue()

    public init(
        rootDirectory: URL,
        cacheMode: CacheSyncMode = .localOnly,
        remoteClient: HyperGRPCClient? = nil,
        maxStorageBytes: Int64? = nil,
        l3ArchiveDirectory: URL? = nil,
        writeBehindEnabled: Bool = true,
        asyncRemoteKVCommit: Bool = false
    ) throws {
        self.rootDirectory = rootDirectory
        self.blobsDir = rootDirectory.appendingPathComponent("blobs", isDirectory: true)
        self.objectsDir = rootDirectory.appendingPathComponent("objects", isDirectory: true)
        self.kvDir = rootDirectory.appendingPathComponent("kv", isDirectory: true)
        self.stagingDir = rootDirectory.appendingPathComponent("staging", isDirectory: true)
        self.cacheMode = cacheMode
        self.remoteClient = remoteClient
        self.maxStorageBytes = maxStorageBytes
        self.l3ArchiveDirectory = l3ArchiveDirectory
        self.writeBehindEnabled = writeBehindEnabled
        self.asyncRemoteKVCommit = asyncRemoteKVCommit

        let fm = FileManager.default
        // Clean ephemeral staging files from previous daemon sessions and pre-create 64 shard directories
        try? fm.removeItem(at: stagingDir)
        var shards: [URL] = []
        shards.reserveCapacity(Self.stagingShardCount)
        for s in 0 ..< Self.stagingShardCount {
            let dir = stagingDir.appendingPathComponent(String(format: "%02x", s), isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            shards.append(dir)
        }
        self.stagingShardDirs = shards

        // Pre-create all 256 hex shard directories for blobs, objects, and kv once at startup
        // so hot-path puts never call createDirectory repeatedly.
        for base in [blobsDir, objectsDir, kvDir] {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            for b in 0 ..< 256 {
                let sub = base.appendingPathComponent(String(format: "%02x", b), isDirectory: true)
                if !fm.fileExists(atPath: sub.path) {
                    try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
                }
            }
        }
        if let l3 = l3ArchiveDirectory {
            for sub in ["blobs", "objects", "kv"] {
                try? fm.createDirectory(at: l3.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
            }
        }

        let initial = Self.loadInitialIndices(kvDir: kvDir, objectsDir: objectsDir, blobsDir: blobsDir)
        self.state = NIOLockedValueBox(StoreState(
            kvIndex: initial.kvIndex,
            objectIndex: initial.objectIndex,
            knownBlobSizes: initial.knownBlobSizes,
            blobAccessSeq: initial.blobAccessSeq,
            nextAccessSeq: initial.nextAccessSeq,
            nextStageSeq: 1,
            bytesStoredUnique: initial.bytesStoredUnique
        ))
    }

    private static func loadInitialIndices(
        kvDir: URL,
        objectsDir: URL,
        blobsDir: URL
    ) -> (
        kvIndex: [Data: KVValue],
        objectIndex: [Data: ObjectMeta],
        knownBlobSizes: [String: Int],
        blobAccessSeq: [String: UInt64],
        nextAccessSeq: UInt64,
        bytesStoredUnique: Int64
    ) {
        var kvIndex: [Data: KVValue] = [:]
        var objectIndex: [Data: ObjectMeta] = [:]
        var knownBlobSizes: [String: Int] = [:]
        var datedBlobs: [(String, Date)] = []
        var bytesStoredUnique: Int64 = 0

        let fm = FileManager.default
        if let blobShards = try? fm.contentsOfDirectory(at: blobsDir, includingPropertiesForKeys: nil) {
            for shard in blobShards {
                guard let files = try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
                for file in files where file.pathExtension == "blob" {
                    let hex = file.deletingPathExtension().lastPathComponent
                    let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let sz = vals?.fileSize ?? 0
                    knownBlobSizes[hex] = sz
                    datedBlobs.append((hex, vals?.contentModificationDate ?? Date.distantPast))
                    bytesStoredUnique += Int64(sz)
                }
            }
        }
        datedBlobs.sort { $0.1 < $1.1 }
        var blobAccessSeq: [String: UInt64] = [:]
        blobAccessSeq.reserveCapacity(datedBlobs.count)
        var seq: UInt64 = 1
        for (hex, _) in datedBlobs {
            blobAccessSeq[hex] = seq
            seq &+= 1
        }

        if let kvShards = try? fm.contentsOfDirectory(at: kvDir, includingPropertiesForKeys: nil) {
            for shard in kvShards {
                guard let files = try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil) else { continue }
                for file in files where file.pathExtension == "kv" {
                    let keyHex = file.deletingPathExtension().lastPathComponent
                    if let keyData = Data(hexString: keyHex),
                       let raw = try? Data(contentsOf: file),
                       let val = try? KVValue.decodeProto(raw) {
                        kvIndex[keyData] = val
                    }
                }
            }
        }
        if let objShards = try? fm.contentsOfDirectory(at: objectsDir, includingPropertiesForKeys: nil) {
            let decoder = JSONDecoder()
            for shard in objShards {
                guard let files = try? fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: nil) else { continue }
                for file in files where file.pathExtension == "json" {
                    let idHex = file.deletingPathExtension().lastPathComponent
                    if let idData = Data(hexString: idHex),
                       let raw = try? Data(contentsOf: file),
                       let meta = try? decoder.decode(ObjectMeta.self, from: raw) {
                        objectIndex[idData] = meta
                    }
                }
            }
        }
        return (kvIndex, objectIndex, knownBlobSizes, blobAccessSeq, seq, bytesStoredUnique)
    }

    // MARK: - KeyValueDB Operations

    public func getValue(key: Data) async -> KVGetValueResponse {
        // Nanosecond in-memory hot lookup
        if let hit = state.withLockedValue({ s -> KVValue? in
            if let v = s.kvIndex[key] {
                s.kvHits += 1
                return v
            }
            return nil
        }) {
            return KVGetValueResponse(outcome: .success, contents: .value(hit))
        }

        // Check disk outside lock if written externally
        let keyHex = key.hexEncoded
        let diskURL = shardedURL(base: kvDir, hex: keyHex, ext: "kv")
        if let raw = try? Data(contentsOf: diskURL), let decoded = try? KVValue.decodeProto(raw) {
            state.withLockedValue { s in
                s.kvIndex[key] = decoded
                s.kvHits += 1
            }
            return KVGetValueResponse(outcome: .success, contents: .value(decoded))
        }

        // L3 persistent archive read-through
        if let l3 = l3ArchiveDirectory {
            let l3URL = shardedURL(base: l3.appendingPathComponent("kv", isDirectory: true), hex: keyHex, ext: "kv")
            if let raw = try? Data(contentsOf: l3URL), let decoded = try? KVValue.decodeProto(raw) {
                persistKVLocally(key: key, keyHex: keyHex, value: decoded, mirrorToL3: false)
                state.withLockedValue { $0.kvHits += 1 }
                return KVGetValueResponse(outcome: .success, contents: .value(decoded))
            }
        }

        // Remote Hub read-through
        if cacheMode != .localOnly, let remoteClient {
            let req = KVGetValueRequest(key: key).encodeProto()
            if let respBytes = try? await remoteClient.unaryCall(path: HyperGRPCPath.kvGetValue, requestProtobuf: req),
               let remoteResp = try? KVGetValueResponse.decodeProto(respBytes),
               remoteResp.outcome == .success,
               case .value(let val) = remoteResp.contents {
                persistKVLocally(key: key, keyHex: keyHex, value: val, mirrorToL3: true)
                state.withLockedValue { s in
                    s.kvHits += 1
                    s.remoteHits += 1
                }
                return KVGetValueResponse(outcome: .success, contents: .value(val))
            }
        }

        state.withLockedValue { $0.kvMisses += 1 }
        return KVGetValueResponse(outcome: .keyNotFound, contents: nil)
    }

    public func putValue(key: Data, value: KVValue) async -> KVPutValueResponse {
        let keyHex = key.hexEncoded
        if writeBehindEnabled {
            state.withLockedValue { s in
                s.kvIndex[key] = value
                s.kvPuts += 1
                s.writeBehindPendingOps += 1
            }
            let encoded = value.encodeProto()
            let kvURL = shardedURL(base: kvDir, hex: keyHex, ext: "kv")
            let l3Dir = self.l3ArchiveDirectory
            await writeBehindQueue.enqueueDisk { [weak self] in
                try? encoded.write(to: kvURL, options: .atomic)
                if let l3 = l3Dir, let self {
                    let l3URL = self.shardedURL(base: l3.appendingPathComponent("kv", isDirectory: true), hex: keyHex, ext: "kv")
                    try? FileManager.default.createDirectory(at: l3URL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? encoded.write(to: l3URL, options: .atomic)
                }
                self?.recordWriteBehindFlushed()
            }
        } else {
            persistKVLocally(key: key, keyHex: keyHex, value: value, mirrorToL3: true)
            state.withLockedValue { $0.kvPuts += 1 }
        }

        if cacheMode == .readWrite, let remoteClient {
            let req = KVPutValueRequest(key: key, value: value).encodeProto()
            if writeBehindEnabled && asyncRemoteKVCommit {
                state.withLockedValue { $0.writeBehindPendingOps += 1 }
                await writeBehindQueue.enqueueRemoteKV { [weak self] in
                    await self?.writeBehindQueue.awaitRemoteBlobs()
                    if (try? await remoteClient.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: req)) != nil {
                        self?.state.withLockedValue { $0.remotePuts += 1 }
                    }
                    self?.recordWriteBehindFlushed()
                }
            } else {
                // Release-Consistency Store Fence: drain pipelined remote blob uploads before committing Action KV
                if writeBehindEnabled {
                    await writeBehindQueue.awaitRemoteBlobs()
                }
                if (try? await remoteClient.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: req)) != nil {
                    state.withLockedValue { $0.remotePuts += 1 }
                }
            }
        }
        return KVPutValueResponse(error: nil)
    }

    private func persistKVLocally(key: Data, keyHex: String, value: KVValue, mirrorToL3: Bool) {
        state.withLockedValue { $0.kvIndex[key] = value }
        let encoded = value.encodeProto()
        let url = shardedURL(base: kvDir, hex: keyHex, ext: "kv")
        try? encoded.write(to: url, options: .atomic)

        if mirrorToL3, let l3 = l3ArchiveDirectory {
            let l3URL = shardedURL(base: l3.appendingPathComponent("kv", isDirectory: true), hex: keyHex, ext: "kv")
            try? FileManager.default.createDirectory(at: l3URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? encoded.write(to: l3URL, options: .atomic)
        }
    }

    private func recordWriteBehindFlushed(releasingHotBlobHex: String? = nil) {
        state.withLockedValue { s in
            if let hex = releasingHotBlobHex, let removed = s.hotPendingBlobs.removeValue(forKey: hex) {
                s.hotPendingBytes = max(0, s.hotPendingBytes - removed.count)
            }
            s.writeBehindPendingOps = max(0, s.writeBehindPendingOps - 1)
            s.writeBehindFlushedOps += 1
        }
    }

    /// Explicitly drains all queued L0 Store Buffer disk writes, L3 mirrors, and pipelined Remote Hub uploads (`SFENCE`).
    @discardableResult
    public func flushPendingWrites() async -> FlushWriteBehindResponse {
        let start = ContinuousClock.now
        let drained = await writeBehindQueue.drainAll()
        evictIfOverCapacity()
        let elapsed = ContinuousClock.now - start
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        return FlushWriteBehindResponse(drainedOperations: drained, durationMilliseconds: max(0, ms))
    }

    // MARK: - CASDBService Operations (Put / Get / Save / Load)

    public func putObject(_ object: CASObject) async -> CASPutResponse {
        do {
            let wantRemote = (cacheMode == .readWrite && remoteClient != nil)
            let (blobHex, blobSize, inlineDataForRemote) = try await ingestBlobBytesAsync(
                object.blob,
                needRemotePayload: wantRemote
            )

            var hasher = SHA256()
            hasher.update(data: Data("casobj-v1:".utf8))
            hasher.update(data: Data(blobHex.utf8))
            for ref in object.references {
                var lenLE = UInt32(ref.id.count).littleEndian
                withUnsafeBytes(of: &lenLE) { hasher.update(bufferPointer: $0) }
                hasher.update(data: ref.id)
            }
            let casIDData = Data(hasher.finalize())
            let casID = CASDataID(id: casIDData)

            let meta = ObjectMeta(
                blobSHA256Hex: blobHex,
                blobSize: blobSize,
                references: object.references.map(\.id)
            )

            let shouldPersistMeta = state.withLockedValue { s -> Bool in
                s.casPuts += 1
                if s.objectIndex[casIDData] != nil {
                    return false
                }
                s.objectIndex[casIDData] = meta
                if writeBehindEnabled {
                    s.writeBehindPendingOps += 1
                }
                return true
            }

            if shouldPersistMeta {
                if writeBehindEnabled {
                    await writeBehindQueue.enqueueDisk { [weak self] in
                        self?.writeObjectMetaToDisk(casID: casID, meta: meta, mirrorToL3: true)
                        self?.evictIfOverCapacity()
                        self?.recordWriteBehindFlushed()
                    }
                } else {
                    writeObjectMetaToDisk(casID: casID, meta: meta, mirrorToL3: true)
                    evictIfOverCapacity()
                }
            }

            if cacheMode == .readWrite, let remoteClient, let payload = inlineDataForRemote {
                let refs = object.references
                if writeBehindEnabled {
                    state.withLockedValue { $0.writeBehindPendingOps += 1 }
                    await writeBehindQueue.enqueueRemoteBlob { [weak self] in
                        let remoteObj = CASObject(blob: CASBytes(contents: .data(payload)), references: refs)
                        let req = CASPutRequest(data: remoteObj).encodeProto()
                        if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: req)) != nil {
                            self?.state.withLockedValue { $0.remotePuts += 1 }
                        }
                        self?.recordWriteBehindFlushed()
                    }
                } else {
                    let remoteObj = CASObject(blob: CASBytes(contents: .data(payload)), references: refs)
                    let req = CASPutRequest(data: remoteObj).encodeProto()
                    if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: req)) != nil {
                        state.withLockedValue { $0.remotePuts += 1 }
                    }
                }
            }

            return CASPutResponse(contents: .casID(casID))
        } catch {
            return CASPutResponse(contents: .error(CASResponseError("CAS Put failed: \(error.localizedDescription)")))
        }
    }

    public func getObject(casID: CASDataID, writeToDisk: Bool, allowZeroCopyFilePath: Bool) async -> CASGetResponse {
        if let meta = loadObjectMeta(casID: casID) {
            let blobURL = shardedURL(base: blobsDir, hex: meta.blobSHA256Hex, ext: "blob")
            let knownInL1 = state.withLockedValue { s -> Bool in
                if s.knownBlobSizes[meta.blobSHA256Hex] != nil {
                    let seq = s.nextAccessSeq
                    s.nextAccessSeq &+= 1
                    s.blobAccessSeq[meta.blobSHA256Hex] = seq
                    return true
                }
                return false
            }

            // Perform L0 Store Buffer lookup or disk mmap / zero-copy clonefile completely OUTSIDE the index lock!
            if knownInL1, let (bytesMsg, didClone) = try? materializeBlobResponse(
                blobHex: meta.blobSHA256Hex,
                blobURL: blobURL,
                size: meta.blobSize,
                writeToDisk: writeToDisk && allowZeroCopyFilePath
            ) {
                state.withLockedValue { s in
                    s.casHits += 1
                    s.bytesServedFromCache += Int64(meta.blobSize)
                    if didClone { s.zeroCopyCloneHits += 1 }
                }
                let obj = CASObject(
                    blob: bytesMsg,
                    references: meta.references.map { CASDataID(id: $0) }
                )
                return CASGetResponse(outcome: .success, contents: .data(obj))
            }

            // Fallback: check L3 promotion or external write if file was evicted from L1
            if !FileManager.default.fileExists(atPath: blobURL.path) {
                _ = promoteBlobFromL3IfAvailable(blobHex: meta.blobSHA256Hex)
            }
            if FileManager.default.fileExists(atPath: blobURL.path) {
                do {
                    let (bytesMsg, didClone) = try materializeBlobResponse(
                        blobHex: meta.blobSHA256Hex,
                        blobURL: blobURL,
                        size: meta.blobSize,
                        writeToDisk: writeToDisk && allowZeroCopyFilePath
                    )
                    state.withLockedValue { s in
                        let seq = s.nextAccessSeq
                        s.nextAccessSeq &+= 1
                        s.blobAccessSeq[meta.blobSHA256Hex] = seq
                        s.casHits += 1
                        s.bytesServedFromCache += Int64(meta.blobSize)
                        if didClone { s.zeroCopyCloneHits += 1 }
                    }
                    let obj = CASObject(
                        blob: bytesMsg,
                        references: meta.references.map { CASDataID(id: $0) }
                    )
                    return CASGetResponse(outcome: .success, contents: .data(obj))
                } catch {
                    return CASGetResponse(outcome: .error, contents: .error(CASResponseError(error.localizedDescription)))
                }
            }
        }

        // Pull from cross-network Remote Hub on L1/L3 miss
        if cacheMode != .localOnly, let remoteClient {
            let req = CASGetRequest(casID: casID, writeToDisk: false).encodeProto()
            if let respBytes = try? await remoteClient.unaryCall(path: HyperGRPCPath.casGet, requestProtobuf: req),
               let remoteResp = try? CASGetResponse.decodeProto(respBytes),
               remoteResp.outcome == .success,
               case .data(let remoteObj) = remoteResp.contents,
               let (blobHex, blobSize, _) = try? ingestBlobBytes(remoteObj.blob, needRemotePayload: false) {
                let meta = ObjectMeta(
                    blobSHA256Hex: blobHex,
                    blobSize: blobSize,
                    references: remoteObj.references.map(\.id)
                )
                state.withLockedValue { $0.objectIndex[casID.id] = meta }
                writeObjectMetaToDisk(casID: casID, meta: meta, mirrorToL3: true)
                let blobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")
                if let (localBytes, didClone) = try? materializeBlobResponse(
                    blobHex: blobHex,
                    blobURL: blobURL,
                    size: blobSize,
                    writeToDisk: writeToDisk && allowZeroCopyFilePath
                ) {
                    state.withLockedValue { s in
                        s.casHits += 1
                        s.remoteHits += 1
                        s.bytesServedFromCache += Int64(blobSize)
                        if didClone { s.zeroCopyCloneHits += 1 }
                    }
                    evictIfOverCapacity()
                    return CASGetResponse(
                        outcome: .success,
                        contents: .data(CASObject(blob: localBytes, references: remoteObj.references))
                    )
                }
            }
        }

        state.withLockedValue { $0.casMisses += 1 }
        return CASGetResponse(outcome: .objectNotFound, contents: nil)
    }

    public func saveBlob(_ blob: CASBlob) async -> CASSaveResponse {
        do {
            let wantRemote = (cacheMode == .readWrite && remoteClient != nil)
            let (blobHex, _, inlineDataForRemote) = try await ingestBlobBytesAsync(
                blob.blob,
                needRemotePayload: wantRemote
            )
            guard let idBytes = Data(hexString: blobHex) else {
                return CASSaveResponse(contents: .error(CASResponseError("Invalid digest hex")))
            }
            let casID = CASDataID(id: idBytes)
            state.withLockedValue { $0.casPuts += 1 }
            if !writeBehindEnabled {
                evictIfOverCapacity()
            }

            if cacheMode == .readWrite, let remoteClient, let payload = inlineDataForRemote {
                if writeBehindEnabled {
                    state.withLockedValue { $0.writeBehindPendingOps += 1 }
                    await writeBehindQueue.enqueueRemoteBlob { [weak self] in
                        let remoteBlob = CASBlob(blob: CASBytes(contents: .data(payload)))
                        let req = CASSaveRequest(data: remoteBlob).encodeProto()
                        if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: req)) != nil {
                            self?.state.withLockedValue { $0.remotePuts += 1 }
                        }
                        self?.recordWriteBehindFlushed()
                    }
                } else {
                    let remoteBlob = CASBlob(blob: CASBytes(contents: .data(payload)))
                    let req = CASSaveRequest(data: remoteBlob).encodeProto()
                    if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: req)) != nil {
                        state.withLockedValue { $0.remotePuts += 1 }
                    }
                }
            }

            return CASSaveResponse(contents: .casID(casID))
        } catch {
            return CASSaveResponse(contents: .error(CASResponseError("CAS Save failed: \(error.localizedDescription)")))
        }
    }

    public func loadBlob(casID: CASDataID, writeToDisk: Bool, allowZeroCopyFilePath: Bool) async -> CASLoadResponse {
        let blobHex = casID.hexString
        let blobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")

        let knownSize = state.withLockedValue { s -> Int? in
            if let sz = s.knownBlobSizes[blobHex] {
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[blobHex] = seq
                return sz
            }
            return nil
        }

        if let size = knownSize,
           let (bytesMsg, didClone) = try? materializeBlobResponse(
               blobHex: blobHex,
               blobURL: blobURL,
               size: size,
               writeToDisk: writeToDisk && allowZeroCopyFilePath
           ) {
            state.withLockedValue { s in
                s.casHits += 1
                s.bytesServedFromCache += Int64(size)
                if didClone { s.zeroCopyCloneHits += 1 }
            }
            return CASLoadResponse(outcome: .success, contents: .data(CASBlob(blob: bytesMsg)))
        }

        if !FileManager.default.fileExists(atPath: blobURL.path) {
            _ = promoteBlobFromL3IfAvailable(blobHex: blobHex)
        }
        if FileManager.default.fileExists(atPath: blobURL.path) {
            do {
                let size = (try? FileManager.default.attributesOfItem(atPath: blobURL.path)[.size] as? Int) ?? 0
                let (bytesMsg, didClone) = try materializeBlobResponse(
                    blobHex: blobHex,
                    blobURL: blobURL,
                    size: size,
                    writeToDisk: writeToDisk && allowZeroCopyFilePath
                )
                state.withLockedValue { s in
                    let seq = s.nextAccessSeq
                    s.nextAccessSeq &+= 1
                    s.blobAccessSeq[blobHex] = seq
                    s.knownBlobSizes[blobHex] = size
                    s.casHits += 1
                    s.bytesServedFromCache += Int64(size)
                    if didClone { s.zeroCopyCloneHits += 1 }
                }
                return CASLoadResponse(outcome: .success, contents: .data(CASBlob(blob: bytesMsg)))
            } catch {
                return CASLoadResponse(outcome: .error, contents: .error(CASResponseError(error.localizedDescription)))
            }
        }

        if cacheMode != .localOnly, let remoteClient {
            let req = CASLoadRequest(casID: casID, writeToDisk: false).encodeProto()
            if let respBytes = try? await remoteClient.unaryCall(path: HyperGRPCPath.casLoad, requestProtobuf: req),
               let remoteResp = try? CASLoadResponse.decodeProto(respBytes),
               remoteResp.outcome == .success,
               case .data(let remoteBlob) = remoteResp.contents,
               let (ingestedHex, size, _) = try? ingestBlobBytes(remoteBlob.blob, needRemotePayload: false) {
                let localURL = shardedURL(base: blobsDir, hex: ingestedHex, ext: "blob")
                if let (localBytes, didClone) = try? materializeBlobResponse(
                    blobHex: ingestedHex,
                    blobURL: localURL,
                    size: size,
                    writeToDisk: writeToDisk && allowZeroCopyFilePath
                ) {
                    state.withLockedValue { s in
                        s.casHits += 1
                        s.remoteHits += 1
                        s.bytesServedFromCache += Int64(size)
                        if didClone { s.zeroCopyCloneHits += 1 }
                    }
                    evictIfOverCapacity()
                    return CASLoadResponse(outcome: .success, contents: .data(CASBlob(blob: localBytes)))
                }
            }
        }

        state.withLockedValue { $0.casMisses += 1 }
        return CASLoadResponse(outcome: .objectNotFound, contents: nil)
    }

    // MARK: - Lock-Free L0 Store Buffer + APFS Zero-Copy & Content-Addressed Ingestion Helpers

    private func ingestBlobBytesAsync(_ casBytes: CASBytes, needRemotePayload: Bool) async throws -> (hex: String, size: Int, payload: Data?) {
        guard writeBehindEnabled else {
            return try ingestBlobBytes(casBytes, needRemotePayload: needRemotePayload)
        }

        switch casBytes.contents {
        case .data(let raw):
            let digest = SHA256.hash(data: raw)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")

            enum WriteAction {
                case deduplicated
                case enqueueBackgroundFlush
                case backpressureSyncDiskWrite
            }

            let action = state.withLockedValue { s -> WriteAction in
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[hex] = seq
                if s.knownBlobSizes[hex] != nil {
                    s.bytesDeduplicatedSaved += Int64(raw.count)
                    return .deduplicated
                }
                s.knownBlobSizes[hex] = raw.count
                s.bytesStoredUnique += Int64(raw.count)
                if s.hotPendingBytes + raw.count <= Self.maxHotStoreBufferBytes {
                    s.hotPendingBlobs[hex] = raw
                    s.hotPendingBytes += raw.count
                    s.writeBehindPendingOps += 1
                    return .enqueueBackgroundFlush
                } else {
                    s.writeBehindPendingOps += 1
                    return .backpressureSyncDiskWrite
                }
            }

            switch action {
            case .deduplicated:
                break
            case .enqueueBackgroundFlush:
                await writeBehindQueue.enqueueDisk { [weak self] in
                    if !FileManager.default.fileExists(atPath: dstURL.path) {
                        try? raw.write(to: dstURL, options: .atomic)
                    }
                    self?.mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
                    self?.recordWriteBehindFlushed(releasingHotBlobHex: hex)
                }
            case .backpressureSyncDiskWrite:
                if !FileManager.default.fileExists(atPath: dstURL.path) {
                    try raw.write(to: dstURL, options: .atomic)
                }
                await writeBehindQueue.enqueueDisk { [weak self] in
                    self?.mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
                    self?.recordWriteBehindFlushed()
                }
            }
            return (hex, raw.count, needRemotePayload ? raw : nil)

        case .filePath(let srcPath):
            let srcURL = URL(fileURLWithPath: srcPath)
            let mapped = try Data(contentsOf: srcURL, options: .mappedIfSafe)
            let digest = SHA256.hash(data: mapped)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            let count = mapped.count
            let remoteCopy: Data? = needRemotePayload ? Data(mapped) : nil

            let alreadyKnown = state.withLockedValue { s -> Bool in
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[hex] = seq
                if s.knownBlobSizes[hex] != nil {
                    s.bytesDeduplicatedSaved += Int64(count)
                    return true
                }
                return false
            }

            if !alreadyKnown {
                // Anchor file immediately via ~15µs zero-copy APFS clonefile before caller unlinks temporary output!
                var didClone = false
                var bufferedFallback: Data?
                if !FileManager.default.fileExists(atPath: dstURL.path) {
                    if Darwin.clonefile(srcPath, dstURL.path, 0) == 0 {
                        didClone = true
                    } else {
                        let copied = Data(mapped)
                        bufferedFallback = copied
                    }
                }
                let bufferedToFlush = bufferedFallback
                state.withLockedValue { s in
                    if didClone { s.zeroCopyCloneHits += 1 }
                    if s.knownBlobSizes[hex] == nil {
                        s.knownBlobSizes[hex] = count
                        s.bytesStoredUnique += Int64(count)
                    } else {
                        s.bytesDeduplicatedSaved += Int64(count)
                    }
                    if let buf = bufferedToFlush {
                        s.hotPendingBlobs[hex] = buf
                        s.hotPendingBytes += buf.count
                    }
                    s.writeBehindPendingOps += 1
                }
                await writeBehindQueue.enqueueDisk { [weak self] in
                    if let buf = bufferedToFlush, !FileManager.default.fileExists(atPath: dstURL.path) {
                        try? buf.write(to: dstURL, options: .atomic)
                    }
                    self?.mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
                    self?.recordWriteBehindFlushed(releasingHotBlobHex: bufferedToFlush != nil ? hex : nil)
                }
            }
            return (hex, count, remoteCopy)

        case .none:
            return try ingestBlobBytes(casBytes, needRemotePayload: needRemotePayload)
        }
    }

    private func ingestBlobBytes(_ casBytes: CASBytes, needRemotePayload: Bool) throws -> (hex: String, size: Int, payload: Data?) {
        switch casBytes.contents {
        case .data(let raw):
            let digest = SHA256.hash(data: raw)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")

            let alreadyKnown = state.withLockedValue { s -> Bool in
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[hex] = seq
                if s.knownBlobSizes[hex] != nil {
                    s.bytesDeduplicatedSaved += Int64(raw.count)
                    return true
                }
                return false
            }

            if !alreadyKnown {
                if !FileManager.default.fileExists(atPath: dstURL.path) {
                    try raw.write(to: dstURL, options: .atomic)
                }
                state.withLockedValue { s in
                    if s.knownBlobSizes[hex] == nil {
                        s.knownBlobSizes[hex] = raw.count
                        s.bytesStoredUnique += Int64(raw.count)
                    } else {
                        s.bytesDeduplicatedSaved += Int64(raw.count)
                    }
                }
            }
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, raw.count, needRemotePayload ? raw : nil)

        case .filePath(let srcPath):
            let srcURL = URL(fileURLWithPath: srcPath)
            let raw = try Data(contentsOf: srcURL, options: .mappedIfSafe)
            let digest = SHA256.hash(data: raw)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")

            let alreadyKnown = state.withLockedValue { s -> Bool in
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[hex] = seq
                if s.knownBlobSizes[hex] != nil {
                    s.bytesDeduplicatedSaved += Int64(raw.count)
                    return true
                }
                return false
            }

            if !alreadyKnown {
                var didClone = false
                if !FileManager.default.fileExists(atPath: dstURL.path) {
                    if Darwin.clonefile(srcPath, dstURL.path, 0) == 0 {
                        didClone = true
                    } else {
                        try raw.write(to: dstURL, options: .atomic)
                    }
                }
                state.withLockedValue { s in
                    if didClone { s.zeroCopyCloneHits += 1 }
                    if s.knownBlobSizes[hex] == nil {
                        s.knownBlobSizes[hex] = raw.count
                        s.bytesStoredUnique += Int64(raw.count)
                    } else {
                        s.bytesDeduplicatedSaved += Int64(raw.count)
                    }
                }
            }
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, raw.count, needRemotePayload ? Data(raw) : nil)

        case .none:
            let empty = Data()
            let digest = SHA256.hash(data: empty)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            if !FileManager.default.fileExists(atPath: dstURL.path) {
                try empty.write(to: dstURL, options: .atomic)
            }
            state.withLockedValue { s in
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[hex] = seq
                s.knownBlobSizes[hex] = 0
            }
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, 0, needRemotePayload ? empty : nil)
        }
    }

    private func materializeBlobResponse(blobHex: String, blobURL: URL, size: Int, writeToDisk: Bool) throws -> (CASBytes, Bool) {
        let hotData = state.withLockedValue { $0.hotPendingBlobs[blobHex] }

        // Serve directly from L0 Store Buffer RAM when disk file path materialization is not required!
        if let hotData, !(writeToDisk && size >= 32_768) {
            return (CASBytes(contents: .data(hotData)), false)
        }

        // If caller requests zero-copy file path for >=32KB blob still sitting in L0 Store Buffer, materialize once to L1 blobURL
        if let hotData, !FileManager.default.fileExists(atPath: blobURL.path) {
            try? hotData.write(to: blobURL, options: .atomic)
        }

        // For local Unix socket callers requesting disk materialization of large artifacts (>= 32 KB),
        // create an APFS zero-copy clone inside one of 64 pre-created staging shard directories.
        if writeToDisk && size >= 32_768 {
            let seq = state.withLockedValue { s -> UInt64 in
                let cur = s.nextStageSeq
                s.nextStageSeq &+= 1
                return cur
            }
            let shardDir = stagingShardDirs[Int(seq % UInt64(Self.stagingShardCount))]
            let stagedURL = shardDir.appendingPathComponent("s\(seq).blob", isDirectory: false)
            if Darwin.clonefile(blobURL.path, stagedURL.path, 0) == 0 {
                return (CASBytes(contents: .filePath(stagedURL.path)), true)
            }
        }
        if let hotData {
            return (CASBytes(contents: .data(hotData)), false)
        }
        let data = try Data(contentsOf: blobURL, options: .mappedIfSafe)
        return (CASBytes(contents: .data(data)), false)
    }

    private func writeObjectMetaToDisk(casID: CASDataID, meta: ObjectMeta, mirrorToL3: Bool) {
        guard let encoded = try? JSONEncoder().encode(meta) else { return }
        let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
        try? encoded.write(to: metaURL, options: .atomic)

        if mirrorToL3, let l3 = l3ArchiveDirectory {
            let l3MetaURL = shardedURL(base: l3.appendingPathComponent("objects", isDirectory: true), hex: casID.hexString, ext: "json")
            if !FileManager.default.fileExists(atPath: l3MetaURL.path) {
                try? FileManager.default.createDirectory(at: l3MetaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? encoded.write(to: l3MetaURL, options: .atomic)
            }
        }
    }

    private func mirrorBlobToL3IfNeeded(blobHex: String, l1BlobURL: URL) {
        guard let l3 = l3ArchiveDirectory else { return }
        let l3BlobURL = shardedURL(base: l3.appendingPathComponent("blobs", isDirectory: true), hex: blobHex, ext: "blob")
        guard !FileManager.default.fileExists(atPath: l3BlobURL.path) else { return }
        try? FileManager.default.createDirectory(at: l3BlobURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if Darwin.clonefile(l1BlobURL.path, l3BlobURL.path, 0) == 0 {
            state.withLockedValue { $0.zeroCopyCloneHits += 1 }
        } else {
            try? FileManager.default.copyItem(at: l1BlobURL, to: l3BlobURL)
        }
    }

    private func promoteBlobFromL3IfAvailable(blobHex: String) -> Bool {
        guard let l3 = l3ArchiveDirectory else { return false }
        let l3BlobURL = shardedURL(base: l3.appendingPathComponent("blobs", isDirectory: true), hex: blobHex, ext: "blob")
        guard FileManager.default.fileExists(atPath: l3BlobURL.path) else { return false }
        let l1BlobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")
        if !FileManager.default.fileExists(atPath: l1BlobURL.path) {
            var cloned = false
            if Darwin.clonefile(l3BlobURL.path, l1BlobURL.path, 0) == 0 {
                cloned = true
            } else if (try? FileManager.default.copyItem(at: l3BlobURL, to: l1BlobURL)) == nil {
                return false
            }
            let sz = (try? FileManager.default.attributesOfItem(atPath: l1BlobURL.path)[.size] as? Int) ?? 0
            state.withLockedValue { s in
                if cloned { s.zeroCopyCloneHits += 1 }
                if s.knownBlobSizes[blobHex] == nil {
                    s.knownBlobSizes[blobHex] = sz
                    s.bytesStoredUnique += Int64(sz)
                }
                let seq = s.nextAccessSeq
                s.nextAccessSeq &+= 1
                s.blobAccessSeq[blobHex] = seq
            }
        }
        return true
    }

    private func loadObjectMeta(casID: CASDataID) -> ObjectMeta? {
        if let hit = state.withLockedValue({ $0.objectIndex[casID.id] }) {
            return hit
        }
        let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
        if let raw = try? Data(contentsOf: metaURL),
           let decoded = try? JSONDecoder().decode(ObjectMeta.self, from: raw) {
            state.withLockedValue { $0.objectIndex[casID.id] = decoded }
            return decoded
        }
        if let l3 = l3ArchiveDirectory {
            let l3MetaURL = shardedURL(base: l3.appendingPathComponent("objects", isDirectory: true), hex: casID.hexString, ext: "json")
            if let raw = try? Data(contentsOf: l3MetaURL),
               let decoded = try? JSONDecoder().decode(ObjectMeta.self, from: raw) {
                state.withLockedValue { $0.objectIndex[casID.id] = decoded }
                writeObjectMetaToDisk(casID: casID, meta: decoded, mirrorToL3: false)
                return decoded
            }
        }
        return nil
    }

    // MARK: - Automatic & On-Demand LRU Garbage Collection

    private func evictIfOverCapacity() {
        guard let maxBytes = maxStorageBytes, maxBytes > 0 else { return }
        let over = state.withLockedValue { $0.bytesStoredUnique > maxBytes }
        guard over else { return }
        let lowWatermark = Int64(Double(maxBytes) * 0.90)
        _ = runGarbageCollectionSync(targetMaxBytes: lowWatermark)
    }

    @discardableResult
    public func runGarbageCollection(targetMaxBytes: Int64) async -> GCResponse {
        _ = await writeBehindQueue.drainAll()
        return runGarbageCollectionSync(targetMaxBytes: targetMaxBytes)
    }

    private func runGarbageCollectionSync(targetMaxBytes: Int64) -> GCResponse {
        gcLock.withLock {
            let clampedTarget = max(0, targetMaxBytes)
            let snapshot = state.withLockedValue { s -> (Int64, [(String, Int, UInt64)])? in
                guard s.bytesStoredUnique > clampedTarget else { return nil }
                // Never evict blobs still pinned in the L0 write-behind buffer before disk flush finishes
                let list = s.knownBlobSizes.compactMap { (hex, sz) -> (String, Int, UInt64)? in
                    guard s.hotPendingBlobs[hex] == nil else { return nil }
                    return (hex, sz, s.blobAccessSeq[hex] ?? 0)
                }
                return (s.bytesStoredUnique, list)
            }
            guard let (initialBytes, candidates) = snapshot else {
                let rem = state.withLockedValue { $0.bytesStoredUnique }
                return GCResponse(evictedBlobs: 0, bytesFreed: 0, remainingBytes: rem)
            }

            let sorted = candidates.sorted { $0.2 < $1.2 }
            let fm = FileManager.default
            var projectedBytes = initialBytes
            var evictedHexes: [(String, Int)] = []

            for (hex, sz, _) in sorted {
                if projectedBytes <= clampedTarget { break }
                let blobURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
                try? fm.removeItem(at: blobURL)
                projectedBytes = max(0, projectedBytes - Int64(sz))
                evictedHexes.append((hex, sz))
            }

            let evictedSet = Set(evictedHexes.map(\.0))
            let (deadObjHexes, remainingBytes, freedBytes) = state.withLockedValue { s -> ([String], Int64, Int64) in
                var freed: Int64 = 0
                for (hex, fallbackSz) in evictedHexes {
                    let removedSz = Int64(s.knownBlobSizes.removeValue(forKey: hex) ?? fallbackSz)
                    s.blobAccessSeq.removeValue(forKey: hex)
                    s.bytesStoredUnique = max(0, s.bytesStoredUnique - removedSz)
                    freed += removedSz
                }
                var deadHex: [String] = []
                if !evictedSet.isEmpty {
                    let deadIDs = s.objectIndex.compactMap { key, meta -> Data? in
                        evictedSet.contains(meta.blobSHA256Hex) ? key : nil
                    }
                    for objID in deadIDs {
                        s.objectIndex.removeValue(forKey: objID)
                        deadHex.append(objID.hexEncoded)
                    }
                }
                s.evictedBlobsTotal += evictedHexes.count
                s.evictedBytesTotal += freed
                return (deadHex, s.bytesStoredUnique, freed)
            }

            for objHex in deadObjHexes {
                let metaURL = shardedURL(base: objectsDir, hex: objHex, ext: "json")
                try? fm.removeItem(at: metaURL)
            }

            return GCResponse(
                evictedBlobs: evictedHexes.count,
                bytesFreed: freedBytes,
                remainingBytes: remainingBytes
            )
        }
    }

    private func shardedURL(base: URL, hex: String, ext: String) -> URL {
        let prefix = hex.count >= 2 ? String(hex.prefix(2)) : "00"
        return base
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(hex).\(ext)", isDirectory: false)
    }

    public func metricsSnapshot(
        singleflightCoalescedWaits: Int,
        activeConcurrentBuilds: Int,
        totalPhysicalCores: Int,
        availableMemoryMB: Int,
        thermalState: String,
        clusterMemberCount: Int,
        authEnabled: Bool = false,
        distributedCompileJobs: Int = 0
    ) async -> DaemonTelemetrySnapshot {
        state.withLockedValue { s in
            DaemonTelemetrySnapshot(
                kvHits: s.kvHits,
                kvMisses: s.kvMisses,
                kvPuts: s.kvPuts,
                casHits: s.casHits,
                casMisses: s.casMisses,
                casPuts: s.casPuts,
                remoteHits: s.remoteHits,
                remotePuts: s.remotePuts,
                singleflightCoalescedWaits: singleflightCoalescedWaits,
                bytesServedFromCache: s.bytesServedFromCache,
                bytesStoredUnique: s.bytesStoredUnique,
                bytesDeduplicatedSaved: s.bytesDeduplicatedSaved,
                zeroCopyCloneHits: s.zeroCopyCloneHits,
                activeConcurrentBuilds: activeConcurrentBuilds,
                totalPhysicalCores: totalPhysicalCores,
                availableMemoryMB: availableMemoryMB,
                thermalState: thermalState,
                cacheMode: cacheMode,
                remoteHubEndpoint: remoteClient?.endpoint.description,
                clusterMemberCount: clusterMemberCount,
                maxStorageBytes: maxStorageBytes,
                evictedBlobsTotal: s.evictedBlobsTotal,
                evictedBytesTotal: s.evictedBytesTotal,
                authEnabled: authEnabled,
                l3ArchivePath: l3ArchiveDirectory?.path,
                writeBehindPendingOps: s.writeBehindPendingOps,
                writeBehindFlushedOps: s.writeBehindFlushedOps,
                distributedCompileJobs: distributedCompileJobs
            )
        }
    }
}

extension Data {
    var hexEncoded: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: hexString.count / 2)
        var idx = hexString.startIndex
        while idx < hexString.endIndex {
            let next = hexString.index(idx, offsetBy: 2)
            guard let b = UInt8(hexString[idx ..< next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self = bytes
    }
}
