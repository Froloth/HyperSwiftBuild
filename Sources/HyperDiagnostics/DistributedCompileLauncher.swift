// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Darwin
import Foundation
import HyperCASProtocol
import HyperDistributedMesh
import HyperHostGovernor
import HyperProjectConfig
import HyperStorageEngine

/// Compiler launcher powering both:
/// 1. **Single-Mac Adaptive Core Bursting** (`--adaptive-threads`): dynamically scales `-num-threads` on Long-Pole WMO Swift targets
///    using `AdaptiveCoreBalancer` so idle physical cores burst onto straggler modules at the tail of a 0%-cache cold build.
/// 2. **Multi-Mac Distributed Compilation / RBE** (`--distributed`): bundles hermetic Clang (`-E -frewrite-includes`) and standalone Swift
///    compilation units into content-addressed `RemoteCompileSpec` actions and dispatches them across peer Mac Runner nodes via `HyperCASServer`.
public enum DistributedCompileLauncher {
    public struct Options: Sendable {
        public var socketPath: String
        public var slotFileURL: URL
        public var adaptiveThreads: Bool
        public var distributed: Bool
        public var compilerPath: String
        public var compilerArgs: [String]

        public init(
            socketPath: String = HyperPaths.defaultSocketPath,
            slotFileURL: URL = HyperPaths.adaptiveCoresSlotURL,
            adaptiveThreads: Bool = false,
            distributed: Bool = false,
            compilerPath: String,
            compilerArgs: [String]
        ) {
            self.socketPath = socketPath
            self.slotFileURL = slotFileURL
            self.adaptiveThreads = adaptiveThreads
            self.distributed = distributed
            self.compilerPath = compilerPath
            self.compilerArgs = compilerArgs
        }
    }

    public static func execute(_ options: Options) async -> Int32 {
        let compilerBasename = URL(fileURLWithPath: options.compilerPath).lastPathComponent.lowercased()
        let isSwift = compilerBasename.contains("swift")
        let isClang = compilerBasename.contains("clang") || compilerBasename == "cc" || compilerBasename == "c++"

        // 1. Attempt distributed compilation across RBE mesh / CAS action cache when `--distributed` is active
        if options.distributed && FileManager.default.fileExists(atPath: options.socketPath) {
            if isClang, let code = try? await tryDistributedClangCompile(options: options) {
                return code
            }
            if isSwift, let code = try? await tryDistributedSwiftCompile(options: options) {
                return code
            }
        }

        // 2. Local execution with Adaptive Core Bursting for WMO Long-Pole targets
        let balancer = AdaptiveCoreBalancer(slotFileURL: options.slotFileURL)
        let shouldBalance = options.adaptiveThreads && (isSwift || isClang)
        let ticket = shouldBalance ? balancer.acquireCompilerTicket() : nil
        defer {
            if let ticket {
                balancer.releaseCompilerTicket(ticket)
            }
        }

        var finalArgs = options.compilerArgs
        if isSwift, let ticket, isWholeModuleSwiftInvocation(finalArgs) {
            finalArgs = injectAdaptiveSwiftThreads(args: finalArgs, recommendedThreads: ticket.recommendedThreads)
        }

        return runLocalCompiler(executable: options.compilerPath, arguments: finalArgs)
    }

    // MARK: - Adaptive WMO Thread Injection

    public static func isWholeModuleSwiftInvocation(_ args: [String]) -> Bool {
        guard !args.contains("-frontend"), !args.contains("-scan-dependencies") else {
            return false
        }
        return args.contains("-whole-module-optimization") || args.contains("-wmo")
    }

    public static func injectAdaptiveSwiftThreads(args: [String], recommendedThreads: Int) -> [String] {
        // Do not inject -num-threads if this is only a driver version/help/print-target-info query
        let metadataFlags: Set<String> = ["-version", "--version", "-help", "-print-target-info", "-emit-supported-features"]
        if !metadataFlags.isDisjoint(with: args) {
            return args
        }
        var updated = args
        if let idx = updated.firstIndex(of: "-num-threads"), idx + 1 < updated.count {
            updated[idx + 1] = "\(recommendedThreads)"
        } else {
            updated.append(contentsOf: ["-num-threads", "\(recommendedThreads)"])
        }
        return updated
    }

    // MARK: - Distributed Clang (`C_COMPILER_LAUNCHER`) RBE Path

    private static let supportedClangExts: Set<String> = ["c", "cc", "cpp", "cxx", "m", "mm"]

    private static func tryDistributedClangCompile(options: Options) async throws -> Int32? {
        let args = options.compilerArgs
        guard args.contains("-c"),
              let outIdx = args.firstIndex(of: "-o"),
              outIdx + 1 < args.count else {
            return nil
        }

        // Skip multi-arch lipo invocations, PCH generation, or explicit index-store/cas-plugin invocations where local CAS plugin already handles it
        let archCount = args.enumerated().filter { $0.element == "-arch" }.count
        if archCount > 1 { return nil }
        if args.contains("-emit-pch") || args.contains("-fsyntax-only") || args.contains("-E") {
            return nil
        }

        let outputObjPath = args[outIdx + 1]
        guard outputObjPath.hasSuffix(".o") else { return nil }

        // Identify single source file input
        var sourceInputPath: String?
        var skipNext = false
        let flagsWithValue: Set<String> = [
            "-o", "-arch", "-target", "-isysroot", "-I", "-F", "-iquote", "-isystem",
            "-include", "-MF", "-MT", "-MQ", "-x", "-ivfsoverlay", "-fmodule-map-file",
            "-index-store-path", "-serialize-diagnostics", "-working-directory"
        ]
        for arg in args {
            if skipNext {
                skipNext = false
                continue
            }
            if flagsWithValue.contains(arg) {
                skipNext = true
                continue
            }
            if arg.hasPrefix("-") { continue }
            let ext = URL(fileURLWithPath: arg).pathExtension.lowercased()
            if supportedClangExts.contains(ext) && FileManager.default.fileExists(atPath: arg) {
                if sourceInputPath != nil {
                    return nil // multiple source files in one clang command -> fallback local
                }
                sourceInputPath = arg
            }
        }
        guard let srcPath = sourceInputPath else { return nil }
        let srcExt = URL(fileURLWithPath: srcPath).pathExtension.lowercased()

        // Run fast local preprocessor (`-E -frewrite-includes`) so headers/macros & `.d` dependency file are resolved locally
        var preprocessArgs: [String] = []
        var codegenArgs: [String] = ["-Wno-unused-command-line-argument"]
        var targetTriple = "arm64-apple-macosx"
        var i = 0
        while i < args.count {
            let a = args[i]
            switch a {
            case "-c":
                i += 1
            case "-o" where i + 1 < args.count:
                i += 2
            case "-serialize-diagnostics" where i + 1 < args.count:
                i += 2
            case "-index-store-path" where i + 1 < args.count:
                // IndexStore relies on local DerivedData; if index store is explicitly requested, prefer local compile
                return nil
            case "-arch" where i + 1 < args.count:
                let arch = args[i + 1]
                preprocessArgs.append(contentsOf: ["-arch", arch])
                codegenArgs.append(contentsOf: ["-arch", arch])
                targetTriple = "\(arch)-apple-darwin"
                i += 2
            case "-target" where i + 1 < args.count:
                let tgt = args[i + 1]
                preprocessArgs.append(contentsOf: ["-target", tgt])
                codegenArgs.append(contentsOf: ["-target", tgt])
                targetTriple = tgt
                i += 2
            case "-isysroot" where i + 1 < args.count:
                let sysroot = args[i + 1]
                preprocessArgs.append(contentsOf: ["-isysroot", sysroot])
                if let sdkName = inferSDKShortName(fromSysroot: sysroot) {
                    codegenArgs.append(contentsOf: ["-isysroot", "/^sdk:\(sdkName)"])
                }
                i += 2
            case "-I", "-F", "-iquote", "-isystem", "-include", "-ivfsoverlay":
                if i + 1 < args.count {
                    preprocessArgs.append(contentsOf: [a, args[i + 1]])
                    i += 2
                } else {
                    i += 1
                }
            case "-MMD", "-MD":
                preprocessArgs.append(a)
                i += 1
            case "-MF", "-MT", "-MQ":
                if i + 1 < args.count {
                    preprocessArgs.append(contentsOf: [a, args[i + 1]])
                    i += 2
                } else {
                    i += 1
                }
            default:
                if a == srcPath {
                    preprocessArgs.append(srcPath)
                } else if a.hasPrefix("-I") || a.hasPrefix("-F") || a.hasPrefix("-D") || a.hasPrefix("-U") {
                    preprocessArgs.append(a)
                } else if a.hasPrefix("-fmodules") || a.hasPrefix("-fmodule-cache-path") || a.hasPrefix("-fmodule-map-file") {
                    // Explicit/implicit module maps cannot be rewritten inline cleanly -> fallback to local explicit-module CAS
                    return nil
                } else {
                    preprocessArgs.append(a)
                    codegenArgs.append(a)
                }
                i += 1
            }
        }

        preprocessArgs.append(contentsOf: ["-E", "-frewrite-includes"])

        let prepProc = Process()
        prepProc.executableURL = URL(fileURLWithPath: options.compilerPath)
        prepProc.arguments = preprocessArgs
        let prepOut = Pipe()
        prepProc.standardOutput = prepOut
        prepProc.standardError = FileHandle.nullDevice
        try prepProc.run()
        let preprocessedData = prepOut.fileHandleForReading.readDataToEndOfFile()
        prepProc.waitUntilExit()

        guard prepProc.terminationStatus == 0, !preprocessedData.isEmpty else {
            return nil
        }

        let isCXX = URL(fileURLWithPath: options.compilerPath).lastPathComponent.contains("++") ||
            srcExt == "cpp" || srcExt == "cc" || srcExt == "cxx" || srcExt == "mm"
        let compilerKind = isCXX ? "clang++" : "clang"
        let virtualInputRel = "input/tu.\(srcExt)"
        let virtualOutputRel = "out/result.o"
        let finalRemoteArgs = codegenArgs + ["-c", "/^ws/\(virtualInputRel)", "-o", "/^ws/\(virtualOutputRel)"]

        // Compute content-addressed actionKey
        var hasher = SHA256()
        hasher.update(data: Data("hb-rbe-clang-v1:\(compilerKind):\(targetTriple):".utf8))
        for arg in finalRemoteArgs {
            hasher.update(data: Data("\(arg)\0".utf8))
        }
        let tuDigest = SHA256.hash(data: preprocessedData)
        hasher.update(data: Data(tuDigest))
        let actionKey = Data(hasher.finalize())

        let client = HyperGRPCClient(endpoint: .unixSocket(options.socketPath))
        defer {
            Task { await client.shutdown() }
        }

        var inlineInputs: [String: Data] = [:]
        var casInputs: [String: CASDataID] = [:]
        if preprocessedData.count <= 262_144 {
            inlineInputs[virtualInputRel] = preprocessedData
        } else {
            let saveRaw = try await client.unaryCall(
                path: HyperGRPCPath.casSave,
                requestProtobuf: CASSaveRequest(data: CASBlob(blob: CASBytes(contents: .data(preprocessedData)))).encodeProto()
            )
            let saveResp = try CASSaveResponse.decodeProto(saveRaw)
            guard case .casID(let id) = saveResp.contents else { return nil }
            casInputs[virtualInputRel] = id
        }

        let spec = RemoteCompileSpec(
            actionKey: actionKey,
            moduleName: URL(fileURLWithPath: srcPath).deletingPathExtension().lastPathComponent,
            targetTriple: targetTriple,
            compilerKind: compilerKind,
            compilerArguments: finalRemoteArgs,
            inputCASObjects: casInputs,
            inlineInputBlobs: inlineInputs,
            expectedOutputs: [virtualOutputRel]
        )

        let reqData = try JSONEncoder().encode(spec)
        let respData = try await client.unaryCall(
            path: HyperGRPCPath.controlDistributedCompile,
            requestProtobuf: reqData,
            timeoutSeconds: 180
        )
        let result = try JSONDecoder().decode(RemoteCompileResult.self, from: respData)

        if !result.diagnosticsText.isEmpty {
            FileHandle.standardError.write(Data(result.diagnosticsText.utf8))
        }
        guard result.exitCode == 0, let kv = result.outputKV else {
            return nil // Fallback cleanly to local compiler on non-zero RBE error
        }

        let outURL = URL(fileURLWithPath: outputObjPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let inlineObj = kv.entries["blob:\(virtualOutputRel)"] {
            try inlineObj.write(to: outURL, options: .atomic)
            return 0
        }
        if let casIDBytes = kv.entries["cas:\(virtualOutputRel)"] {
            let loadRaw = try await client.unaryCall(
                path: HyperGRPCPath.casLoad,
                requestProtobuf: CASLoadRequest(casID: CASDataID(id: casIDBytes), writeToDisk: true).encodeProto()
            )
            let loadResp = try CASLoadResponse.decodeProto(loadRaw)
            if loadResp.outcome == .success, case .data(let blob) = loadResp.contents {
                switch blob.blob.contents {
                case .filePath(let staged):
                    if FileManager.default.fileExists(atPath: outURL.path) {
                        try? FileManager.default.removeItem(at: outURL)
                    }
                    if Darwin.clonefile(staged, outURL.path, 0) != 0 {
                        try FileManager.default.copyItem(atPath: staged, toPath: outURL.path)
                    }
                    try? FileManager.default.removeItem(atPath: staged)
                    return 0
                case .data(let raw):
                    try raw.write(to: outURL, options: .atomic)
                    return 0
                case .none:
                    break
                }
            }
        }
        return nil
    }

    // MARK: - Distributed Swift (`SWIFT_EXEC`) RBE Path for Standalone Hermetic Modules

    private static func tryDistributedSwiftCompile(options: Options) async throws -> Int32? {
        let args = options.compilerArgs
        guard (args.contains("-c") || args.contains("-emit-object")),
              let outIdx = args.firstIndex(of: "-o"),
              outIdx + 1 < args.count else {
            return nil
        }
        // Defer complex Xcode response-file / supplementary file-map / local index-store jobs to integrated local CAS + Adaptive WMO
        if args.contains(where: { $0.hasPrefix("@") }) ||
           args.contains("-output-file-map") ||
           args.contains("-index-store-path") ||
           args.contains("-import-objc-header") {
            return nil
        }

        let outputObjPath = args[outIdx + 1]
        guard outputObjPath.hasSuffix(".o") else { return nil }

        var swiftSources: [String] = []
        var remoteArgs: [String] = []
        var moduleName = "SwiftUnit"
        var targetTriple = "arm64-apple-macosx"
        var inlineInputs: [String: Data] = [:]

        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-o" && i + 1 < args.count {
                i += 2
                continue
            }
            if a == "-module-name" && i + 1 < args.count {
                moduleName = args[i + 1]
                remoteArgs.append(contentsOf: [a, moduleName])
                i += 2
                continue
            }
            if a == "-target" && i + 1 < args.count {
                targetTriple = args[i + 1]
                remoteArgs.append(contentsOf: [a, targetTriple])
                i += 2
                continue
            }
            if a == "-sdk" && i + 1 < args.count {
                if let sdkShort = inferSDKShortName(fromSysroot: args[i + 1]) {
                    remoteArgs.append(contentsOf: ["-sdk", "/^sdk:\(sdkShort)"])
                }
                i += 2
                continue
            }
            if a == "-I" || a == "-F" {
                // External local search paths require local filesystem -> let local Adaptive WMO handle it
                return nil
            }
            if !a.hasPrefix("-") && a.hasSuffix(".swift") && FileManager.default.fileExists(atPath: a) {
                let idx = swiftSources.count
                let rel = "src/s\(idx)_\(URL(fileURLWithPath: a).lastPathComponent)"
                let data = try Data(contentsOf: URL(fileURLWithPath: a))
                inlineInputs[rel] = data
                swiftSources.append(a)
                remoteArgs.append("/^ws/\(rel)")
                i += 1
                continue
            }
            remoteArgs.append(a)
            i += 1
        }

        guard !swiftSources.isEmpty else { return nil }
        let virtualOut = "out/module.o"
        remoteArgs.append(contentsOf: ["-o", "/^ws/\(virtualOut)"])

        var hasher = SHA256()
        hasher.update(data: Data("hb-rbe-swift-v1:\(moduleName):\(targetTriple):".utf8))
        for arg in remoteArgs {
            hasher.update(data: Data("\(arg)\0".utf8))
        }
        for key in inlineInputs.keys.sorted() {
            if let d = inlineInputs[key] {
                hasher.update(data: Data(SHA256.hash(data: d)))
            }
        }
        let actionKey = Data(hasher.finalize())

        let client = HyperGRPCClient(endpoint: .unixSocket(options.socketPath))
        defer {
            Task { await client.shutdown() }
        }

        let spec = RemoteCompileSpec(
            actionKey: actionKey,
            moduleName: moduleName,
            targetTriple: targetTriple,
            compilerKind: "swiftc",
            compilerArguments: remoteArgs,
            inlineInputBlobs: inlineInputs,
            expectedOutputs: [virtualOut]
        )

        let respData = try await client.unaryCall(
            path: HyperGRPCPath.controlDistributedCompile,
            requestProtobuf: try JSONEncoder().encode(spec),
            timeoutSeconds: 180
        )
        let result = try JSONDecoder().decode(RemoteCompileResult.self, from: respData)
        guard result.exitCode == 0, let kv = result.outputKV else { return nil }

        let outURL = URL(fileURLWithPath: outputObjPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let inlineObj = kv.entries["blob:\(virtualOut)"] {
            try inlineObj.write(to: outURL, options: .atomic)
            return 0
        }
        return nil
    }

    private static func inferSDKShortName(fromSysroot path: String) -> String? {
        let lower = path.lowercased()
        if lower.contains("iphonesimulator") { return "iphonesimulator" }
        if lower.contains("iphoneos") { return "iphoneos" }
        if lower.contains("macosx") { return "macosx" }
        if lower.contains("appletvsimulator") { return "appletvsimulator" }
        if lower.contains("appletvos") { return "appletvos" }
        if lower.contains("watchsimulator") { return "watchsimulator" }
        if lower.contains("watchos") { return "watchos" }
        if lower.contains("xrsimulator") { return "xrsimulator" }
        if lower.contains("xros") { return "xros" }
        return nil
    }

    private static func runLocalCompiler(executable: String, arguments: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardOutput = FileHandle.standardOutput
        proc.standardError = FileHandle.standardError
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            fputs("[hyperbuild:compile-launcher] Failed to exec \(executable): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
