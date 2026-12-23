// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Distributed
import DistributedCluster
import Foundation
import HyperCASProtocol

/// Distributed Singleflight Action Coordinator powered by Apple's `swift-distributed-actors`.
/// Prevents redundant concurrent compilation (Cache Stampede) across multi-tenant local builds
/// and cross-network CI Runners connected via the `ClusterSystem`.
public distributed actor ActionCoordinator {
    public typealias ActorSystem = ClusterSystem

    public enum Resolution: Codable, Sendable, Equatable {
        case executeCompile(leaseID: UUID)
        case cachedValue(KVValue)
    }

    private struct InFlightState {
        var leaseID: UUID
        var ownerNodeDescription: String
        var startedAt: ContinuousClock.Instant
        var waiters: [CheckedContinuation<Resolution, Never>]
    }

    private var completedCache: [Data: KVValue] = [:]
    private var inFlightActions: [Data: InFlightState] = [:]
    private var coalescedWaitCount: Int = 0
    private let leaseTimeout: Duration = .seconds(180)

    public init(actorSystem: ClusterSystem) {
        self.actorSystem = actorSystem
    }

    /// Atomically checks if `actionKey` is already completed or currently being compiled by another build/Runner.
    /// - First caller receives `.executeCompile(leaseID)`.
    /// - Concurrent callers for the same `actionKey` suspend without burning CPU and receive `.cachedValue` the instant the first caller finishes.
    public distributed func acquireOrAwait(
        actionKey: Data,
        requesterID: String
    ) async -> Resolution {
        if let completed = completedCache[actionKey] {
            return .cachedValue(completed)
        }

        let now = ContinuousClock.now
        if let existing = inFlightActions[actionKey] {
            // Reclaim stale lease if a remote Runner crashed or lost WAN connectivity mid-compile
            if now - existing.startedAt > leaseTimeout {
                let staleWaiters = existing.waiters
                let freshLease = UUID()
                inFlightActions[actionKey] = InFlightState(
                    leaseID: freshLease,
                    ownerNodeDescription: requesterID,
                    startedAt: now,
                    waiters: []
                )
                for waiter in staleWaiters {
                    waiter.resume(returning: .executeCompile(leaseID: UUID()))
                }
                return .executeCompile(leaseID: freshLease)
            }

            if existing.ownerNodeDescription == requesterID {
                return .executeCompile(leaseID: existing.leaseID)
            }

            coalescedWaitCount += 1
            return await withCheckedContinuation { continuation in
                var current = inFlightActions[actionKey] ?? existing
                current.waiters.append(continuation)
                inFlightActions[actionKey] = current
            }
        }

        let leaseID = UUID()
        inFlightActions[actionKey] = InFlightState(
            leaseID: leaseID,
            ownerNodeDescription: requesterID,
            startedAt: now,
            waiters: []
        )
        return .executeCompile(leaseID: leaseID)
    }

    /// Publishes a newly produced compilation action result and wakes all suspended peer Runners waiting on this action.
    public distributed func publishCompletion(
        actionKey: Data,
        leaseID: UUID?,
        value: KVValue
    ) {
        completedCache[actionKey] = value
        if let state = inFlightActions.removeValue(forKey: actionKey) {
            for waiter in state.waiters {
                waiter.resume(returning: .cachedValue(value))
            }
        }
    }

    /// Releases an in-flight lease on compile error so waiting peers fall back cleanly instead of hanging.
    public distributed func abortLease(actionKey: Data, leaseID: UUID) {
        guard let state = inFlightActions[actionKey], state.leaseID == leaseID else {
            return
        }
        inFlightActions.removeValue(forKey: actionKey)
        for waiter in state.waiters {
            waiter.resume(returning: .executeCompile(leaseID: UUID()))
        }
    }

    public distributed func getCoalescedWaitCount() -> Int {
        coalescedWaitCount
    }
}

public struct RemoteCompileSpec: Codable, Sendable, Equatable {
    public var actionKey: Data
    public var moduleName: String
    public var targetTriple: String
    public var sdkVersion: String
    public var compilerKind: String
    public var compilerArguments: [String]
    public var inputCASObjects: [String: CASDataID]
    public var inlineInputBlobs: [String: Data]
    public var expectedOutputs: [String]
    public var inlineOutputBlobs: [String: Data]?
    public var apiSignatureHash: String?

    public init(
        actionKey: Data,
        moduleName: String,
        targetTriple: String,
        sdkVersion: String = "default",
        compilerKind: String = "clang",
        compilerArguments: [String] = [],
        inputCASObjects: [String: CASDataID] = [:],
        inlineInputBlobs: [String: Data] = [:],
        expectedOutputs: [String] = [],
        inlineOutputBlobs: [String: Data]? = nil,
        apiSignatureHash: String? = nil
    ) {
        self.actionKey = actionKey
        self.moduleName = moduleName
        self.targetTriple = targetTriple
        self.sdkVersion = sdkVersion
        self.compilerKind = compilerKind
        self.compilerArguments = compilerArguments
        self.inputCASObjects = inputCASObjects
        self.inlineInputBlobs = inlineInputBlobs
        self.expectedOutputs = expectedOutputs
        self.inlineOutputBlobs = inlineOutputBlobs
        self.apiSignatureHash = apiSignatureHash
    }
}

public struct RemoteCompileResult: Codable, Sendable, Equatable {
    public var actionKey: Data
    public var exitCode: Int32
    public var outputKV: KVValue?
    public var inlineOutputs: [String: Data]
    public var diagnosticsText: String
    public var workerNodeID: String
    public var durationMilliseconds: Int

    public init(
        actionKey: Data,
        exitCode: Int32,
        outputKV: KVValue?,
        inlineOutputs: [String: Data] = [:],
        diagnosticsText: String = "",
        workerNodeID: String,
        durationMilliseconds: Int
    ) {
        self.actionKey = actionKey
        self.exitCode = exitCode
        self.outputKV = outputKV
        self.inlineOutputs = inlineOutputs
        self.diagnosticsText = diagnosticsText
        self.workerNodeID = workerNodeID
        self.durationMilliseconds = durationMilliseconds
    }
}

public struct WorkerCapabilities: Codable, Sendable, Equatable {
    public var workerNodeID: String
    public var maxConcurrentJobs: Int
    public var inFlightJobs: Int
    public var completedJobs: Int
    public var supportedTriples: [String]

    public init(
        workerNodeID: String,
        maxConcurrentJobs: Int,
        inFlightJobs: Int,
        completedJobs: Int,
        supportedTriples: [String]
    ) {
        self.workerNodeID = workerNodeID
        self.maxConcurrentJobs = maxConcurrentJobs
        self.inFlightJobs = inFlightJobs
        self.completedJobs = completedJobs
        self.supportedTriples = supportedTriples
    }
}

/// Distributed Remote Compilation Worker powered by `swift-distributed-actors`.
/// Enables idle Mac Runner nodes in an internal cluster mesh to execute Swift/Clang explicit-module compilation tasks
/// backed by content-addressed `CASDataID` inputs and publish outputs back to the `ActionCoordinator`.
public distributed actor RemoteCompileWorker {
    public typealias ActorSystem = ClusterSystem
    public typealias CompileExecutor = @Sendable (RemoteCompileSpec) async throws -> (exitCode: Int32, outputKV: KVValue?, diagnostics: String)

    private let workerNodeID: String
    private let maxConcurrentJobs: Int
    private let supportedTriples: [String]
    private let executor: CompileExecutor?
    private var inFlightJobs: Int = 0
    private var completedJobs: Int = 0

    public init(
        actorSystem: ClusterSystem,
        workerNodeID: String = ProcessInfo.processInfo.hostName,
        maxConcurrentJobs: Int = max(2, ProcessInfo.processInfo.activeProcessorCount),
        supportedTriples: [String] = ["arm64-apple-ios-simulator", "arm64-apple-ios", "arm64-apple-macosx"],
        executor: CompileExecutor? = nil
    ) {
        self.actorSystem = actorSystem
        self.workerNodeID = workerNodeID
        self.maxConcurrentJobs = maxConcurrentJobs
        self.supportedTriples = supportedTriples
        self.executor = executor
    }

    public distributed func capabilities() -> WorkerCapabilities {
        WorkerCapabilities(
            workerNodeID: workerNodeID,
            maxConcurrentJobs: maxConcurrentJobs,
            inFlightJobs: inFlightJobs,
            completedJobs: completedJobs,
            supportedTriples: supportedTriples
        )
    }

    public distributed func executeCompile(_ spec: RemoteCompileSpec) async throws -> RemoteCompileResult {
        let start = ContinuousClock.now
        inFlightJobs += 1
        defer {
            inFlightJobs = max(0, inFlightJobs - 1)
            completedJobs += 1
        }

        let (exitCode, kv, diag): (Int32, KVValue?, String)
        if let executor {
            (exitCode, kv, diag) = try await executor(spec)
        } else {
            // Default CAS metadata synthesis when running without custom sandboxed toolchain runner
            let entryData = Data("module:\(spec.moduleName):triple:\(spec.targetTriple)".utf8)
            (exitCode, kv, diag) = (0, KVValue(entries: ["remote_worker_meta": entryData]), "")
        }

        let elapsed = ContinuousClock.now - start
        let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        return RemoteCompileResult(
            actionKey: spec.actionKey,
            exitCode: exitCode,
            outputKV: kv,
            diagnosticsText: diag,
            workerNodeID: workerNodeID,
            durationMilliseconds: max(0, ms)
        )
    }
}

/// Manages a `ClusterSystem` node for either standalone developer operation or cross-network TCP Runner clustering.
public actor HyperClusterMesh {
    public let system: ClusterSystem
    public let localCoordinator: ActionCoordinator
    public let localWorker: RemoteCompileWorker
    private var joinedSeeds: Set<Cluster.Endpoint> = []

    public init(
        systemName: String = "HyperSwiftBuildMesh",
        bindHost: String? = nil,
        bindPort: Int? = nil,
        seedEndpoints: [(host: String, port: Int)] = [],
        compileExecutor: RemoteCompileWorker.CompileExecutor? = nil
    ) async {
        let clusterSystem: ClusterSystem
        if let bindHost, let bindPort {
            let settings = ClusterSystemSettings(name: systemName, host: bindHost, port: bindPort)
            clusterSystem = await ClusterSystem(settings: settings)
        } else {
            let randomPort = Int.random(in: 31000 ... 58999)
            let settings = ClusterSystemSettings(name: systemName, host: "127.0.0.1", port: randomPort)
            clusterSystem = await ClusterSystem(settings: settings)
        }

        self.system = clusterSystem
        self.localCoordinator = ActionCoordinator(actorSystem: clusterSystem)
        self.localWorker = RemoteCompileWorker(actorSystem: clusterSystem, executor: compileExecutor)

        for seed in seedEndpoints {
            let ep = Cluster.Endpoint(systemName: systemName, host: seed.host, port: seed.port)
            clusterSystem.cluster.join(endpoint: ep)
            joinedSeeds.insert(ep)
        }
    }

    public func memberCount() -> Int {
        max(1, joinedSeeds.count + 1)
    }

    public func coalescedWaitCount() async -> Int {
        (try? await localCoordinator.getCoalescedWaitCount()) ?? 0
    }

    public func shutdown() async {
        try? await system.shutdown().wait()
    }
}
