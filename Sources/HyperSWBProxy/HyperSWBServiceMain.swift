// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol
import HyperDiagnostics
import HyperProjectConfig
import HyperStorageEngine

/// Zero-touch Xcode `SWBBuildService` transparent proxy executable (`hyperbuild-swb-service`).
/// Packaged inside `~/.hyperbuild/PlugIns/HyperSWBBuildService.bundle` and activated via `SWBBUILDSERVICE_BUNDLE_PATH`.
/// - Preserves 100% raw MessagePack binary frame fidelity between `Xcode.app` and Apple's native `SWBBuildService`
///   so Xcode beta/major MessagePack schema updates can never break builds.
/// - Auto-bootstraps `hyperbuild daemon`, injects `XCODE_XCCONFIG_FILE` (`HyperBuild.ide.xcconfig`),
///   and coordinates active Xcode IDE build sessions with `HostResourceGovernor` so concurrent background AI agents
///   yield CPU/RAM headroom automatically.
@main
struct HyperSWBServiceMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let realServicePath = resolveRealAppleSWBBuildServicePath()

        if args.contains("--verify-target") {
            if let realServicePath, FileManager.default.isExecutableFile(atPath: realServicePath) {
                print(realServicePath)
                Darwin.exit(0)
            } else {
                fputs("[hyperbuild-swb-service] Unable to locate Apple SWBBuildService binary.\n", stderr)
                Darwin.exit(1)
            }
        }

        guard let realServicePath, FileManager.default.isExecutableFile(atPath: realServicePath) else {
            fputs("[hyperbuild-swb-service] Fatal: Apple SWBBuildService not found.\n", stderr)
            Darwin.exit(1)
        }

        let socketPath = HyperPaths.defaultSocketPath
        let hyperbuildBin = resolveSiblingHyperbuildBinary()

        // Best-effort daemon auto-start and IDE xcconfig preparation (never block or break Xcode if anything fails)
        if let hyperbuildBin {
            let cfg = HyperResolvedConfig.load()
            try? await HyperBuildOrchestrator.ensureDaemonRunning(
                socketPath: socketPath,
                hyperbuildBinaryPath: hyperbuildBin,
                remoteHubArg: cfg.remoteHub,
                remoteToken: cfg.bearerToken,
                maxStorageGBArg: cfg.maxSizeGB.map { String($0) },
                l3DirArg: cfg.l3Dir,
                cacheMode: cfg.remoteHub != nil && cfg.cacheMode == .localOnly ? .readOnly : cfg.cacheMode
            )

            let ideConfigURL = HyperPaths.ideXCConfigURL
            let desiredContent = HyperBuildOrchestrator.generateIDEXCConfigContent(
                socketPath: socketPath,
                hyperbuildBinaryPath: hyperbuildBin
            )
            let existingContent = try? String(contentsOf: ideConfigURL, encoding: .utf8)
            if existingContent != desiredContent {
                try? FileManager.default.createDirectory(at: HyperPaths.xcodeDirectory, withIntermediateDirectories: true)
                try? desiredContent.write(to: ideConfigURL, atomically: true, encoding: .utf8)
            }
        }

        var childEnv = ProcessInfo.processInfo.environment
        // Strip proxy override keys so Apple's SWBBuildService never recursively spawns this proxy
        childEnv.removeValue(forKey: "SWBBUILDSERVICE_BUNDLE_PATH")
        childEnv.removeValue(forKey: "SWBBUILDSERVICE_PATH")
        childEnv.removeValue(forKey: "XCBBUILDSERVICE_BUNDLE_PATH")
        childEnv.removeValue(forKey: "XCBBUILDSERVICE_PATH")
        childEnv["HYPERBUILD_CAS_SOCKET"] = socketPath

        if childEnv["XCODE_XCCONFIG_FILE"] == nil,
           FileManager.default.fileExists(atPath: HyperPaths.ideXCConfigURL.path) {
            childEnv["XCODE_XCCONFIG_FILE"] = HyperPaths.ideXCConfigURL.path
        }

        let child = Process()
        child.executableURL = URL(fileURLWithPath: realServicePath)
        child.arguments = args
        child.environment = childEnv

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        child.standardInput = stdinPipe
        child.standardOutput = stdoutPipe
        child.standardError = FileHandle.standardError

        do {
            try child.run()
        } catch {
            fputs("[hyperbuild-swb-service] Failed to launch \(realServicePath): \(error.localizedDescription)\n", stderr)
            Darwin.exit(1)
        }

        let leaseTracker = GovernorSessionTracker(socketPath: socketPath)
        let buildStartMarker = Data("BUILD_START".utf8)
        let buildEndMarker = Data("BUILD_OPERATION_ENDED".utf8)

        // Bridge Xcode -> Real SWBBuildService (stdin -> childStdin) at raw byte speed
        let childInFD = stdinPipe.fileHandleForWriting.fileDescriptor
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
                if n <= 0 {
                    break
                }
                let slice = Data(buf[0 ..< n])
                if slice.range(of: buildStartMarker) != nil {
                    Task { await leaseTracker.notifyBuildStarted() }
                }
                var written = 0
                while written < n {
                    let w = buf.withUnsafeBytes { rawPtr -> Int in
                        guard let base = rawPtr.baseAddress else { return -1 }
                        return Darwin.write(childInFD, base.advanced(by: written), n - written)
                    }
                    if w <= 0 { break }
                    written += w
                }
                if written < n { break }
            }
            Darwin.close(childInFD)
        }

        // Bridge Real SWBBuildService -> Xcode (childStdout -> stdout) at raw byte speed
        let childOutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                var buf = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let n = Darwin.read(childOutFD, &buf, buf.count)
                    if n <= 0 {
                        break
                    }
                    let slice = Data(buf[0 ..< n])
                    if slice.range(of: buildEndMarker) != nil {
                        Task { await leaseTracker.releaseIfHeld() }
                    }
                    var written = 0
                    while written < n {
                        let w = buf.withUnsafeBytes { rawPtr -> Int in
                            guard let base = rawPtr.baseAddress else { return -1 }
                            return Darwin.write(STDOUT_FILENO, base.advanced(by: written), n - written)
                        }
                        if w <= 0 { break }
                        written += w
                    }
                    if written < n { break }
                }
                continuation.resume()
            }
        }

        child.waitUntilExit()
        await leaseTracker.releaseIfHeld()
        Darwin.exit(child.terminationStatus)
    }

    private static func resolveRealAppleSWBBuildServicePath() -> String? {
        let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        var developerDirs: [String] = []

        if let envDev = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !envDev.isEmpty {
            developerDirs.append(envDev)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        proc.arguments = ["-p"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let selected = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !selected.isEmpty {
                developerDirs.append(selected)
            }
        }
        developerDirs.append("/Applications/Xcode.app/Contents/Developer")

        for devDir in developerDirs {
            // devDir is typically /Applications/Xcode.app/Contents/Developer -> Contents is parent
            let contentsURL = URL(fileURLWithPath: devDir).deletingLastPathComponent()
            let candidates = [
                contentsURL.appendingPathComponent("SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService").path,
                contentsURL.appendingPathComponent("SharedFrameworks/XCBuild.framework/Versions/A/PlugIns/XCBBuildService.bundle/Contents/MacOS/XCBBuildService").path
            ]
            for c in candidates {
                let resolved = URL(fileURLWithPath: c).resolvingSymlinksInPath().path
                if resolved != selfPath && FileManager.default.isExecutableFile(atPath: resolved) {
                    return resolved
                }
            }
        }
        return nil
    }

    private static func resolveSiblingHyperbuildBinary() -> String? {
        if let envBin = ProcessInfo.processInfo.environment["HYPERBUILD_BIN"],
           FileManager.default.isExecutableFile(atPath: envBin) {
            return envBin
        }
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let sibling = selfURL.deletingLastPathComponent().appendingPathComponent("hyperbuild").path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        for candidate in ["/opt/homebrew/bin/hyperbuild", "/usr/local/bin/hyperbuild"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

/// Asynchronous non-blocking governor lease tracker for Xcode IDE active build sessions.
private actor GovernorSessionTracker {
    private let socketPath: String
    private var activeLeaseID: UUID?
    private var requestInFlight = false

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func notifyBuildStarted() async {
        if activeLeaseID != nil || requestInFlight {
            return
        }
        requestInFlight = true
        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))
        if let reqData = try? JSONEncoder().encode(SlotLeaseRequest(projectLabel: "Xcode-IDE")),
           let respData = try? await client.unaryCall(path: HyperGRPCPath.controlAcquireSlot, requestProtobuf: reqData, timeoutSeconds: 2),
           let lease = try? JSONDecoder().decode(SlotLeaseResponse.self, from: respData) {
            activeLeaseID = lease.leaseID
        }
        requestInFlight = false
        await client.shutdown()
    }

    func releaseIfHeld() async {
        guard let leaseID = activeLeaseID else { return }
        activeLeaseID = nil
        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))
        if let reqData = try? JSONEncoder().encode(SlotReleaseRequest(leaseID: leaseID)) {
            _ = try? await client.unaryCall(path: HyperGRPCPath.controlReleaseSlot, requestProtobuf: reqData, timeoutSeconds: 2)
        }
        await client.shutdown()
    }
}
