// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol
import HyperDiagnostics
import HyperProjectConfig

enum XcodeIntegrationMode: String, Sendable {
    case xcconfig
    case global
    case proxy
}

enum IntegrationSetupManager {
    static let launchAgentLabel = "com.froloth.hyperbuild.agent"

    static var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    // MARK: - `hyperbuild init`

    static func runInit(args: [String], hyperbuildBin: String) throws {
        var targetDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        var enableBSP = false
        var enableVSCode = false
        var enableZed = false
        var enableXcode = false
        var remoteHub: String?
        var forceOverwrite = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--dir":
                i += 1; if i < args.count { targetDir = URL(fileURLWithPath: args[i], isDirectory: true) }
            case "--bsp":
                enableBSP = true
            case "--vscode":
                enableVSCode = true
            case "--zed":
                enableZed = true
            case "--xcode":
                enableXcode = true
            case "--all":
                enableBSP = true; enableVSCode = true; enableZed = true; enableXcode = true
            case "--hub", "--remote-hub":
                i += 1; if i < args.count { remoteHub = args[i] }
            case "--force":
                forceOverwrite = true
            default:
                break
            }
            i += 1
        }

        if !enableBSP && !enableVSCode && !enableZed && !enableXcode {
            enableBSP = true
            enableVSCode = true
        }

        let resolvedBin = HyperBuildOrchestrator.resolveExecutablePath(hyperbuildBin)
        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let discovered = WorkspaceDiscovery.inspect(directory: targetDir)

        // 1. Write `.hyperbuild.toml`
        let tomlURL = targetDir.appendingPathComponent(".hyperbuild.toml")
        if forceOverwrite || !fm.fileExists(atPath: tomlURL.path) {
            var projectSectionLines = ["[project]"]
            if let discovered {
                let relName = URL(fileURLWithPath: discovered.containerPath).lastPathComponent
                switch discovered.kind {
                case .xcworkspace:
                    projectSectionLines.append("workspace = \"\(relName)\"")
                case .xcodeproj:
                    projectSectionLines.append("project = \"\(relName)\"")
                case .swiftPackage:
                    projectSectionLines.append("# Pure SwiftPM package detected (Package.swift)")
                }
                if let firstScheme = discovered.schemes.first {
                    projectSectionLines.append("default_scheme = \"\(firstScheme)\"")
                }
            }
            let hubLine = remoteHub.map { "remote_hub = \"\($0)\"" } ?? "# remote_hub = \"cache-hub.example.internal:9876\""
            let tomlText = """
            # HyperSwiftBuild Project Configuration
            \(projectSectionLines.joined(separator: "\n"))

            [cache]
            \(hubLine)
            default_mode = "read-only"
            actool = true
            ibtool = true

            [ide]
            preserve_debug_incremental = true
            index_store = true

            [agent]
            keep_index_store = false

            [cold_build]
            fast_verification = false
            adaptive_wmo_threads = false
            distributed_compile = false
            # rbe_workers = ["10.0.1.21:9877", "10.0.1.22:9877"]
            """
            try tomlText.write(to: tomlURL, atomically: true, encoding: .utf8)
            print("[hyperbuild] Created \(tomlURL.path)")
        }

        // 2. Write `.bsp/hyperbuild.json` for `sourcekit-lsp`
        if enableBSP {
            let bspDir = targetDir.appendingPathComponent(".bsp", isDirectory: true)
            try fm.createDirectory(at: bspDir, withIntermediateDirectories: true)
            let bspFile = bspDir.appendingPathComponent("hyperbuild.json")
            let bspConfig: [String: Any] = [
                "name": "hyperbuild",
                "version": HyperBuildVersion.current,
                "bspVersion": "2.1.0",
                "languages": ["swift", "objective-c", "objective-cpp", "c", "cpp"],
                "argv": [resolvedBin, "bsp"]
            ]
            let data = try JSONSerialization.data(withJSONObject: bspConfig, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: bspFile, options: .atomic)
            print("[hyperbuild] Configured Build Server Protocol (sourcekit-lsp): \(bspFile.path)")
        }

        // 3. Write `.vscode/tasks.json` & `.vscode/mcp.json`
        if enableVSCode {
            let vscodeDir = targetDir.appendingPathComponent(".vscode", isDirectory: true)
            try fm.createDirectory(at: vscodeDir, withIntermediateDirectories: true)

            let tasksFile = vscodeDir.appendingPathComponent("tasks.json")
            if forceOverwrite || !fm.fileExists(atPath: tasksFile.path) {
                let tasksObj: [String: Any] = [
                    "version": "2.0.0",
                    "tasks": [
                        [
                            "label": "HyperBuild: Build (IDE Incremental + CAS)",
                            "type": "shell",
                            "command": resolvedBin,
                            "args": ["build", "--profile", "ide"],
                            "group": ["kind": "build", "isDefault": true],
                            "problemMatcher": ["$swiftc"]
                        ],
                        [
                            "label": "HyperBuild: Run Tests",
                            "type": "shell",
                            "command": resolvedBin,
                            "args": ["test", "--profile", "ide"],
                            "group": ["kind": "test", "isDefault": true],
                            "problemMatcher": ["$swiftc"]
                        ],
                        [
                            "label": "HyperBuild: Clean Build (CI WMO Profile)",
                            "type": "shell",
                            "command": resolvedBin,
                            "args": ["build", "--profile", "ci"],
                            "problemMatcher": ["$swiftc"]
                        ],
                        [
                            "label": "HyperBuild: Daemon Telemetry",
                            "type": "shell",
                            "command": resolvedBin,
                            "args": ["status"]
                        ]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: tasksObj, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: tasksFile, options: .atomic)
                print("[hyperbuild] Created VS Code / Cursor tasks: \(tasksFile.path)")
            }

            let mcpFile = vscodeDir.appendingPathComponent("mcp.json")
            if forceOverwrite || !fm.fileExists(atPath: mcpFile.path) {
                let mcpObj: [String: Any] = [
                    "servers": [
                        "hyperbuild": [
                            "type": "stdio",
                            "command": resolvedBin,
                            "args": ["mcp"]
                        ]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: mcpObj, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: mcpFile, options: .atomic)
                print("[hyperbuild] Created VS Code MCP server config: \(mcpFile.path)")
            }
        }

        // 4. Write `.zed/tasks.json`
        if enableZed {
            let zedDir = targetDir.appendingPathComponent(".zed", isDirectory: true)
            try fm.createDirectory(at: zedDir, withIntermediateDirectories: true)
            let zedTasksFile = zedDir.appendingPathComponent("tasks.json")
            if forceOverwrite || !fm.fileExists(atPath: zedTasksFile.path) {
                let tasksArr: [[String: Any]] = [
                    [
                        "label": "HyperBuild: Build",
                        "command": resolvedBin,
                        "args": ["build", "--profile", "ide"]
                    ],
                    [
                        "label": "HyperBuild: Test",
                        "command": resolvedBin,
                        "args": ["test", "--profile", "ide"]
                    ]
                ]
                let data = try JSONSerialization.data(withJSONObject: tasksArr, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: zedTasksFile, options: .atomic)
                print("[hyperbuild] Created Zed editor tasks: \(zedTasksFile.path)")
            }
        }

        if enableXcode {
            try setupXcodeIntegration(mode: .xcconfig, installLaunchAgent: false, socketPath: HyperPaths.defaultSocketPath, hyperbuildBin: resolvedBin)
        }
    }

    // MARK: - `hyperbuild xcode`

    static func runXcodeCommand(args: [String], hyperbuildBin: String) async throws {
        let sub = args.first ?? "status"
        let rest = Array(args.dropFirst())
        let resolvedBin = HyperBuildOrchestrator.resolveExecutablePath(hyperbuildBin)

        switch sub {
        case "setup":
            var mode: XcodeIntegrationMode = .xcconfig
            var installAgent = true
            var socketPath = HyperPaths.defaultSocketPath
            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "--mode":
                    i += 1
                    if i < rest.count, let parsed = XcodeIntegrationMode(rawValue: rest[i]) {
                        mode = parsed
                    }
                case "--no-launch-agent":
                    installAgent = false
                case "--socket":
                    i += 1
                    if i < rest.count { socketPath = rest[i] }
                default:
                    break
                }
                i += 1
            }
            try setupXcodeIntegration(
                mode: mode,
                installLaunchAgent: installAgent,
                socketPath: socketPath,
                hyperbuildBin: resolvedBin
            )

        case "open":
            let targetPath = rest.first
            try await openXcodeWithProxy(targetPath: targetPath, socketPath: HyperPaths.defaultSocketPath, hyperbuildBin: resolvedBin)

        case "uninstall":
            var removeLaunchAgent = true
            var removeDefaults = true
            for flag in rest {
                if flag == "--no-launch-agent" { removeLaunchAgent = false }
                if flag == "--no-defaults" { removeDefaults = false }
            }
            uninstallXcodeIntegration(removeLaunchAgent: removeLaunchAgent, removeDefaults: removeDefaults)

        case "status":
            printXcodeStatus()

        default:
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild xcode <setup|open|status|uninstall> [--mode xcconfig|global|proxy]"]
            )
        }
    }

    static func setupXcodeIntegration(
        mode: XcodeIntegrationMode,
        installLaunchAgent: Bool,
        socketPath: String,
        hyperbuildBin: String
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: HyperPaths.xcodeDirectory, withIntermediateDirectories: true)

        let xcconfigContent = HyperBuildOrchestrator.generateIDEXCConfigContent(
            socketPath: socketPath,
            hyperbuildBinaryPath: hyperbuildBin
        )
        let xcconfigURL = HyperPaths.ideXCConfigURL
        try xcconfigContent.write(to: xcconfigURL, atomically: true, encoding: .utf8)
        print("[hyperbuild] Generated IDE-safe .xcconfig: \(xcconfigURL.path)")

        if installLaunchAgent {
            try installUserLaunchAgent(socketPath: socketPath, hyperbuildBin: hyperbuildBin)
        }

        switch mode {
        case .xcconfig:
            print("[hyperbuild] Add this optional 1-line include to your base .xcconfig (safe for teammates without hyperbuild):")
            print("  #include? \"\(xcconfigURL.path)\"")

        case .global:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            p.arguments = ["write", "com.apple.dt.Xcode", "OverridingXCConfigPath", "-string", xcconfigURL.path]
            try p.run()
            p.waitUntilExit()
            print("[hyperbuild] Enabled zero-touch global Xcode override (com.apple.dt.Xcode OverridingXCConfigPath -> \(xcconfigURL.path)).")
            print("[hyperbuild] Restart Xcode.app if currently open; all ⌘B / Archive builds now use HyperSwiftBuild automatically.")

        case .proxy:
            let bundleURL = try assembleSWBProxyBundle(hyperbuildBin: hyperbuildBin)
            print("[hyperbuild] Installed SWBBuildService proxy bundle: \(bundleURL.path)")
            print("[hyperbuild] Launch Xcode anytime via: hyperbuild xcode open [YourApp.xcworkspace]")
        }
    }

    static func assembleSWBProxyBundle(hyperbuildBin: String) throws -> URL {
        let fm = FileManager.default
        let binURL = URL(fileURLWithPath: hyperbuildBin).resolvingSymlinksInPath()
        let swbProxySrc = binURL.deletingLastPathComponent().appendingPathComponent("hyperbuild-swb-service")
        guard fm.isExecutableFile(atPath: swbProxySrc.path) else {
            throw NSError(
                domain: "HyperBuildCLI",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "hyperbuild-swb-service binary not found next to \(binURL.path)"]
            )
        }

        let bundleURL = HyperPaths.swbProxyBundleURL
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let dstExec = macOSURL.appendingPathComponent("SWBBuildService")
        if fm.fileExists(atPath: dstExec.path) {
            try fm.removeItem(at: dstExec)
        }
        try fm.copyItem(at: swbProxySrc, to: dstExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dstExec.path)

        // Also link `hyperbuild` reference path in Info.plist / sibling symlink for rapid lookup
        let siblingLink = macOSURL.appendingPathComponent("hyperbuild")
        if fm.fileExists(atPath: siblingLink.path) {
            try? fm.removeItem(at: siblingLink)
        }
        try? fm.createSymbolicLink(atPath: siblingLink.path, withDestinationPath: binURL.path)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>SWBBuildService</string>
            <key>CFBundleIdentifier</key>
            <string>com.froloth.hyperbuild.SWBBuildServiceProxy</string>
            <key>CFBundleInfoDictionaryVersion</key>
            <string>6.0</string>
            <key>CFBundleName</key>
            <string>SWBBuildService</string>
            <key>CFBundlePackageType</key>
            <string>BNDL</string>
            <key>CFBundleShortVersionString</key>
            <string>\(HyperBuildVersion.current)</string>
            <key>CFBundleVersion</key>
            <string>1</string>
        </dict>
        </plist>
        """
        try infoPlist.write(to: contentsURL.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        // Ad-hoc sign bundle so macOS library/process validation succeeds cleanly
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundleURL.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try? sign.run()
        sign.waitUntilExit()

        return bundleURL
    }

    private static func openXcodeWithProxy(
        targetPath: String?,
        socketPath: String,
        hyperbuildBin: String
    ) async throws {
        try setupXcodeIntegration(mode: .proxy, installLaunchAgent: false, socketPath: socketPath, hyperbuildBin: hyperbuildBin)
        let cfg = HyperResolvedConfig.load()
        try await HyperBuildOrchestrator.ensureDaemonRunning(
            socketPath: socketPath,
            hyperbuildBinaryPath: hyperbuildBin,
            remoteHubArg: cfg.remoteHub,
            remoteToken: cfg.bearerToken,
            maxStorageGBArg: cfg.maxSizeGB.map { String($0) },
            l3DirArg: cfg.l3Dir,
            cacheMode: cfg.remoteHub != nil && cfg.cacheMode == .localOnly ? .readOnly : cfg.cacheMode
        )

        let bundlePath = HyperPaths.swbProxyBundleURL.path
        let execPath = HyperPaths.swbProxyBundleURL.appendingPathComponent("Contents/MacOS/SWBBuildService").path
        var openArgs = [
            "-a", "Xcode",
            "--env", "SWBBUILDSERVICE_BUNDLE_PATH=\(bundlePath)",
            "--env", "SWBBUILDSERVICE_PATH=\(execPath)",
            "--env", "XCODE_XCCONFIG_FILE=\(HyperPaths.ideXCConfigURL.path)",
            "--env", "HYPERBUILD_CAS_SOCKET=\(socketPath)"
        ]
        if let targetPath, !targetPath.isEmpty {
            openArgs.append(targetPath)
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = openArgs
        try p.run()
        p.waitUntilExit()
        print("[hyperbuild] Launched Xcode with HyperSWBBuildService proxy active.")
    }

    private static func installUserLaunchAgent(socketPath: String, hyperbuildBin: String) throws {
        let plistURL = launchAgentPlistURL
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let logDir = HyperPaths.homeDirectory
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(launchAgentLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(hyperbuildBin)</string>
                <string>daemon</string>
                <string>--socket</string>
                <string>\(socketPath)</string>
            </array>
            <key>KeepAlive</key>
            <true/>
            <key>RunAtLoad</key>
            <true/>
            <key>StandardOutPath</key>
            <string>\(logDir.appendingPathComponent("launchd-daemon.log").path)</string>
            <key>StandardErrorPath</key>
            <string>\(logDir.appendingPathComponent("launchd-daemon.err.log").path)</string>
        </dict>
        </plist>
        """
        try plistContent.write(to: plistURL, atomically: true, encoding: .utf8)

        let uid = Darwin.getuid()
        let unload = Process()
        unload.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        unload.arguments = ["bootout", "gui/\(uid)", plistURL.path]
        unload.standardOutput = FileHandle.nullDevice
        unload.standardError = FileHandle.nullDevice
        try? unload.run()
        unload.waitUntilExit()

        let load = Process()
        load.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        load.arguments = ["bootstrap", "gui/\(uid)", plistURL.path]
        load.standardOutput = FileHandle.nullDevice
        load.standardError = FileHandle.nullDevice
        try? load.run()
        load.waitUntilExit()

        print("[hyperbuild] Installed background LaunchAgent: \(plistURL.path)")
    }

    private static func uninstallXcodeIntegration(removeLaunchAgent: Bool, removeDefaults: Bool) {
        let fm = FileManager.default
        if removeDefaults {
            let readProc = Process()
            readProc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            readProc.arguments = ["read", "com.apple.dt.Xcode", "OverridingXCConfigPath"]
            let pipe = Pipe()
            readProc.standardOutput = pipe
            readProc.standardError = FileHandle.nullDevice
            if (try? readProc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                readProc.waitUntilExit()
                let currentVal = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if currentVal.contains("HyperBuild.ide.xcconfig") {
                    let del = Process()
                    del.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
                    del.arguments = ["delete", "com.apple.dt.Xcode", "OverridingXCConfigPath"]
                    try? del.run()
                    del.waitUntilExit()
                    print("[hyperbuild] Cleared com.apple.dt.Xcode OverridingXCConfigPath.")
                }
            }
        }

        if removeLaunchAgent && fm.fileExists(atPath: launchAgentPlistURL.path) {
            let uid = Darwin.getuid()
            let unload = Process()
            unload.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            unload.arguments = ["bootout", "gui/\(uid)", launchAgentPlistURL.path]
            unload.standardOutput = FileHandle.nullDevice
            unload.standardError = FileHandle.nullDevice
            try? unload.run()
            unload.waitUntilExit()
            try? fm.removeItem(at: launchAgentPlistURL)
            print("[hyperbuild] Removed LaunchAgent \(launchAgentPlistURL.path).")
        }

        if fm.fileExists(atPath: HyperPaths.swbProxyBundleURL.path) {
            try? fm.removeItem(at: HyperPaths.swbProxyBundleURL)
            print("[hyperbuild] Removed SWBBuildService proxy bundle.")
        }
        if fm.fileExists(atPath: HyperPaths.ideXCConfigURL.path) {
            try? fm.removeItem(at: HyperPaths.ideXCConfigURL)
            print("[hyperbuild] Removed \(HyperPaths.ideXCConfigURL.path).")
        }
    }

    private static func printXcodeStatus() {
        let fm = FileManager.default
        let xcconfigExists = fm.fileExists(atPath: HyperPaths.ideXCConfigURL.path)
        let proxyExists = fm.fileExists(atPath: HyperPaths.swbProxyBundleURL.path)
        let agentExists = fm.fileExists(atPath: launchAgentPlistURL.path)

        var globalOverride = "not set"
        let readProc = Process()
        readProc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        readProc.arguments = ["read", "com.apple.dt.Xcode", "OverridingXCConfigPath"]
        let pipe = Pipe()
        readProc.standardOutput = pipe
        readProc.standardError = FileHandle.nullDevice
        if (try? readProc.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            readProc.waitUntilExit()
            if readProc.terminationStatus == 0 {
                globalOverride = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        print("=== HyperSwiftBuild Xcode Integration Status ===")
        print("IDE .xcconfig         : \(xcconfigExists ? HyperPaths.ideXCConfigURL.path : "not generated")")
        print("Global Xcode Default  : \(globalOverride)")
        print("SWBBuildService Proxy : \(proxyExists ? HyperPaths.swbProxyBundleURL.path : "not installed")")
        print("LaunchAgent Daemon    : \(agentExists ? launchAgentPlistURL.path : "not installed")")
    }

    // MARK: - `hyperbuild shim` (SweetPad, xcodebuild.nvim, Fastlane, Tuist, Agents)

    static func runShimCommand(args: [String], hyperbuildBin: String) throws {
        let sub = args.first ?? "status"
        let fm = FileManager.default
        let shimsDir = HyperPaths.shimsDirectory
        let xcodebuildShimURL = shimsDir.appendingPathComponent("xcodebuild")
        let resolvedBin = HyperBuildOrchestrator.resolveExecutablePath(hyperbuildBin)

        switch sub {
        case "install":
            try fm.createDirectory(at: shimsDir, withIntermediateDirectories: true)
            let script = """
            #!/bin/sh
            # HyperSwiftBuild Transparent xcodebuild Shim (SweetPad, Neovim, Fastlane, Tuist, AI Agents)
            if [ "${HYPERBUILD_SHIM_BYPASS:-0}" = "1" ]; then
              exec /usr/bin/xcrun xcodebuild "$@"
            fi
            exec "\(resolvedBin)" build --shim-xcodebuild -- "$@"
            """
            try script.write(to: xcodebuildShimURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcodebuildShimURL.path)
            print("[hyperbuild] Installed transparent xcodebuild shim: \(xcodebuildShimURL.path)")
            print("[hyperbuild] Prepend to your shell or editor PATH:")
            print("  export PATH=\"\(shimsDir.path):$PATH\"")

        case "uninstall":
            if fm.fileExists(atPath: xcodebuildShimURL.path) {
                try fm.removeItem(at: xcodebuildShimURL)
                print("[hyperbuild] Removed shim \(xcodebuildShimURL.path)")
            } else {
                print("[hyperbuild] No shim installed at \(xcodebuildShimURL.path)")
            }

        case "path":
            print(shimsDir.path)

        case "status":
            let installed = fm.isExecutableFile(atPath: xcodebuildShimURL.path)
            let inPath = (ProcessInfo.processInfo.environment["PATH"] ?? "")
                .split(separator: ":")
                .contains { URL(fileURLWithPath: String($0)).resolvingSymlinksInPath().path == shimsDir.resolvingSymlinksInPath().path }
            print("Shim Binary : \(installed ? xcodebuildShimURL.path : "not installed")")
            print("Active PATH : \(inPath ? "yes (first-class interception active)" : "no (add \(shimsDir.path) to PATH)")")

        default:
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild shim <install|uninstall|status|path>"]
            )
        }
    }

    // MARK: - `hyperbuild agent` (MCP, SKILL.md, Claude/Cursor PreToolUse Command Hook)

    static func runAgentCommand(args: [String], hyperbuildBin: String) throws {
        let sub = args.first ?? "setup"
        let rest = Array(args.dropFirst())
        let resolvedBin = HyperBuildOrchestrator.resolveExecutablePath(hyperbuildBin)

        switch sub {
        case "setup":
            var targetDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            var installClaudeHook = false
            var installMCPJson = true
            var installSkill = true
            var globalSkill = false

            var i = 0
            while i < rest.count {
                switch rest[i] {
                case "--dir":
                    i += 1; if i < rest.count { targetDir = URL(fileURLWithPath: rest[i], isDirectory: true) }
                case "--claude":
                    installClaudeHook = true
                case "--no-mcp":
                    installMCPJson = false
                case "--no-skill":
                    installSkill = false
                case "--global":
                    globalSkill = true
                default:
                    break
                }
                i += 1
            }

            let fm = FileManager.default
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

            if installMCPJson {
                let mcpURL = targetDir.appendingPathComponent(".mcp.json")
                var rootObj: [String: Any] = [:]
                if let existingData = try? Data(contentsOf: mcpURL),
                   let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                    rootObj = existing
                }
                var servers = (rootObj["mcpServers"] as? [String: Any]) ?? [:]
                servers["hyperbuild"] = [
                    "command": resolvedBin,
                    "args": ["mcp"]
                ]
                rootObj["mcpServers"] = servers
                let data = try JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: mcpURL, options: .atomic)
                print("[hyperbuild] Registered MCP server in \(mcpURL.path)")
            }

            if installSkill {
                let skillBase = globalSkill
                    ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agents/skills/hyperbuild", isDirectory: true)
                    : targetDir.appendingPathComponent(".agents/skills/hyperbuild", isDirectory: true)
                try fm.createDirectory(at: skillBase, withIntermediateDirectories: true)
                let skillFile = skillBase.appendingPathComponent("SKILL.md")
                try generateAgentSkillMarkdown().write(to: skillFile, atomically: true, encoding: .utf8)
                print("[hyperbuild] Installed AI Agent Skill: \(skillFile.path)")
            }

            if installClaudeHook {
                let claudeDir = targetDir.appendingPathComponent(".claude", isDirectory: true)
                try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
                let settingsURL = claudeDir.appendingPathComponent("settings.json")
                var rootObj: [String: Any] = [:]
                if let existingData = try? Data(contentsOf: settingsURL),
                   let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                    rootObj = existing
                }
                let hookEntry: [String: Any] = [
                    "matcher": "Bash",
                    "hooks": [
                        [
                            "type": "command",
                            "command": "\"\(resolvedBin)\" agent rewrite-hook"
                        ]
                    ]
                ]
                rootObj["hooks"] = ["PreToolUse": [hookEntry]]
                let data = try JSONSerialization.data(withJSONObject: rootObj, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: settingsURL, options: .atomic)
                print("[hyperbuild] Installed Claude Code PreToolUse command hook in \(settingsURL.path)")
            }

        case "rewrite-hook":
            runPreToolUseRewriteHook(hyperbuildBin: resolvedBin)

        default:
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild agent <setup|rewrite-hook> [--dir <path>] [--claude] [--global]"]
            )
        }
    }

    /// Reads Claude Code / Cursor `PreToolUse` JSON from `stdin`. When an agent tries to run a raw `xcodebuild` compilation
    /// command, rewrites `updatedInput.command` to route through `hyperbuild build --profile agent --format agent -- ...`.
    static func rewriteRawAgentShellCommand(_ command: String, hyperbuildBin: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("xcodebuild ") || trimmed.hasPrefix("xcrun xcodebuild ") else {
            return nil
        }
        // Leave piped or complex compound commands and metadata queries untouched
        if trimmed.contains("|") || trimmed.contains("&&") || trimmed.contains(";") {
            return nil
        }
        let tokens = trimmed.split(separator: " ").map(String.init)
        if HyperBuildOrchestrator.isMetadataPassthroughInvocation(tokens) {
            return nil
        }
        let argsPortion: String
        if trimmed.hasPrefix("xcrun xcodebuild ") {
            argsPortion = String(trimmed.dropFirst("xcrun xcodebuild ".count))
        } else {
            argsPortion = String(trimmed.dropFirst("xcodebuild ".count))
        }
        return "\"\(hyperbuildBin)\" build --profile agent --format agent -- \(argsPortion)"
    }

    private static func runPreToolUseRewriteHook(hyperbuildBin: String) {
        let inputData = FileHandle.standardInput.readDataToEndOfFile()
        guard !inputData.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any],
              let toolInput = json["tool_input"] as? [String: Any],
              let cmd = toolInput["command"] as? String,
              let rewritten = rewriteRawAgentShellCommand(cmd, hyperbuildBin: hyperbuildBin) else {
            return
        }

        var updatedInput = toolInput
        updatedInput["command"] = rewritten
        let response: [String: Any] = [
            "hookSpecificOutput": [
                "hookEventName": "PreToolUse",
                "permissionDecision": "allow",
                "updatedInput": updatedInput
            ]
        ]
        if let outData = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(outData)
        }
    }

    // MARK: - `hyperbuild auth`

    static func runAuthCommand(args: [String]) throws {
        let sub = args.first ?? "status"
        let rest = Array(args.dropFirst())
        var hub = "default"
        var token: String?

        var i = 0
        while i < rest.count {
            switch rest[i] {
            case "--hub":
                i += 1; if i < rest.count { hub = rest[i] }
            case "--token":
                i += 1; if i < rest.count { token = rest[i] }
            default:
                break
            }
            i += 1
        }

        switch sub {
        case "login", "set-token":
            let resolvedToken = token ?? ProcessInfo.processInfo.environment["HYPERBUILD_TOKEN"]
            guard let resolvedToken, !resolvedToken.isEmpty else {
                throw NSError(
                    domain: "HyperBuildCLI",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild auth login [--hub <host:port>] --token <bearer-token>"]
                )
            }
            try HyperTokenStore.saveToken(resolvedToken, forHub: hub)
            print("[hyperbuild] Stored credentials for hub '\(hub)' in secure token store.")

        case "logout", "delete-token":
            HyperTokenStore.deleteToken(forHub: hub)
            print("[hyperbuild] Removed credentials for hub '\(hub)'.")

        case "status":
            let hasToken = (HyperTokenStore.retrieveToken(forHub: hub) != nil)
            print("Hub '\(hub)' credentials: \(hasToken ? "configured" : "not configured")")

        default:
            throw NSError(
                domain: "HyperBuildCLI",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: hyperbuild auth <login|status|logout> [--hub <host:port>] [--token <tok>]"]
            )
        }
    }

    static func generateAgentSkillMarkdown() -> String {
        """
        ---
        name: hyperbuild
        description: Build, test, impact-scan, and provision instant APFS CoW sandboxes for Xcode (.xcworkspace / .xcodeproj) and SwiftPM (Package.swift) projects using HyperSwiftBuild. Always prefer hyperbuild over raw xcodebuild to save 60-75% build time, avoid 50k-line log context pollution, and prevent host RAM swap across concurrent agents.
        ---

        # HyperSwiftBuild Agent Workflow

        When working in an iOS, macOS, watchOS, tvOS, visionOS, or Swift repository:

        1. **Never run raw `xcodebuild` for compilation or tests** when `hyperbuild` (or its MCP server tools `hyperbuild_*`) is available.
        2. **Token-efficient build verification**:
           ```bash
           hyperbuild build --profile agent --format agent
           # Or pass explicit xcodebuild flags:
           hyperbuild build --profile agent --format agent -- -workspace App.xcworkspace -scheme App -destination "generic/platform=iOS Simulator" build
           ```
        3. **Targeted test execution**:
           ```bash
           hyperbuild test --profile agent --format agent --only MyModuleTests/MySuite
           ```
        4. **Fast API signature impact check (<10ms)**:
           Before rebuilding an entire monorepo after editing a module, check if the module's public/internal API signature changed:
           ```bash
           hyperbuild signature-hash Sources/MyModule --json
           ```
           If `apiSignatureHashHex` matches the pre-edit hash, downstream modules do not need recompilation.
        5. **Parallel subagent sandboxes (<5ms, 0 disk bytes)**:
           When spawning parallel workers/subagents, provision zero-copy APFS workspaces that share 100% of CAS compilation artifacts:
           ```bash
           hyperbuild clone-workspace . /tmp/hb-agent-worker-1
           ```
        """
    }
}
