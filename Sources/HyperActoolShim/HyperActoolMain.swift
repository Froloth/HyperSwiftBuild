// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Darwin
import Foundation
import HyperCASProtocol
import HyperStorageEngine

private struct ActoolCacheManifest: Codable, Sendable {
    var stdoutTemplate: String
    var stderrText: String
    var compiledFiles: [String: Data] // relativePath inside --compile dir -> CASDataID.id
    var partialPlistCASID: Data?
    var swiftSymbolsCASID: Data?
    var objcSymbolsCASID: Data?
    var symbolIndexCASID: Data?
    var depInfoCreated: Bool?
}

@main
struct HyperActoolMain {
    static let realActoolPath = "/Applications/Xcode.app/Contents/Developer/usr/bin/actool"

    static let booleanFlags: Set<String> = [
        "--notices",
        "--warnings",
        "--errors",
        "--compress-pngs",
        "--include-all-app-icons",
        "--skip-app-store-deployment",
        "--include-sticker-content",
        "--print-contents",
        "--print-asset-tag-combinations",
        "--version"
    ]

    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())

        // Fast pass-through for metadata queries, GenerateAssetSymbols (lightweight ~40ms text step that must not
        // pre-create assetcatalog_dependencies before LinkAssetCatalog copies assetcatalog_dependencies_thinned), or ODR modes
        guard rawArgs.contains("--compile"),
              !rawArgs.contains("--generate-asset-symbol-index"),
              !rawArgs.contains("--generate-swift-asset-symbols"),
              !rawArgs.contains("--generate-objc-asset-symbols"),
              !rawArgs.contains("--asset-pack-output-specifications"),
              !rawArgs.contains("--enable-incremental-distill"),
              let socketPath = resolveSocketPath(),
              FileManager.default.fileExists(atPath: socketPath) else {
            let code = runPassthrough(args: rawArgs)
            Darwin.exit(code)
        }

        do {
            let code = try await runCachedActool(args: rawArgs, socketPath: socketPath)
            Darwin.exit(code)
        } catch {
            // Graceful fallback: never break a build if caching encounters an unexpected edge case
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

    private static func runCachedActool(args: [String], socketPath: String) async throws -> Int32 {
        var compileDir: String?
        var depInfoPath: String?
        var partialPlistPath: String?
        var swiftSymbolsPath: String?
        var objcSymbolsPath: String?
        var symbolIndexPath: String?
        var inputDirs: [String] = []
        var canonicalTokens: [String] = []

        let fm = FileManager.default
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--compile" where i + 1 < args.count:
                compileDir = args[i + 1]
                canonicalTokens.append("--compile=<COMPILE_DIR>")
                i += 2
            case "--export-dependency-info" where i + 1 < args.count:
                depInfoPath = args[i + 1]
                canonicalTokens.append("--export-dependency-info=<DEP_INFO>")
                i += 2
            case "--output-partial-info-plist" where i + 1 < args.count:
                partialPlistPath = args[i + 1]
                canonicalTokens.append("--output-partial-info-plist=<PARTIAL_PLIST>")
                i += 2
            case "--generate-swift-asset-symbols" where i + 1 < args.count:
                swiftSymbolsPath = args[i + 1]
                canonicalTokens.append("--generate-swift-asset-symbols=<SWIFT_SYM>")
                i += 2
            case "--generate-objc-asset-symbols" where i + 1 < args.count:
                objcSymbolsPath = args[i + 1]
                canonicalTokens.append("--generate-objc-asset-symbols=<OBJC_SYM>")
                i += 2
            case "--generate-asset-symbol-index" where i + 1 < args.count:
                symbolIndexPath = args[i + 1]
                canonicalTokens.append("--generate-asset-symbol-index=<SYM_INDEX>")
                i += 2
            default:
                if arg.hasPrefix("--") {
                    if booleanFlags.contains(arg) {
                        canonicalTokens.append(arg)
                        i += 1
                    } else if i + 1 < args.count && !args[i + 1].hasPrefix("--") && !isCatalogInputPath(args[i + 1], fm: fm) {
                        canonicalTokens.append("\(arg)=\(args[i + 1])")
                        i += 2
                    } else {
                        canonicalTokens.append(arg)
                        i += 1
                    }
                } else {
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: arg, isDirectory: &isDir) {
                        let idx = inputDirs.count
                        inputDirs.append(arg)
                        canonicalTokens.append("<INPUT_\(idx)>:\(URL(fileURLWithPath: arg).lastPathComponent)")
                    } else {
                        canonicalTokens.append(arg)
                    }
                    i += 1
                }
            }
        }

        guard let compileDir, !inputDirs.isEmpty else {
            return runPassthrough(args: args)
        }

        let (actionKey, allInputFiles) = try computeActionKey(canonicalTokens: canonicalTokens, inputDirs: inputDirs)

        let client = HyperGRPCClient(endpoint: .unixSocket(socketPath))

        // 1. Check Action Cache (KeyValueDB — v2 schema ensures rewritten dependency-info & templated input paths)
        let kvGetRaw = try await client.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        )
        let kvGetResp = try KVGetValueResponse.decodeProto(kvGetRaw)
        if kvGetResp.outcome == .success,
           case .value(let kvVal) = kvGetResp.contents,
           let manifestData = kvVal.entries["actool_manifest_v2"],
           let manifest = try? JSONDecoder().decode(ActoolCacheManifest.self, from: manifestData) {
            if try await materializeCachedActool(
                manifest: manifest,
                client: client,
                compileDir: compileDir,
                depInfoPath: depInfoPath,
                partialPlistPath: partialPlistPath,
                swiftSymbolsPath: swiftSymbolsPath,
                objcSymbolsPath: objcSymbolsPath,
                symbolIndexPath: symbolIndexPath,
                inputDirs: inputDirs,
                allInputFiles: allInputFiles
            ) {
                await client.shutdown()
                return 0
            }
        }

        // 2. Cache Miss: run real actool into an isolated staging compile directory so we capture only actool's outputs,
        //    and redirect --export-dependency-info so temporary `/private/tmp/hb-actool-...` paths never leak into llbuild!
        let tempRoot = URL(fileURLWithPath: "/private/tmp/hb-actool-\(UUID().uuidString)", isDirectory: true)
        let stagedCompileDir = tempRoot.appendingPathComponent("compile_out", isDirectory: true)
        let stagedDepInfoURL = tempRoot.appendingPathComponent("actool_dep_info.dat", isDirectory: false)
        try fm.createDirectory(at: stagedCompileDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        var rewrittenArgs = args
        if let cIdx = rewrittenArgs.firstIndex(of: "--compile"), cIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[cIdx + 1] = stagedCompileDir.path
        }
        if depInfoPath != nil, let dIdx = rewrittenArgs.firstIndex(of: "--export-dependency-info"), dIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[dIdx + 1] = stagedDepInfoURL.path
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: realActoolPath)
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
        var stderrStr = String(decoding: errData, as: UTF8.self)

        // Move/clone compiled outputs from stagedCompileDir into real compileDir and fix stdout/dep-info paths
        try fm.createDirectory(atPath: compileDir, withIntermediateDirectories: true)
        let producedRelPaths = try listRelativeFiles(in: stagedCompileDir)
        var realWrittenOutputs: [String] = []
        for rel in producedRelPaths {
            let srcURL = stagedCompileDir.appendingPathComponent(rel)
            let dstURL = URL(fileURLWithPath: compileDir).appendingPathComponent(rel)
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            if Darwin.clonefile(srcURL.path, dstURL.path, 0) != 0 {
                try fm.copyItem(at: srcURL, to: dstURL)
            }
            realWrittenOutputs.append(dstURL.path)
        }

        var depCreated = false
        if let depInfoPath {
            let depURL = URL(fileURLWithPath: depInfoPath)
            try fm.createDirectory(at: depURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: stagedDepInfoURL.path),
               let rawDep = try? Data(contentsOf: stagedDepInfoURL) {
                let rewritten = rewriteDependencyInfoData(
                    rawDep,
                    stagedPrefix: stagedCompileDir.path,
                    realPrefix: compileDir
                )
                try rewritten.write(to: depURL, options: .atomic)
                depCreated = true
            } else if exitCode == 0 {
                let synth = buildDependencyInfoBinary(inputs: allInputFiles, outputs: realWrittenOutputs)
                try synth.write(to: depURL, options: .atomic)
                depCreated = true
            }
        }

        let altTmpStaged = stagedCompileDir.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        stdoutStr = stdoutStr
            .replacingOccurrences(of: stagedCompileDir.path, with: compileDir)
            .replacingOccurrences(of: altTmpStaged, with: compileDir)
        stderrStr = stderrStr
            .replacingOccurrences(of: stagedCompileDir.path, with: compileDir)
            .replacingOccurrences(of: altTmpStaged, with: compileDir)

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            FileHandle.standardError.write(Data(stderrStr.utf8))
        }

        // 3. Persist outputs to CASDBService & KeyValueDB on success
        if exitCode == 0 {
            var compiledCASMap: [String: Data] = [:]
            for rel in producedRelPaths {
                let fileURL = stagedCompileDir.appendingPathComponent(rel)
                if let id = try? await saveFileToCAS(fileURL: fileURL, client: client) {
                    compiledCASMap[rel] = id
                }
            }

            let partialID = try? await saveOptionalFileToCAS(path: partialPlistPath, client: client)
            let swiftSymID = try? await saveOptionalFileToCAS(path: swiftSymbolsPath, client: client)
            let objcSymID = try? await saveOptionalFileToCAS(path: objcSymbolsPath, client: client)
            let symIdxID = try? await saveOptionalFileToCAS(path: symbolIndexPath, client: client)

            var template = stdoutStr.replacingOccurrences(of: compileDir, with: "<COMPILE_DIR>")
            var errTemplate = stderrStr.replacingOccurrences(of: compileDir, with: "<COMPILE_DIR>")
            if let p = partialPlistPath {
                template = template.replacingOccurrences(of: p, with: "<PARTIAL_PLIST>")
                errTemplate = errTemplate.replacingOccurrences(of: p, with: "<PARTIAL_PLIST>")
            }
            if let p = swiftSymbolsPath { template = template.replacingOccurrences(of: p, with: "<SWIFT_SYM>") }
            if let p = objcSymbolsPath { template = template.replacingOccurrences(of: p, with: "<OBJC_SYM>") }
            if let p = symbolIndexPath { template = template.replacingOccurrences(of: p, with: "<SYM_INDEX>") }
            for (idx, inp) in inputDirs.enumerated() {
                template = template.replacingOccurrences(of: inp, with: "<INPUT_DIR_\(idx)>")
                errTemplate = errTemplate.replacingOccurrences(of: inp, with: "<INPUT_DIR_\(idx)>")
                let altInp = inp.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
                if altInp != inp {
                    template = template.replacingOccurrences(of: altInp, with: "<INPUT_DIR_\(idx)>")
                    errTemplate = errTemplate.replacingOccurrences(of: altInp, with: "<INPUT_DIR_\(idx)>")
                }
            }

            let manifest = ActoolCacheManifest(
                stdoutTemplate: template,
                stderrText: errTemplate,
                compiledFiles: compiledCASMap,
                partialPlistCASID: partialID,
                swiftSymbolsCASID: swiftSymID,
                objcSymbolsCASID: objcSymID,
                symbolIndexCASID: symIdxID,
                depInfoCreated: depCreated
            )
            if let encodedManifest = try? JSONEncoder().encode(manifest) {
                let kvPut = KVPutValueRequest(
                    key: actionKey,
                    value: KVValue(entries: ["actool_manifest_v2": encodedManifest])
                )
                _ = try? await client.unaryCall(path: HyperGRPCPath.kvPutValue, requestProtobuf: kvPut.encodeProto())
            }
        }

        await client.shutdown()
        return exitCode
    }

    private static func materializeCachedActool(
        manifest: ActoolCacheManifest,
        client: HyperGRPCClient,
        compileDir: String,
        depInfoPath: String?,
        partialPlistPath: String?,
        swiftSymbolsPath: String?,
        objcSymbolsPath: String?,
        symbolIndexPath: String?,
        inputDirs: [String],
        allInputFiles: [String]
    ) async throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(atPath: compileDir, withIntermediateDirectories: true)
        var writtenOutputs: [String] = []

        for (rel, casIDBytes) in manifest.compiledFiles {
            let dstURL = URL(fileURLWithPath: compileDir).appendingPathComponent(rel)
            guard try await restoreFileFromCAS(casIDBytes: casIDBytes, destination: dstURL, client: client) else {
                for p in writtenOutputs { try? fm.removeItem(atPath: p) }
                return false
            }
            writtenOutputs.append(dstURL.path)
        }

        let optionalPairs: [(String?, Data?)] = [
            (partialPlistPath, manifest.partialPlistCASID),
            (swiftSymbolsPath, manifest.swiftSymbolsCASID),
            (objcSymbolsPath, manifest.objcSymbolsCASID),
            (symbolIndexPath, manifest.symbolIndexCASID)
        ]
        for (optPath, optCASID) in optionalPairs {
            if let path = optPath, let idBytes = optCASID {
                let dstURL = URL(fileURLWithPath: path)
                guard try await restoreFileFromCAS(casIDBytes: idBytes, destination: dstURL, client: client) else {
                    for p in writtenOutputs { try? fm.removeItem(atPath: p) }
                    return false
                }
                writtenOutputs.append(dstURL.path)
            }
        }

        if let depInfoPath, (manifest.depInfoCreated ?? true) {
            let depBytes = buildDependencyInfoBinary(inputs: allInputFiles, outputs: writtenOutputs)
            let depURL = URL(fileURLWithPath: depInfoPath)
            try fm.createDirectory(at: depURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try depBytes.write(to: depURL, options: .atomic)
        }

        var stdoutStr = manifest.stdoutTemplate.replacingOccurrences(of: "<COMPILE_DIR>", with: compileDir)
        if let regex = try? NSRegularExpression(pattern: "/(?:private/)?tmp/hb-actool-[0-9A-Fa-f-]+/compile_out") {
            let range = NSRange(stdoutStr.startIndex ..< stdoutStr.endIndex, in: stdoutStr)
            stdoutStr = regex.stringByReplacingMatches(in: stdoutStr, range: range, withTemplate: compileDir)
        }
        var stderrStr = manifest.stderrText.replacingOccurrences(of: "<COMPILE_DIR>", with: compileDir)
        if let p = partialPlistPath {
            stdoutStr = stdoutStr.replacingOccurrences(of: "<PARTIAL_PLIST>", with: p)
            stderrStr = stderrStr.replacingOccurrences(of: "<PARTIAL_PLIST>", with: p)
        }
        if let p = swiftSymbolsPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<SWIFT_SYM>", with: p) }
        if let p = objcSymbolsPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<OBJC_SYM>", with: p) }
        if let p = symbolIndexPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<SYM_INDEX>", with: p) }
        for (idx, inp) in inputDirs.enumerated() {
            stdoutStr = stdoutStr.replacingOccurrences(of: "<INPUT_DIR_\(idx)>", with: inp)
            stderrStr = stderrStr.replacingOccurrences(of: "<INPUT_DIR_\(idx)>", with: inp)
        }

        if !stdoutStr.isEmpty {
            FileHandle.standardOutput.write(Data(stdoutStr.utf8))
        }
        if !stderrStr.isEmpty {
            FileHandle.standardError.write(Data(stderrStr.utf8))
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

    private static func computeActionKey(canonicalTokens: [String], inputDirs: [String]) throws -> (Data, [String]) {
        var hasher = SHA256()
        hasher.update(data: Data("hyperbuild-actool-v2\0".utf8))

        if let attrs = try? FileManager.default.attributesOfItem(atPath: realActoolPath) {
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
        for (dirIdx, dirPath) in inputDirs.enumerated() {
            allInputFiles.append(dirPath)
            let baseURL = URL(fileURLWithPath: dirPath).resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), !isDir.boolValue {
                let raw = try Data(contentsOf: baseURL, options: .mappedIfSafe)
                hasher.update(data: Data("file:\(dirIdx):\(baseURL.lastPathComponent):\(raw.count):".utf8))
                let fileHash = SHA256.hash(data: raw)
                fileHash.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                continue
            }

            let relFiles = try listRelativeFiles(in: baseURL)
            hasher.update(data: Data("dir:\(dirIdx):count=\(relFiles.count)\0".utf8))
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

    /// Encodes Xcode/llbuild binary dependency-info format (`0x00` version, `0x10` inputs, `0x40` outputs).
    private static func buildDependencyInfoBinary(inputs: [String], outputs: [String]) -> Data {
        var out = Data()
        out.append(0x00)
        out.append(contentsOf: "actool-hyperbuild".utf8)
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

    private static func isCatalogInputPath(_ arg: String, fm: FileManager) -> Bool {
        let ext = URL(fileURLWithPath: arg).pathExtension.lowercased()
        guard ["xcassets", "stickers", "imagecatalog", "icon"].contains(ext) else {
            return false
        }
        return fm.fileExists(atPath: arg)
    }

    private static func runPassthrough(args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: realActoolPath)
        proc.arguments = args
        proc.standardOutput = FileHandle.standardOutput
        proc.standardError = FileHandle.standardError
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            fputs("actool execution error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}
