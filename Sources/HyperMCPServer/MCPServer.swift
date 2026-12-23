// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol
import HyperDiagnostics
import HyperHostGovernor
import HyperProjectConfig
import HyperStorageEngine

/// Built-in Model Context Protocol (MCP) stdio server exposing `HyperSwiftBuild` as an Agent-Native build engine
/// for Claude Code, Codex, Antigravity, Cursor, Windsurf, Zed, OpenCode, and Paseo.
/// Supports both newline-delimited JSON-RPC 2.0 (MCP standard stdio) and `Content-Length` framed JSON-RPC 2.0.
public final class HyperMCPServer: @unchecked Sendable {
    public enum WireFraming: Sendable {
        case newlineDelimited
        case contentLength
    }

    private let defaultSocketPath: String
    private let hyperbuildBinaryPath: String

    public init(
        defaultSocketPath: String = HyperPaths.defaultSocketPath,
        hyperbuildBinaryPath: String = CommandLine.arguments.first ?? "/usr/local/bin/hyperbuild"
    ) {
        self.defaultSocketPath = defaultSocketPath
        self.hyperbuildBinaryPath = hyperbuildBinaryPath
    }

    public func runStdioLoop() async {
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput

        while let (messageData, framing) = Self.readNextMessage(from: input) {
            if let responseData = await handleMessageData(messageData) {
                Self.writeMessage(responseData, framing: framing, to: output)
            }
        }
    }

    public func handleMessageData(_ data: Data) async -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let method = json["method"] as? String else {
            return nil
        }

        let requestID = json["id"]
        let params = (json["params"] as? [String: Any]) ?? [:]

        switch method {
        case "initialize":
            let clientProto = (params["protocolVersion"] as? String) ?? "2024-11-05"
            let result: [String: Any] = [
                "protocolVersion": clientProto,
                "capabilities": [
                    "tools": [
                        "listChanged": false
                    ]
                ],
                "serverInfo": [
                    "name": "hyperbuild",
                    "version": "0.5.0"
                ]
            ]
            return encodeResult(id: requestID, result: result)

        case "notifications/initialized", "initialized":
            return nil

        case "ping":
            return encodeResult(id: requestID, result: [:] as [String: Any])

        case "tools/list":
            return encodeResult(id: requestID, result: ["tools": Self.toolDefinitions()])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return encodeError(id: requestID, code: -32602, message: "Missing required parameter 'name'")
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let (text, isError) = await executeTool(name: toolName, arguments: args)
            let result: [String: Any] = [
                "content": [
                    [
                        "type": "text",
                        "text": text
                    ]
                ],
                "isError": isError
            ]
            return encodeResult(id: requestID, result: result)

        default:
            if requestID != nil {
                return encodeError(id: requestID, code: -32601, message: "Method not found: \(method)")
            }
            return nil
        }
    }

    // MARK: - Tool Execution

    private func executeTool(name: String, arguments: [String: Any]) async -> (text: String, isError: Bool) {
        switch name {
        case "hyperbuild_build":
            return await runBuildOrTestTool(action: "build", arguments: arguments)

        case "hyperbuild_test":
            return await runBuildOrTestTool(action: "test", arguments: arguments)

        case "hyperbuild_impact_scan":
            return runImpactScanTool(arguments: arguments)

        case "hyperbuild_sandbox_clone":
            return runSandboxCloneTool(arguments: arguments)

        case "hyperbuild_discover":
            return runDiscoverTool(arguments: arguments)

        case "hyperbuild_telemetry":
            return await runTelemetryTool(arguments: arguments)

        case "hyperbuild_warmup":
            return await runWarmupTool(arguments: arguments)

        default:
            return ("Unknown tool '\(name)'.", true)
        }
    }

    private func runBuildOrTestTool(action: String, arguments: [String: Any]) async -> (String, Bool) {
        let dirPath = (arguments["directory"] as? String) ?? FileManager.default.currentDirectoryPath
        let workingDir = URL(fileURLWithPath: dirPath, isDirectory: true)
        var passthrough: [String] = []

        if let ws = arguments["workspace"] as? String, !ws.isEmpty {
            passthrough.append(contentsOf: ["-workspace", ws])
        } else if let proj = arguments["project"] as? String, !proj.isEmpty {
            passthrough.append(contentsOf: ["-project", proj])
        }
        if let scheme = arguments["scheme"] as? String, !scheme.isEmpty {
            passthrough.append(contentsOf: ["-scheme", scheme])
        }
        if let dest = arguments["destination"] as? String, !dest.isEmpty {
            passthrough.append(contentsOf: ["-destination", dest])
        }
        if let target = arguments["target"] as? String, !target.isEmpty {
            passthrough.append(contentsOf: ["-target", target])
        }
        if (arguments["clean"] as? Bool) == true {
            passthrough.append("clean")
        }
        if let extra = arguments["extra_args"] as? [String] {
            passthrough.append(contentsOf: extra)
        }
        if action == "build" && !passthrough.isEmpty && !passthrough.contains("build") && !passthrough.contains("archive") {
            passthrough.append("build")
        }

        let onlyTesting = (arguments["only_testing"] as? [String]) ?? []
        let skipTesting = (arguments["skip_testing"] as? [String]) ?? []
        let fastCold = arguments["fast_cold"] as? Bool

        let opts = HyperBuildRequestOptions(
            action: action,
            socketPath: defaultSocketPath,
            workingDirectory: workingDir,
            requestedProfile: fastCold == true ? .fast : .agent,
            outputFormat: .agent,
            fastColdOverride: fastCold,
            onlyTesting: onlyTesting,
            skipTesting: skipTesting,
            passthroughArgs: passthrough,
            hyperbuildBinaryPath: hyperbuildBinaryPath,
            quietSubprocessOutput: true
        )

        do {
            let report = try await HyperBuildOrchestrator.execute(opts)
            let summary = HyperDiagnosticsRenderer.renderAgentSummary(report: report)
            return (summary, !report.succeeded)
        } catch {
            return ("[hyperbuild:mcp] Execution error: \(error.localizedDescription)", true)
        }
    }

    private func runImpactScanTool(arguments: [String: Any]) -> (String, Bool) {
        let paths = (arguments["paths"] as? [String]) ?? []
        let baselines = (arguments["baseline_signatures"] as? [String: String]) ?? [:]
        guard !paths.isEmpty else {
            return ("Parameter 'paths' must contain at least one file or module directory path.", true)
        }

        var entries: [[String: Any]] = []
        var anySignatureChanged = false

        for rawPath in paths {
            do {
                let scan = try SignatureCutoffScanner.scan(path: URL(fileURLWithPath: rawPath))
                let baseline = baselines[rawPath] ?? baselines[scan.targetPath]
                let sigChanged: Bool? = baseline.map { $0 != scan.apiSignatureHashHex }
                if sigChanged == true {
                    anySignatureChanged = true
                }
                var item: [String: Any] = [
                    "path": scan.targetPath,
                    "swiftFileCount": scan.swiftFileCount,
                    "apiSignatureHashHex": scan.apiSignatureHashHex,
                    "fullSourceHashHex": scan.fullSourceHashHex,
                    "scanDurationMs": scan.scanDurationMilliseconds
                ]
                if let sigChanged {
                    item["signatureChanged"] = sigChanged
                    item["recommendation"] = sigChanged
                        ? "Public/internal API signature changed: rebuild downstream dependent modules & tests."
                        : "Body-only edit (early-cutoff): downstream dependent modules do NOT need recompilation."
                }
                entries.append(item)
            } catch {
                return ("Signature scan failed for '\(rawPath)': \(error.localizedDescription)", true)
            }
        }

        let payload: [String: Any] = [
            "scannedTargets": entries,
            "anyDownstreamRebuildRequired": baselines.isEmpty ? NSNull() : anySignatureChanged
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else {
            return ("Failed to serialize impact scan result.", true)
        }
        return (String(decoding: data, as: UTF8.self), false)
    }

    private func runSandboxCloneTool(arguments: [String: Any]) -> (String, Bool) {
        guard let srcRaw = arguments["source_dir"] as? String,
              let dstRaw = arguments["destination_dir"] as? String,
              !srcRaw.isEmpty, !dstRaw.isEmpty else {
            return ("Both 'source_dir' and 'destination_dir' are required.", true)
        }
        let srcURL = URL(fileURLWithPath: srcRaw).standardizedFileURL
        let dstURL = URL(fileURLWithPath: dstRaw).standardizedFileURL
        let start = ContinuousClock.now
        do {
            try APFSWorkspaceCloner.cloneDirectoryZeroCopy(from: srcURL, to: dstURL)
            let elapsed = ContinuousClock.now - start
            let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
            let resp: [String: Any] = [
                "sourceDir": srcURL.path,
                "sandboxDir": dstURL.path,
                "cloneDurationMs": (ms * 100).rounded() / 100,
                "casSharing": "100% shared via /^ws and /^dd prefix mappings"
            ]
            let data = try JSONSerialization.data(withJSONObject: resp, options: [.prettyPrinted, .sortedKeys])
            return (String(decoding: data, as: UTF8.self), false)
        } catch {
            return ("APFS zero-copy clone failed: \(error.localizedDescription)", true)
        }
    }

    private func runDiscoverTool(arguments: [String: Any]) -> (String, Bool) {
        let dirPath = (arguments["directory"] as? String) ?? FileManager.default.currentDirectoryPath
        let includeSims = (arguments["include_simulators"] as? Bool) ?? true
        let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
        guard let summary = WorkspaceDiscovery.inspect(directory: dirURL, includeSimulators: includeSims) else {
            return ("No .xcworkspace, .xcodeproj, or Package.swift found in \(dirURL.standardizedFileURL.path).", true)
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(summary) else {
            return ("Failed to encode discovery summary.", true)
        }
        return (String(decoding: data, as: UTF8.self), false)
    }

    private func runTelemetryTool(arguments: [String: Any]) async -> (String, Bool) {
        let sock = (arguments["socket_path"] as? String) ?? defaultSocketPath
        if let snap = try? await HyperBuildOrchestrator.fetchStats(endpoint: .unixSocket(sock)) {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(snap) {
                return (String(decoding: data, as: UTF8.self), false)
            }
        }
        let hw = MacHardwareTelemetry.sample()
        let fallback: [String: Any] = [
            "daemonRunning": false,
            "socketPath": sock,
            "totalPhysicalCores": hw.totalPhysicalCores,
            "performanceCores": hw.performanceCores,
            "efficiencyCores": hw.efficiencyCores,
            "availableMemoryMB": hw.availableMemoryMB,
            "thermalState": hw.thermalDescription
        ]
        let data = (try? JSONSerialization.data(withJSONObject: fallback, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
        return (String(decoding: data, as: UTF8.self), false)
    }

    private func runWarmupTool(arguments: [String: Any]) async -> (String, Bool) {
        let dirPath = (arguments["directory"] as? String) ?? FileManager.default.currentDirectoryPath
        let platforms = (arguments["platforms"] as? [String]) ?? []
        let sdkOnly = (arguments["sdk_only"] as? Bool) ?? false
        let opts = WarmupOptions(
            workingDirectory: URL(fileURLWithPath: dirPath, isDirectory: true),
            socketPath: defaultSocketPath,
            hyperbuildBinaryPath: hyperbuildBinaryPath,
            platforms: platforms,
            sdkOnly: sdkOnly,
            resolveDependencies: !sdkOnly,
            quiet: true
        )
        do {
            let report = try await HyperToolchainWarmup.execute(opts)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try enc.encode(report)
            return (String(decoding: data, as: UTF8.self), false)
        } catch {
            return ("[hyperbuild:mcp] Warmup failed: \(error.localizedDescription)", true)
        }
    }

    // MARK: - Tool Schemas

    public static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "hyperbuild_build",
                "description": "Accelerated Xcode (.xcworkspace/.xcodeproj) or SwiftPM (Package.swift) build using HyperSwiftBuild LLVM CAS, HostResourceGovernor concurrency slot leasing, and token-efficient structured compiler diagnostics.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "directory": ["type": "string", "description": "Project root directory (defaults to current working directory)."],
                        "workspace": ["type": "string", "description": "Optional .xcworkspace path."],
                        "project": ["type": "string", "description": "Optional .xcodeproj path."],
                        "scheme": ["type": "string", "description": "Optional Xcode scheme name."],
                        "destination": ["type": "string", "description": "Optional destination (e.g. 'generic/platform=iOS Simulator')."],
                        "target": ["type": "string", "description": "Optional specific target name."],
                        "clean": ["type": "boolean", "description": "Run clean before building."],
                        "fast_cold": ["type": "boolean", "description": "Enable fast-cold verification mode (bypasses dsymutil, AppIntents scan, and ld deduplication on 0%-cache first builds)."],
                        "extra_args": ["type": "array", "items": ["type": "string"], "description": "Extra xcodebuild or swift build flags."]
                    ]
                ]
            ],
            [
                "name": "hyperbuild_test",
                "description": "Run accelerated XCTest or Swift Testing suites via HyperSwiftBuild and return concise failure locations and assertions.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "directory": ["type": "string", "description": "Project root directory."],
                        "scheme": ["type": "string", "description": "Xcode test scheme."],
                        "destination": ["type": "string", "description": "Simulator or macOS destination."],
                        "only_testing": ["type": "array", "items": ["type": "string"], "description": "Test identifiers/filters to run (e.g. ['MyAppTests/PaymentTests/testCheckout'])."],
                        "skip_testing": ["type": "array", "items": ["type": "string"], "description": "Test identifiers to skip."],
                        "extra_args": ["type": "array", "items": ["type": "string"]]
                    ]
                ]
            ],
            [
                "name": "hyperbuild_impact_scan",
                "description": "Scan Swift module files/directories (<10ms) using Rattle-style SignatureCutoffScanner to check whether API signatures changed or if edits are body-only (early-cutoff).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "paths": ["type": "array", "items": ["type": "string"], "description": "File or module directory paths to scan."],
                        "baseline_signatures": ["type": "object", "additionalProperties": ["type": "string"], "description": "Optional map of path -> previous apiSignatureHashHex."]
                    ],
                    "required": ["paths"]
                ]
            ],
            [
                "name": "hyperbuild_sandbox_clone",
                "description": "Create an instant (<5ms, 0 extra disk bytes) APFS Copy-on-Write workspace sandbox for parallel subagents with 100% shared CAS cache hits.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "source_dir": ["type": "string", "description": "Existing repository directory."],
                        "destination_dir": ["type": "string", "description": "Target path for isolated CoW sandbox clone."]
                    ],
                    "required": ["source_dir", "destination_dir"]
                ]
            ],
            [
                "name": "hyperbuild_discover",
                "description": "Discover .xcworkspace, .xcodeproj, or Package.swift containers, available schemes, targets, and simulator destinations.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "directory": ["type": "string", "description": "Directory to inspect."],
                        "include_simulators": ["type": "boolean", "description": "Include available iOS Simulator destinations."]
                    ]
                ]
            ],
            [
                "name": "hyperbuild_telemetry",
                "description": "Inspect HyperSwiftBuild daemon CAS cache hit rates, active concurrent builds, RAM headroom, and thermal state.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "socket_path": ["type": "string", "description": "Optional custom daemon Unix socket path."]
                    ]
                ]
            ],
            [
                "name": "hyperbuild_warmup",
                "description": "Pre-warm Apple SDK Explicit Modules, SDKStatCaches, Clang modules, and external package dependencies into the shared CAS before first project build.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "directory": ["type": "string", "description": "Project root directory."],
                        "platforms": ["type": "array", "items": ["type": "string"], "description": "SDK platforms to pre-warm (e.g. ['macosx', 'iphonesimulator'])."],
                        "sdk_only": ["type": "boolean", "description": "Pre-warm only Apple SDK modules without resolving external project packages."]
                    ]
                ]
            ]
        ]
    }

    // MARK: - Dual-Mode Framing (Newline-Delimited JSON & Content-Length)

    public static func readNextMessage(from handle: FileHandle) -> (Data, WireFraming)? {
        // Skip leading whitespace / blank lines to inspect first meaningful byte
        var firstByte: UInt8?
        while true {
            guard let chunk = try? handle.read(upToCount: 1), let b = chunk.first else {
                return nil
            }
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
                continue
            }
            firstByte = b
            break
        }

        guard let b0 = firstByte else { return nil }

        // `{` -> standard MCP newline-delimited JSON-RPC message
        if b0 == 0x7B {
            var lineData = Data([b0])
            while true {
                guard let chunk = try? handle.read(upToCount: 1), let b = chunk.first else {
                    break
                }
                if b == 0x0A { // '\n'
                    break
                }
                if b != 0x0D {
                    lineData.append(b)
                }
            }
            return (lineData, .newlineDelimited)
        }

        // Otherwise (`C` / `c` for `Content-Length:`), read header block up to `\r\n\r\n`
        var headerData = Data([b0])
        let delimiter = Data("\r\n\r\n".utf8)
        while true {
            guard let chunk = try? handle.read(upToCount: 1), !chunk.isEmpty else {
                return nil
            }
            headerData.append(chunk)
            if headerData.count >= 4 && headerData.suffix(4) == delimiter {
                break
            }
            if headerData.count > 8192 {
                return nil
            }
        }

        let headerStr = String(decoding: headerData, as: UTF8.self)
        var length: Int?
        for line in headerStr.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                length = Int(raw)
            }
        }
        guard let contentLength = length, contentLength > 0 else {
            return nil
        }

        var body = Data()
        body.reserveCapacity(contentLength)
        while body.count < contentLength {
            guard let chunk = try? handle.read(upToCount: contentLength - body.count), !chunk.isEmpty else {
                return nil
            }
            body.append(chunk)
        }
        return (body, .contentLength)
    }

    public static func writeMessage(_ payload: Data, framing: WireFraming, to handle: FileHandle) {
        switch framing {
        case .newlineDelimited:
            handle.write(payload)
            handle.write(Data([0x0A]))
        case .contentLength:
            handle.write(Data("Content-Length: \(payload.count)\r\n\r\n".utf8))
            handle.write(payload)
        }
    }

    private func encodeResult(id: Any?, result: Any) -> Data? {
        guard let id else { return nil }
        let msg: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        return try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys])
    }

    private func encodeError(id: Any?, code: Int, message: String) -> Data? {
        let msg: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": [
                "code": code,
                "message": message
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys])
    }
}
