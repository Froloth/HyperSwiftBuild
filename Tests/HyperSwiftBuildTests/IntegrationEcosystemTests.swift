// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation
import Testing
@testable import HyperBSPServer
@testable import HyperCASProtocol
@testable import HyperDiagnostics
@testable import HyperHostGovernor
@testable import HyperMCPServer
@testable import HyperProjectConfig

@Suite("Multi-IDE, Editor (BSP) & AI Agent (MCP) Ecosystem Integration Verification")
struct IntegrationEcosystemTests {
    @Test("BuildProfile auto-detects IDE, Agent, Preview, and CI contexts while protecting IndexStore in IDE mode")
    func buildProfileResolutionAndSafetyMatrix() {
        let previewProf = BuildProfile.auto.resolved(
            xcodeArgs: ["-scheme", "MyApp"],
            environment: ["XCODE_RUNNING_FOR_PREVIEWS": "1"]
        )
        #expect(previewProf == .preview)

        let agentProf = BuildProfile.auto.resolved(
            xcodeArgs: ["build"],
            environment: ["CLAUDECODE": "1"]
        )
        #expect(agentProf == .agent)

        let agyAgentProf = BuildProfile.auto.resolved(
            xcodeArgs: ["build"],
            environment: ["ANTIGRAVITY_CLI": "1"]
        )
        #expect(agyAgentProf == .agent)

        let vscodeTermCLIProf = BuildProfile.auto.resolved(
            xcodeArgs: ["build"],
            environment: ["TERM_PROGRAM": "vscode"]
        )
        #expect(vscodeTermCLIProf == .ci)

        let explicitIndexProf = BuildProfile.auto.resolved(
            xcodeArgs: ["-showBuildSettingsForIndex"],
            environment: ["TERM_PROGRAM": "vscode"]
        )
        #expect(explicitIndexProf == .ide)

        let ciProf = BuildProfile.auto.resolved(
            xcodeArgs: ["archive"],
            environment: ["TERM_PROGRAM": "vscode"]
        )
        #expect(ciProf == .ci)

        let defaultConfig = HyperResolvedConfig()
        let idePlan = ProfileSettingsPlan.make(for: .ide, config: defaultConfig)
        #expect(idePlan.disableIndexStore == false)
        #expect(idePlan.forceWholeModule == false)
        #expect(idePlan.enableParallelWMO == true)

        // Regression test: non-nil default HyperResolvedConfig (where ideIndexStore == true) MUST still disable IndexStore in .ci & .agent!
        let ciPlan = ProfileSettingsPlan.make(for: .ci, config: defaultConfig)
        #expect(ciPlan.disableIndexStore == true)
        #expect(ciPlan.forceWholeModule == true)

        let agentPlan = ProfileSettingsPlan.make(for: .agent, config: defaultConfig)
        #expect(agentPlan.disableIndexStore == true)
        #expect(agentPlan.forceWholeModule == true)

        // Verify POSIX realpath + /tmp dual canonicalization & deterministic 28-char Xcode DerivedData hash
        let pair = HyperBuildOrchestrator.canonicalPathPair(for: "/tmp/hb-nonexistent-probe-dir/sub")
        #expect(pair.realPath == "/private/tmp/hb-nonexistent-probe-dir/sub")
        #expect(pair.allVariants.contains("/private/tmp/hb-nonexistent-probe-dir/sub"))
        #expect(pair.allVariants.contains("/tmp/hb-nonexistent-probe-dir/sub"))

        let sampleHash = HyperBuildOrchestrator.xcodeDerivedDataHash(
            forCanonicalContainerPath: "/Users/developer/Workspace/SampleApp/SampleApp.xcworkspace"
        )
        #expect(sampleHash == "ecjbbezntbugvfbjbgfhgjluwjwd")

        // Verify generated IDE .xcconfig never disables IndexStore, never emits broken $(DERIVED_DATA_DIR)=/^dd,
        // omits remote service in local-only mode, and includes remote service when enabled.
        let localXcconfig = HyperBuildOrchestrator.generateIDEXCConfigContent(
            socketPath: "/tmp/hb-test/cas.sock",
            hyperbuildBinaryPath: "/usr/local/bin/hyperbuild",
            includeRemoteService: false
        )
        #expect(!localXcconfig.contains("COMPILER_INDEX_STORE_ENABLE = NO"))
        #expect(!localXcconfig.contains("SWIFT_COMPILATION_MODE = wholemodule"))
        #expect(!localXcconfig.contains("DERIVED_DATA_DIR"))
        #expect(!localXcconfig.contains("COMPILATION_CACHE_REMOTE_SERVICE_PATH ="))
        #expect(localXcconfig.contains("$(PROJECT_DIR)=/^ws"))

        let remoteXcconfig = HyperBuildOrchestrator.generateIDEXCConfigContent(
            socketPath: "/tmp/hb-test/cas.sock",
            hyperbuildBinaryPath: "/usr/local/bin/hyperbuild",
            includeRemoteService: true
        )
        #expect(remoteXcconfig.contains("COMPILATION_CACHE_REMOTE_SERVICE_PATH = /tmp/hb-test/cas.sock"))
        #expect(!remoteXcconfig.contains("DERIVED_DATA_DIR"))
    }

    @Test("HyperTOMLDocument, upward .hyperbuild.toml discovery, and secure TokenStore round-trip")
    func tomlConfigAndSecureTokenStore() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hb-cfg-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = tempRoot.appendingPathComponent("home", isDirectory: true)
        let repoRoot = tempRoot.appendingPathComponent("repo", isDirectory: true)
        let nestedDir = repoRoot.appendingPathComponent("Features/Payments/Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try """
        # Project config
        [project]
        workspace = "SuperApp.xcworkspace"
        default_scheme = "SuperApp"
        default_profile = "ide"

        [cache]
        remote_hub = "hub.corp.internal:9876"
        default_mode = "read-only"
        max_size_gb = 80
        actool = true
        ibtool = false

        [ide]
        preserve_debug_incremental = true
        index_store = true
        """.write(to: repoRoot.appendingPathComponent(".hyperbuild.toml"), atomically: true, encoding: .utf8)

        try HyperTokenStore.saveToken(
            "secret-ro-token-xyz",
            forHub: "hub.corp.internal:9876",
            homeDirectory: fakeHome,
            preferFileOnly: true
        )

        let loaded = HyperResolvedConfig.load(
            startingAt: nestedDir,
            homeDirectory: fakeHome,
            environment: ["HYPERBUILD_DISABLE_KEYCHAIN": "1"]
        )
        #expect(loaded.workspace == "SuperApp.xcworkspace")
        #expect(loaded.defaultScheme == "SuperApp")
        #expect(loaded.defaultProfile == .ide)
        #expect(loaded.remoteHub == "hub.corp.internal:9876")
        #expect(loaded.cacheMode == .readOnly)
        #expect(loaded.maxSizeGB == 80.0)
        #expect(loaded.actoolCache == true)
        #expect(loaded.ibtoolCache == false)
        #expect(loaded.bearerToken == "secret-ro-token-xyz")
    }

    @Test("HyperDiagnosticsCollector deduplicates compiler errors, captures XCTest/SwiftTesting, and renders Agent & SARIF")
    func diagnosticsCollectorDeduplicationAndFormatting() throws {
        let collector = HyperDiagnosticsCollector(workspaceRoot: "/Users/dev/MyApp")
        let simulatedLog = [
            "CompileSwift normal arm64 /Users/dev/MyApp/Sources/Pay/Cart.swift (in target 'PayFeature' from project 'MyApp')",
            "Cache hit",
            "Cache hit",
            "Cache miss",
            "/Users/dev/MyApp/Sources/Pay/Cart.swift:42:18: error: cannot assign value of type 'String' to type 'Int'",
            " 42 |     totalCents = \"100\"",
            "    |                  ^~~~~",
            "/Users/dev/MyApp/Sources/Pay/Cart.swift:42:18: note: replace '\"100\"' with '100'",
            // Duplicate from second architecture slice must be deduplicated
            "/Users/dev/MyApp/Sources/Pay/Cart.swift:42:18: error: cannot assign value of type 'String' to type 'Int'",
            "/Users/dev/MyApp/Sources/Pay/Legacy.m:19:5: warning: 'openURL:' is deprecated",
            "✔ Test \"Calculates tax\" passed after 0.003 seconds.",
            "✘ Test \"Rejects negative amount\" recorded an issue at PayTests.swift:88:9: Expectation failed: (result == false)",
            "Test Case '-[PayObjCTests testRounding]' passed (0.004 seconds)."
        ]
        for line in simulatedLog {
            collector.consumeLine(line)
        }
        #expect(collector.compilerCacheStats.hits == 2)
        #expect(collector.compilerCacheStats.misses == 1)

        let report = collector.finalizeReport(
            exitCode: 65,
            action: "test",
            projectLabel: "MyApp",
            profile: .agent,
            assignedJobs: 10,
            durationSeconds: 3.25,
            casTelemetry: BuildCASTelemetryDelta(actionHits: 498, actionMisses: 2, casObjectsServed: 512, bytesServedFromCache: 1_048_576)
        )

        #expect(report.succeeded == false)
        #expect(report.errors.count == 1)
        #expect(report.warnings.count == 1)
        #expect(report.errors[0].file == "Sources/Pay/Cart.swift")
        #expect(report.errors[0].line == 42)
        #expect(report.errors[0].target == "PayFeature")
        #expect(report.errors[0].codeSnippet.count == 2)
        #expect(!report.errors[0].fixIts.isEmpty)
        #expect(report.passedTestsCount == 2)
        #expect(report.failedTests.count == 1)

        let agentSummary = HyperDiagnosticsRenderer.renderAgentSummary(report: report)
        #expect(agentSummary.contains("[hyperbuild:agent] FAILED"))
        #expect(agentSummary.contains("Sources/Pay/Cart.swift:42:18 [Target: PayFeature]"))
        #expect(agentSummary.contains("TESTS: 2 passed, 1 failed"))

        let sarifRaw = try HyperDiagnosticsRenderer.renderSARIF(report: report)
        let sarifJSON = try JSONSerialization.jsonObject(with: Data(sarifRaw.utf8)) as? [String: Any]
        #expect((sarifJSON?["version"] as? String) == "2.1.0")
    }

    @Test("HyperBSPServer serves sourcekit-lsp requests and performs SignatureCutoffScanner early-cutoff on prepare")
    func bspServerSourceKitHandshakeAndEarlyCutoff() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hb-bsp-\(UUID().uuidString)", isDirectory: true)
        let modDir = tempRoot.appendingPathComponent("Sources/CoreDomain", isDirectory: true)
        try FileManager.default.createDirectory(at: modDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let swiftFile = modDir.appendingPathComponent("Order.swift")
        try """
        public struct Order: Sendable {
            public let id: String
            public func subtotal() -> Int { 100 }
        }
        """.write(to: swiftFile, atomically: true, encoding: .utf8)

        let bsp = HyperBSPServer(workspaceRoot: tempRoot, homeDirectory: tempRoot.appendingPathComponent(".hb-home"))

        // 1. build/initialize
        let initReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "build/initialize",
            "params": ["rootUri": tempRoot.absoluteString]
        ])
        let initRespData = try #require(bsp.handleMessageData(initReq))
        let initResp = try #require(try JSONSerialization.jsonObject(with: initRespData) as? [String: Any])
        let initResult = try #require(initResp["result"] as? [String: Any])
        #expect((initResult["dataKind"] as? String) == "sourceKit")

        // 2. workspace/buildTargets
        let targetsReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "workspace/buildTargets",
            "params": [:] as [String: Any]
        ])
        let targetsRespData = try #require(bsp.handleMessageData(targetsReq))
        let targetsResp = try #require(try JSONSerialization.jsonObject(with: targetsRespData) as? [String: Any])
        let targetsResult = try #require(targetsResp["result"] as? [String: Any])
        let targets = try #require(targetsResult["targets"] as? [[String: Any]])
        #expect(targets.count == 1)
        let targetID = try #require(targets[0]["id"] as? [String: Any])
        let targetURI = try #require(targetID["uri"] as? String)

        // 3. textDocument/sourceKitOptions
        let optsReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "textDocument/sourceKitOptions",
            "params": [
                "textDocument": ["uri": swiftFile.absoluteString],
                "target": ["uri": targetURI]
            ]
        ])
        let optsRespData = try #require(bsp.handleMessageData(optsReq))
        let optsResp = try #require(try JSONSerialization.jsonObject(with: optsRespData) as? [String: Any])
        let optsResult = try #require(optsResp["result"] as? [String: Any])
        let compilerArgs = try #require(optsResult["compilerArguments"] as? [String])
        #expect(compilerArgs.contains("-index-store-path"))
        #expect(compilerArgs.contains(swiftFile.path))

        // 4. First buildTarget/prepare -> prepares 1 target
        let prepReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 4,
            "method": "buildTarget/prepare",
            "params": ["targets": [["uri": targetURI]]]
        ])
        let prep1Data = try #require(bsp.handleMessageData(prepReq))
        let prep1 = try #require((try JSONSerialization.jsonObject(with: prep1Data) as? [String: Any])?["result"] as? [String: Any])
        let prep1Meta = try #require(prep1["data"] as? [String: Any])
        #expect((prep1Meta["preparedTargets"] as? Int) == 1)
        #expect((prep1Meta["earlyCutoffSkippedTargets"] as? Int) == 0)

        // 5. Modify function body only -> second buildTarget/prepare MUST trigger Early-Cutoff skip!
        try """
        public struct Order: Sendable {
            public let id: String
            public func subtotal() -> Int {
                // Edited body implementation only
                let base = 250
                return base * 2
            }
        }
        """.write(to: swiftFile, atomically: true, encoding: .utf8)

        let prep2Data = try #require(bsp.handleMessageData(prepReq))
        let prep2 = try #require((try JSONSerialization.jsonObject(with: prep2Data) as? [String: Any])?["result"] as? [String: Any])
        let prep2Meta = try #require(prep2["data"] as? [String: Any])
        #expect((prep2Meta["earlyCutoffSkippedTargets"] as? Int) == 1)
    }

    @Test("HyperMCPServer handles initialize, tools/list, impact_scan, sandbox_clone, and telemetry over JSON-RPC")
    func mcpServerAgentToolsEndToEnd() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hb-mcp-\(UUID().uuidString)", isDirectory: true)
        let srcRepo = tempRoot.appendingPathComponent("src-repo", isDirectory: true)
        let cloneDst = tempRoot.appendingPathComponent("agent-sandbox-1", isDirectory: true)
        try FileManager.default.createDirectory(at: srcRepo.appendingPathComponent("Sources/FeatureA"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let sampleSwift = srcRepo.appendingPathComponent("Sources/FeatureA/Auth.swift")
        try "public struct AuthToken: Sendable { public let raw: String }\n".write(to: sampleSwift, atomically: true, encoding: .utf8)

        let mcp = HyperMCPServer(defaultSocketPath: tempRoot.appendingPathComponent("nonexistent.sock").path)

        // 1. initialize
        let initReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26"]
        ])
        let initRespData = try #require(await mcp.handleMessageData(initReq))
        let initResp = try #require(try JSONSerialization.jsonObject(with: initRespData) as? [String: Any])
        let initResult = try #require(initResp["result"] as? [String: Any])
        #expect((initResult["protocolVersion"] as? String) == "2025-03-26")

        // 2. tools/list
        let listReq = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list"
        ])
        let listRespData = try #require(await mcp.handleMessageData(listReq))
        let listResult = try #require((try JSONSerialization.jsonObject(with: listRespData) as? [String: Any])?["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        #expect(tools.count == 7)

        // 3. tools/call -> hyperbuild_impact_scan
        let scanCall = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": [
                "name": "hyperbuild_impact_scan",
                "arguments": ["paths": [sampleSwift.path]]
            ]
        ])
        let scanRespData = try #require(await mcp.handleMessageData(scanCall))
        let scanResult = try #require((try JSONSerialization.jsonObject(with: scanRespData) as? [String: Any])?["result"] as? [String: Any])
        #expect((scanResult["isError"] as? Bool) == false)

        // 4. tools/call -> hyperbuild_sandbox_clone
        let cloneCall = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": [
                "name": "hyperbuild_sandbox_clone",
                "arguments": [
                    "source_dir": srcRepo.path,
                    "destination_dir": cloneDst.path
                ]
            ]
        ])
        let cloneRespData = try #require(await mcp.handleMessageData(cloneCall))
        let cloneResult = try #require((try JSONSerialization.jsonObject(with: cloneRespData) as? [String: Any])?["result"] as? [String: Any])
        #expect((cloneResult["isError"] as? Bool) == false)
        #expect(FileManager.default.fileExists(atPath: cloneDst.appendingPathComponent("Sources/FeatureA/Auth.swift").path))
    }

    @Test("Host macro SDK destination guard activates strictly on non-macOS Apple targets")
    func testExplicitNonMacOSAppleDestinationDetection() {
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-workspace", "Talk.xcworkspace",
            "-destination", "platform=iOS Simulator,id=6C0223AA-DF33-44B4-B744-A7EEEF50954A"
        ]) == true)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-sdk", "iphonesimulator"
        ]) == true)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-destination", "generic/platform=visionOS"
        ]) == true)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-destination", "platform=macOS,arch=arm64"
        ]) == false)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-destination", "platform=macOS,variant=Mac Catalyst"
        ]) == false)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-sdk", "macosx"
        ]) == false)
        #expect(HyperBuildOrchestrator.isExplicitNonMacOSAppleDestination([
            "-project", "MacTool.xcodeproj", "-scheme", "MacTool"
        ]) == false)
    }
}
