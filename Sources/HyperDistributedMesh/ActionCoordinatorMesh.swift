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

/// Manages a `ClusterSystem` node for either standalone developer operation or cross-network TCP Runner clustering.
public actor HyperClusterMesh {
    public let system: ClusterSystem
    public let localCoordinator: ActionCoordinator
    private var joinedSeeds: Set<Cluster.Endpoint> = []

    public init(
        systemName: String = "HyperSwiftBuildMesh",
        bindHost: String? = nil,
        bindPort: Int? = nil,
        seedEndpoints: [(host: String, port: Int)] = []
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
