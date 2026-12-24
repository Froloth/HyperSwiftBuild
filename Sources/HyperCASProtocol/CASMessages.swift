// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation

/// Mandatory authorship provenance embedded into all compiled binaries and HTTP/2 gRPC transport headers
/// pursuant to Apache License 2.0 Sections 4(c) and 4(d) (see repository NOTICE file).
public enum HyperBuildAttribution {
    public static let author = "bbdyno (https://github.com/bbdyno)"
    public static let projectURL = "https://github.com/Froloth/HyperSwiftBuild"
    public static let copyrightNotice = "HyperSwiftBuild - Copyright 2026 bbdyno (Froloth) - Apache-2.0"
    public static let userAgent = "hyperbuild/0.5.2 (Created-by-bbdyno; +https://github.com/Froloth/HyperSwiftBuild)"
}

/// Exact gRPC service paths used by Xcode's `libToolchainCASPlugin.dylib` plus HyperSwiftBuild control endpoints.
public enum HyperGRPCPath {
    public static let casGet = "/compilation_cache_service.cas.v1.CASDBService/Get"
    public static let casPut = "/compilation_cache_service.cas.v1.CASDBService/Put"
    public static let casLoad = "/compilation_cache_service.cas.v1.CASDBService/Load"
    public static let casSave = "/compilation_cache_service.cas.v1.CASDBService/Save"
    public static let kvGetValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/GetValue"
    public static let kvPutValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/PutValue"

    // HyperSwiftBuild internal control plane endpoints (JSON-over-gRPC framing for zero-overhead CLI diagnostics & slot leasing)
    public static let controlStats = "/hyperbuild.control.v1.ControlService/GetStats"
    public static let controlAcquireSlot = "/hyperbuild.control.v1.ControlService/AcquireSlot"
    public static let controlReleaseSlot = "/hyperbuild.control.v1.ControlService/ReleaseSlot"
    public static let controlRunGC = "/hyperbuild.control.v1.ControlService/RunGC"
    public static let controlFlush = "/hyperbuild.control.v1.ControlService/Flush"
    public static let controlDistributedCompile = "/hyperbuild.control.v1.ControlService/ExecuteDistributedCompile"
}

// MARK: - compilation_cache_service.cas.v1

public struct CASDataID: Sendable, Hashable, Codable {
    public var id: Data

    public init(id: Data = Data()) {
        self.id = id
    }

    public var hexString: String {
        id.map { String(format: "%02x", $0) }.joined()
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter(capacity: id.count + 8)
        w.writeBytesField(fieldNumber: 1, value: id, omitEmpty: true)
        return w.data
    }

    public static func decodeProto(_ data: Data) throws -> CASDataID {
        var r = ProtoReader(data: data)
        var id = Data()
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                id = try r.readLengthDelimited()
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return CASDataID(id: id)
    }
}

public enum CASBytesContents: Sendable, Equatable {
    case data(Data)
    case filePath(String)
}

public struct CASBytes: Sendable, Equatable {
    public var contents: CASBytesContents?

    public init(contents: CASBytesContents? = nil) {
        self.contents = contents
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        switch contents {
        case .data(let d):
            // In proto3 oneof, even an empty Data payload must emit tag 1 so the receiver knows `data` is set.
            w.writeBytesField(fieldNumber: 1, value: d, omitEmpty: false)
        case .filePath(let p):
            w.writeStringField(fieldNumber: 2, value: p, omitEmpty: false)
        case .none:
            break
        }
        return w.data
    }

    public static func decodeProto(_ data: Data) throws -> CASBytes {
        var r = ProtoReader(data: data)
        var contents: CASBytesContents?
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 2):
                contents = .data(try r.readLengthDelimited())
            case (2, 2):
                contents = .filePath(try r.readString())
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASBytes(contents: contents)
    }
}

public struct CASBlob: Sendable, Equatable {
    public var blob: CASBytes

    public init(blob: CASBytes = CASBytes()) {
        self.blob = blob
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(fieldNumber: 1, encoded: blob.encodeProto())
        return w.data
    }

    public static func decodeProto(_ data: Data) throws -> CASBlob {
        var r = ProtoReader(data: data)
        var blob = CASBytes()
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                blob = try CASBytes.decodeProto(try r.readLengthDelimited())
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return CASBlob(blob: blob)
    }
}

public struct CASObject: Sendable, Equatable {
    public var blob: CASBytes
    public var references: [CASDataID]

    public init(blob: CASBytes = CASBytes(), references: [CASDataID] = []) {
        self.blob = blob
        self.references = references
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(fieldNumber: 1, encoded: blob.encodeProto())
        for ref in references {
            w.writeMessageField(fieldNumber: 2, encoded: ref.encodeProto())
        }
        return w.data
    }

    public static func decodeProto(_ data: Data) throws -> CASObject {
        var r = ProtoReader(data: data)
        var blob = CASBytes()
        var refs: [CASDataID] = []
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 2):
                blob = try CASBytes.decodeProto(try r.readLengthDelimited())
            case (2, 2):
                refs.append(try CASDataID.decodeProto(try r.readLengthDelimited()))
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASObject(blob: blob, references: refs)
    }
}

public struct CASResponseError: Sendable, Equatable {
    public var descriptionText: String

    public init(_ descriptionText: String) {
        self.descriptionText = descriptionText
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeStringField(fieldNumber: 1, value: descriptionText, omitEmpty: true)
        return w.data
    }

    public static func decodeProto(_ data: Data) throws -> CASResponseError {
        var r = ProtoReader(data: data)
        var desc = ""
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                desc = try r.readString()
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return CASResponseError(desc)
    }
}

/// Verified against Xcode 27.3 `libToolchainCASPlugin.dylib` runtime `_NameMap`:
/// `0 = ERROR`, `1 = OBJECT_NOT_FOUND`, `2 = SUCCESS`.
public enum CASLookupOutcome: UInt64, Sendable, Equatable {
    case error = 0
    case objectNotFound = 1
    case success = 2
}

public struct CASPutRequest: Sendable, Equatable {
    public var data: CASObject

    public init(data: CASObject) {
        self.data = data
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(fieldNumber: 1, encoded: data.encodeProto())
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASPutRequest {
        var r = ProtoReader(data: raw)
        var obj = CASObject()
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                obj = try CASObject.decodeProto(try r.readLengthDelimited())
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return CASPutRequest(data: obj)
    }
}

public struct CASPutResponse: Sendable, Equatable {
    public enum Contents: Sendable, Equatable {
        case error(CASResponseError) // tag 1
        case casID(CASDataID)        // tag 2
    }

    public var contents: Contents

    public init(contents: Contents) {
        self.contents = contents
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        switch contents {
        case .error(let err):
            w.writeMessageField(fieldNumber: 1, encoded: err.encodeProto())
        case .casID(let id):
            w.writeMessageField(fieldNumber: 2, encoded: id.encodeProto())
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASPutResponse {
        var r = ProtoReader(data: raw)
        var contents: Contents = .error(CASResponseError("empty response"))
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 2):
                contents = .error(try CASResponseError.decodeProto(try r.readLengthDelimited()))
            case (2, 2):
                contents = .casID(try CASDataID.decodeProto(try r.readLengthDelimited()))
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASPutResponse(contents: contents)
    }
}

public struct CASGetRequest: Sendable, Equatable {
    public var casID: CASDataID
    public var writeToDisk: Bool

    public init(casID: CASDataID, writeToDisk: Bool = false) {
        self.casID = casID
        self.writeToDisk = writeToDisk
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(fieldNumber: 1, encoded: casID.encodeProto())
        w.writeBoolField(fieldNumber: 2, value: writeToDisk, omitFalse: true)
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASGetRequest {
        var r = ProtoReader(data: raw)
        var id = CASDataID()
        var writeToDisk = false
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 2):
                id = try CASDataID.decodeProto(try r.readLengthDelimited())
            case (2, 0):
                writeToDisk = (try r.readVarint()) != 0
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASGetRequest(casID: id, writeToDisk: writeToDisk)
    }
}

public struct CASGetResponse: Sendable, Equatable {
    public enum Contents: Sendable, Equatable {
        case error(CASResponseError) // tag 2
        case data(CASObject)         // tag 3
    }

    public var outcome: CASLookupOutcome
    public var contents: Contents?

    public init(outcome: CASLookupOutcome, contents: Contents? = nil) {
        self.outcome = outcome
        self.contents = contents
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeVarintField(fieldNumber: 1, value: outcome.rawValue, omitZero: true)
        switch contents {
        case .error(let err):
            w.writeMessageField(fieldNumber: 2, encoded: err.encodeProto())
        case .data(let obj):
            w.writeMessageField(fieldNumber: 3, encoded: obj.encodeProto())
        case .none:
            break
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASGetResponse {
        var r = ProtoReader(data: raw)
        var outcome: CASLookupOutcome = .error
        var contents: Contents?
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 0):
                outcome = CASLookupOutcome(rawValue: try r.readVarint()) ?? .error
            case (2, 2):
                contents = .error(try CASResponseError.decodeProto(try r.readLengthDelimited()))
            case (3, 2):
                contents = .data(try CASObject.decodeProto(try r.readLengthDelimited()))
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASGetResponse(outcome: outcome, contents: contents)
    }
}

public struct CASSaveRequest: Sendable, Equatable {
    public var data: CASBlob

    public init(data: CASBlob) {
        self.data = data
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeMessageField(fieldNumber: 1, encoded: data.encodeProto())
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASSaveRequest {
        var r = ProtoReader(data: raw)
        var blob = CASBlob()
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                blob = try CASBlob.decodeProto(try r.readLengthDelimited())
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return CASSaveRequest(data: blob)
    }
}

public typealias CASSaveResponse = CASPutResponse
public typealias CASLoadRequest = CASGetRequest

public struct CASLoadResponse: Sendable, Equatable {
    public enum Contents: Sendable, Equatable {
        case error(CASResponseError) // tag 2
        case data(CASBlob)           // tag 3
    }

    public var outcome: CASLookupOutcome
    public var contents: Contents?

    public init(outcome: CASLookupOutcome, contents: Contents? = nil) {
        self.outcome = outcome
        self.contents = contents
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeVarintField(fieldNumber: 1, value: outcome.rawValue, omitZero: true)
        switch contents {
        case .error(let err):
            w.writeMessageField(fieldNumber: 2, encoded: err.encodeProto())
        case .data(let blob):
            w.writeMessageField(fieldNumber: 3, encoded: blob.encodeProto())
        case .none:
            break
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> CASLoadResponse {
        var r = ProtoReader(data: raw)
        var outcome: CASLookupOutcome = .error
        var contents: Contents?
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 0):
                outcome = CASLookupOutcome(rawValue: try r.readVarint()) ?? .error
            case (2, 2):
                contents = .error(try CASResponseError.decodeProto(try r.readLengthDelimited()))
            case (3, 2):
                contents = .data(try CASBlob.decodeProto(try r.readLengthDelimited()))
            default:
                try r.skipField(wireType: wt)
            }
        }
        return CASLoadResponse(outcome: outcome, contents: contents)
    }
}

// MARK: - compilation_cache_service.keyvalue.v1

/// Verified against Xcode 27.3 `libToolchainCASPlugin.dylib` runtime `_NameMap`:
/// `0 = ERROR`, `1 = KEY_NOT_FOUND`, `2 = SUCCESS`.
public enum KVLookupOutcome: UInt64, Sendable, Equatable {
    case error = 0
    case keyNotFound = 1
    case success = 2
}

public struct KVValue: Sendable, Equatable, Codable {
    public var entries: [String: Data]

    public init(entries: [String: Data] = [:]) {
        self.entries = entries
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        for key in entries.keys.sorted() {
            let val = entries[key] ?? Data()
            var entryWriter = ProtoWriter(capacity: key.utf8.count + val.count + 8)
            entryWriter.writeStringField(fieldNumber: 1, value: key, omitEmpty: true)
            entryWriter.writeBytesField(fieldNumber: 2, value: val, omitEmpty: true)
            w.writeMessageField(fieldNumber: 1, encoded: entryWriter.data)
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> KVValue {
        var r = ProtoReader(data: raw)
        var entries: [String: Data] = [:]
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                var er = ProtoReader(data: try r.readLengthDelimited())
                var k = ""
                var v = Data()
                while let (ef, ewt) = try er.nextTag() {
                    switch (ef, ewt) {
                    case (1, 2): k = try er.readString()
                    case (2, 2): v = try er.readLengthDelimited()
                    default: try er.skipField(wireType: ewt)
                    }
                }
                entries[k] = v
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return KVValue(entries: entries)
    }
}

public struct KVGetValueRequest: Sendable, Equatable {
    public var key: Data

    public init(key: Data) {
        self.key = key
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter(capacity: key.count + 8)
        w.writeBytesField(fieldNumber: 1, value: key, omitEmpty: true)
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> KVGetValueRequest {
        var r = ProtoReader(data: raw)
        var key = Data()
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                key = try r.readLengthDelimited()
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return KVGetValueRequest(key: key)
    }
}

public struct KVGetValueResponse: Sendable, Equatable {
    public enum Contents: Sendable, Equatable {
        case error(CASResponseError) // tag 2
        case value(KVValue)          // tag 3
    }

    public var outcome: KVLookupOutcome
    public var contents: Contents?

    public init(outcome: KVLookupOutcome, contents: Contents? = nil) {
        self.outcome = outcome
        self.contents = contents
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeVarintField(fieldNumber: 1, value: outcome.rawValue, omitZero: true)
        switch contents {
        case .error(let err):
            w.writeMessageField(fieldNumber: 2, encoded: err.encodeProto())
        case .value(let val):
            w.writeMessageField(fieldNumber: 3, encoded: val.encodeProto())
        case .none:
            break
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> KVGetValueResponse {
        var r = ProtoReader(data: raw)
        var outcome: KVLookupOutcome = .error
        var contents: Contents?
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 0):
                outcome = KVLookupOutcome(rawValue: try r.readVarint()) ?? .error
            case (2, 2):
                contents = .error(try CASResponseError.decodeProto(try r.readLengthDelimited()))
            case (3, 2):
                contents = .value(try KVValue.decodeProto(try r.readLengthDelimited()))
            default:
                try r.skipField(wireType: wt)
            }
        }
        return KVGetValueResponse(outcome: outcome, contents: contents)
    }
}

public struct KVPutValueRequest: Sendable, Equatable {
    public var key: Data
    public var value: KVValue

    public init(key: Data, value: KVValue) {
        self.key = key
        self.value = value
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        w.writeBytesField(fieldNumber: 1, value: key, omitEmpty: true)
        w.writeMessageField(fieldNumber: 2, encoded: value.encodeProto())
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> KVPutValueRequest {
        var r = ProtoReader(data: raw)
        var key = Data()
        var value = KVValue()
        while let (field, wt) = try r.nextTag() {
            switch (field, wt) {
            case (1, 2): key = try r.readLengthDelimited()
            case (2, 2): value = try KVValue.decodeProto(try r.readLengthDelimited())
            default: try r.skipField(wireType: wt)
            }
        }
        return KVPutValueRequest(key: key, value: value)
    }
}

public struct KVPutValueResponse: Sendable, Equatable {
    public var error: CASResponseError?

    public init(error: CASResponseError? = nil) {
        self.error = error
    }

    public func encodeProto() -> Data {
        var w = ProtoWriter()
        if let error {
            w.writeMessageField(fieldNumber: 1, encoded: error.encodeProto())
        }
        return w.data
    }

    public static func decodeProto(_ raw: Data) throws -> KVPutValueResponse {
        var r = ProtoReader(data: raw)
        var err: CASResponseError?
        while let (field, wt) = try r.nextTag() {
            if field == 1 && wt == 2 {
                err = try CASResponseError.decodeProto(try r.readLengthDelimited())
            } else {
                try r.skipField(wireType: wt)
            }
        }
        return KVPutValueResponse(error: err)
    }
}

// MARK: - HyperSwiftBuild Control & Telemetry Payloads

public enum CacheSyncMode: String, Sendable, Codable {
    case localOnly = "local-only"
    case readOnly = "read-only"
    case readWrite = "read-write"
}

public struct DaemonTelemetrySnapshot: Sendable, Codable, Equatable {
    public var kvHits: Int
    public var kvMisses: Int
    public var kvPuts: Int
    public var casHits: Int
    public var casMisses: Int
    public var casPuts: Int
    public var remoteHits: Int
    public var remotePuts: Int
    public var singleflightCoalescedWaits: Int
    public var bytesServedFromCache: Int64
    public var bytesStoredUnique: Int64
    public var bytesDeduplicatedSaved: Int64
    public var zeroCopyCloneHits: Int
    public var activeConcurrentBuilds: Int
    public var totalPhysicalCores: Int
    public var availableMemoryMB: Int
    public var thermalState: String
    public var cacheMode: CacheSyncMode
    public var remoteHubEndpoint: String?
    public var clusterMemberCount: Int
    public var maxStorageBytes: Int64?
    public var evictedBlobsTotal: Int
    public var evictedBytesTotal: Int64
    public var authEnabled: Bool
    public var l3ArchivePath: String?
    public var writeBehindPendingOps: Int
    public var writeBehindFlushedOps: Int
    public var distributedCompileJobs: Int

    public init(
        kvHits: Int = 0,
        kvMisses: Int = 0,
        kvPuts: Int = 0,
        casHits: Int = 0,
        casMisses: Int = 0,
        casPuts: Int = 0,
        remoteHits: Int = 0,
        remotePuts: Int = 0,
        singleflightCoalescedWaits: Int = 0,
        bytesServedFromCache: Int64 = 0,
        bytesStoredUnique: Int64 = 0,
        bytesDeduplicatedSaved: Int64 = 0,
        zeroCopyCloneHits: Int = 0,
        activeConcurrentBuilds: Int = 0,
        totalPhysicalCores: Int = 0,
        availableMemoryMB: Int = 0,
        thermalState: String = "nominal",
        cacheMode: CacheSyncMode = .localOnly,
        remoteHubEndpoint: String? = nil,
        clusterMemberCount: Int = 1,
        maxStorageBytes: Int64? = nil,
        evictedBlobsTotal: Int = 0,
        evictedBytesTotal: Int64 = 0,
        authEnabled: Bool = false,
        l3ArchivePath: String? = nil,
        writeBehindPendingOps: Int = 0,
        writeBehindFlushedOps: Int = 0,
        distributedCompileJobs: Int = 0
    ) {
        self.kvHits = kvHits
        self.kvMisses = kvMisses
        self.kvPuts = kvPuts
        self.casHits = casHits
        self.casMisses = casMisses
        self.casPuts = casPuts
        self.remoteHits = remoteHits
        self.remotePuts = remotePuts
        self.singleflightCoalescedWaits = singleflightCoalescedWaits
        self.bytesServedFromCache = bytesServedFromCache
        self.bytesStoredUnique = bytesStoredUnique
        self.bytesDeduplicatedSaved = bytesDeduplicatedSaved
        self.zeroCopyCloneHits = zeroCopyCloneHits
        self.activeConcurrentBuilds = activeConcurrentBuilds
        self.totalPhysicalCores = totalPhysicalCores
        self.availableMemoryMB = availableMemoryMB
        self.thermalState = thermalState
        self.cacheMode = cacheMode
        self.remoteHubEndpoint = remoteHubEndpoint
        self.clusterMemberCount = clusterMemberCount
        self.maxStorageBytes = maxStorageBytes
        self.evictedBlobsTotal = evictedBlobsTotal
        self.evictedBytesTotal = evictedBytesTotal
        self.authEnabled = authEnabled
        self.l3ArchivePath = l3ArchivePath
        self.writeBehindPendingOps = writeBehindPendingOps
        self.writeBehindFlushedOps = writeBehindFlushedOps
        self.distributedCompileJobs = distributedCompileJobs
    }
}

public struct FlushWriteBehindResponse: Sendable, Codable, Equatable {
    public var drainedOperations: Int
    public var durationMilliseconds: Int

    public init(drainedOperations: Int, durationMilliseconds: Int) {
        self.drainedOperations = drainedOperations
        self.durationMilliseconds = durationMilliseconds
    }
}

public struct GCRequest: Sendable, Codable {
    public var targetMaxBytes: Int64

    public init(targetMaxBytes: Int64) {
        self.targetMaxBytes = targetMaxBytes
    }
}

public struct GCResponse: Sendable, Codable, Equatable {
    public var evictedBlobs: Int
    public var bytesFreed: Int64
    public var remainingBytes: Int64

    public init(evictedBlobs: Int, bytesFreed: Int64, remainingBytes: Int64) {
        self.evictedBlobs = evictedBlobs
        self.bytesFreed = bytesFreed
        self.remainingBytes = remainingBytes
    }
}

public struct SlotLeaseRequest: Sendable, Codable {
    public var projectLabel: String
    public var requestedMaxJobs: Int?

    public init(projectLabel: String, requestedMaxJobs: Int? = nil) {
        self.projectLabel = projectLabel
        self.requestedMaxJobs = requestedMaxJobs
    }
}

public struct SlotLeaseResponse: Sendable, Codable {
    public var leaseID: UUID
    public var assignedJobs: Int
    public var activeConcurrentBuilds: Int
    public var sharedStatCacheDir: String

    public init(leaseID: UUID, assignedJobs: Int, activeConcurrentBuilds: Int, sharedStatCacheDir: String) {
        self.leaseID = leaseID
        self.assignedJobs = assignedJobs
        self.activeConcurrentBuilds = activeConcurrentBuilds
        self.sharedStatCacheDir = sharedStatCacheDir
    }
}

public struct SlotReleaseRequest: Sendable, Codable {
    public var leaseID: UUID

    public init(leaseID: UUID) {
        self.leaseID = leaseID
    }
}
