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
    var stderrText: String
    var isSingleFileCompile: Bool
    var singleCompileFileCASID: Data?
    var compiledFiles: [String: Data] // relativePath inside output dir -> CASDataID.id
    var partialPlistCASID: Data?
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

    private static func runCachedIbtool(args: [String], socketPath: String) async throws -> Int32 {
        var compileTarget: String?          // --compile <file-or-dir.nib>
        var compilationDirectory: String?   // --compilation-directory <dir>
        var depInfoPath: String?
        var partialPlistPath: String?
        var inputPaths: [String] = []
        var companionStringsFiles: [String] = []
        var canonicalTokens: [String] = []

        let fm = FileManager.default
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--compile" where i + 1 < args.count:
                compileTarget = args[i + 1]
                canonicalTokens.append("--compile=<COMPILE_TARGET>:\(URL(fileURLWithPath: args[i + 1]).lastPathComponent)")
                i += 2
            case "--compilation-directory" where i + 1 < args.count:
                compilationDirectory = args[i + 1]
                canonicalTokens.append("--compilation-directory=<COMPILATION_DIR>")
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
                    canonicalTokens.append("--companion-strings-file=\(locale):<STRINGS_\(idx)>:\(URL(fileURLWithPath: strPath).lastPathComponent)")
                } else {
                    canonicalTokens.append("--companion-strings-file=\(spec)")
                }
                i += 2
            case "--strings-file" where i + 1 < args.count:
                let strPath = args[i + 1]
                let idx = companionStringsFiles.count
                companionStringsFiles.append(strPath)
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

        let (actionKey, allInputFiles) = try computeActionKey(
            canonicalTokens: canonicalTokens,
            inputPaths: inputPaths + companionStringsFiles
        )

        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))

        // 1. Query Action Cache (KeyValueDB)
        let kvGetRaw = try await client.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        )
        let kvGetResp = try KVGetValueResponse.decodeProto(kvGetRaw)
        if kvGetResp.outcome == .success,
           case .value(let kvVal) = kvGetResp.contents,
           let manifestData = kvVal.entries["ibtool_manifest"],
           let manifest = try? JSONDecoder().decode(IbtoolCacheManifest.self, from: manifestData) {
            if try await materializeCachedIbtool(
                manifest: manifest,
                client: client,
                compileTarget: compileTarget,
                compilationDirectory: compilationDirectory,
                depInfoPath: depInfoPath,
                partialPlistPath: partialPlistPath,
                allInputFiles: allInputFiles
            ) {
                await client.shutdown()
                return 0
            }
        }

        // 2. Cache Miss: run real ibtool in an isolated staging output location
        let tempRoot = URL(fileURLWithPath: "/private/tmp/hb-ibtool-\(UUID().uuidString)", isDirectory: true)
        let stagedDir = tempRoot.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: stagedDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        var rewrittenArgs = args
        var stagedCompileTargetURL: URL?
        if let compileTarget, let cIdx = rewrittenArgs.firstIndex(of: "--compile"), cIdx + 1 < rewrittenArgs.count {
            let targetLeaf = URL(fileURLWithPath: compileTarget).lastPathComponent
            let sURL = stagedDir.appendingPathComponent(targetLeaf)
            rewrittenArgs[cIdx + 1] = sURL.path
            stagedCompileTargetURL = sURL
        } else if compilationDirectory != nil, let dIdx = rewrittenArgs.firstIndex(of: "--compilation-directory"), dIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[dIdx + 1] = stagedDir.path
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
        var stdoutStr = String(decoding: outData, as: UTF8.self)
        let stderrStr = String(decoding: errData, as: UTF8.self)

        var isSingleFile = false
        var producedRelPaths: [String] = []

        if let compileTarget, let stagedTarget = stagedCompileTargetURL {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: stagedTarget.path, isDirectory: &isDir) {
                let dstURL = URL(fileURLWithPath: compileTarget)
                try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dstURL.path) {
                    try fm.removeItem(at: dstURL)
                }
                if !isDir.boolValue {
                    isSingleFile = true
                    if Darwin.clonefile(stagedTarget.path, dstURL.path, 0) != 0 {
                        try fm.copyItem(at: stagedTarget, to: dstURL)
                    }
                } else {
                    try fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
                    producedRelPaths = try listRelativeFiles(in: stagedTarget)
                    for rel in producedRelPaths {
                        let sFile = stagedTarget.appendingPathComponent(rel)
                        let dFile = dstURL.appendingPathComponent(rel)
                        try fm.createDirectory(at: dFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if Darwin.clonefile(sFile.path, dFile.path, 0) != 0 {
                            try fm.copyItem(at: sFile, to: dFile)
                        }
                    }
                }
            }
            stdoutStr = stdoutStr.replacingOccurrences(of: stagedTarget.path, with: compileTarget)
        } else if let compilationDirectory {
            try fm.createDirectory(atPath: compilationDirectory, withIntermediateDirectories: true)
            producedRelPaths = try listRelativeFiles(in: stagedDir)
            for rel in producedRelPaths {
                let sFile = stagedDir.appendingPathComponent(rel)
                let dFile = URL(fileURLWithPath: compilationDirectory).appendingPathComponent(rel)
                try fm.createDirectory(at: dFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dFile.path) {
                    try fm.removeItem(at: dFile)
                }
                if Darwin.clonefile(sFile.path, dFile.path, 0) != 0 {
                    try fm.copyItem(at: sFile, to: dFile)
                }
            }
            stdoutStr = stdoutStr.replacingOccurrences(of: stagedDir.path, with: compilationDirectory)
        }

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            FileHandle.standardError.write(Data(stderrStr.utf8))
        }

        // 3. Persist artifacts into CASDBService & KeyValueDB
        if exitCode == 0 {
            var singleID: Data?
            var compiledCASMap: [String: Data] = [:]

            if isSingleFile, let stagedTarget = stagedCompileTargetURL {
                singleID = try? await saveFileToCAS(fileURL: stagedTarget, client: client)
            } else {
                let rootForRel = stagedCompileTargetURL ?? stagedDir
                for rel in producedRelPaths {
                    let fileURL = rootForRel.appendingPathComponent(rel)
                    if let id = try? await saveFileToCAS(fileURL: fileURL, client: client) {
                        compiledCASMap[rel] = id
                    }
                }
            }

            let partialID = try? await saveOptionalFileToCAS(path: partialPlistPath, client: client)

            var template = stdoutStr
            if let ct = compileTarget { template = template.replacingOccurrences(of: ct, with: "<COMPILE_TARGET>") }
            if let cd = compilationDirectory { template = template.replacingOccurrences(of: cd, with: "<COMPILATION_DIR>") }
            if let pp = partialPlistPath { template = template.replacingOccurrences(of: pp, with: "<PARTIAL_PLIST>") }

            let manifest = IbtoolCacheManifest(
                stdoutTemplate: template,
                stderrText: stderrStr,
                isSingleFileCompile: isSingleFile,
                singleCompileFileCASID: singleID,
                compiledFiles: compiledCASMap,
                partialPlistCASID: partialID
            )
            if let encodedManifest = try? JSONEncoder().encode(manifest) {
                let kvPut = KVPutValueRequest(
                    key: actionKey,
                    value: KVValue(entries: ["ibtool_manifest": encodedManifest])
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
        compileTarget: String?,
        compilationDirectory: String?,
        depInfoPath: String?,
        partialPlistPath: String?,
        allInputFiles: [String]
    ) async throws -> Bool {
        let fm = FileManager.default
        var writtenOutputs: [String] = []

        if manifest.isSingleFileCompile {
            guard let compileTarget, let casIDBytes = manifest.singleCompileFileCASID else {
                return false
            }
            let dstURL = URL(fileURLWithPath: compileTarget)
            guard try await restoreFileFromCAS(casIDBytes: casIDBytes, destination: dstURL, client: client) else {
                return false
            }
            writtenOutputs.append(dstURL.path)
        } else {
            guard let baseOutPath = compileTarget ?? compilationDirectory else {
                return false
            }
            try fm.createDirectory(atPath: baseOutPath, withIntermediateDirectories: true)
            for (rel, casIDBytes) in manifest.compiledFiles {
                let dstURL = URL(fileURLWithPath: baseOutPath).appendingPathComponent(rel)
                guard try await restoreFileFromCAS(casIDBytes: casIDBytes, destination: dstURL, client: client) else {
                    return false
                }
                writtenOutputs.append(dstURL.path)
            }
        }

        if let partialPlistPath, let idBytes = manifest.partialPlistCASID {
            let dstURL = URL(fileURLWithPath: partialPlistPath)
            guard try await restoreFileFromCAS(casIDBytes: idBytes, destination: dstURL, client: client) else {
                return false
            }
            writtenOutputs.append(dstURL.path)
        }

        if let depInfoPath {
            let depBytes = buildDependencyInfoBinary(inputs: allInputFiles, outputs: writtenOutputs)
            let depURL = URL(fileURLWithPath: depInfoPath)
            try fm.createDirectory(at: depURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try depBytes.write(to: depURL, options: .atomic)
        }

        var stdoutStr = manifest.stdoutTemplate
        if let ct = compileTarget { stdoutStr = stdoutStr.replacingOccurrences(of: "<COMPILE_TARGET>", with: ct) }
        if let cd = compilationDirectory { stdoutStr = stdoutStr.replacingOccurrences(of: "<COMPILATION_DIR>", with: cd) }
        if let pp = partialPlistPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<PARTIAL_PLIST>", with: pp) }

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !manifest.stderrText.isEmpty {
            FileHandle.standardError.write(Data(manifest.stderrText.utf8))
        }
        return true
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
        hasher.update(data: Data("hyperbuild-ibtool-v1\0".utf8))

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
