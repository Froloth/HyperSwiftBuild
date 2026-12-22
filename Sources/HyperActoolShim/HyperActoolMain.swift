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

        // 1. Check Action Cache (KeyValueDB)
        let kvGetRaw = try await client.unaryCall(
            path: HyperGRPCPath.kvGetValue,
            requestProtobuf: KVGetValueRequest(key: actionKey).encodeProto()
        )
        let kvGetResp = try KVGetValueResponse.decodeProto(kvGetRaw)
        if kvGetResp.outcome == .success,
           case .value(let kvVal) = kvGetResp.contents,
           let manifestData = kvVal.entries["actool_manifest"],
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
                allInputFiles: allInputFiles
            ) {
                await client.shutdown()
                return 0
            }
        }

        // 2. Cache Miss: run real actool into an isolated staging compile directory so we capture only actool's outputs
        let tempRoot = URL(fileURLWithPath: "/private/tmp/hb-actool-\(UUID().uuidString)", isDirectory: true)
        let stagedCompileDir = tempRoot.appendingPathComponent("compile_out", isDirectory: true)
        try fm.createDirectory(at: stagedCompileDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempRoot)
        }

        var rewrittenArgs = args
        if let cIdx = rewrittenArgs.firstIndex(of: "--compile"), cIdx + 1 < rewrittenArgs.count {
            rewrittenArgs[cIdx + 1] = stagedCompileDir.path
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
        let stderrStr = String(decoding: errData, as: UTF8.self)

        // Move/clone compiled outputs from stagedCompileDir into real compileDir and fix stdout paths
        try fm.createDirectory(atPath: compileDir, withIntermediateDirectories: true)
        let producedRelPaths = try listRelativeFiles(in: stagedCompileDir)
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
        }
        stdoutStr = stdoutStr.replacingOccurrences(of: stagedCompileDir.path, with: compileDir)
        let altTmpStaged = stagedCompileDir.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        stdoutStr = stdoutStr.replacingOccurrences(of: altTmpStaged, with: compileDir)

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
            if let p = partialPlistPath { template = template.replacingOccurrences(of: p, with: "<PARTIAL_PLIST>") }
            if let p = swiftSymbolsPath { template = template.replacingOccurrences(of: p, with: "<SWIFT_SYM>") }
            if let p = objcSymbolsPath { template = template.replacingOccurrences(of: p, with: "<OBJC_SYM>") }
            if let p = symbolIndexPath { template = template.replacingOccurrences(of: p, with: "<SYM_INDEX>") }

            let depCreated = depInfoPath.map { fm.fileExists(atPath: $0) } ?? false

            let manifest = ActoolCacheManifest(
                stdoutTemplate: template,
                stderrText: stderrStr,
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
                    value: KVValue(entries: ["actool_manifest": encodedManifest])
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
        allInputFiles: [String]
    ) async throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(atPath: compileDir, withIntermediateDirectories: true)
        var writtenOutputs: [String] = []

        for (rel, casIDBytes) in manifest.compiledFiles {
            let dstURL = URL(fileURLWithPath: compileDir).appendingPathComponent(rel)
            guard try await restoreFileFromCAS(casIDBytes: casIDBytes, destination: dstURL, client: client) else {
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
        if let p = partialPlistPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<PARTIAL_PLIST>", with: p) }
        if let p = swiftSymbolsPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<SWIFT_SYM>", with: p) }
        if let p = objcSymbolsPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<OBJC_SYM>", with: p) }
        if let p = symbolIndexPath { stdoutStr = stdoutStr.replacingOccurrences(of: "<SYM_INDEX>", with: p) }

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

    private static func computeActionKey(canonicalTokens: [String], inputDirs: [String]) throws -> (Data, [String]) {
        var hasher = SHA256()
        hasher.update(data: Data("hyperbuild-actool-v1\0".utf8))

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
