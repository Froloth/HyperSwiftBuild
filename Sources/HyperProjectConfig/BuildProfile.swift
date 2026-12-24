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
    case fast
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

        if let configuredDefault, configuredDefault != .auto {
            return configuredDefault
        }

        // Default CLI build profile (including integrated terminals inside VS Code / Cursor / Zed / Neovim):
        // deliver full WMO + persistent CAS acceleration out-of-the-box; explicit IDE index builds use `--profile ide`
        // or pass `-showBuildSettingsForIndex` / `COMPILER_INDEX_STORE_ENABLE=YES`.
        return .ci
    }
}

/// Concrete build setting overrides computed for a resolved `BuildProfile`.
public struct ProfileSettingsPlan: Sendable, Equatable {
    public var resolvedProfile: BuildProfile
    public var disableIndexStore: Bool
    public var forceWholeModule: Bool
    public var enableParallelWMO: Bool
    public var eagerModuleEmissionInWMO: Bool
    public var validateClangModulesOnce: Bool
    public var fuseBuildPhases: Bool
    public var fastColdVerification: Bool
    public var eagerLinking: Bool
    public var skipLinkerDeduplication: Bool
    public var skipDsymGeneration: Bool
    public var skipAppIntentsMetadata: Bool
    public var fuseBuildScriptPhases: Bool
    public var adaptiveWMOThreads: Bool
    public var distributedCompile: Bool
    public var enableActoolCache: Bool
    public var enableIbtoolCache: Bool
    public var persistDerivedCaches: Bool
    public var reserveInteractiveCores: Int

    public init(
        resolvedProfile: BuildProfile,
        disableIndexStore: Bool,
        forceWholeModule: Bool,
        enableParallelWMO: Bool,
        eagerModuleEmissionInWMO: Bool = true,
        validateClangModulesOnce: Bool = true,
        fuseBuildPhases: Bool = false,
        fastColdVerification: Bool = false,
        eagerLinking: Bool = false,
        skipLinkerDeduplication: Bool = false,
        skipDsymGeneration: Bool = false,
        skipAppIntentsMetadata: Bool = false,
        fuseBuildScriptPhases: Bool = false,
        adaptiveWMOThreads: Bool = false,
        distributedCompile: Bool = false,
        enableActoolCache: Bool,
        enableIbtoolCache: Bool,
        enablePersistDerivedCaches: Bool? = nil,
        persistDerivedCaches: Bool,
        reserveInteractiveCores: Int
    ) {
        self.resolvedProfile = resolvedProfile
        self.disableIndexStore = disableIndexStore
        self.forceWholeModule = forceWholeModule
        self.enableParallelWMO = enableParallelWMO
        self.eagerModuleEmissionInWMO = eagerModuleEmissionInWMO
        self.validateClangModulesOnce = validateClangModulesOnce
        self.fuseBuildPhases = fuseBuildPhases
        self.fastColdVerification = fastColdVerification
        self.eagerLinking = eagerLinking
        self.skipLinkerDeduplication = skipLinkerDeduplication
        self.skipDsymGeneration = skipDsymGeneration
        self.skipAppIntentsMetadata = skipAppIntentsMetadata
        self.fuseBuildScriptPhases = fuseBuildScriptPhases
        self.adaptiveWMOThreads = adaptiveWMOThreads
        self.distributedCompile = distributedCompile
        self.enableActoolCache = enableActoolCache
        self.enableIbtoolCache = enableIbtoolCache
        self.persistDerivedCaches = enablePersistDerivedCaches ?? persistDerivedCaches
        self.reserveInteractiveCores = reserveInteractiveCores
    }

    public mutating func applyFastColdOverrides() {
        fastColdVerification = true
        eagerModuleEmissionInWMO = true
        validateClangModulesOnce = true
        eagerLinking = true
        skipLinkerDeduplication = true
        skipDsymGeneration = true
        skipAppIntentsMetadata = true
    }

    public static func make(
        for profile: BuildProfile,
        config: HyperResolvedConfig? = nil
    ) -> ProfileSettingsPlan {
        let actool = config?.actoolCache ?? true
        let ibtool = config?.ibtoolCache ?? true
        let persist = config?.persistDerivedCaches ?? true
        let cfgFast = config?.fastColdVerification ?? false
        let cfgAdaptive = config?.adaptiveWMOThreads ?? false
        let cfgDist = config?.distributedCompile ?? false

        switch profile {
        case .ci, .auto:
            var p = ProfileSettingsPlan(
                resolvedProfile: .ci,
                disableIndexStore: !(config?.ciKeepIndexStore ?? false),
                forceWholeModule: true,
                enableParallelWMO: true,
                eagerModuleEmissionInWMO: true,
                validateClangModulesOnce: true,
                fuseBuildPhases: false,
                adaptiveWMOThreads: cfgAdaptive,
                distributedCompile: cfgDist,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 0
            )
            if cfgFast { p.applyFastColdOverrides() }
            return p

        case .fast:
            // Maximum 0%-cache first-build throughput for local clean builds & PR verification:
            // bypasses dsymutil (~110s), AppIntents metadata scan (~45s), ld deduplication, and serial linking!
            var p = ProfileSettingsPlan(
                resolvedProfile: .fast,
                disableIndexStore: true,
                forceWholeModule: true,
                enableParallelWMO: true,
                eagerModuleEmissionInWMO: true,
                validateClangModulesOnce: true,
                fuseBuildPhases: false,
                adaptiveWMOThreads: cfgAdaptive,
                distributedCompile: cfgDist,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 0
            )
            p.applyFastColdOverrides()
            return p

        case .ide:
            // Preserve IndexStore, incremental Debug compilation, and LLDB debuggability while sharing L1/L2 CAS!
            return ProfileSettingsPlan(
                resolvedProfile: .ide,
                disableIndexStore: !(config?.ideIndexStore ?? true),
                forceWholeModule: !(config?.preserveDebugIncremental ?? true),
                enableParallelWMO: true,
                eagerModuleEmissionInWMO: true,
                validateClangModulesOnce: true,
                fuseBuildPhases: false,
                adaptiveWMOThreads: cfgAdaptive,
                distributedCompile: cfgDist,
                enableActoolCache: actool,
                enableIbtoolCache: ibtool,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 2
            )

        case .agent:
            // Full WMO + CAS key compatibility with `.ci` for maximum clean/branch-switch speed, while keeping
            // static-framework linker deduplication safe and reserving 1 interactive core for the host OS/agent.
            return ProfileSettingsPlan(
                resolvedProfile: .agent,
                disableIndexStore: !(config?.agentKeepIndexStore ?? false),
                forceWholeModule: true,
                enableParallelWMO: true,
                eagerModuleEmissionInWMO: true,
                validateClangModulesOnce: true,
                fuseBuildPhases: false,
                skipLinkerDeduplication: false,
                adaptiveWMOThreads: cfgAdaptive,
                distributedCompile: cfgDist,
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
                eagerModuleEmissionInWMO: false,
                validateClangModulesOnce: true,
                fuseBuildPhases: false,
                enableActoolCache: false,
                enableIbtoolCache: false,
                persistDerivedCaches: persist,
                reserveInteractiveCores: 2
            )
        }
    }
}
