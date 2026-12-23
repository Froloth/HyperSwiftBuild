// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import Testing
@testable import HyperCASDaemon
@testable import HyperCASProtocol
@testable import HyperDiagnostics
@testable import HyperDistributedMesh
@testable import HyperHostGovernor
@testable import HyperProjectConfig
@testable import HyperStorageEngine

@Suite("v0.5.0 Cold-Build Acceleration Engine (L0 Write-Behind, Adaptive Cores, Script Memoizer & Multi-Node RBE)")
struct ColdBuildAccelerationTests {
    @Test("L0 Store Buffer + Async Write-Behind serves immediate Read-Your-Writes from RAM and flushes cleanly")
    func l0WriteBehindStoreBufferAndFlush() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempDir = URL(fileURLWithPath: "/tmp/hb-wb-\(shortID)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sockPath = tempDir.appendingPathComponent("wb.sock").path
        let server = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: sockPath,
            storageDirectory: tempDir.appendingPathComponent("store", isDirectory: true),
            cacheMode: .localOnly
        ))
        try await server.start()

        let client = HyperGRPCClient(endpoint: .unixSocket(sockPath))
        let payload = Data("cold-build-zero-tax-l0-store-buffer-payload".utf8)
        let putRaw = try await client.unaryCall(
            path: HyperGRPCPath.casPut,
            requestProtobuf: CASPutRequest(data: CASObject(blob: CASBytes(contents: .data(payload)))).encodeProto()
        )
        let putResp = try CASPutResponse.decodeProto(putRaw)
        guard case .casID(let id) = putResp.contents else {
            Issue.record("Expected CASDataID from L0 write-behind put")
            await client.shutdown()
            await server.shutdown()
            return
        }

        // Immediate read-your-writes before explicit flush
        let getRaw = try await client.unaryCall(
            path: HyperGRPCPath.casGet,
            requestProtobuf: CASGetRequest(casID: id, writeToDisk: false).encodeProto()
        )
        let getResp = try CASGetResponse.decodeProto(getRaw)
        #expect(getResp.outcome == .success)
        if case .data(let obj) = getResp.contents, case .data(let readBytes) = obj.blob.contents {
            #expect(readBytes == payload)
        } else {
            Issue.record("Expected inline payload from L0 Store Buffer")
        }

        // Explicit SFENCE drain via controlFlush
        let flushRaw = try await client.unaryCall(path: HyperGRPCPath.controlFlush, requestProtobuf: Data())
        let flushResp = try JSONDecoder().decode(FlushWriteBehindResponse.self, from: flushRaw)
        #expect(flushResp.durationMilliseconds >= 0)

        let stats = try await HyperBuildOrchestrator.fetchStats(client: client)
        #expect(stats.writeBehindPendingOps == 0)
        #expect(stats.writeBehindFlushedOps >= 2)

        await client.shutdown()
        await server.shutdown()
    }

    @Test("AdaptiveCoreBalancer and BuildProfile.fast configure Long-Pole thread bursting and DAG unblockers")
    func adaptiveCoreBalancerAndFastColdProfile() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hb-adapt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let balancer = AdaptiveCoreBalancer(slotFileURL: tempDir.appendingPathComponent("adaptive.slot"))

        // 1 active Long-Pole straggler on an 18-core Mac -> bursts to all 18 cores!
        let t1 = balancer.acquireCompilerTicket(totalPhysicalCores: 18)
        #expect(t1.activeCompilers == 1)
        #expect(t1.recommendedThreads == 18)

        // 2 active modules -> 9 threads each (zero oversubscription!)
        let t2 = balancer.acquireCompilerTicket(totalPhysicalCores: 18)
        #expect(t2.activeCompilers == 2)
        #expect(t2.recommendedThreads == 9)

        // Release both -> active returns to 0
        balancer.releaseCompilerTicket(t2)
        balancer.releaseCompilerTicket(t1)
        #expect(balancer.currentActiveCompilers() == 0)

        // Verify WMO argument injection
        let injected = DistributedCompileLauncher.injectAdaptiveSwiftThreads(
            args: ["-c", "App.swift", "-whole-module-optimization", "-num-threads", "2"],
            recommendedThreads: 16
        )
        #expect(injected.contains("16"))
        #expect(!injected.contains("2"))

        // Verify BuildProfile.fast & [cold_build] TOML parsing
        let tomlFile = tempDir.appendingPathComponent(".hyperbuild.toml")
        try """
        [cold_build]
        fast_verification = true
        adaptive_wmo_threads = true
        distributed_compile = true
        rbe_workers = ["10.0.1.21:9877", "10.0.1.22:9877"]
        """.write(to: tomlFile, atomically: true, encoding: .utf8)

        let cfg = HyperResolvedConfig.load(
            startingAt: tempDir,
            homeDirectory: tempDir,
            environment: ["HYPERBUILD_DISABLE_KEYCHAIN": "1"]
        )
        #expect(cfg.fastColdVerification == true)
        #expect(cfg.adaptiveWMOThreads == true)
        #expect(cfg.distributedCompile == true)
        #expect(cfg.rbeWorkers == ["10.0.1.21:9877", "10.0.1.22:9877"])

        let fastPlan = ProfileSettingsPlan.make(for: .fast, config: cfg)
        #expect(fastPlan.eagerModuleEmissionInWMO == true)
        #expect(fastPlan.validateClangModulesOnce == true)
        #expect(fastPlan.skipDsymGeneration == true)
        #expect(fastPlan.skipAppIntentsMetadata == true)
        #expect(fastPlan.skipLinkerDeduplication == true)
        #expect(fastPlan.eagerLinking == true)
        #expect(fastPlan.adaptiveWMOThreads == true)
        #expect(fastPlan.distributedCompile == true)
    }

    @Test("HyperScriptMemoizer caches deterministic Run Script phases across clean builds and invalidates on input edits")
    func runScriptPhaseContentAddressedMemoization() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempDir = URL(fileURLWithPath: "/tmp/hb-sc-\(shortID)", isDirectory: true)
        let workDir = tempDir.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sockPath = tempDir.appendingPathComponent("sc.sock").path
        let server = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: sockPath,
            storageDirectory: tempDir.appendingPathComponent("store", isDirectory: true)
        ))
        try await server.start()

        let inputFile = workDir.appendingPathComponent("schema.json")
        let outputFile = workDir.appendingPathComponent("Generated/Model.swift")
        let counterFile = tempDir.appendingPathComponent("exec_count.txt")
        try "{\"entity\":\"Message\"}".write(to: inputFile, atomically: true, encoding: .utf8)

        let scriptCmd = [
            "/bin/sh", "-c",
            "mkdir -p Generated && echo x >> '\(counterFile.path)' && echo 'public struct Message {}' > '\(outputFile.path)'"
        ]

        // 1. Cold execution -> cache miss, runs script and populates CAS
        let run1 = try await HyperScriptMemoizer.runMemoized(
            phaseName: "CodegenPhase",
            declaredInputs: [inputFile.path],
            declaredOutputs: [outputFile.path],
            command: scriptCmd,
            socketPath: sockPath,
            workingDirectory: workDir
        )
        #expect(run1.exitCode == 0)
        #expect(run1.cacheHit == false)
        #expect(FileManager.default.fileExists(atPath: outputFile.path))

        // 2. Wipe generated output (simulating 0%-DerivedData clean build) -> must hit CAS without re-running script!
        try FileManager.default.removeItem(at: outputFile.deletingLastPathComponent())
        let run2 = try await HyperScriptMemoizer.runMemoized(
            phaseName: "CodegenPhase",
            declaredInputs: [inputFile.path],
            declaredOutputs: [outputFile.path],
            command: scriptCmd,
            socketPath: sockPath,
            workingDirectory: workDir
        )
        #expect(run2.exitCode == 0)
        #expect(run2.cacheHit == true)
        let restored = try String(contentsOf: outputFile, encoding: .utf8)
        #expect(restored.contains("public struct Message"))
        let execLinesAfterHit = try String(contentsOf: counterFile, encoding: .utf8)
            .split(separator: "\n")
        #expect(execLinesAfterHit.count == 1)

        // 3. Edit input file -> must invalidate and re-execute once
        try "{\"entity\":\"UpdatedMessage\"}".write(to: inputFile, atomically: true, encoding: .utf8)
        let run3 = try await HyperScriptMemoizer.runMemoized(
            phaseName: "CodegenPhase",
            declaredInputs: [inputFile.path],
            declaredOutputs: [outputFile.path],
            command: scriptCmd,
            socketPath: sockPath,
            workingDirectory: workDir
        )
        #expect(run3.exitCode == 0)
        #expect(run3.cacheHit == false)

        await server.shutdown()
    }

    @Test("Multi-Node Distributed Compilation (RBE) compiles real C and Swift units on remote peer Mac daemon and links executable")
    func multiNodeDistributedCompilationRBE() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let tempDir = URL(fileURLWithPath: "/tmp/hb-rbe-\(shortID)", isDirectory: true)
        let localSrcDir = tempDir.appendingPathComponent("local-ws", isDirectory: true)
        try FileManager.default.createDirectory(at: localSrcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Start Remote Peer Mac Worker Daemon (Node B) over TCP with completely separate storage
        let workerServer = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: tempDir.appendingPathComponent("workerB.sock").path,
            tcpBindHost: "127.0.0.1",
            tcpBindPort: 0,
            storageDirectory: tempDir.appendingPathComponent("workerB-store", isDirectory: true),
            cacheMode: .localOnly
        ))
        try await workerServer.start()
        let workerPort = try #require(workerServer.boundTCPPort)

        // 2. Start Local Mac Coordinator Daemon (Node A) configured to offload RBE compile jobs to Node B
        let localSock = tempDir.appendingPathComponent("localA.sock").path
        let localServer = try await HyperCASServer(config: HyperCASServerConfig(
            unixSocketPath: localSock,
            storageDirectory: tempDir.appendingPathComponent("localA-store", isDirectory: true),
            cacheMode: .localOnly,
            rbeWorkers: [("127.0.0.1", workerPort)]
        ))
        try await localServer.start()

        // 3. Write real C header + C implementation on Node A ONLY (Node B does NOT have local-ws on its search path!)
        let hdrURL = localSrcDir.appendingPathComponent("fast_math.h")
        let cSrcURL = localSrcDir.appendingPathComponent("fast_math.c")
        let cObjURL = localSrcDir.appendingPathComponent("build/fast_math.o")
        let cDepURL = localSrcDir.appendingPathComponent("build/fast_math.d")
        try FileManager.default.createDirectory(at: cObjURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        try """
        #define HYPER_SCALE 7
        int hyper_compute(int x);
        """.write(to: hdrURL, atomically: true, encoding: .utf8)

        try """
        #include "fast_math.h"
        int hyper_compute(int x) {
            return x * HYPER_SCALE;
        }
        int main(void) {
            return hyper_compute(6) == 42 ? 0 : 1;
        }
        """.write(to: cSrcURL, atomically: true, encoding: .utf8)

        // Invoke DistributedCompileLauncher for Clang (-c fast_math.c -o fast_math.o)
        let clangExit = await DistributedCompileLauncher.execute(.init(
            socketPath: localSock,
            slotFileURL: tempDir.appendingPathComponent("slot.bin"),
            adaptiveThreads: true,
            distributed: true,
            compilerPath: "/usr/bin/clang",
            compilerArgs: [
                "-O2", "-I", localSrcDir.path,
                "-MMD", "-MF", cDepURL.path,
                "-c", cSrcURL.path,
                "-o", cObjURL.path
            ]
        ))
        #expect(clangExit == 0)
        #expect(FileManager.default.fileExists(atPath: cObjURL.path))
        #expect(FileManager.default.fileExists(atPath: cDepURL.path))

        // Verify valid 64-bit Mach-O object header (0xcffaedfe -> fe ed fa cf little-endian)
        let objBytes = try Data(contentsOf: cObjURL)
        #expect(objBytes.count > 128)
        #expect(Array(objBytes.prefix(4)) == [0xCF, 0xFA, 0xED, 0xFE])

        // Link the remotely compiled .o into a real native binary and run it to prove binary validity!
        let binURL = localSrcDir.appendingPathComponent("build/fast_math_bin")
        let linkProc = Process()
        linkProc.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        linkProc.arguments = [cObjURL.path, "-o", binURL.path]
        try linkProc.run()
        linkProc.waitUntilExit()
        #expect(linkProc.terminationStatus == 0)

        let runProc = Process()
        runProc.executableURL = binURL
        try runProc.run()
        runProc.waitUntilExit()
        #expect(runProc.terminationStatus == 0)

        // 4. Also test standalone Swift unit distributed compilation to Node B!
        let swiftSrcURL = localSrcDir.appendingPathComponent("PureSwiftUnit.swift")
        let swiftObjURL = localSrcDir.appendingPathComponent("build/PureSwiftUnit.o")
        try """
        public func distributedSwiftAnswer() -> Int {
            return 21 * 2
        }
        """.write(to: swiftSrcURL, atomically: true, encoding: .utf8)

        let swiftExit = await DistributedCompileLauncher.execute(.init(
            socketPath: localSock,
            slotFileURL: tempDir.appendingPathComponent("slot.bin"),
            adaptiveThreads: true,
            distributed: true,
            compilerPath: "/usr/bin/swiftc",
            compilerArgs: [
                "-O", "-parse-as-library",
                "-module-name", "PureSwiftUnit",
                "-c", swiftSrcURL.path,
                "-o", swiftObjURL.path
            ]
        ))
        #expect(swiftExit == 0)
        let swiftObjBytes = try Data(contentsOf: swiftObjURL)
        #expect(Array(swiftObjBytes.prefix(4)) == [0xCF, 0xFA, 0xED, 0xFE])

        // Verify telemetry confirms Node B actually executed the remote RBE compile jobs!
        let workerStats = try await HyperBuildOrchestrator.fetchStats(endpoint: .tcp(host: "127.0.0.1", port: workerPort))
        #expect(workerStats.distributedCompileJobs >= 2)

        let localStats = try await HyperBuildOrchestrator.fetchStats(endpoint: .unixSocket(localSock))
        #expect(localStats.distributedCompileJobs >= 2)

        await localServer.shutdown()
        await workerServer.shutdown()
    }
}
