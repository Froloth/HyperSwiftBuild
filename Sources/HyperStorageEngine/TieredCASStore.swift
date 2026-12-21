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

    public init(endpoint: Endpoint, group: EventLoopGroup? = nil) {
        self.endpoint = endpoint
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

        let headers = HPACKHeaders([
            (":method", "POST"),
            (":scheme", "http"),
            (":path", path),
            (":authority", authority),
            ("content-type", "application/grpc"),
            ("te", "trailers")
        ])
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

    public let rootDirectory: URL
    private let blobsDir: URL
    private let objectsDir: URL
    private let kvDir: URL
    private let stagingDir: URL

    public let cacheMode: CacheSyncMode
    private let remoteClient: HyperGRPCClient?

    // Hot in-memory indices
    private var kvIndex: [Data: KVValue] = [:]
    private var objectIndex: [Data: ObjectMeta] = [:]
    private var knownBlobSizes: [String: Int] = [:]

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

    public init(
        rootDirectory: URL,
        cacheMode: CacheSyncMode = .localOnly,
        remoteClient: HyperGRPCClient? = nil
    ) throws {
        self.rootDirectory = rootDirectory
        self.blobsDir = rootDirectory.appendingPathComponent("blobs", isDirectory: true)
        self.objectsDir = rootDirectory.appendingPathComponent("objects", isDirectory: true)
        self.kvDir = rootDirectory.appendingPathComponent("kv", isDirectory: true)
        self.stagingDir = rootDirectory.appendingPathComponent("staging", isDirectory: true)
        self.cacheMode = cacheMode
        self.remoteClient = remoteClient

        let fm = FileManager.default
        for dir in [blobsDir, objectsDir, kvDir, stagingDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Clean ephemeral staging files from previous daemon sessions
        if let oldStaged = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
            for url in oldStaged {
                try? fm.removeItem(at: url)
            }
        }

        // Warm in-memory KV & Object index from existing L1 store on startup
        let initial = Self.loadInitialIndices(kvDir: kvDir, objectsDir: objectsDir)
        self.kvIndex = initial.kvIndex
        self.objectIndex = initial.objectIndex
        self.knownBlobSizes = initial.knownBlobSizes
        self.bytesStoredUnique = initial.bytesStoredUnique
    }

    private static func loadInitialIndices(
        kvDir: URL,
        objectsDir: URL
    ) -> (
        kvIndex: [Data: KVValue],
        objectIndex: [Data: ObjectMeta],
        knownBlobSizes: [String: Int],
        bytesStoredUnique: Int64
    ) {
        var kvIndex: [Data: KVValue] = [:]
        var objectIndex: [Data: ObjectMeta] = [:]
        var knownBlobSizes: [String: Int] = [:]
        var bytesStoredUnique: Int64 = 0

        let fm = FileManager.default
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
                        if knownBlobSizes[meta.blobSHA256Hex] == nil {
                            knownBlobSizes[meta.blobSHA256Hex] = meta.blobSize
                            bytesStoredUnique += Int64(meta.blobSize)
                        }
                    }
                }
            }
        }
        return (kvIndex, objectIndex, knownBlobSizes, bytesStoredUnique)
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

    private func persistKVLocally(key: Data, value: KVValue) {
        kvIndex[key] = value
        let url = shardedURL(base: kvDir, hex: key.hexEncoded, ext: "kv")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? value.encodeProto().write(to: url, options: .atomic)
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
                objectIndex[casIDData] = meta
                let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
                try FileManager.default.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoded = try JSONEncoder().encode(meta)
                try encoded.write(to: metaURL, options: .atomic)
            }

            casPuts += 1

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
            if FileManager.default.fileExists(atPath: blobURL.path) {
                do {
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

        // Pull from cross-network Remote Hub on L1 miss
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
                    objectIndex[casID.id] = meta
                    let metaURL = shardedURL(base: objectsDir, hex: casID.hexString, ext: "json")
                    try? FileManager.default.createDirectory(at: metaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let encoded = try? JSONEncoder().encode(meta) {
                        try? encoded.write(to: metaURL, options: .atomic)
                    }
                    let blobURL = shardedURL(base: blobsDir, hex: blobHex, ext: "blob")
                    if let localBytes = try? materializeBlobResponse(blobURL: blobURL, size: blobSize, writeToDisk: writeToDisk && allowZeroCopyFilePath) {
                        casHits += 1
                        remoteHits += 1
                        bytesServedFromCache += Int64(blobSize)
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
        if FileManager.default.fileExists(atPath: blobURL.path) {
            do {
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
        return nil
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
        clusterMemberCount: Int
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
            clusterMemberCount: clusterMemberCount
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
