// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol

/// Hardware topology and real-time pressure reader for Apple Silicon Mac Runners and local developer Macs.
public struct MacHardwareTelemetry: Sendable {
    public let totalLogicalCores: Int
    public let totalPhysicalCores: Int
    public let performanceCores: Int
    public let efficiencyCores: Int
    public let totalMemoryMB: Int
    public let availableMemoryMB: Int
    public let thermalState: ProcessInfo.ThermalState

    public var thermalDescription: String {
        switch thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    public static func sample() -> MacHardwareTelemetry {
        let logical = max(1, sysctlInt("hw.logicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount)
        let physical = max(1, sysctlInt("hw.physicalcpu") ?? logical)
        let pCores = sysctlInt("hw.perflevel0.physicalcpu") ?? physical
        let eCores = sysctlInt("hw.perflevel1.physicalcpu") ?? max(0, physical - pCores)
        let totalMemMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let availMemMB = queryAvailableMemoryMB(fallbackTotalMB: totalMemMB)
        let thermal = ProcessInfo.processInfo.thermalState

        return MacHardwareTelemetry(
            totalLogicalCores: logical,
            totalPhysicalCores: physical,
            performanceCores: pCores,
            efficiencyCores: eCores,
            totalMemoryMB: totalMemMB,
            availableMemoryMB: availMemMB,
            thermalState: thermal
        )
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &value, &size, nil, 0) == 0 && value > 0 {
            return Int(value)
        }
        return nil
    }

    private static func queryAvailableMemoryMB(fallbackTotalMB: Int) -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let hostPort = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, hostPort) }

        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return fallbackTotalMB / 2
        }
        var pageSize: vm_size_t = 0
        host_page_size(hostPort, &pageSize)
        if pageSize == 0 { pageSize = 16_384 }
        // Free + purgeable + external/inactive file cache pages represent reclaimable memory before swap pressure
        let reclaimablePages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
        let bytes = reclaimablePages * UInt64(pageSize)
        return max(512, Int(bytes / (1024 * 1024)))
    }
}

/// High-density multi-tenant Runner Governor.
/// Prevents `N * Cores` `swift-frontend` process explosion and Unified Memory swapping when running
/// multiple concurrent Xcode builds on a single Mac Studio / Mac mini Runner.
public actor HostResourceGovernor {
    private struct ActiveLease {
        var leaseID: UUID
        var projectLabel: String
        var assignedJobs: Int
        var acquiredAt: ContinuousClock.Instant
    }

    private var activeLeases: [UUID: ActiveLease] = [:]
    public let sharedStatCacheDir: URL
    private let staleLeaseTTL: Duration = .seconds(3600)

    public init(baseDirectory: URL) throws {
        self.sharedStatCacheDir = baseDirectory.appendingPathComponent("shared-stat-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedStatCacheDir, withIntermediateDirectories: true)
    }

    public func acquireSlot(request: SlotLeaseRequest) -> SlotLeaseResponse {
        reapStaleLeases()
        let hw = MacHardwareTelemetry.sample()
        let newConcurrentCount = activeLeases.count + 1

        // Weighted compute capacity: P-cores count 1.0x, E-cores count 0.65x for heavy Swift compilation
        let baseComputeSlots = max(2, hw.performanceCores + Int((Double(hw.efficiencyCores) * 0.65).rounded(.up)))

        // Thermal throttling factor: prevent thermal runaway on dense Mac mini / Mac Studio racks
        let thermalFactor: Double
        switch hw.thermalState {
        case .nominal: thermalFactor = 1.0
        case .fair: thermalFactor = 0.9
        case .serious: thermalFactor = 0.72
        case .critical: thermalFactor = 0.5
        @unknown default: thermalFactor = 0.85
        }

        // Memory ceiling: include unified APFS file-cache reclaimable headroom when a single build owns the host,
        // and enforce conservative per-worker RAM budgets when multiple tenant builds run concurrently.
        let effectiveMemoryMB = newConcurrentCount == 1
            ? max(hw.availableMemoryMB, Int(Double(hw.totalMemoryMB) * 0.65))
            : max(hw.availableMemoryMB, Int(Double(hw.totalMemoryMB) * 0.45))
        let memorySafeTotalWorkers = max(2, effectiveMemoryMB / 550)
        let targetComputeWorkers = newConcurrentCount == 1
            ? max(hw.totalPhysicalCores, Int((Double(baseComputeSlots) * 1.15 * thermalFactor).rounded()))
            : Int((Double(baseComputeSlots) * 1.15 * thermalFactor).rounded())
        let hostSafeTotalWorkers = max(2, min(targetComputeWorkers, memorySafeTotalWorkers))

        // Fairly partition host capacity across concurrent builds with slight over-subscription (1.2x)
        // because I/O and CAS cache hits leave gaps between active frontend compile bursts.
        let oversubscribedPool = newConcurrentCount == 1
            ? hostSafeTotalWorkers
            : Int((Double(hostSafeTotalWorkers) * 1.25).rounded(.up))
        var perBuildJobs = max(2, oversubscribedPool / newConcurrentCount)
        if let cap = request.requestedMaxJobs, cap > 0 {
            perBuildJobs = min(perBuildJobs, cap)
        }

        let leaseID = UUID()
        activeLeases[leaseID] = ActiveLease(
            leaseID: leaseID,
            projectLabel: request.projectLabel,
            assignedJobs: perBuildJobs,
            acquiredAt: .now
        )

        return SlotLeaseResponse(
            leaseID: leaseID,
            assignedJobs: perBuildJobs,
            activeConcurrentBuilds: activeLeases.count,
            sharedStatCacheDir: sharedStatCacheDir.path
        )
    }

    public func releaseSlot(leaseID: UUID) {
        activeLeases.removeValue(forKey: leaseID)
    }

    public func activeBuildCount() -> Int {
        reapStaleLeases()
        return activeLeases.count
    }

    private func reapStaleLeases() {
        let now = ContinuousClock.now
        activeLeases = activeLeases.filter { now - $0.value.acquiredAt < staleLeaseTTL }
    }
}

/// Instant APFS Copy-on-Write (`clonefile(2)`) workspace provisioner for running multiple isolated
/// concurrent CI builds on a single Mac Runner with zero disk duplication and <50ms checkout overhead.
public enum APFSWorkspaceCloner {
    public static func cloneDirectoryZeroCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        if Darwin.clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        let err = errno
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(err),
            userInfo: [NSLocalizedDescriptionKey: "APFS clonefile failed from \(source.path) to \(destination.path) (errno \(err))"]
        )
    }
}

/// Cross-process lock-free/flock adaptive thread allocator for Long-Pole WMO compilation targets.
/// Prevents `N * M` thread oversubscription during wide target waves while dynamically bursting all idle physical cores
/// onto the final 1–3 Long-Pole straggler modules at the tail of a 0%-cache cold build.
public struct AdaptiveCoreBalancer: Sendable {
    public struct ScopedTicket: Sendable {
        public let activeCompilers: Int
        public let recommendedThreads: Int
        fileprivate let slotFilePath: String
    }

    private let slotFilePath: String
    private let staleSeconds: Int64 = 180

    public init(slotFileURL: URL) {
        self.slotFilePath = slotFileURL.path
        try? FileManager.default.createDirectory(
            at: slotFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    public func acquireCompilerTicket(totalPhysicalCores: Int? = nil) -> ScopedTicket {
        let cores = max(2, totalPhysicalCores ?? MacHardwareTelemetry.sample().totalPhysicalCores)
        let active = mutateCounter(delta: 1)
        let recommended = Self.computeOptimalThreads(totalPhysicalCores: cores, activeCompilers: active)
        return ScopedTicket(
            activeCompilers: active,
            recommendedThreads: recommended,
            slotFilePath: slotFilePath
        )
    }

    public func releaseCompilerTicket(_ ticket: ScopedTicket) {
        _ = mutateCounter(delta: -1)
    }

    public func currentActiveCompilers() -> Int {
        mutateCounter(delta: 0)
    }

    /// Computes dynamic thread issue width:
    /// - 1 active Long-Pole straggler on 18-core Mac -> 18 threads (100% chip burst)
    /// - 2 active Long-Pole modules on 18-core Mac   -> 9 threads each
    /// - 9+ active modules in wide DAG wave          -> 2 threads each (eliminates context-switch thrashing)
    public static func computeOptimalThreads(totalPhysicalCores: Int, activeCompilers: Int) -> Int {
        let safeCores = max(2, totalPhysicalCores)
        let safeActive = max(1, activeCompilers)
        return max(2, min(safeCores, safeCores / safeActive))
    }

    private func mutateCounter(delta: Int32) -> Int {
        let fd = Darwin.open(slotFilePath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return 1 }
        defer { Darwin.close(fd) }

        var writeLock = Darwin.flock(
            l_start: 0,
            l_len: 0,
            l_pid: 0,
            l_type: Int16(F_WRLCK),
            l_whence: Int16(SEEK_SET)
        )
        guard Darwin.fcntl(fd, F_SETLKW, &writeLock) != -1 else { return 1 }
        defer {
            var unlock = Darwin.flock(
                l_start: 0,
                l_len: 0,
                l_pid: 0,
                l_type: Int16(F_UNLCK),
                l_whence: Int16(SEEK_SET)
            )
            _ = Darwin.fcntl(fd, F_SETLK, &unlock)
        }

        var buf = [Int64](repeating: 0, count: 2) // [0] = active count, [1] = unix timestamp
        let byteLen = MemoryLayout<Int64>.size * 2
        let readBytes = buf.withUnsafeMutableBytes { rawPtr -> Int in
            guard let base = rawPtr.baseAddress else { return 0 }
            return Darwin.pread(fd, base, byteLen, 0)
        }

        let now = Int64(Date().timeIntervalSince1970)
        var current: Int64 = 0
        if readBytes == byteLen {
            let lastEpoch = buf[1]
            if now - lastEpoch <= staleSeconds && buf[0] >= 0 {
                current = buf[0]
            }
        }

        if delta != 0 {
            current = max(0, current + Int64(delta))
            buf[0] = current
            buf[1] = now
            buf.withUnsafeBytes { rawPtr in
                if let base = rawPtr.baseAddress {
                    _ = Darwin.pwrite(fd, base, byteLen, 0)
                }
            }
        }
        return Int(max(delta > 0 ? 1 : 0, current))
    }
}
