// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import DistributedCluster
import Foundation
import Testing
@testable import HyperCASDaemon
@testable import HyperCASProtocol
@testable import HyperDistributedMesh
@testable import HyperHostGovernor
@testable import HyperStorageEngine

@Suite("HyperSwiftBuild Architecture & Wire Protocol Verification")
struct HyperSwiftBuildTests {
    @Test("Protobuf wire messages round-trip accurately with Xcode CAS & KV schema")
    func protobufRoundTrip() throws {
        let ref1 = CASDataID(id: Data([0xde, 0xad, 0xbe, 0xef]))
        let ref2 = CASDataID(id: Data([0xca, 0xfe, 0xba, 0xbe]))
        let obj = CASObject(
            blob: CASBytes(contents: .data(Data("swiftmodule-payload".utf8))),
            references: [ref1, ref2]
        )

        let putReq = CASPutRequest(data: obj)
        let decodedPutReq = try CASPutRequest.decodeProto(putReq.encodeProto())
        #expect(decodedPutReq == putReq)

        let getResp = CASGetResponse(outcome: .success, contents: .data(obj))
        let decodedGetResp = try CASGetResponse.decodeProto(getResp.encodeProto())
        #expect(decodedGetResp.outcome == .success)
        #expect(decodedGetResp == getResp)

        let missResp = CASGetResponse(outcome: .objectNotFound, contents: nil)
        let decodedMiss = try CASGetResponse.decodeProto(missResp.encodeProto())
        #expect(decodedMiss.outcome == .objectNotFound)

        let kvVal = KVValue(entries: [
            "output.o": Data([0x01, 0x02, 0x03]),
            "diagnostics": Data([0x04, 0x05])
        ])
        let kvResp = KVGetValueResponse(outcome: .success, contents: .value(kvVal))
        let decodedKV = try KVGetValueResponse.decodeProto(kvResp.encodeProto())
        #expect(decodedKV.outcome == .success)
        #expect(decodedKV == kvResp)
    }

    @Test("swift-distributed-actors ActionCoordinator coalesces concurrent duplicate compilations into 1 build")
    func singleflightDistributedActorCoalescing() async throws {
        let mesh = await HyperClusterMesh()
        defer {
            Task { await mesh.shutdown() }
        }

        let actionKey = Data("CompileSwift:CoreModule:arm64".utf8)
        let expectedOutput = KVValue(entries: ["cas_id": Data([0xaa, 0xbb, 0xcc])])

        // First Runner acquires the compile lease
        let first = try await mesh.localCoordinator.acquireOrAwait(actionKey: actionKey, requesterID: "runner-1")
        guard case .executeCompile(let leaseID) = first else {
            Issue.record("Expected first runner to receive compile ticket")
            return
        }

        // Launch 8 concurrent peer Runners requesting the exact same compilation unit while runner-1 is compiling
        let waiterTasks = (2 ... 9).map { idx in
            Task {
                try await mesh.localCoordinator.acquireOrAwait(actionKey: actionKey, requesterID: "runner-\(idx)")
            }
        }

        // Give waiter tasks a moment to register in the distributed actor's in-flight queue
        try await Task.sleep(for: .milliseconds(60))

        // Runner 1 finishes compilation and publishes CAS result once
        try await mesh.localCoordinator.publishCompletion(
            actionKey: actionKey,
            leaseID: leaseID,
            value: expectedOutput
        )

        for t in waiterTasks {
            let res = try await t.value
            #expect(res == .cachedValue(expectedOutput))
        }

        let coalescedCount = await mesh.coalescedWaitCount()
        #expect(coalescedCount == 8)
    }

    @Test("Cross-Network Remote Hub + Local Sidecar tiered gRPC sync and APFS zero-copy staging")
    func tieredLocalAndRemoteHubSync() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempBase = URL(fileURLWithPath: "/tmp/hb-\(shortID)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: tempBase)
        }

        // 1. Start Central Remote Hub (TCP HTTP/2 gRPC)
        let hubConfig = HyperCASServerConfig(
            unixSocketPath: tempBase.appendingPathComponent("hub.sock").path,
            tcpBindHost: "127.0.0.1",
            tcpBindPort: 0,
            storageDirectory: tempBase.appendingPathComponent("hub-store", isDirectory: true),
            cacheMode: .localOnly
        )
        let hubServer = try await HyperCASServer(config: hubConfig)
        try await hubServer.start()
        guard let hubPort = hubServer.boundTCPPort else {
            Issue.record("Hub failed to bind TCP port")
            await hubServer.shutdown()
            return
        }

        // 2. Start Runner A (separate network simulated via TCP to Hub, read-write)
        let runnerASock = tempBase.appendingPathComponent("runnerA.sock").path
        let runnerA = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: runnerASock,
            storageDirectory: tempBase.appendingPathComponent("runnerA-store", isDirectory: true),
            cacheMode: .readWrite,
            remoteHubHost: "127.0.0.1",
            remoteHubPort: hubPort
        ))
        try await runnerA.start()

        // 3. Start Local Developer Mac B (connected to Hub in read-only mode so it pulls CI cache safely)
        let devBSock = tempBase.appendingPathComponent("devB.sock").path
        let devB = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: devBSock,
            storageDirectory: tempBase.appendingPathComponent("devB-store", isDirectory: true),
            cacheMode: .readOnly,
            remoteHubHost: "127.0.0.1",
            remoteHubPort: hubPort
        ))
        try await devB.start()

        let clientA = HyperGRPCClient(endpoint: .unixSocket(runnerASock))
        let clientB = HyperGRPCClient(endpoint: .unixSocket(devBSock))

        // Runner A stores a 64KB compiled object + Action KV entry
        let largePayload = Data(repeating: 0x5a, count: 65_536)
        let putObjReq = CASPutRequest(data: CASObject(
            blob: CASBytes(contents: .data(largePayload)),
            references: []
        ))
        let putObjRaw = try await clientA.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: putObjReq.encodeProto())
        let putObjResp = try CASPutResponse.decodeProto(putObjRaw)
        guard case .casID(let storedID) = putObjResp.contents else {
            Issue.record("Runner A failed to store CASObject")
            await devB.shutdown(); await runnerA.shutdown(); await hubServer.shutdown()
            return
        }

        let actionKey = Data("SwiftCompileActionHash001".utf8)
        let kvPutReq = KVPutValueRequest(key: actionKey, value: KVValue(entries: ["root": storedID.id]))
        _ = try await clientA.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: kvPutReq.encodeProto())

        // Developer Mac B (with completely empty local L1 cache!) queries actionKey and pulls object via Hub over TCP!
        let kvGetRaw = try await clientB.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        )
        let kvGetResp = try KVGetValueResponse.decodeProto(kvGetRaw)
        #expect(kvGetResp.outcome == .success)

        let casGetRaw = try await clientB.unaryCall(
            path: HyperGRPCPath.casGet,
            requestProtobuf: CASGetRequest(casID: storedID, writeToDisk: true).encodeProto()
        )
        let casGetResp = try CASGetResponse.decodeProto(casGetRaw)
        #expect(casGetResp.outcome == .success)
        if case .data(let fetchedObj) = casGetResp.contents {
            switch fetchedObj.blob.contents {
            case .filePath(let path):
                let diskBytes = try Data(contentsOf: URL(fileURLWithPath: path))
                #expect(diskBytes == largePayload)
            case .data(let inlineBytes):
                #expect(inlineBytes == largePayload)
            case .none:
                Issue.record("Empty CASBytes returned")
            }
        } else {
            Issue.record("Expected CASObject payload on Dev B")
        }

        await clientA.shutdown()
        await clientB.shutdown()
        await devB.shutdown()
        await runnerA.shutdown()
        await hubServer.shutdown()
    }

    @Test("HostResourceGovernor partitions concurrency slots safely across multi-tenant Runner builds")
    func hostGovernorMultiTenantSlotPartitioning() async throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyperbuild-gov-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let gov = try HostResourceGovernor(baseDirectory: tempBase)
        let lease1 = await gov.acquireSlot(request: SlotLeaseRequest(projectLabel: "Build-1"))
        let lease2 = await gov.acquireSlot(request: SlotLeaseRequest(projectLabel: "Build-2"))
        let lease3 = await gov.acquireSlot(request: SlotLeaseRequest(projectLabel: "Build-3"))

        #expect(lease1.assignedJobs >= lease2.assignedJobs)
        #expect(lease2.assignedJobs >= lease3.assignedJobs)
        #expect(lease3.activeConcurrentBuilds == 3)

        await gov.releaseSlot(leaseID: lease1.leaseID)
        await gov.releaseSlot(leaseID: lease2.leaseID)
        await gov.releaseSlot(leaseID: lease3.leaseID)
        let activeAfter = await gov.activeBuildCount()
        #expect(activeAfter == 0)
    }

    @Test("Remote Hub enforces separated Read/Write Bearer Token RBAC against cache poisoning")
    func bearerTokenRBACEnforcement() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempBase = URL(fileURLWithPath: "/tmp/hb-auth-\(shortID)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let hubServer = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: tempBase.appendingPathComponent("hub.sock").path,
            tcpBindHost: "127.0.0.1",
            tcpBindPort: 0,
            storageDirectory: tempBase.appendingPathComponent("hub-store", isDirectory: true),
            cacheMode: .localOnly,
            readToken: "ro-dev-token-2026",
            writeToken: "rw-ci-runner-token-2026"
        ))
        try await hubServer.start()
        guard let port = hubServer.boundTCPPort else {
            Issue.record("Hub failed to bind TCP")
            await hubServer.shutdown()
            return
        }

        let anonClient = HyperGRPCClient(endpoint: .tcp(host: "127.0.0.1", port: port))
        let roClient = HyperGRPCClient(endpoint: .tcp(host: "127.0.0.1", port: port), bearerToken: "ro-dev-token-2026")
        let rwClient = HyperGRPCClient(endpoint: .tcp(host: "127.0.0.1", port: port), bearerToken: "rw-ci-runner-token-2026")

        let samplePut = CASPutRequest(data: CASObject(
            blob: CASBytes(contents: .data(Data("verified-ci-artifact".utf8))),
            references: []
        )).encodeProto()

        // 1. Anonymous TCP client must be denied on both read and write
        do {
            _ = try await anonClient.unaryCall(path: HyperGRPCPath.controlStats, requestProtobuf: Data())
            Issue.record("Anonymous client should have been rejected")
        } catch let err as NSError {
            #expect(err.code == 7)
        }

        // 2. Read-only developer token must be denied on write (prevents cache poisoning)
        do {
            _ = try await roClient.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: samplePut)
            Issue.record("Read-only token should have been rejected on CAS Put")
        } catch let err as NSError {
            #expect(err.code == 7)
        }

        // 3. Write-authorized CI token succeeds on write
        let putRespRaw = try await rwClient.unaryCall(path: HyperGRPCPath.casPut, requestProtobuf: samplePut)
        let putResp = try CASPutResponse.decodeProto(putRespRaw)
        guard case .casID(let storedID) = putResp.contents else {
            Issue.record("Expected CAS ID from authorized write")
            await hubServer.shutdown()
            return
        }

        // 4. Read-only developer token succeeds on read & telemetry
        let getRespRaw = try await roClient.unaryCall(
            path: HyperGRPCPath.casGet,
            requestProtobuf: CASGetRequest(casID: storedID).encodeProto()
        )
        let getResp = try CASGetResponse.decodeProto(getRespRaw)
        #expect(getResp.outcome == .success)

        let statsRaw = try await roClient.unaryCall(path: HyperGRPCPath.controlStats, requestProtobuf: Data())
        let stats = try JSONDecoder().decode(DaemonTelemetrySnapshot.self, from: statsRaw)
        #expect(stats.authEnabled == true)

        await anonClient.shutdown()
        await roClient.shutdown()
        await rwClient.shutdown()
        await hubServer.shutdown()
    }

    @Test("LRU Garbage Collection evicts cold L1 blobs and seamlessly re-promotes from L3 archive")
    func lruGarbageCollectionAndL3ArchiveTier() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempBase = URL(fileURLWithPath: "/tmp/hb-gc-\(shortID)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let l1Dir = tempBase.appendingPathComponent("l1", isDirectory: true)
        let l3Dir = tempBase.appendingPathComponent("l3-nas", isDirectory: true)
        let store = try TieredCASStore(
            rootDirectory: l1Dir,
            cacheMode: .localOnly,
            maxStorageBytes: nil,
            l3ArchiveDirectory: l3Dir
        )

        let payload1 = Data(repeating: 0x11, count: 32_768)
        let payload2 = Data(repeating: 0x22, count: 32_768)
        let payload3 = Data(repeating: 0x33, count: 32_768)

        guard case .casID(let id1) = (await store.putObject(CASObject(blob: .init(contents: .data(payload1))))).contents else {
            Issue.record("Failed to store id1"); return
        }
        try await Task.sleep(for: .milliseconds(25))
        guard case .casID(let id2) = (await store.putObject(CASObject(blob: .init(contents: .data(payload2))))).contents else {
            Issue.record("Failed to store id2"); return
        }
        try await Task.sleep(for: .milliseconds(25))
        guard case .casID = (await store.putObject(CASObject(blob: .init(contents: .data(payload3))))).contents else {
            Issue.record("Failed to store id3"); return
        }
        try await Task.sleep(for: .milliseconds(25))

        // Touch id1 so id2 and id3 are older than id1 (id2 is oldest)
        let touch1 = await store.getObject(casID: id1, writeToDisk: false, allowZeroCopyFilePath: false)
        #expect(touch1.outcome == .success)

        // Evict down to 40 KB -> must evict 2 oldest blobs (id2 and id3), keeping hot id1
        let gcResp = await store.runGarbageCollection(targetMaxBytes: 40_000)
        #expect(gcResp.evictedBlobs == 2)
        #expect(gcResp.remainingBytes == 32_768)

        // Fetching evicted id2 must transparently promote it back from L3 persistent archive!
        let restored2 = await store.getObject(casID: id2, writeToDisk: false, allowZeroCopyFilePath: false)
        #expect(restored2.outcome == .success)
        if case .data(let obj2) = restored2.contents, case .data(let raw2) = obj2.blob.contents {
            #expect(raw2 == payload2)
        } else {
            Issue.record("Expected restored L3 payload for id2")
        }
    }

    @Test("Rattle-style SignatureCutoffScanner preserves API hash on body edits and RemoteCompileWorker executes")
    func signatureEarlyCutoffAndRemoteWorker() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempBase = URL(fileURLWithPath: "/tmp/hb-sig-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let fileURL = tempBase.appendingPathComponent("PricingEngine.swift")
        try """
        import Foundation

        public struct PricingEngine: Sendable {
            public let taxRate: Double

            public init(taxRate: Double) {
                self.taxRate = taxRate
            }

            public func total(subtotal: Double) -> Double {
                return subtotal * (1.0 + taxRate)
            }
        }
        """.write(to: fileURL, atomically: true, encoding: .utf8)

        let scan1 = try SignatureCutoffScanner.scan(path: tempBase)

        // Modify function body, add nested comments, and add a private helper method -> API signature must NOT change
        try """
        import Foundation

        /* Multi-line /* nested */ optimization note */
        public struct PricingEngine: Sendable {
            public let taxRate: Double

            public init(taxRate: Double) {
                // Clamp negative values internally
                self.taxRate = max(0.0, taxRate)
            }

            public func total(subtotal: Double) -> Double {
                let raw = subtotal + (subtotal * taxRate)
                return roundToCents(raw)
            }

            private func roundToCents(_ value: Double) -> Double {
                (value * 100.0).rounded() / 100.0
            }
        }
        """.write(to: fileURL, atomically: true, encoding: .utf8)

        let scan2 = try SignatureCutoffScanner.scan(path: tempBase)
        #expect(scan1.apiSignatureHashHex == scan2.apiSignatureHashHex)
        #expect(scan1.fullSourceHashHex != scan2.fullSourceHashHex)

        // Change public method signature -> API signature MUST change
        try """
        import Foundation

        public struct PricingEngine: Sendable {
            public let taxRate: Double

            public init(taxRate: Double) {
                self.taxRate = max(0.0, taxRate)
            }

            public func total(subtotal: Double, discountRate: Double = 0.0) -> Double {
                let discounted = subtotal * (1.0 - discountRate)
                return discounted * (1.0 + taxRate)
            }
        }
        """.write(to: fileURL, atomically: true, encoding: .utf8)

        let scan3 = try SignatureCutoffScanner.scan(path: tempBase)
        #expect(scan3.apiSignatureHashHex != scan2.apiSignatureHashHex)

        // Verify distributed RemoteCompileWorker execution
        let mesh = await HyperClusterMesh { spec in
            let out = KVValue(entries: ["object": Data("compiled-\(spec.moduleName)".utf8)])
            return (0, out, "")
        }
        let spec = RemoteCompileSpec(
            actionKey: Data("CompileSwift:PricingEngine".utf8),
            moduleName: "PricingEngine",
            targetTriple: "arm64-apple-ios-simulator",
            apiSignatureHash: scan3.apiSignatureHashHex
        )
        let result = try await mesh.localWorker.executeCompile(spec)
        #expect(result.exitCode == 0)
        #expect(result.outputKV?.entries["object"] == Data("compiled-PricingEngine".utf8))
        let caps = try await mesh.localWorker.capabilities()
        #expect(caps.completedJobs == 1)
        await mesh.shutdown()
    }

    @Test("High-concurrency parallel CAS and pooled HTTP/2 gRPC burst serves 256 concurrent streams without contention")
    func highConcurrencyPooledGRPCAndShardedZeroCopyBurst() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempBase = URL(fileURLWithPath: "/tmp/hb-burst-\(shortID)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let sockPath = tempBase.appendingPathComponent("burst.sock").path
        let server = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: sockPath,
            storageDirectory: tempBase.appendingPathComponent("store", isDirectory: true),
            cacheMode: .localOnly
        ))
        try await server.start()

        let client = HyperGRPCClient(endpoint: .unixSocket(sockPath), poolSize: 4)
        let blobPayload = Data(repeating: 0x7c, count: 49_152) // >= 32 KB triggers sharded zero-copy staging
        let putRaw = try await client.unaryCall(
            path: HyperGRPCPath.casPut,
            requestProtobuf: CASPutRequest(data: CASObject(blob: .init(contents: .data(blobPayload)))).encodeProto()
        )
        guard case .casID(let casID) = try CASPutResponse.decodeProto(putRaw).contents else {
            Issue.record("Failed to store burst payload")
            await client.shutdown()
            await server.shutdown()
            return
        }

        // Fire 256 concurrent stream requests multiplexed across the 4-connection HTTP/2 pool
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0 ..< 256 {
                group.addTask {
                    let raw = try await client.unaryCall(
                        path: HyperGRPCPath.casGet,
                        requestProtobuf: CASGetRequest(casID: casID, writeToDisk: true).encodeProto()
                    )
                    let resp = try CASGetResponse.decodeProto(raw)
                    guard resp.outcome == .success, case .data(let obj) = resp.contents else {
                        return false
                    }
                    switch obj.blob.contents {
                    case .filePath(let stagedPath):
                        let data = try Data(contentsOf: URL(fileURLWithPath: stagedPath))
                        try? FileManager.default.removeItem(atPath: stagedPath)
                        return data.count == blobPayload.count
                    case .data(let inline):
                        return inline.count == blobPayload.count
                    case .none:
                        return false
                    }
                }
            }
            for try await ok in group {
                #expect(ok == true)
            }
        }

        await client.shutdown()
        await server.shutdown()
    }
}
