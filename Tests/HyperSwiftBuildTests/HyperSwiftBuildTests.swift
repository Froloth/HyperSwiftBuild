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
}
