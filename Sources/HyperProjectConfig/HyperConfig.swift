// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Darwin
import Foundation
import HyperCASProtocol
import Security

/// Lightweight zero-dependency TOML parser & generator tailored for `.hyperbuild.toml` and `~/.hyperbuild/config.toml`.
public struct HyperTOMLDocument: Sendable, Equatable {
    public enum Value: Sendable, Equatable {
        case string(String)
        case bool(Bool)
        case int(Int)
        case double(Double)
        case stringArray([String])

        public var stringValue: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        public var boolValue: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }

        public var intValue: Int? {
            if case .int(let i) = self { return i }
            return nil
        }

        public var doubleValue: Double? {
            switch self {
            case .double(let d): return d
            case .int(let i): return Double(i)
            default: return nil
            }
        }

        public var stringArrayValue: [String]? {
            if case .stringArray(let arr) = self { return arr }
            return nil
        }
    }

    public var sections: [String: [String: Value]]

    public init(sections: [String: [String: Value]] = [:]) {
        self.sections = sections
    }

    public subscript(section: String, key: String) -> Value? {
        get { sections[section]?[key] }
        set {
            var dict = sections[section] ?? [:]
            dict[key] = newValue
            sections[section] = dict
        }
    }

    public static func parse(_ text: String) -> HyperTOMLDocument {
        var doc = HyperTOMLDocument()
        var currentSection = "root"

        let lines = text.components(separatedBy: .newlines)
        for rawLine in lines {
            let stripped = stripComment(from: rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.isEmpty { continue }

            if stripped.hasPrefix("[") && stripped.hasSuffix("]") && !stripped.hasPrefix("[[") {
                let name = String(stripped.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    currentSection = name
                }
                continue
            }

            guard let eqIdx = stripped.firstIndex(of: "=") else { continue }
            let key = String(stripped[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let rawVal = String(stripped[stripped.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, let parsedVal = parseValue(rawVal) else { continue }
            doc[currentSection, key] = parsedVal
        }
        return doc
    }

    private static func stripComment(from line: String) -> String {
        var inQuotes = false
        var quoteChar: Character = "\""
        var escaped = false
        var out = ""
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes && quoteChar == "\"" {
                out.append(ch)
                escaped = true
                continue
            }
            if (ch == "\"" || ch == "'") {
                if !inQuotes {
                    inQuotes = true
                    quoteChar = ch
                } else if quoteChar == ch {
                    inQuotes = false
                }
                out.append(ch)
                continue
            }
            if ch == "#" && !inQuotes {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func parseValue(_ raw: String) -> Value? {
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2) ||
           (raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2) {
            let inner = String(raw.dropFirst().dropLast())
            return .string(unescape(inner))
        }
        if raw == "true" { return .bool(true) }
        if raw == "false" { return .bool(false) }
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return .stringArray([]) }
            var items: [String] = []
            for part in splitArrayElements(inner) {
                if case .string(let s) = parseValue(part.trimmingCharacters(in: .whitespaces)) {
                    items.append(s)
                }
            }
            return .stringArray(items)
        }
        if let intVal = Int(raw) { return .int(intVal) }
        if let dblVal = Double(raw) { return .double(dblVal) }
        return nil
    }

    private static func splitArrayElements(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in inner {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" || ch == "'" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == "," && !inQuotes {
                result.append(current)
                current = ""
                continue
            }
            current.append(ch)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            result.append(current)
        }
        return result
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}

/// Merged configuration loaded across user config (`~/.hyperbuild/config.toml`),
/// project config (`.hyperbuild.toml`), environment variables, and macOS Keychain.
public struct HyperResolvedConfig: Sendable, Equatable {
    public static let defaultLocalMaxSizeGB: Double = 30.0

    public var projectConfigPath: String?
    public var workspace: String?
    public var project: String?
    public var defaultScheme: String?
    public var defaultDestination: String?
    public var defaultProfile: BuildProfile
    public var remoteHub: String?
    public var cacheMode: CacheSyncMode
    public var maxSizeGB: Double?
    public var l3Dir: String?
    public var actoolCache: Bool
    public var ibtoolCache: Bool
    public var persistDerivedCaches: Bool
    public var preserveDebugIncremental: Bool
    public var ideIndexStore: Bool
    public var ciKeepIndexStore: Bool
    public var agentKeepIndexStore: Bool
    public var fastColdVerification: Bool
    public var adaptiveWMOThreads: Bool
    public var distributedCompile: Bool
    public var rbeWorkers: [String]
    public var bearerToken: String?

    public init(
        projectConfigPath: String? = nil,
        workspace: String? = nil,
        project: String? = nil,
        defaultScheme: String? = nil,
        defaultDestination: String? = nil,
        defaultProfile: BuildProfile = .auto,
        remoteHub: String? = nil,
        cacheMode: CacheSyncMode = .localOnly,
        maxSizeGB: Double? = nil,
        l3Dir: String? = nil,
        actoolCache: Bool = true,
        ibtoolCache: Bool = true,
        persistDerivedCaches: Bool = true,
        preserveDebugIncremental: Bool = true,
        ideIndexStore: Bool = true,
        ciKeepIndexStore: Bool = false,
        agentKeepIndexStore: Bool = false,
        fastColdVerification: Bool = false,
        adaptiveWMOThreads: Bool = false,
        distributedCompile: Bool = false,
        rbeWorkers: [String] = [],
        bearerToken: String? = nil
    ) {
        self.projectConfigPath = projectConfigPath
        self.workspace = workspace
        self.project = project
        self.defaultScheme = defaultScheme
        self.defaultDestination = defaultDestination
        self.defaultProfile = defaultProfile
        self.remoteHub = remoteHub
        self.cacheMode = cacheMode
        self.maxSizeGB = maxSizeGB
        self.l3Dir = l3Dir
        self.actoolCache = actoolCache
        self.ibtoolCache = ibtoolCache
        self.persistDerivedCaches = persistDerivedCaches
        self.preserveDebugIncremental = preserveDebugIncremental
        self.ideIndexStore = ideIndexStore
        self.ciKeepIndexStore = ciKeepIndexStore
        self.agentKeepIndexStore = agentKeepIndexStore
        self.fastColdVerification = fastColdVerification
        self.adaptiveWMOThreads = adaptiveWMOThreads
        self.distributedCompile = distributedCompile
        self.rbeWorkers = rbeWorkers
        self.bearerToken = bearerToken
    }

    public static func load(
        startingAt directory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        homeDirectory: URL = HyperPaths.homeDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> HyperResolvedConfig {
        var resolved = HyperResolvedConfig()

        // 1. User global config (~/.hyperbuild/config.toml)
        let userConfigURL = homeDirectory.appendingPathComponent("config.toml")
        if let rawUser = try? String(contentsOf: userConfigURL, encoding: .utf8) {
            apply(toml: HyperTOMLDocument.parse(rawUser), into: &resolved)
        }

        // 2. Project config (.hyperbuild.toml walking upwards to filesystem root)
        if let projTOMLURL = locateProjectConfigFile(startingAt: directory) {
            resolved.projectConfigPath = projTOMLURL.path
            if let rawProj = try? String(contentsOf: projTOMLURL, encoding: .utf8) {
                apply(toml: HyperTOMLDocument.parse(rawProj), into: &resolved)
            }
        }

        // 3. Environment variable overrides
        if let envHub = environment["HYPERBUILD_REMOTE_HUB"], !envHub.isEmpty {
            resolved.remoteHub = envHub
        }
        if let envMode = environment["HYPERBUILD_MODE"], let mode = CacheSyncMode(rawValue: envMode) {
            resolved.cacheMode = mode
        } else if resolved.remoteHub != nil && resolved.cacheMode == .localOnly {
            // Safe read-only default for local developer Macs & IDE builds when remote_hub is configured
            resolved.cacheMode = .readOnly
        }
        if let envProfile = environment["HYPERBUILD_PROFILE"], let p = BuildProfile(rawValue: envProfile) {
            resolved.defaultProfile = p
        }

        // 4. Token lookup: Environment -> macOS Keychain / Secure Credentials Store
        if let envTok = environment["HYPERBUILD_TOKEN"], !envTok.isEmpty {
            resolved.bearerToken = envTok
        } else if let envRead = environment["HYPERBUILD_READ_TOKEN"], !envRead.isEmpty, resolved.cacheMode == .readOnly {
            resolved.bearerToken = envRead
        } else if let envWrite = environment["HYPERBUILD_WRITE_TOKEN"], !envWrite.isEmpty, resolved.cacheMode == .readWrite {
            resolved.bearerToken = envWrite
        } else if let hub = resolved.remoteHub {
            resolved.bearerToken = HyperTokenStore.retrieveToken(forHub: hub, homeDirectory: homeDirectory)
                ?? HyperTokenStore.retrieveToken(forHub: "default", homeDirectory: homeDirectory)
        } else {
            resolved.bearerToken = HyperTokenStore.retrieveToken(forHub: "default", homeDirectory: homeDirectory)
        }

        return resolved
    }

    public static func locateProjectConfigFile(startingAt directory: URL) -> URL? {
        let fm = FileManager.default
        var current = directory.standardizedFileURL
        for _ in 0 ..< 32 {
            let candidate = current.appendingPathComponent(".hyperbuild.toml")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return nil
    }

    private static func apply(toml: HyperTOMLDocument, into cfg: inout HyperResolvedConfig) {
        if let ws = toml["project", "workspace"]?.stringValue { cfg.workspace = ws }
        if let pr = toml["project", "project"]?.stringValue { cfg.project = pr }
        if let sc = toml["project", "default_scheme"]?.stringValue { cfg.defaultScheme = sc }
        if let dst = toml["project", "default_destination"]?.stringValue { cfg.defaultDestination = dst }
        if let profStr = toml["project", "default_profile"]?.stringValue,
           let prof = BuildProfile(rawValue: profStr) {
            cfg.defaultProfile = prof
        }

        if let hub = toml["cache", "remote_hub"]?.stringValue, !hub.isEmpty { cfg.remoteHub = hub }
        if let modeStr = toml["cache", "default_mode"]?.stringValue,
           let mode = CacheSyncMode(rawValue: modeStr) {
            cfg.cacheMode = mode
        }
        if let maxGB = toml["cache", "max_size_gb"]?.doubleValue { cfg.maxSizeGB = maxGB }
        if let l3 = toml["cache", "l3_dir"]?.stringValue, !l3.isEmpty { cfg.l3Dir = l3 }
        if let ac = toml["cache", "actool"]?.boolValue { cfg.actoolCache = ac }
        if let ib = toml["cache", "ibtool"]?.boolValue { cfg.ibtoolCache = ib }
        if let pd = toml["cache", "persist_derived_caches"]?.boolValue { cfg.persistDerivedCaches = pd }

        if let inc = toml["ide", "preserve_debug_incremental"]?.boolValue { cfg.preserveDebugIncremental = inc }
        if let idx = toml["ide", "index_store"]?.boolValue { cfg.ideIndexStore = idx }
        if let ciIdx = toml["ci", "index_store"]?.boolValue { cfg.ciKeepIndexStore = ciIdx }
        if let aIdx = toml["agent", "keep_index_store"]?.boolValue { cfg.agentKeepIndexStore = aIdx }

        if let fc = toml["cold_build", "fast_verification"]?.boolValue { cfg.fastColdVerification = fc }
        if let aw = toml["cold_build", "adaptive_wmo_threads"]?.boolValue { cfg.adaptiveWMOThreads = aw }
        if let dc = toml["cold_build", "distributed_compile"]?.boolValue { cfg.distributedCompile = dc }
        if let workers = toml["cold_build", "rbe_workers"]?.stringArrayValue {
            cfg.rbeWorkers = workers.filter { !$0.isEmpty }
        }
    }
}

/// Canonical filesystem locations under `~/.hyperbuild` (or `$HYPERBUILD_HOME`).
public enum HyperPaths {
    public static var homeDirectory: URL {
        if let envHome = ProcessInfo.processInfo.environment["HYPERBUILD_HOME"], !envHome.isEmpty {
            return URL(fileURLWithPath: envHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hyperbuild", isDirectory: true)
    }

    public static var defaultSocketPath: String {
        homeDirectory.appendingPathComponent("cas.sock").path
    }

    public static var defaultStorageDir: URL {
        homeDirectory.appendingPathComponent("cas-store", isDirectory: true)
    }

    public static var shimsDirectory: URL {
        homeDirectory.appendingPathComponent("shims", isDirectory: true)
    }

    public static var xcodeDirectory: URL {
        homeDirectory.appendingPathComponent("xcode", isDirectory: true)
    }

    public static var ideXCConfigURL: URL {
        xcodeDirectory.appendingPathComponent("HyperBuild.ide.xcconfig")
    }

    public static var pluginsDirectory: URL {
        homeDirectory.appendingPathComponent("PlugIns", isDirectory: true)
    }

    public static var swbProxyBundleURL: URL {
        pluginsDirectory.appendingPathComponent("HyperSWBBuildService.bundle", isDirectory: true)
    }

    public static var adaptiveCoresSlotURL: URL {
        homeDirectory.appendingPathComponent("adaptive-cores.slot")
    }
}

/// Secure token storage backed by macOS Keychain (`Security.framework`) so GUI apps (Xcode, VS Code, Cursor, Zed)
/// authenticate with Remote Hubs without relying on `.zshrc` environment variables, with automatic `0600` file fallback
/// for headless SSH CI sessions where user Keychain interaction is locked.
public enum HyperTokenStore {
    public static let keychainService = "com.froloth.hyperbuild.token"

    public static func saveToken(
        _ token: String,
        forHub hub: String = "default",
        homeDirectory: URL = HyperPaths.homeDirectory,
        preferFileOnly: Bool = false
    ) throws {
        let normalizedAccount = hub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : hub

        if !preferFileOnly && ProcessInfo.processInfo.environment["HYPERBUILD_DISABLE_KEYCHAIN"] != "1" {
            let tokenData = Data(token.utf8)
            let baseQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: normalizedAccount
            ]
            SecItemDelete(baseQuery as CFDictionary)

            var addQuery = baseQuery
            addQuery[kSecValueData as String] = tokenData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(addQuery as CFDictionary, nil)
            if status == errSecSuccess {
                // Also remove any stale fallback entry for this account
                try? removeFallbackToken(account: normalizedAccount, homeDirectory: homeDirectory)
                return
            }
        }

        try saveFallbackToken(token, account: normalizedAccount, homeDirectory: homeDirectory)
    }

    public static func retrieveToken(
        forHub hub: String = "default",
        homeDirectory: URL = HyperPaths.homeDirectory
    ) -> String? {
        let normalizedAccount = hub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : hub

        if ProcessInfo.processInfo.environment["HYPERBUILD_DISABLE_KEYCHAIN"] != "1" {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: normalizedAccount,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data,
               let str = String(data: data, encoding: .utf8), !str.isEmpty {
                return str
            }
        }

        return readFallbackToken(account: normalizedAccount, homeDirectory: homeDirectory)
    }

    public static func deleteToken(
        forHub hub: String = "default",
        homeDirectory: URL = HyperPaths.homeDirectory
    ) {
        let normalizedAccount = hub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "default" : hub
        if ProcessInfo.processInfo.environment["HYPERBUILD_DISABLE_KEYCHAIN"] != "1" {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: normalizedAccount
            ]
            SecItemDelete(query as CFDictionary)
        }
        try? removeFallbackToken(account: normalizedAccount, homeDirectory: homeDirectory)
    }

    private static func credentialsFileURL(homeDirectory: URL) -> URL {
        homeDirectory.appendingPathComponent("credentials.json")
    }

    private static func saveFallbackToken(_ token: String, account: String, homeDirectory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: homeDirectory, withIntermediateDirectories: true)
        let url = credentialsFileURL(homeDirectory: homeDirectory)
        var map: [String: String] = [:]
        if let raw = try? Data(contentsOf: url),
           let existing = try? JSONDecoder().decode([String: String].self, from: raw) {
            map = existing
        }
        map[account] = token
        let encoded = try JSONEncoder().encode(map)
        try encoded.write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func readFallbackToken(account: String, homeDirectory: URL) -> String? {
        let url = credentialsFileURL(homeDirectory: homeDirectory)
        guard let raw = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: raw) else {
            return nil
        }
        return map[account]
    }

    private static func removeFallbackToken(account: String, homeDirectory: URL) throws {
        let url = credentialsFileURL(homeDirectory: homeDirectory)
        guard let raw = try? Data(contentsOf: url),
              var map = try? JSONDecoder().decode([String: String].self, from: raw) else {
            return
        }
        map.removeValue(forKey: account)
        let encoded = try JSONEncoder().encode(map)
        try encoded.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
