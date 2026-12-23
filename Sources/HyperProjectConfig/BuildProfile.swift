// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation
import HyperCASProtocol

/// Context-aware execution profile separating headless CI throughput optimizations
/// from interactive IDE indexing, incremental debugging, SwiftUI Previews, and AI Agent token efficiency.
public enum BuildProfile: String, Sendable, Codable, CaseIterable {
    case auto
    case ci
    case ide
    case agent
    case preview

    /// Resolves `.auto` into a concrete execution profile based on invocation arguments,
    /// project configuration defaults, and caller environment variables.
    public func resolved(
        xcodeArgs: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        configuredDefault: BuildProfile? = nil
    ) -> BuildProfile {
        if self != .auto {
            return self
        }

        // 1. SwiftUI Previews / Dynamic Replacement must keep single-file incremental & previews hooks intact
        if environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
           xcodeArgs.contains(where: { $0 == "ENABLE_PREVIEWS=YES" || $0.contains("Previews") && $0.hasPrefix("-scheme") }) {
            return .preview
        }

        // 2. Explicit IDE index query or interactive editor context
        if xcodeArgs.contains("-showBuildSettingsForIndex") ||
           xcodeArgs.contains("COMPILER_INDEX_STORE_ENABLE=YES") {
            return .ide
        }

        // 3. AI Coding Agents (Claude Code, Antigravity, Cursor Agent, Codex, OpenCode, Paseo, MCP)
        let agentEnvKeys = [
            "HYPERBUILD_AGENT_MODE",
            "CLAUDECODE",
            "CLAUDE_CODE_ENTRYPOINT",
            "ANTIGRAVITY_CLI",
            "ANTIGRAVITY_AGENT",
            "CODEX_SANDBOX",
            "OPENCODE_AGENT"
        ]
        for key in agentEnvKeys {
            if let val = environment[key], !val.isEmpty, val != "0", val != "false" {
                return .agent
            }
        }

        // 4. Headless CI Runners or explicit Release archive actions
        let ciEnvKeys = ["CI", "GITHUB_ACTIONS", "BUILDKITE", "GITLAB_CI", "JENKINS_URL", "TEAMCITY_VERSION"]
        if xcodeArgs.contains("archive") ||
           ciEnvKeys.contains(where: { if let v = environment[$0], !v.isEmpty, v != "0", v != "false" { return true } else { return false } }) {
            return .ci
        }

        // 5. Interactive non-Xcode editors (VS Code, Cursor, Windsurf, Zed, Neovim)
        if environment["VSCODE_PID"] != nil ||
           environment["TERM_PROGRAM"] == "vscode" ||
           environment["ZED_TERM"] != nil ||
           environment["NVIM"] != nil {
            return .ide
        }

        if let configuredDefault, configuredDefault != .auto {
            return configuredDefault
        }

        // Backwards-compatible CLI default
        return .ci
    }
}

/// Concrete build setting overrides computed for a resolved `BuildProfile`.
public struct ProfileSettingsPlan: Sendable, Equatable {
    public var resolvedProfile: BuildProfile
    public var disableIndexStore: Bool
    public var forceWholeModule: Bool
    public var enableParallelWMO: Bool
    public var enableActoolCache: Bool
    public var enableIbtoolCache: Bool
    public var persistDerivedCaches: Bool
    public var reserveInteractiveCores: Int

    public init(
        resolvedProfile: BuildProfile,
        disableIndexStore: Bool,
        forceWholeModule: Bool,
        enableParallelWMO: Bool,
        enableActoolCache: Bool,
        enableIbtoolCache: Bool,
        persistDerivedCaches: Bool,
        reserveInteractiveCores: Int
    ) {
        self.resolvedProfile = resolvedProfile
        self.disableIndexStore = disableIndexStore
        self.forceWholeModule = forceWholeModule
        self.enableParallelWMO = enableParallelWMO
        self.enableActoolCache = enableActoolCache
        self.enableIbtoolCache = enableIbtoolCache
        self.persistDerivedCaches = persistDerivedCaches
        self.reserveInteractiveCores = reserveInteractiveCores
    }

    public static func make(
        for profile: BuildProfile,
        config: HyperResolvedConfig? = nil
    ) -> ProfileSettingsPlan {
        let actool = config?.actoolCache ?? true
        let ibtool = config?.ibtoolCache ?? true
        let persist = config?.persistDerivedCaches ?? true

        switch profile {
        case .ci, .auto:
            return ProfileSettingsPlan(
                resolvedProfile: .ci,
                disableIndexStore: !(config?.ideIndexStore ?? false),
                forceWholeModule: true,
                enableParallelWMO: true,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 0
            )
        case .ide:
            // Preserve IndexStore, incremental Debug compilation, and LLDB debuggability while sharing L1/L2 CAS!
            return ProfileSettingsPlan(
                resolvedProfile: .ide,
                disableIndexStore: false,
                forceWholeModule: !(config?.preserveDebugIncremental ?? true),
                enableParallelWMO: true,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 2
            )
        case .agent:
            // Preserve incremental speed on single-target edits while avoiding index-store I/O unless requested
            return ProfileSettingsPlan(
                resolvedProfile: .agent,
                disableIndexStore: !(config?.agentKeepIndexStore ?? false),
                forceWholeModule: false,
                enableParallelWMO: true,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 1
            )
        case .preview:
            return ProfileSettingsPlan(
                resolvedProfile: .preview,
                disableIndexStore: false,
                forceWholeModule: false,
                enableParallelWMO: false,
                enableActoolCache: false,
                enableIbtoolCache: false,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 2
            )
        }
    }
}
