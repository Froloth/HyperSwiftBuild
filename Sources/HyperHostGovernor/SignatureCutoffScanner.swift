// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import CryptoKit
import Foundation

public struct SignatureScanSummary: Sendable, Codable, Equatable {
    public var targetPath: String
    public var swiftFileCount: Int
    public var apiSignatureHashHex: String
    public var fullSourceHashHex: String
    public var scanDurationMilliseconds: Double

    public init(
        targetPath: String,
        swiftFileCount: Int,
        apiSignatureHashHex: String,
        fullSourceHashHex: String,
        scanDurationMilliseconds: Double
    ) {
        self.targetPath = targetPath
        self.swiftFileCount = swiftFileCount
        self.apiSignatureHashHex = apiSignatureHashHex
        self.fullSourceHashHex = fullSourceHashHex
        self.scanDurationMilliseconds = scanDurationMilliseconds
    }
}

/// Rattle-inspired Swift API Signature Early-Cutoff Scanner.
/// Extracts a canonical declaration skeleton by stripping comments, private helper functions,
/// and executable method/initializer/computed-getter implementation bodies (`{ ... }`), while
/// preserving type hierarchies, stored property layouts, generics, attributes, and member signatures.
/// When `apiSignatureHashHex` remains unchanged across edits, downstream dependent modules can skip recompilation.
public enum SignatureCutoffScanner {
    public static func scan(path: URL) throws -> SignatureScanSummary {
        let start = ContinuousClock.now
        let fm = FileManager.default
        let resolved = path.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw NSError(
                domain: "SignatureCutoffScanner",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Path does not exist: \(path.path)"]
            )
        }

        let swiftFiles: [(rel: String, url: URL)]
        if !isDir.boolValue {
            swiftFiles = [(resolved.lastPathComponent, resolved)]
        } else {
            var collected: [(String, URL)] = []
            let rootPath = resolved.path
            if let enumerator = fm.enumerator(
                at: resolved,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                while let item = enumerator.nextObject() as? URL {
                    guard item.pathExtension == "swift",
                          let vals = try? item.resourceValues(forKeys: [.isRegularFileKey]),
                          vals.isRegularFile == true else { continue }
                    let full = item.resolvingSymlinksInPath().path
                    let rel = full.hasPrefix(rootPath + "/")
                        ? String(full.dropFirst(rootPath.count + 1))
                        : item.lastPathComponent
                    collected.append((rel, item))
                }
            }
            collected.sort { $0.0 < $1.0 }
            swiftFiles = collected
        }

        var fullHasher = SHA256()
        var sigHasher = SHA256()
        fullHasher.update(data: Data("hyperbuild-full-v1\0".utf8))
        sigHasher.update(data: Data("hyperbuild-sig-v1\0".utf8))

        for (rel, fileURL) in swiftFiles {
            let raw = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            fullHasher.update(data: Data("\(rel):\(raw.count)\0".utf8))
            fullHasher.update(data: raw)

            let skeleton = extractSignatureSkeleton(from: String(decoding: raw, as: UTF8.self))
            sigHasher.update(data: Data("\(rel)\0".utf8))
            sigHasher.update(data: Data(skeleton.utf8))
            sigHasher.update(data: Data([0]))
        }

        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15

        return SignatureScanSummary(
            targetPath: resolved.path,
            swiftFileCount: swiftFiles.count,
            apiSignatureHashHex: fullHex(sigHasher.finalize()),
            fullSourceHashHex: fullHex(fullHasher.finalize()),
            scanDurationMilliseconds: ms
        )
    }

    public static func extractSignatureSkeleton(from source: String) -> String {
        let tokens = tokenizeSwift(source)
        var emitted: [String] = []
        var clauseTokens: [String] = []

        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            switch tok {
            case "{":
                let kind = classifyBraceOpening(clauseTokens: clauseTokens)
                switch kind {
                case .typeContainer:
                    emitted.append(contentsOf: clauseTokens)
                    emitted.append("{")
                    clauseTokens.removeAll(keepingCapacity: true)
                    i += 1

                case .privateCallable:
                    // Drop private/fileprivate function/initializer signature and its entire body
                    clauseTokens.removeAll(keepingCapacity: true)
                    i = skipBalancedBraces(tokens: tokens, openIndex: i)

                case .executableBody:
                    // Keep callable signature, collapse implementation body to "{}"
                    emitted.append(contentsOf: clauseTokens)
                    emitted.append("{}")
                    clauseTokens.removeAll(keepingCapacity: true)
                    i = skipBalancedBraces(tokens: tokens, openIndex: i)

                case .accessorBlock:
                    // Preserve property/subscript signature and whether a setter/mutator exists
                    let closeIdx = skipBalancedBraces(tokens: tokens, openIndex: i)
                    let hasSetter = detectTopLevelSetter(tokens: tokens, openIndex: i, afterCloseIndex: closeIdx)
                    emitted.append(contentsOf: clauseTokens)
                    emitted.append(hasSetter ? "{get set}" : "{get}")
                    clauseTokens.removeAll(keepingCapacity: true)
                    i = closeIdx
                }

            case "}":
                if !clauseTokens.isEmpty {
                    emitted.append(contentsOf: clauseTokens)
                    clauseTokens.removeAll(keepingCapacity: true)
                }
                emitted.append("}")
                i += 1

            case ";", "\n":
                // Terminate declaration statement only if not clearly continuing a signature across lines
                if !clauseTokens.isEmpty && shouldFlushStatementOnBreak(tok: tok, clause: clauseTokens) {
                    if !isPrivateFunctionDeclaration(clauseTokens) {
                        emitted.append(contentsOf: clauseTokens)
                        emitted.append(";")
                    }
                    clauseTokens.removeAll(keepingCapacity: true)
                }
                i += 1

            default:
                clauseTokens.append(tok)
                i += 1
            }
        }

        if !clauseTokens.isEmpty && !isPrivateFunctionDeclaration(clauseTokens) {
            emitted.append(contentsOf: clauseTokens)
        }

        return emitted.joined(separator: " ")
    }

    private enum BraceKind {
        case typeContainer
        case executableBody
        case privateCallable
        case accessorBlock
    }

    private static let typeKeywords: Set<String> = [
        "struct", "class", "enum", "actor", "protocol", "extension"
    ]

    private static let callableKeywords: Set<String> = [
        "func", "init", "deinit"
    ]

    private static func isPrivateScope(_ clause: [String]) -> Bool {
        for idx in 0 ..< clause.count {
            let t = clause[idx]
            if t == "private" || t == "fileprivate" {
                // Note: `private(set) public var` has "(" right after `private`, meaning getter is still module/public visible!
                let next = (idx + 1 < clause.count) ? clause[idx + 1] : ""
                if next != "(" {
                    return true
                }
            }
        }
        return false
    }

    private static func isPrivateFunctionDeclaration(_ clause: [String]) -> Bool {
        isPrivateScope(clause) && clause.contains(where: { callableKeywords.contains($0) })
    }

    private static func classifyBraceOpening(clauseTokens: [String]) -> BraceKind {
        if clauseTokens.contains(where: { callableKeywords.contains($0) }) {
            if isPrivateScope(clauseTokens) {
                return .privateCallable
            }
            return .executableBody
        }
        if clauseTokens.contains("var") || clauseTokens.contains("let") || clauseTokens.contains("subscript") {
            // Note: stored property closure initializer `var x: Int = { ... }()` has `=` before `{`
            if clauseTokens.contains("=") {
                return .executableBody
            }
            return .accessorBlock
        }
        if clauseTokens.contains(where: { typeKeywords.contains($0) }) {
            return .typeContainer
        }
        return .executableBody
    }

    private static func shouldFlushStatementOnBreak(tok: String, clause: [String]) -> Bool {
        if tok == ";" { return true }
        // Check if parentheses/angle-brackets are balanced and last token isn't an incomplete continuation token
        var parenDepth = 0
        for c in clause {
            if c == "(" || c == "[" { parenDepth += 1 }
            else if c == ")" || c == "]" { parenDepth = max(0, parenDepth - 1) }
        }
        if parenDepth > 0 { return false }
        guard let last = clause.last else { return false }
        let continuations: Set<String> = [
            ",", ":", "->", "=", "where", "throws", "rethrows", "async", "@", "."
        ]
        if continuations.contains(last) || last.hasPrefix("@") {
            return false
        }
        // Attributes-only line (e.g. `@MainActor` or `@available(...)` before `public func`) should continue onto next line
        let nonAttr = clause.filter { !$0.hasPrefix("@") && $0 != "(" && $0 != ")" }
        if nonAttr.isEmpty || clause.first?.hasPrefix("@") == true && !clause.contains(where: {
            typeKeywords.contains($0) || callableKeywords.contains($0) || $0 == "var" || $0 == "let" || $0 == "typealias" || $0 == "associatedtype" || $0 == "import" || $0 == "case"
        }) {
            return false
        }
        return true
    }

    private static func skipBalancedBraces(tokens: [String], openIndex: Int) -> Int {
        var depth = 0
        var idx = openIndex
        while idx < tokens.count {
            if tokens[idx] == "{" {
                depth += 1
            } else if tokens[idx] == "}" {
                depth -= 1
                if depth <= 0 {
                    return idx + 1
                }
            }
            idx += 1
        }
        return tokens.count
    }

    private static func detectTopLevelSetter(tokens: [String], openIndex: Int, afterCloseIndex: Int) -> Bool {
        var depth = 0
        var idx = openIndex + 1
        let limit = min(tokens.count, max(openIndex + 1, afterCloseIndex - 1))
        while idx < limit {
            let t = tokens[idx]
            if t == "{" {
                depth += 1
            } else if t == "}" {
                depth = max(0, depth - 1)
            } else if depth == 0 && (t == "set" || t == "_modify") {
                return true
            }
            idx += 1
        }
        return false
    }

    /// Fast Swift lexical tokenizer that strips line comments (`//`) and nested block comments (`/* ... */`)
    /// while keeping string literals and structural punctuation intact.
    private static func tokenizeSwift(_ source: String) -> [String] {
        let utf8 = Array(source.utf8)
        let n = utf8.count
        var tokens: [String] = []
        var i = 0

        func isIdentByte(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || // A-Z
            (b >= 0x61 && b <= 0x7A) || // a-z
            (b >= 0x30 && b <= 0x39) || // 0-9
            b == 0x5F || b >= 0x80      // _ or UTF-8 multibyte identifier
        }

        while i < n {
            let b = utf8[i]

            // Whitespace
            if b == 0x0A { // \n
                if tokens.last != "\n" {
                    tokens.append("\n")
                }
                i += 1
                continue
            }
            if b == 0x20 || b == 0x09 || b == 0x0D {
                i += 1
                continue
            }

            // Line comment `//`
            if b == 0x2F && i + 1 < n && utf8[i + 1] == 0x2F {
                i += 2
                while i < n && utf8[i] != 0x0A {
                    i += 1
                }
                continue
            }

            // Nested block comment `/* ... */`
            if b == 0x2F && i + 1 < n && utf8[i + 1] == 0x2A {
                var depth = 1
                i += 2
                while i < n && depth > 0 {
                    if utf8[i] == 0x2F && i + 1 < n && utf8[i + 1] == 0x2A {
                        depth += 1
                        i += 2
                    } else if utf8[i] == 0x2A && i + 1 < n && utf8[i + 1] == 0x2F {
                        depth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }

            // Raw string literal `#"..."#` or standard/multiline string literal `"..."` / `"""..."""`
            var hashCount = 0
            if b == 0x23 { // '#'
                var probe = i
                while probe < n && utf8[probe] == 0x23 {
                    hashCount += 1
                    probe += 1
                }
                if probe < n && utf8[probe] == 0x22 {
                    let start = i
                    i = skipStringLiteral(utf8: utf8, quoteStart: probe, hashCount: hashCount)
                    tokens.append(String(decoding: utf8[start ..< i], as: UTF8.self))
                    continue
                }
            }
            if b == 0x22 { // '"'
                let start = i
                i = skipStringLiteral(utf8: utf8, quoteStart: i, hashCount: 0)
                tokens.append(String(decoding: utf8[start ..< i], as: UTF8.self))
                continue
            }

            // Attribute `@MainActor`
            if b == 0x40 { // '@'
                let start = i
                i += 1
                while i < n && isIdentByte(utf8[i]) {
                    i += 1
                }
                tokens.append(String(decoding: utf8[start ..< i], as: UTF8.self))
                continue
            }

            // Arrow `->`
            if b == 0x2D && i + 1 < n && utf8[i + 1] == 0x3E {
                tokens.append("->")
                i += 2
                continue
            }

            // Identifiers / keywords / numeric literals / backticked identifiers
            if b == 0x60 { // '`'
                let start = i
                i += 1
                while i < n && utf8[i] != 0x60 && utf8[i] != 0x0A {
                    i += 1
                }
                if i < n && utf8[i] == 0x60 { i += 1 }
                tokens.append(String(decoding: utf8[start ..< i], as: UTF8.self))
                continue
            }

            if isIdentByte(b) {
                let start = i
                i += 1
                while i < n && isIdentByte(utf8[i]) {
                    i += 1
                }
                tokens.append(String(decoding: utf8[start ..< i], as: UTF8.self))
                continue
            }

            // Single-character punctuation / operator byte
            tokens.append(String(decoding: [b], as: UTF8.self))
            i += 1
        }

        return tokens
    }

    private static func skipStringLiteral(utf8: [UInt8], quoteStart: Int, hashCount: Int) -> Int {
        let n = utf8.count
        let isMultiline = (quoteStart + 2 < n && utf8[quoteStart + 1] == 0x22 && utf8[quoteStart + 2] == 0x22)
        var i = quoteStart + (isMultiline ? 3 : 1)

        while i < n {
            // Backslash escape `\` followed by `hashCount` `#`s
            if utf8[i] == 0x5C {
                var hashes = 0
                var p = i + 1
                while p < n && hashes < hashCount && utf8[p] == 0x23 {
                    hashes += 1
                    p += 1
                }
                if hashes == hashCount {
                    i = min(n, p + 1)
                    continue
                }
            }

            if utf8[i] == 0x22 {
                if isMultiline {
                    if i + 2 < n && utf8[i + 1] == 0x22 && utf8[i + 2] == 0x22 {
                        var hashes = 0
                        var p = i + 3
                        while p < n && hashes < hashCount && utf8[p] == 0x23 {
                            hashes += 1
                            p += 1
                        }
                        if hashes == hashCount {
                            return p
                        }
                    }
                } else {
                    var hashes = 0
                    var p = i + 1
                    while p < n && hashes < hashCount && utf8[p] == 0x23 {
                        hashes += 1
                        p += 1
                    }
                    if hashes == hashCount {
                        return p
                    }
                }
            }
            i += 1
        }
        return n
    }

    private static func fullHex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
