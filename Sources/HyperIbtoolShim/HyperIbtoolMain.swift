// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Darwin
import Foundation
import HyperCASProtocol
import HyperStorageEngine

private struct IbtoolCacheManifest: Codable, Sendable {
    var stdoutTemplate: String
    var stderrTemplate: String
    var compiledFiles: [String: Data] // relativePath under realAnchorDir -> CASDataID.id
    var partialPlistCASID: Data?
    var depInfoCreated: Bool?
}

@main
struct HyperIbtoolMain {
    static let realIbtoolPath = "/Applications/Xcode.app/Contents/Developer/usr/bin/ibtool"

    static let booleanFlags: Set<String> = [
        "--notices",
        "--warnings",
        "--errors",
        "--auto-activate-custom-fonts",
        "--flatten",
        "--Upgrade",
        "--upgrade",
        "--version"
    ]

    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())

        // Fast pass-through for --version, --link (LinkStoryboards mutates bundle dir), --write, or --strip
        let hasCompile = rawArgs.contains("--compile") || rawArgs.contains("--compilation-directory")
        guard hasCompile,
              !rawArgs.contains("--link"),
              !rawArgs.contains("--write"),
              !rawArgs.contains("--strip"),
              let socketPath = resolveSocketPath(),
              FileManager.default.fileExists(atPath: socketPath) else {
            let code = runPassthrough(args: rawArgs)
            Darwin.exit(code)
        }

        do {
            let code = try await runCachedIbtool(args: rawArgs, socketPath: socketPath)
            Darwin.exit(code)
        } catch {
            let code = runPassthrough(args: rawArgs)
            Darwin.exit(code)
        }
    }

    private static func resolveSocketPath() -> String? {
        if let s = ProcessInfo.processInfo.environment["HYPERBUILD_CAS_SOCKET"], !s.isEmpty {
            return s
        }
        if let home = ProcessInfo.processInfo.environment["HYPERBUILD_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home).appendingPathComponent("cas.sock").path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".hyperbuild/cas.sock").path
    }

    /// Resolves the bundle-root anchor directory and staged flag path, preserving `<locale>.lproj`
    /// (`Base.lproj`) subdirectories so `--companion-strings-file` validations succeed and sibling
    /// localized `.lproj/*.strings` outputs are captured inside `stagedRoot`.
    private static func resolveOutputLayout(
        compileTarget: String?,
        compilationDirectory: String?,
        stagedRoot: URL
    ) throws -> (realAnchorDir: URL, stagedFlagPath: String) {
        let fm = FileManager.default
        if let compileTarget {
            let targetURL = URL(fileURLWithPath: compileTarget)
            let parentURL = targetURL.deletingLastPathComponent()
            if parentURL.pathExtension.lowercased() == "lproj" {
                let realAnchor = parentURL.deletingLastPathComponent()
                let stagedLproj = stagedRoot.appendingPathComponent(parentURL.lastPathComponent, isDirectory: true)
                try fm.createDirectory(at: stagedLproj, withIntermediateDirectories: true)
                return (realAnchor, stagedLproj.appendingPathComponent(targetURL.lastPathComponent).path)
            } else {
                try fm.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
                return (parentURL, stagedRoot.appendingPathComponent(targetURL.lastPathComponent).path)
            }
        } else if let compilationDirectory {
            let dirURL = URL(fileURLWithPath: compilationDirectory)
            if dirURL.pathExtension.lowercased() == "lproj" {
                let realAnchor = dirURL.deletingLastPathComponent()
                let stagedLproj = stagedRoot.appendingPathComponent(dirURL.lastPathComponent, isDirectory: true)
                try fm.createDirectory(at: stagedLproj, withIntermediateDirectories: true)
                return (realAnchor, stagedLproj.path)
            } else {
                try fm.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
                return (dirURL, stagedRoot.path)
            }
        }
        throw NSError(domain: "HyperIbtool", code: 1, userInfo: nil)
    }

    private static func runCachedIbtool(args: [String], socketPath: String) async throws -> Int32 {
        var compileTarget: String?          // --compile <file-or-dir.nib>
        var compilationDirectory: String?   // --compilation-directory <dir>
        var depInfoPath: String?
        var partialPlistPath: String?
        var inputPaths: [String] = []
        var companionStringsFiles: [String] = []
        var companionStringsByLocale: [String: String] = [:]
        var canonicalTokens: [String] = []

        let fm = FileManager.default
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--compile" where i + 1 < args.count:
                let val = args[i + 1]
                compileTarget = val
                let url = URL(fileURLWithPath: val)
                let parent = url.deletingLastPathComponent()
                let suffix = parent.pathExtension.lowercased() == "lproj"
                    ? "\(parent.lastPathComponent)/\(url.lastPathComponent)"
                    : url.lastPathComponent
                canonicalTokens.append("--compile=<ANCHOR>/\(suffix)")
                i += 2
            case "--compilation-directory" where i + 1 < args.count:
                let val = args[i + 1]
                compilationDirectory = val
                let url = URL(fileURLWithPath: val)
                let suffix = url.pathExtension.lowercased() == "lproj" ? url.lastPathComponent : "."
                canonicalTokens.append("--compilation-directory=<ANCHOR>/\(suffix)")
                i += 2
            case "--export-dependency-info" where i + 1 < args.count:
                depInfoPath = args[i + 1]
                canonicalTokens.append("--export-dependency-info=<DEP_INFO>")
                i += 2
            case "--output-partial-info-plist" where i + 1 < args.count:
                partialPlistPath = args[i + 1]
                canonicalTokens.append("--output-partial-info-plist=<PARTIAL_PLIST>")
                i += 2
            case "--companion-strings-file" where i + 1 < args.count:
                let spec = args[i + 1] // format: locale:/abs/path/Foo.strings
                if let colon = spec.firstIndex(of: ":") {
                    let locale = String(spec[..<colon])
                    let strPath = String(spec[spec.index(after: colon)...])
                    let idx = companionStringsFiles.count
                    companionStringsFiles.append(strPath)
                    companionStringsByLocale[locale] = strPath
                    canonicalTokens.append("--companion-strings-file=\(locale):<STRINGS_\(idx)>:\(URL(fileURLWithPath: strPath).lastPathComponent)")
                } else {
                    canonicalTokens.append("--companion-strings-file=\(spec)")
                }
                i += 2
            case "--strings-file" where i + 1 < args.count:
                let strPath = args[i + 1]
                let idx = companionStringsFiles.count
                companionStringsFiles.append(strPath)
                let parentDir = URL(fileURLWithPath: strPath).deletingLastPathComponent()
                if parentDir.pathExtension.lowercased() == "lproj" {
                    let inferredLocale = parentDir.deletingPathExtension().lastPathComponent
                    if companionStringsByLocale[inferredLocale] == nil {
                        companionStringsByLocale[inferredLocale] = strPath
                    }
                }
                canonicalTokens.append("--strings-file=<STRINGS_\(idx)>:\(URL(fileURLWithPath: strPath).lastPathComponent)")
                i += 2
            default:
                if arg.hasPrefix("--") {
                    if booleanFlags.contains(arg) {
                        canonicalTokens.append(arg)
                        i += 1
                    } else if i + 1 < args.count && !args[i + 1].hasPrefix("--") && !isIBInputPath(args[i + 1], fm: fm) {
                        canonicalTokens.append("\(arg)=\(args[i + 1])")
                        i += 2
                    } else {
                        canonicalTokens.append(arg)
                        i += 1
                    }
                } else {
                    if fm.fileExists(atPath: arg) {
                        let idx = inputPaths.count
                        inputPaths.append(arg)
                        canonicalTokens.append("<INPUT_\(idx)>:\(URL(fileURLWithPath: arg).lastPathComponent)")
                    } else {
                        canonicalTokens.append(arg)
                    }
                    i += 1
                }
            }
        }

        guard (compileTarget != nil || compilationDirectory != nil), !inputPaths.isEmpty else {
            return runPassthrough(args: args)
        }

        let tempRoot = URL(fileURLWithPath: "/private/tmp/hb-ibtool-\(UUID().uuidString)", isDirectory: true)
        let stagedRoot = tempRoot.appendingPathComponent("bundle", isDirectory: true)
        let stagedDepInfoURL = tempRoot.appendingPathComponent("ibtool_dep_info.dat", isDirectory: false)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        let (realAnchorDir, stagedFlagPath) = try resolveOutputLayout(
            compileTarget: compileTarget,
            compilationDirectory: compilationDirectory,
            stagedRoot: stagedRoot
        )

        let (actionKey, allInputFiles) = try computeActionKey(
            canonicalTokens: canonicalTokens,
            inputPaths: inputPaths + companionStringsFiles
        )

        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))

        // 1. Query Action Cache (KeyValueDB — v3 schema relocates embedded StringsFiles.plist paths)
        let kvGetRaw = try await client.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        )
        let kvGetResp = try KVGetValueResponse.decodeProto(kvGetRaw)
        if kvGetResp.outcome == .success,
           case .value(let kvVal) = kvGetResp.contents,
           let manifestData = kvVal.entries["ibtool_manifest_v3"],
           let manifest = try? JSONDecoder().decode(IbtoolCacheManifest.self, from: manifestData) {
            if try await materializeCachedIbtool(
                manifest: manifest,
                client: client,
                realAnchorDir: realAnchorDir,
                depInfoPath: depInfoPath,
                partialPlistPath: partialPlistPath,
                inputPaths: inputPaths,
                companionStringsFiles: companionStringsFiles,
                companionStringsByLocale: companionStringsByLocale,
                allInputFiles: allInputFiles
            ) {
                await client.shutdown()
                return 0
            }
        }

        // 2. Cache Miss: run real ibtool inside stagedRoot (redirecting --export-dependency-info so temp paths never leak)
        var rewrittenArgs = args
        if compileTarget != nil, let cIdx = rewrittenArgs.firstIndex(of: "--compile"), cIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[cIdx + 1] = stagedFlagPath
        } else if compilationDirectory != nil, let dIdx = rewrittenArgs.firstIndex(of: "--compilation-directory"), dIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[dIdx + 1] = stagedFlagPath
        }
        if depInfoPath != nil, let depIdx = rewrittenArgs.firstIndex(of: "--export-dependency-info"), depIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[depIdx + 1] = stagedDepInfoURL.path
        }

        if let pp = partialPlistPath {
            try? fm.createDirectory(
                at: URL(fileURLWithPath: pp).deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: realIbtoolPath)
        proc.arguments = rewrittenArgs
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let exitCode = proc.terminationStatus
        if exitCode != 0 {
            // Never fail a build due to staging path differences: fall back directly to real ibtool with original paths
            await client.shutdown()
            return runPassthrough(args: args)
        }

        var stdoutStr = String(decoding: outData, as: UTF8.self)
        var stderrStr = String(decoding: errData, as: UTF8.self)

        try fm.createDirectory(at: realAnchorDir, withIntermediateDirectories: true)
        let producedRelPaths = try listRelativeFiles(in: stagedRoot)
        var realWrittenOutputs: [String] = []
        for rel in producedRelPaths {
            let sFile = stagedRoot.appendingPathComponent(rel)
            let dFile = realAnchorDir.appendingPathComponent(rel)
            try fm.createDirectory(at: dFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dFile.path) {
                try fm.removeItem(at: dFile)
            }
            if Darwin.clonefile(sFile.path, dFile.path, 0) != 0 {
                try fm.copyItem(at: sFile, to: dFile)
            }
            realWrittenOutputs.append(dFile.path)
        }
        if let pp = partialPlistPath, fm.fileExists(atPath: pp) {
            realWrittenOutputs.append(pp)
        }

        // Rewrite dependency info file so temporary `/private/tmp/hb-ibtool-...` paths never enter llbuild's build.db
        var depCreated = false
        if let depInfoPath {
            let depURL = URL(fileURLWithPath: depInfoPath)
            try fm.createDirectory(at: depURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: stagedDepInfoURL.path),
               let rawDep = try? Data(contentsOf: stagedDepInfoURL) {
                let rewritten = rewriteDependencyInfoData(
                    rawDep,
                    stagedPrefix: stagedRoot.path,
                    realPrefix: realAnchorDir.path
                )
                try rewritten.write(to: depURL, options: .atomic)
                depCreated = true
            } else {
                let synth = buildDependencyInfoBinary(inputs: allInputFiles, outputs: realWrittenOutputs)
                try synth.write(to: depURL, options: .atomic)
                depCreated = true
            }
        }

        let altTmpStaged = stagedRoot.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        stdoutStr = stdoutStr
            .replacingOccurrences(of: stagedRoot.path, with: realAnchorDir.path)
            .replacingOccurrences(of: altTmpStaged, with: realAnchorDir.path)
        stderrStr = stderrStr
            .replacingOccurrences(of: stagedRoot.path, with: realAnchorDir.path)
            .replacingOccurrences(of: altTmpStaged, with: realAnchorDir.path)

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            FileHandle.standardError.write(Data(stderrStr.utf8))
        }

        // 3. Persist artifacts into CASDBService & KeyValueDB
        if !producedRelPaths.isEmpty {
            var compiledCASMap: [String: Data] = [:]
            for rel in producedRelPaths {
                let fileURL = stagedRoot.appendingPathComponent(rel)
                if let id = try? await saveFileToCAS(fileURL: fileURL, client: client) {
                    compiledCASMap[rel] = id
                }
            }

            let partialID = try? await saveOptionalFileToCAS(path: partialPlistPath, client: client)

            let outTpl = templatizeOutputText(
                stdoutStr,
                realAnchorPath: realAnchorDir.path,
                partialPlistPath: partialPlistPath,
                inputPaths: inputPaths,
                companionStringsFiles: companionStringsFiles
            )
            let errTpl = templatizeOutputText(
                stderrStr,
                realAnchorPath: realAnchorDir.path,
                partialPlistPath: partialPlistPath,
                inputPaths: inputPaths,
                companionStringsFiles: companionStringsFiles
            )

            let manifest = IbtoolCacheManifest(
                stdoutTemplate: outTpl,
                stderrTemplate: errTpl,
                compiledFiles: compiledCASMap,
                partialPlistCASID: partialID,
                depInfoCreated: depCreated
            )
            if let encodedManifest = try? JSONEncoder().encode(manifest) {
                let kvPut = KVPutValueRequest(
                    key: actionKey,
                    value: KVValue(entries: ["ibtool_manifest_v3": encodedManifest])
                )
                _ = try? await client.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: kvPut.encodeProto())
            }
        }

        await client.shutdown()
        return exitCode
    }

    private static func materializeCachedIbtool(
        manifest: IbtoolCacheManifest,
        client: HyperGRPCClient,
        realAnchorDir: URL,
        depInfoPath: String?,
        partialPlistPath: String?,
        inputPaths: [String],
        companionStringsFiles: [String],
        companionStringsByLocale: [String: String],
        allInputFiles: [String]
    ) async throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: realAnchorDir, withIntermediateDirectories: true)
        var writtenOutputs: [String] = []

        for (rel, casIDBytes) in manifest.compiledFiles {
            let dstURL = realAnchorDir.appendingPathComponent(rel)
            guard try await restoreFileFromCAS(casIDBytes: casIDBytes, destination: dstURL, client: client) else {
                cleanupRestoredOutputs(writtenOutputs)
                return false
            }
            writtenOutputs.append(dstURL.path)

            // Relocate & validate embedded StringsFiles.plist produced by `--companion-strings-file`
            // so `ibtool --link` (`LinkStoryboards`) never references a deleted/foreign checkout path!
            if dstURL.lastPathComponent == "StringsFiles.plist" {
                guard relocateAndValidateStringsFilesPlist(
                    at: dstURL,
                    companionStringsByLocale: companionStringsByLocale
                ) else {
                    cleanupRestoredOutputs(writtenOutputs)
                    return false
                }
            }
        }

        if let partialPlistPath, let idBytes = manifest.partialPlistCASID {
            let dstURL = URL(fileURLWithPath: partialPlistPath)
            guard try await restoreFileFromCAS(casIDBytes: idBytes, destination: dstURL, client: client) else {
                cleanupRestoredOutputs(writtenOutputs)
                return false
            }
            writtenOutputs.append(dstURL.path)
        }

        if let depInfoPath, (manifest.depInfoCreated ?? true) {
            let depBytes = buildDependencyInfoBinary(inputs: allInputFiles, outputs: writtenOutputs)
            let depURL = URL(fileURLWithPath: depInfoPath)
            try fm.createDirectory(at: depURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try depBytes.write(to: depURL, options: .atomic)
        }

        let stdoutStr = detemplatizeOutputText(
            manifest.stdoutTemplate,
            realAnchorPath: realAnchorDir.path,
            partialPlistPath: partialPlistPath,
            inputPaths: inputPaths,
            companionStringsFiles: companionStringsFiles
        )
        let stderrStr = detemplatizeOutputText(
            manifest.stderrTemplate,
            realAnchorPath: realAnchorDir.path,
            partialPlistPath: partialPlistPath,
            inputPaths: inputPaths,
            companionStringsFiles: companionStringsFiles
        )

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            FileHandle.standardError.write(Data(stderrStr.utf8))
        }
        return true
    }

    private static func cleanupRestoredOutputs(_ paths: [String]) {
        let fm = FileManager.default
        for p in paths {
            try? fm.removeItem(atPath: p)
        }
    }

    /// Rewrites `[locale: "/foreign/checkout/.../Interface.strings"]` inside `<Name>.storyboardc/StringsFiles.plist`
    /// to the current workspace's `--companion-strings-file` paths and verifies every referenced file exists on disk.
    private static func relocateAndValidateStringsFilesPlist(
        at plistURL: URL,
        companionStringsByLocale: [String: String]
    ) -> Bool {
        let fm = FileManager.default
        guard let raw = try? Data(contentsOf: plistURL) else {
            return false
        }
        var fmt = PropertyListSerialization.PropertyListFormat.binary
        guard let plistObj = try? PropertyListSerialization.propertyList(from: raw, options: [], format: &fmt) else {
            return false
        }
        guard let dict = plistObj as? [String: String] else {
            return true
        }

        var relocated: [String: String] = [:]
        relocated.reserveCapacity(dict.count)
        for (locale, cachedPath) in dict {
            let targetPath = companionStringsByLocale[locale] ?? cachedPath
            guard fm.fileExists(atPath: targetPath) else {
                return false
            }
            relocated[locale] = targetPath
        }

        guard let encoded = try? PropertyListSerialization.data(fromPropertyList: relocated, format: fmt, options: 0) else {
            return false
        }
        do {
            try encoded.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func templatizeOutputText(
        _ text: String,
        realAnchorPath: String,
        partialPlistPath: String?,
        inputPaths: [String],
        companionStringsFiles: [String]
    ) -> String {
        guard !text.isEmpty else { return text }
        var out = text.replacingOccurrences(of: realAnchorPath, with: "<ANCHOR_DIR>")
        if let pp = partialPlistPath {
            out = out.replacingOccurrences(of: pp, with: "<PARTIAL_PLIST>")
        }
        for (idx, inp) in inputPaths.enumerated() {
            out = out.replacingOccurrences(of: inp, with: "<INPUT_PATH_\(idx)>")
            let altInp = inp.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
            if altInp != inp {
                out = out.replacingOccurrences(of: altInp, with: "<INPUT_PATH_\(idx)>")
            }
            if let pct = inp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                out = out.replacingOccurrences(of: pct, with: "<INPUT_URL_PATH_\(idx)>")
            }
        }
        for (idx, sp) in companionStringsFiles.enumerated() {
            out = out.replacingOccurrences(of: sp, with: "<STRINGS_PATH_\(idx)>")
            let altSp = sp.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
            if altSp != sp {
                out = out.replacingOccurrences(of: altSp, with: "<STRINGS_PATH_\(idx)>")
            }
            if let pct = sp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                out = out.replacingOccurrences(of: pct, with: "<STRINGS_URL_PATH_\(idx)>")
            }
        }
        return out
    }

    private static func detemplatizeOutputText(
        _ template: String,
        realAnchorPath: String,
        partialPlistPath: String?,
        inputPaths: [String],
        companionStringsFiles: [String]
    ) -> String {
        guard !template.isEmpty else { return template }
        var out = template.replacingOccurrences(of: "<ANCHOR_DIR>", with: realAnchorPath)
        if let pp = partialPlistPath {
            out = out.replacingOccurrences(of: "<PARTIAL_PLIST>", with: pp)
        }
        for (idx, inp) in inputPaths.enumerated() {
            out = out.replacingOccurrences(of: "<INPUT_PATH_\(idx)>", with: inp)
            let pct = inp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? inp
            out = out.replacingOccurrences(of: "<INPUT_URL_PATH_\(idx)>", with: pct)
        }
        for (idx, sp) in companionStringsFiles.enumerated() {
            out = out.replacingOccurrences(of: "<STRINGS_PATH_\(idx)>", with: sp)
            let pct = sp.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sp
            out = out.replacingOccurrences(of: "<STRINGS_URL_PATH_\(idx)>", with: pct)
        }
        return out
    }

    /// Rewrites temporary staging directory prefixes inside Xcode/llbuild binary dependency-info blobs.
    private static func rewriteDependencyInfoData(_ raw: Data, stagedPrefix: String, realPrefix: String) -> Data {
        let altStaged = stagedPrefix.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        var out = Data()
        out.reserveCapacity(raw.count)
        var i = 0
        let bytes = Array(raw)
        while i < bytes.count {
            let tag = bytes[i]
            out.append(tag)
            i += 1
            var end = i
            while end < bytes.count && bytes[end] != 0 {
                end += 1
            }
            if var str = String(bytes: bytes[i ..< end], encoding: .utf8) {
                str = str
                    .replacingOccurrences(of: stagedPrefix, with: realPrefix)
                    .replacingOccurrences(of: altStaged, with: realPrefix)
                out.append(contentsOf: str.utf8)
            } else {
                out.append(contentsOf: bytes[i ..< end])
            }
            if end < bytes.count {
                out.append(0)
                i = end + 1
            } else {
                i = end
            }
        }
        return out
    }

    private static func saveOptionalFileToCAS(path: String?, client: HyperGRPCClient) async throws -> Data? {
        guard let path, FileManager.default.fileExists(atPath: path) else { return nil }
        return try await saveFileToCAS(fileURL: URL(fileURLWithPath: path), client: client)
    }

    private static func saveFileToCAS(fileURL: URL, client: HyperGRPCClient) async throws -> Data? {
        let req = CASSaveRequest(data: CASBlob(blob: CASBytes(contents: .filePath(fileURL.path))))
        let respRaw = try await client.unaryCall(path: HyperGRPCPath.casSave, requestProtobuf: req.encodeProto())
        let resp = try CASSaveResponse.decodeProto(respRaw)
        if case .casID(let id) = resp.contents {
            return id.id
        }
        return nil
    }

    private static func restoreFileFromCAS(casIDBytes: Data, destination: URL, client: HyperGRPCClient) async throws -> Bool {
        let fm = FileManager.default
        let req = CASLoadRequest(casID: CASDataID(id: casIDBytes), writeToDisk: true)
        let respRaw = try await client.unaryCall(path: HyperGRPCPath.casLoad, requestProtobuf: req.encodeProto())
        let resp = try CASLoadResponse.decodeProto(respRaw)
        guard resp.outcome == .success, case .data(let blob) = resp.contents else {
            return false
        }

        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }

        switch blob.blob.contents {
        case .filePath(let stagedPath):
            let stagedURL = URL(fileURLWithPath: stagedPath)
            defer { try? fm.removeItem(at: stagedURL) }
            if Darwin.clonefile(stagedPath, destination.path, 0) != 0 {
                try fm.copyItem(at: stagedURL, to: destination)
            }
            return true
        case .data(let inlineBytes):
            try inlineBytes.write(to: destination, options: .atomic)
            return true
        case .none:
            return false
        }
    }

    private static func computeActionKey(canonicalTokens: [String], inputPaths: [String]) throws -> (Data, [String]) {
        var hasher = SHA256()
        hasher.update(data: Data("hyperbuild-ibtool-v3\0".utf8))

        if let attrs = try? FileManager.default.attributesOfItem(atPath: realIbtoolPath) {
            let size = (attrs[.size] as? Int) ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            hasher.update(data: Data("tool:\(size):\(Int(mtime))\0".utf8))
        }

        for tok in canonicalTokens {
            hasher.update(data: Data(tok.utf8))
            hasher.update(data: Data([0]))
        }

        var allInputFiles: [String] = []
        let fm = FileManager.default
        for (idx, inPath) in inputPaths.enumerated() {
            allInputFiles.append(inPath)
            let baseURL = URL(fileURLWithPath: inPath).resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), !isDir.boolValue {
                let raw = try Data(contentsOf: baseURL, options: .mappedIfSafe)
                hasher.update(data: Data("file:\(idx):\(baseURL.lastPathComponent):\(raw.count):".utf8))
                let fileHash = SHA256.hash(data: raw)
                fileHash.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                continue
            }

            let relFiles = try listRelativeFiles(in: baseURL)
            hasher.update(data: Data("dir:\(idx):count=\(relFiles.count)\0".utf8))
            for rel in relFiles {
                let fullURL = baseURL.appendingPathComponent(rel)
                allInputFiles.append(fullURL.path)
                let raw = try Data(contentsOf: fullURL, options: .mappedIfSafe)
                hasher.update(data: Data("\(rel):\(raw.count):".utf8))
                let fileHash = SHA256.hash(data: raw)
                fileHash.withUnsafeBytes { hasher.update(bufferPointer: $0) }
            }
        }

        return (Data(hasher.finalize()), allInputFiles)
    }

    private static func listRelativeFiles(in rootURL: URL) throws -> [String] {
        let fm = FileManager.default
        let rootPath = rootURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: rootPath),
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return []
        }
        var rels: [String] = []
        while let itemURL = enumerator.nextObject() as? URL {
            if let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey]), vals.isRegularFile == true {
                let full = itemURL.resolvingSymlinksInPath().path
                if full.hasPrefix(rootPath + "/") {
                    rels.append(String(full.dropFirst(rootPath.count + 1)))
                }
            }
        }
        rels.sort()
        return rels
    }

    private static func buildDependencyInfoBinary(inputs: [String], outputs: [String]) -> Data {
        var out = Data()
        out.append(0x00)
        out.append(contentsOf: "ibtool-hyperbuild".utf8)
        out.append(0x00)
        for inp in inputs {
            out.append(0x10)
            out.append(contentsOf: inp.utf8)
            out.append(0x00)
        }
        for prod in outputs {
            out.append(0x40)
            out.append(contentsOf: prod.utf8)
            out.append(0x00)
        }
        return out
    }

    private static func isIBInputPath(_ arg: String, fm: FileManager) -> Bool {
        let ext = URL(fileURLWithPath: arg).pathExtension.lowercased()
        guard ["storyboard", "xib", "nib", "storyboardc"].contains(ext) else {
            return false
        }
        return fm.fileExists(atPath: arg)
    }

    private static func runPassthrough(args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: realIbtoolPath)
        proc.arguments = args
        proc.standardOutput = FileHandle.standardOutput
        proc.standardError = FileHandle.standardError
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            fputs("ibtool execution error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
