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

/// Lightweight HTTP/2 unary gRPC client used for:
/// 1. Local Sidecar <-> Cross-Network Remote Cache Hub communication (TCP WAN).
/// 2. `hyperbuild` CLI <-> Local Sidecar control plane queries (Unix Domain Socket or TCP).
public final class HyperGRPCClient: Sendable {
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

    private let group: EventLoopGroup
    private let ownsGroup: Bool
    public let endpoint: Endpoint
    private let bearerToken: String?

    public init(endpoint: Endpoint, bearerToken: String? = nil, group: EventLoopGroup? = nil) {
        self.endpoint = endpoint
        self.bearerToken = bearerToken
        if let group {
            self.group = group
            self.ownsGroup = false
        } else {
            self.group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
            self.ownsGroup = true
        }
    }

    public func shutdown() async {
        if ownsGroup {
            try? await group.shutdownGracefully()
        }
    }

    public func unaryCall(path: String, requestProtobuf: Data, timeoutSeconds: Int64 = 15) async throws -> Data {
        final class MuxHolder: @unchecked Sendable {
            let box = NIOLockedValueBox<HTTP2StreamMultiplexer?>(nil)
        }
        let muxHolder = MuxHolder()
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelInitializer { channel in
                channel.configureHTTP2Pipeline(mode: .client, targetWindowSize: 16 * 1024 * 1024) { streamChannel in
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

        defer {
            _ = channel.close()
        }

        guard let multiplexer = muxHolder.box.withLockedValue({ $0 }) else {
            throw ProtoWireError.invalidGRPCFrame
        }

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

        let streamChannel = try await multiplexer.createStreamChannel { stream in
            stream.pipeline.addHandler(ClientUnaryResponseHandler(promise: responsePromise))
        }.get()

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

        let rawResponseFrame = try await responsePromise.futureResult.get()
        return try GRPCFrameCodec.unpack(rawResponseFrame)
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

/// High-performance L1 (NVMe + APFS `clonefile` zero-copy + hot in-memory index) + L2/L3 (Cross-Network Remote Hub) CAS store.
public actor TieredCASStore {
    private struct ObjectMeta: Codable, Sendable {
        var blobSHA256Hex: String
        var blobSize: Int
        var references: [Data]
    }

    public nonisolated let rootDirectory: URL
    private let blobsDir: URL
    private let objectsDir: URL
    private let kvDir: URL
    private let stagingDir: URL

    public nonisolated let cacheMode: CacheSyncMode
    private let remoteClient: HyperGRPCClient?
    public nonisolated let maxStorageBytes: Int64?
    public nonisolated let l3ArchiveDirectory: URL?

    // Hot in-memory indices
    private var kvIndex: [Data: KVValue] = [:]
    private var objectIndex: [Data: ObjectMeta] = [:]
    private var knownBlobSizes: [String: Int] = [:]
    private var blobLastAccess: [String: Date] = [:]

    // Live telemetry
    private var kvHits = 0
    private var kvMisses = 0
    private var kvPuts = 0
    private var casHits = 0
    private var casMisses = 0
    private var casPuts = 0
    private var remoteHits = 0
    private var remotePuts = 0
    private var bytesServedFromCache: Int64 = 0
    private var bytesStoredUnique: Int64 = 0
    private var bytesDeduplicatedSaved: Int64 = 0
    private var zeroCopyCloneHits = 0
    private var evictedBlobsTotal = 0
    private var evictedBytesTotal: Int64 = 0

    public init(
        rootDirectory: URL,
        cacheMode: CacheSyncMode = .localOnly,
        remoteClient: HyperGRPCClient? = nil,
        maxStorageBytes: Int64? = nil,
        l3ArchiveDirectory: URL? = nil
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

        let fm = FileManager.default
        for dir in [blobsDir, objectsDir, kvDir, stagingDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let l3 = l3ArchiveDirectory {
            for sub in ["blobs", "objects", "kv"] {
                try? fm.createDirectory(at: l3.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
            }
        }

        // Clean ephemeral staging files from previous daemon sessions
        if let oldStaged = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
            for url in oldStaged {
                try? fm.removeItem(at: url)
            }
        }

        // Warm in-memory KV & Object index from existing L1 store on startup
        let initial = Self.loadInitialIndices(kvDir: kvDir, objectsDir: objectsDir, blobsDir: blobsDir)
        self.kvIndex = initial.kvIndex
        self.objectIndex = initial.objectIndex
        self.knownBlobSizes = initial.knownBlobSizes
        self.blobLastAccess = initial.blobLastAccess
        self.bytesStoredUnique = initial.bytesStoredUnique
    }

    private static func loadInitialIndices(
        kvDir: URL,
        objectsDir: URL,
        blobsDir: URL
    ) -> (
        kvIndex: [Data: KVValue],
        objectIndex: [Data: ObjectMeta],
        knownBlobSizes: [String: Int],
        blobLastAccess: [String: Date],
        bytesStoredUnique: Int64
    ) {
        var kvIndex: [Data: KVValue] = [:]
        var objectIndex: [Data: ObjectMeta] = [:]
        var knownBlobSizes: [String: Int] = [:]
        var blobLastAccess: [String: Date] = [:]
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
                    blobLastAccess[hex] = vals?.contentModificationDate ?? Date.distantPast
                    bytesStoredUnique += Int64(sz)
                }
            }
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
        return (kvIndex, objectIndex, knownBlobSizes, blobLastAccess, bytesStoredUnique)
    }

    // MARK: - KeyValueDB Operations

    public func getValue(key: Data) async -> KVGetValueResponse {
        if let hit = kvIndex[key] {
            kvHits += 1
            return KVGetValueResponse(outcome: .success, contents: .value(hit))
        }

        // Check disk if written externally
        let diskURL = shardedURL(base: kvDir, hex: key.hexEncoded, ext: "kv")
        if let raw = try? Data(contentsOf: diskURL), let decoded = try? KVValue.decodeProto(raw) {
            kvIndex[key] = decoded
            kvHits += 1
            return KVGetValueResponse(outcome: .success, contents: .value(decoded))
        }

        // L3 persistent archive read-through (NFS / SMB / S3FS / external volume)
        if let l3 = l3ArchiveDirectory {
            let l3URL = shardedURL(base: l3.appendingPathComponent("kv", isDirectory: true), hex: key.hexEncoded, ext: "kv")
            if let raw = try? Data(contentsOf: l3URL), let decoded = try? KVValue.decodeProto(raw) {
                persistKVLocally(key: key, value: decoded, mirrorToL3: false)
                kvHits += 1
                return KVGetValueResponse(outcome: .success, contents: .value(decoded))
            }
        }

        // Remote Hub read-through for cross-network Runners & local developers
        if cacheMode != .localOnly, let remoteClient {
            let req = KVGetValueRequest(key: key).encodeProto()
            if let respBytes = try? await remoteClient.unaryCall(path: HyperGRPCPath.kvGetValue, requestProtobuf: req),
               let remoteResp = try? KVGetValueResponse.decodeProto(respBytes),
               remoteResp.outcome == .success,
               case .value(let val) = remoteResp.contents {
                persistKVLocally(key: key, value: val)
                kvHits += 1
                remoteHits += 1
                return KVGetValueResponse(outcome: .success, contents: .value(val))
            }
        }

        kvMisses += 1
        return KVGetValueResponse(outcome: .keyNotFound, contents: nil)
    }

    public func putValue(key: Data, value: KVValue) async -> KVPutValueResponse {
        persistKVLocally(key: key, value: value)
        kvPuts += 1

        if cacheMode == .readWrite, let remoteClient {
            let req = KVPutValueRequest(key: key, value: value).encodeProto()
            if (try? await remoteClient.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: req)) != nil {
                remotePuts += 1
            }
        }
        return KVPutValueResponse(error: nil)
    }

    private func persistKVLocally(key: Data, value: KVValue, mirrorToL3: Bool = true) {
        kvIndex[key] = value
        let encoded = value.encodeProto()
        let url = shardedURL(base: kvDir, hex: key.hexEncoded, ext: "kv")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoded.write(to: url, options: .atomic)

        if mirrorToL3, let l3 = l3ArchiveDirectory {
            let l3URL = shardedURL(base: l3.appendingPathComponent("kv", isDirectory: true), hex: key.hexEncoded, ext: "kv")
            try? FileManager.default.createDirectory(at: l3URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? encoded.write(to: l3URL, options: .atomic)
        }
    }

    // MARK: - CASDBService Operations (Put / Get / Save / Load)

    public func putObject(_ object: CASObject) async -> CASPutResponse {
        do {
            let (blobHex, blobSize, inlineDataForRemote) = try ingestBlobBytes(object.blob, needRemotePayload: cacheMode == .readWrite && remoteClient != nil)

            // Compute deterministic Object CASDataID = SHA256("obj:" + blobHex + sorted/ordered refs)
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

            if objectIndex[casIDData] == nil {
                let meta = ObjectMeta(
                    blobSHA256Hex: blobHex,
                    blobSize: blobSize,
                    references: object.references.map(\.id)
                )
                persistObjectMetaLocally(casID: casID, meta: meta, mirrorToL3: true)
            }

            casPuts += 1
            evictIfOverCapacity()

            // Replicate over WAN using inline bytes (never local file paths!) when in readWrite mode
            if cacheMode == .readWrite, let remoteClient, let payload = inlineDataForRemote {
                let remoteObj = CASObject(blob: CASBytes(contents: .data(payload)), references: object.references)
                let req = CASPutRequest(data: remoteObj).encodeProto()
                if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: req)) != nil {
                    remotePuts += 1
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
            if !FileManager.default.fileExists(atPath: blobURL.path) {
                _ = promoteBlobFromL3IfAvailable(blobHex: meta.blobSHA256Hex)
            }
            if FileManager.default.fileExists(atPath: blobURL.path) {
                do {
                    blobLastAccess[meta.blobSHA256Hex] = Date()
                    let bytesMsg = try materializeBlobResponse(blobURL: blobURL, size: meta.blobSize, writeToDisk: writeToDisk && allowZeroCopyFilePath)
                    let obj = CASObject(
                        blob: bytesMsg,
                        references: meta.references.map { CASDataID(id: $0) }
                    )
                    casHits += 1
                    bytesServedFromCache += Int64(meta.blobSize)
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
               case .data(let remoteObj) = remoteResp.contents {
                // Store into L1 local NVMe cache for subsequent builds
                if let (blobHex, blobSize, _) = try? ingestBlobBytes(remoteObj.blob, needRemotePayload: false) {
                    let meta = ObjectMeta(
                        blobSHA256Hex: blobHex,
                        blobSize: blobSize,
                        references: remoteObj.references.map(\.id)
                    )
                    persistObjectMetaLocally(casID: casID, meta: meta, mirrorToL3: true)
                    let blobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")
                    if let localBytes = try? materializeBlobResponse(blobURL: blobURL, size: blobSize, writeToDisk: writeToDisk && allowZeroCopyFilePath) {
                        casHits += 1
                        remoteHits += 1
                        bytesServedFromCache += Int64(blobSize)
                        evictIfOverCapacity()
                        return CASGetResponse(
                            outcome: .success,
                            contents: .data(CASObject(blob: localBytes, references: remoteObj.references))
                        )
                    }
                }
            }
        }

        casMisses += 1
        return CASGetResponse(outcome: .objectNotFound, contents: nil)
    }

    public func saveBlob(_ blob: CASBlob) async -> CASSaveResponse {
        do {
            let (blobHex, _, inlineDataForRemote) = try ingestBlobBytes(blob.blob, needRemotePayload: cacheMode == .readWrite && remoteClient != nil)
            guard let idBytes = Data(hexString: blobHex) else {
                return CASSaveResponse(contents: .error(CASResponseError("Invalid digest hex")))
            }
            let casID = CASDataID(id: idBytes)
            casPuts += 1
            evictIfOverCapacity()

            if cacheMode == .readWrite, let remoteClient, let payload = inlineDataForRemote {
                let remoteBlob = CASBlob(blob: CASBytes(contents: .data(payload)))
                let req = CASSaveRequest(data: remoteBlob).encodeProto()
                if (try? await remoteClient.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: req)) != nil {
                    remotePuts += 1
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
        if !FileManager.default.fileExists(atPath: blobURL.path) {
            _ = promoteBlobFromL3IfAvailable(blobHex: blobHex)
        }
        if FileManager.default.fileExists(atPath: blobURL.path) {
            do {
                blobLastAccess[blobHex] = Date()
                let size = knownBlobSizes[blobHex] ?? ((try? FileManager.default.attributesOfItem(atPath: blobURL.path)[.size] as? Int) ?? 0)
                let bytesMsg = try materializeBlobResponse(blobURL: blobURL, size: size, writeToDisk: writeToDisk && allowZeroCopyFilePath)
                casHits += 1
                bytesServedFromCache += Int64(size)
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
                if let localBytes = try? materializeBlobResponse(blobURL: localURL, size: size, writeToDisk: writeToDisk && allowZeroCopyFilePath) {
                    casHits += 1
                    remoteHits += 1
                    bytesServedFromCache += Int64(size)
                    evictIfOverCapacity()
                    return CASLoadResponse(outcome: .success, contents: .data(CASBlob(blob: localBytes)))
                }
            }
        }

        casMisses += 1
        return CASLoadResponse(outcome: .objectNotFound, contents: nil)
    }

    // MARK: - APFS Zero-Copy & Content-Addressed Ingestion Helpers

    private func ingestBlobBytes(_ casBytes: CASBytes, needRemotePayload: Bool) throws -> (hex: String, size: Int, payload: Data?) {
        switch casBytes.contents {
        case .data(let raw):
            let digest = SHA256.hash(data: raw)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            if FileManager.default.fileExists(atPath: dstURL.path) {
                bytesDeduplicatedSaved += Int64(raw.count)
            } else {
                try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try raw.write(to: dstURL, options: .atomic)
                knownBlobSizes[hex] = raw.count
                bytesStoredUnique += Int64(raw.count)
            }
            blobLastAccess[hex] = Date()
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, raw.count, needRemotePayload ? raw : nil)

        case .filePath(let srcPath):
            let srcURL = URL(fileURLWithPath: srcPath)
            let raw = try Data(contentsOf: srcURL, options: .mappedIfSafe)
            let digest = SHA256.hash(data: raw)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            if FileManager.default.fileExists(atPath: dstURL.path) {
                bytesDeduplicatedSaved += Int64(raw.count)
            } else {
                try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Attempt zero-copy APFS clonefile(2) first; fall back to atomic write across different volumes.
                if Darwin.clonefile(srcPath, dstURL.path, 0) == 0 {
                    zeroCopyCloneHits += 1
                } else {
                    try raw.write(to: dstURL, options: .atomic)
                }
                knownBlobSizes[hex] = raw.count
                bytesStoredUnique += Int64(raw.count)
            }
            blobLastAccess[hex] = Date()
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, raw.count, needRemotePayload ? Data(raw) : nil)

        case .none:
            let empty = Data()
            let digest = SHA256.hash(data: empty)
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            let dstURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            if !FileManager.default.fileExists(atPath: dstURL.path) {
                try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try empty.write(to: dstURL, options: .atomic)
                knownBlobSizes[hex] = 0
            }
            blobLastAccess[hex] = Date()
            mirrorBlobToL3IfNeeded(blobHex: hex, l1BlobURL: dstURL)
            return (hex, 0, needRemotePayload ? empty : nil)
        }
    }

    private func materializeBlobResponse(blobURL: URL, size: Int, writeToDisk: Bool) throws -> CASBytes {
        // For local Unix socket callers requesting disk materialization of large artifacts (>= 32 KB),
        // create an APFS zero-copy clone in staging so Xcode reads directly from NVMe with zero socket payload copy.
        if writeToDisk && size >= 32_768 {
            let stagedURL = stagingDir.appendingPathComponent(UUID().uuidString + ".blob")
            if Darwin.clonefile(blobURL.path, stagedURL.path, 0) == 0 {
                zeroCopyCloneHits += 1
                return CASBytes(contents: .filePath(stagedURL.path))
            }
        }
        let data = try Data(contentsOf: blobURL, options: .mappedIfSafe)
        return CASBytes(contents: .data(data))
    }

    private func persistObjectMetaLocally(casID: CASDataID, meta: ObjectMeta, mirrorToL3: Bool) {
        objectIndex[casID.id] = meta
        guard let encoded = try? JSONEncoder().encode(meta) else { return }
        let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
        try? FileManager.default.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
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
            zeroCopyCloneHits += 1
        } else {
            try? FileManager.default.copyItem(at: l1BlobURL, to: l3BlobURL)
        }
    }

    private func promoteBlobFromL3IfAvailable(blobHex: String) -> Bool {
        guard let l3 = l3ArchiveDirectory else { return false }
        let l3BlobURL = shardedURL(base: l3.appendingPathComponent("blobs", isDirectory: true), hex: blobHex, ext: "blob")
        guard FileManager.default.fileExists(atPath: l3BlobURL.path) else { return false }
        let l1BlobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")
        try? FileManager.default.createDirectory(at: l1BlobURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: l1BlobURL.path) {
            if Darwin.clonefile(l3BlobURL.path, l1BlobURL.path, 0) == 0 {
                zeroCopyCloneHits += 1
            } else if (try? FileManager.default.copyItem(at: l3BlobURL, to: l1BlobURL)) == nil {
                return false
            }
            let sz = (try? FileManager.default.attributesOfItem(atPath: l1BlobURL.path)[.size] as? Int) ?? 0
            knownBlobSizes[blobHex] = sz
            blobLastAccess[blobHex] = Date()
            bytesStoredUnique += Int64(sz)
        }
        return true
    }

    private func loadObjectMeta(casID: CASDataID) -> ObjectMeta? {
        if let hit = objectIndex[casID.id] {
            return hit
        }
        let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
        if let raw = try? Data(contentsOf: metaURL),
           let decoded = try? JSONDecoder().decode(ObjectMeta.self, from: raw) {
            objectIndex[casID.id] = decoded
            return decoded
        }
        if let l3 = l3ArchiveDirectory {
            let l3MetaURL = shardedURL(base: l3.appendingPathComponent("objects", isDirectory: true), hex: casID.hexString, ext: "json")
            if let raw = try? Data(contentsOf: l3MetaURL),
               let decoded = try? JSONDecoder().decode(ObjectMeta.self, from: raw) {
                persistObjectMetaLocally(casID: casID, meta: decoded, mirrorToL3: false)
                return decoded
            }
        }
        return nil
    }

    // MARK: - Automatic & On-Demand LRU Garbage Collection

    private func evictIfOverCapacity() {
        guard let maxBytes = maxStorageBytes, maxBytes > 0, bytesStoredUnique > maxBytes else {
            return
        }
        // Evict down to 90% low-watermark to avoid per-object eviction thrashing
        let lowWatermark = Int64(Double(maxBytes) * 0.90)
        _ = runGarbageCollection(targetMaxBytes: lowWatermark)
    }

    @discardableResult
    public func runGarbageCollection(targetMaxBytes: Int64) -> GCResponse {
        let clampedTarget = max(0, targetMaxBytes)
        guard bytesStoredUnique > clampedTarget else {
            return GCResponse(evictedBlobs: 0, bytesFreed: 0, remainingBytes: bytesStoredUnique)
        }

        let sortedBlobs = knownBlobSizes.keys.sorted { a, b in
            let ta = blobLastAccess[a] ?? .distantPast
            let tb = blobLastAccess[b] ?? .distantPast
            return ta < tb
        }

        let fm = FileManager.default
        var evictedCount = 0
        var freedBytes: Int64 = 0
        var evictedHexSet: Set<String> = []

        for hex in sortedBlobs {
            if bytesStoredUnique <= clampedTarget {
                break
            }
            let sz = Int64(knownBlobSizes[hex] ?? 0)
            let blobURL = shardedURL(base: blobsDir, hex: hex, ext: "blob")
            try? fm.removeItem(at: blobURL)
            knownBlobSizes.removeValue(forKey: hex)
            blobLastAccess.removeValue(forKey: hex)
            bytesStoredUnique = max(0, bytesStoredUnique - sz)
            evictedCount += 1
            freedBytes += sz
            evictedHexSet.insert(hex)
        }

        if !evictedHexSet.isEmpty {
            let deadObjectIDs = objectIndex.compactMap { key, meta -> Data? in
                evictedHexSet.contains(meta.blobSHA256Hex) ? key : nil
            }
            for objID in deadObjectIDs {
                objectIndex.removeValue(forKey: objID)
                let metaURL = shardedURL(base: objectsDir, hex: objID.hexEncoded, ext: "json")
                try? fm.removeItem(at: metaURL)
            }
        }

        evictedBlobsTotal += evictedCount
        evictedBytesTotal += freedBytes

        return GCResponse(
            evictedBlobs: evictedCount,
            bytesFreed: freedBytes,
            remainingBytes: bytesStoredUnique
        )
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
        authEnabled: Bool = false
    ) -> DaemonTelemetrySnapshot {
        DaemonTelemetrySnapshot(
            kvHits: kvHits,
            kvMisses: kvMisses,
            kvPuts: kvPuts,
            casHits: casHits,
            casMisses: casMisses,
            casPuts: casPuts,
            remoteHits: remoteHits,
            remotePuts: remotePuts,
            singleflightCoalescedWaits: singleflightCoalescedWaits,
            bytesServedFromCache: bytesServedFromCache,
            bytesStoredUnique: bytesStoredUnique,
            bytesDeduplicatedSaved: bytesDeduplicatedSaved,
            zeroCopyCloneHits: zeroCopyCloneHits,
            activeConcurrentBuilds: activeConcurrentBuilds,
            totalPhysicalCores: totalPhysicalCores,
            availableMemoryMB: availableMemoryMB,
            thermalState: thermalState,
            cacheMode: cacheMode,
            remoteHubEndpoint: remoteClient?.endpoint.description,
            clusterMemberCount: clusterMemberCount,
            maxStorageBytes: maxStorageBytes,
            evictedBlobsTotal: evictedBlobsTotal,
            evictedBytesTotal: evictedBytesTotal,
            authEnabled: authEnabled,
            l3ArchivePath: l3ArchiveDirectory?.path
        )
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
