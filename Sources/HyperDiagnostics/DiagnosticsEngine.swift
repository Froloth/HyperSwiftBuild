// Copyright 2026 bbdyno (https://github.com/bbdyno)
// SPDX-License-Identifier: Apache-2.0
// Originally created and architected by bbdyno (Froloth) - see NOTICE file.

import Foundation
import HyperCASProtocol
import HyperProjectConfig

public enum OutputFormat: String, Sendable, Codable, CaseIterable {
    case human
    case agent
    case json
    case ndjson
    case sarif
}

public enum DiagnosticSeverity: String, Sendable, Codable, Equatable {
    case error
    case warning
    case note
}

public struct BuildDiagnostic: Sendable, Codable, Equatable, Hashable {
    public var severity: DiagnosticSeverity
    public var file: String?
    public var line: Int?
    public var column: Int?
    public var target: String?
    public var message: String
    public var codeSnippet: [String]
    public var fixIts: [String]
    public var notes: [String]

    public init(
        severity: DiagnosticSeverity,
        file: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        target: String? = nil,
        message: String,
        codeSnippet: [String] = [],
        fixIts: [String] = [],
        notes: [String] = []
    ) {
        self.severity = severity
        self.file = file
        self.line = line
        self.column = column
        self.target = target
        self.message = message
        self.codeSnippet = codeSnippet
        self.fixIts = fixIts
        self.notes = notes
    }

    fileprivate var deduplicationKey: String {
        "\(severity.rawValue)|\(file ?? "")|\(line ?? 0)|\(column ?? 0)|\(message)"
    }
}

public struct TestCaseOutcome: Sendable, Codable, Equatable {
    public var name: String
    public var passed: Bool
    public var durationSeconds: Double?
    public var failureLocation: String?
    public var failureMessage: String?

    public init(
        name: String,
        passed: Bool,
        durationSeconds: Double? = nil,
        failureLocation: String? = nil,
        failureMessage: String? = nil
    ) {
        self.name = name
        self.passed = passed
        self.durationSeconds = durationSeconds
        self.failureLocation = failureLocation
        self.failureMessage = failureMessage
    }
}

public struct BuildCASTelemetryDelta: Sendable, Codable, Equatable {
    public var actionHits: Int
    public var actionMisses: Int
    public var compilerHits: Int
    public var compilerMisses: Int
    public var resourceHits: Int
    public var resourceMisses: Int
    public var casObjectsServed: Int
    public var bytesServedFromCache: Int64
    public var directL1MmapHit: Bool

    public var hitRatePercent: Double {
        let total = actionHits + actionMisses
        if total > 0 {
            return (Double(actionHits) / Double(total)) * 100.0
        }
        return directL1MmapHit ? 100.0 : 0.0
    }

    public init(
        actionHits: Int = 0,
        actionMisses: Int = 0,
        compilerHits: Int = 0,
        compilerMisses: Int = 0,
        resourceHits: Int = 0,
        resourceMisses: Int = 0,
        casObjectsServed: Int = 0,
        bytesServedFromCache: Int64 = 0,
        directL1MmapHit: Bool = false
    ) {
        self.actionHits = actionHits
        self.actionMisses = actionMisses
        self.compilerHits = compilerHits
        self.compilerMisses = compilerMisses
        self.resourceHits = resourceHits
        self.resourceMisses = resourceMisses
        self.casObjectsServed = casObjectsServed
        self.bytesServedFromCache = bytesServedFromCache
        self.directL1MmapHit = directL1MmapHit
    }
}

public struct BuildExecutionReport: Sendable, Codable, Equatable {
    public var succeeded: Bool
    public var exitCode: Int32
    public var action: String
    public var projectLabel: String
    public var profile: String
    public var assignedJobs: Int
    public var durationSeconds: Double
    public var rawLinesProcessed: Int
    public var errors: [BuildDiagnostic]
    public var warnings: [BuildDiagnostic]
    public var passedTestsCount: Int
    public var failedTests: [TestCaseOutcome]
    public var casTelemetry: BuildCASTelemetryDelta?

    public init(
        succeeded: Bool,
        exitCode: Int32,
        action: String = "build",
        projectLabel: String,
        profile: String,
        assignedJobs: Int,
        durationSeconds: Double,
        rawLinesProcessed: Int,
        errors: [BuildDiagnostic],
        warnings: [BuildDiagnostic],
        passedTestsCount: Int = 0,
        failedTests: [TestCaseOutcome] = [],
        casTelemetry: BuildCASTelemetryDelta? = nil
    ) {
        self.succeeded = succeeded
        self.exitCode = exitCode
        self.action = action
        self.projectLabel = projectLabel
        self.profile = profile
        self.assignedJobs = assignedJobs
        self.durationSeconds = durationSeconds
        self.rawLinesProcessed = rawLinesProcessed
        self.errors = errors
        self.warnings = warnings
        self.passedTestsCount = passedTestsCount
        self.failedTests = failedTests
        self.casTelemetry = casTelemetry
    }
}

/// Real-time line-by-line parser and deduplicator for `xcodebuild`, `swift build`, `swift test`,
/// `swiftc`, `clang`, `ld`, `XCTest`, and `Swift Testing` output streams.
public final class HyperDiagnosticsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let workspaceRoot: String?
    private let onEvent: (@Sendable (String) -> Void)?

    private var rawLinesCount: Int = 0
    private var currentTarget: String?
    private var seenKeys: Set<String> = []
    private var errorsList: [BuildDiagnostic] = []
    private var warningsList: [BuildDiagnostic] = []
    private var recentFailureContextLines: [String] = []
    private var lastWasError: Bool?
    private var passedTests: Int = 0
    private var failedTestsList: [TestCaseOutcome] = []
    private var observedCompilerHits: Int = 0
    private var observedCompilerMisses: Int = 0

    public var compilerCacheStats: (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (observedCompilerHits, observedCompilerMisses)
    }

    public init(
        workspaceRoot: String? = nil,
        onNDJSONEvent: (@Sendable (String) -> Void)? = nil
    ) {
        self.workspaceRoot = workspaceRoot
        self.onEvent = onNDJSONEvent
    }

    public func consumeChunk(_ text: String, partialBuffer: inout String) {
        partialBuffer.append(text)
        while let newlineIdx = partialBuffer.firstIndex(of: "\n") {
            var line = String(partialBuffer[..<newlineIdx])
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            partialBuffer.removeSubrange(...newlineIdx)
            consumeLine(line)
        }
    }

    public func flushRemaining(_ partialBuffer: inout String) {
        if !partialBuffer.isEmpty {
            let line = partialBuffer.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            partialBuffer.removeAll(keepingCapacity: false)
            if !line.isEmpty {
                consumeLine(line)
            }
        }
    }

    public func consumeLine(_ line: String) {
        lock.lock()
        defer { lock.unlock() }

        rawLinesCount += 1
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return }

        if trimmed == "Cache hit" {
            observedCompilerHits += 1
            return
        }
        if trimmed == "Cache miss" {
            observedCompilerMisses += 1
            return
        }

        // 1. Track active target from Xcode / SwiftPM build step headers
        if let target = Self.extractTargetName(from: line) {
            currentTarget = target
        }

        // 2. Check XCTest / Swift Testing outcomes
        if let testOutcome = Self.parseTestOutcome(from: trimmed) {
            if testOutcome.passed {
                passedTests += 1
            } else if let existingIdx = failedTestsList.lastIndex(where: { $0.name == testOutcome.name }) {
                if failedTestsList[existingIdx].durationSeconds == nil {
                    failedTestsList[existingIdx].durationSeconds = testOutcome.durationSeconds
                }
                if failedTestsList[existingIdx].failureLocation == nil {
                    failedTestsList[existingIdx].failureLocation = testOutcome.failureLocation
                }
                if failedTestsList[existingIdx].failureMessage == nil {
                    failedTestsList[existingIdx].failureMessage = testOutcome.failureMessage
                }
                return
            } else {
                failedTestsList.append(testOutcome)
            }
            if let onEvent {
                onEvent(Self.encodeNDJSON([
                    "type": "test_case",
                    "name": testOutcome.name,
                    "passed": testOutcome.passed,
                    "failureMessage": testOutcome.failureMessage ?? ""
                ]))
            }
        }

        // 3. Parse file:line:col: severity: message
        if let parsed = Self.parseFileDiagnostic(from: line, defaultTarget: currentTarget, workspaceRoot: workspaceRoot) {
            switch parsed.severity {
            case .error:
                let key = parsed.deduplicationKey
                if seenKeys.insert(key).inserted {
                    errorsList.append(parsed)
                    lastWasError = true
                    emitDiagnosticNDJSON(parsed)
                } else {
                    lastWasError = nil
                }
            case .warning:
                let key = parsed.deduplicationKey
                if seenKeys.insert(key).inserted {
                    warningsList.append(parsed)
                    lastWasError = false
                    emitDiagnosticNDJSON(parsed)
                } else {
                    lastWasError = nil
                }
            case .note:
                let noteMsg = Self.formatNoteText(parsed)
                attachToLastDiagnostic(note: noteMsg, fixIt: Self.extractFixItHint(from: parsed.message))
            }
            return
        }

        // 4. Parse top-level tool errors (xcodebuild: error:, ld: error:, error: ...)
        if let topErr = Self.parseTopLevelToolError(from: trimmed, defaultTarget: currentTarget) {
            let key = topErr.deduplicationKey
            if seenKeys.insert(key).inserted {
                errorsList.append(topErr)
                lastWasError = true
                emitDiagnosticNDJSON(topErr)
            }
            return
        }

        // 5. Capture compiler source snippet / caret / inline fix-it lines (`  84 | ...` or `     | ^~~~`)
        if Self.isCodeSnippetOrCaretLine(line) {
            attachSnippetToLastDiagnostic(line)
            return
        }

        // 6. Retain a compact tail ring-buffer of meaningful lines so non-standard script/tool failures are never blank
        if !trimmed.hasPrefix("export ") && !trimmed.hasPrefix("cd ") && !trimmed.hasPrefix("note: ") && trimmed != "** BUILD FAILED **" {
            if recentFailureContextLines.count >= 10 {
                recentFailureContextLines.removeFirst()
            }
            recentFailureContextLines.append(trimmed)
        }
    }

    public func finalizeReport(
        exitCode: Int32,
        action: String = "build",
        projectLabel: String,
        profile: BuildProfile,
        assignedJobs: Int,
        durationSeconds: Double,
        casTelemetry: BuildCASTelemetryDelta? = nil
    ) -> BuildExecutionReport {
        lock.lock()
        defer { lock.unlock() }

        // Sort specific root-cause diagnostics ahead of generic cascading `Command X failed with a nonzero exit code` lines
        var orderedErrors = errorsList.sorted { a, b in
            let aGeneric = a.message.hasPrefix("Command ") && a.message.hasSuffix(" failed with a nonzero exit code")
            let bGeneric = b.message.hasPrefix("Command ") && b.message.hasSuffix(" failed with a nonzero exit code")
            if aGeneric != bGeneric {
                return !aGeneric
            }
            return false
        }

        if exitCode != 0 && orderedErrors.isEmpty && failedTestsList.isEmpty && !recentFailureContextLines.isEmpty {
            let fallbackMsg = recentFailureContextLines.suffix(5).joined(separator: " | ")
            orderedErrors.append(BuildDiagnostic(
                severity: .error,
                target: currentTarget,
                message: fallbackMsg
            ))
        }

        let report = BuildExecutionReport(
            succeeded: exitCode == 0,
            exitCode: exitCode,
            action: action,
            projectLabel: projectLabel,
            profile: profile.rawValue,
            assignedJobs: assignedJobs,
            durationSeconds: durationSeconds,
            rawLinesProcessed: rawLinesCount,
            errors: orderedErrors,
            warnings: warningsList,
            passedTestsCount: passedTests,
            failedTests: failedTestsList,
            casTelemetry: casTelemetry
        )
        if let onEvent {
            onEvent(Self.encodeNDJSON([
                "type": "build_finished",
                "succeeded": report.succeeded,
                "exitCode": Int(report.exitCode),
                "durationSeconds": report.durationSeconds,
                "errorCount": report.errors.count,
                "warningCount": report.warnings.count,
                "passedTests": report.passedTestsCount,
                "failedTests": report.failedTests.count
            ]))
        }
        return report
    }

    private func attachToLastDiagnostic(note: String?, fixIt: String?) {
        guard let isErr = lastWasError else { return }
        if isErr, !errorsList.isEmpty {
            let idx = errorsList.count - 1
            if let note, errorsList[idx].notes.count < 4 {
                errorsList[idx].notes.append(note)
            }
            if let fixIt, !errorsList[idx].fixIts.contains(fixIt) {
                errorsList[idx].fixIts.append(fixIt)
            }
        } else if !isErr, !warningsList.isEmpty {
            let idx = warningsList.count - 1
            if let note, warningsList[idx].notes.count < 3 {
                warningsList[idx].notes.append(note)
            }
            if let fixIt, !warningsList[idx].fixIts.contains(fixIt) {
                warningsList[idx].fixIts.append(fixIt)
            }
        }
    }

    private func attachSnippetToLastDiagnostic(_ snippetLine: String) {
        guard let isErr = lastWasError else { return }
        if isErr, !errorsList.isEmpty {
            let idx = errorsList.count - 1
            if errorsList[idx].codeSnippet.count < 4 {
                errorsList[idx].codeSnippet.append(snippetLine)
            }
        } else if !isErr, !warningsList.isEmpty {
            let idx = warningsList.count - 1
            if warningsList[idx].codeSnippet.count < 3 {
                warningsList[idx].codeSnippet.append(snippetLine)
            }
        }
    }

    private func emitDiagnosticNDJSON(_ diag: BuildDiagnostic) {
        guard let onEvent else { return }
        onEvent(Self.encodeNDJSON([
            "type": "diagnostic",
            "severity": diag.severity.rawValue,
            "file": diag.file ?? "",
            "line": diag.line ?? 0,
            "column": diag.column ?? 0,
            "target": diag.target ?? "",
            "message": diag.message
        ]))
    }

    // MARK: - Line Parsers

    private static func extractTargetName(from line: String) -> String? {
        if let range = line.range(of: "(in target '") {
            let after = line[range.upperBound...]
            if let endQuote = after.firstIndex(of: "'") {
                return String(after[..<endQuote])
            }
        }
        // SwiftPM format: `[12/34] Compiling HyperProjectConfig HyperConfig.swift`
        if let range = line.range(of: "] Compiling ") {
            let after = line[range.upperBound...]
            if let space = after.firstIndex(of: " ") {
                let candidate = String(after[..<space])
                if !candidate.isEmpty {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func parseFileDiagnostic(
        from line: String,
        defaultTarget: String?,
        workspaceRoot: String?
    ) -> BuildDiagnostic? {
        // Match `<path>:<line>:<col>: (error|warning|note): <msg>` or `<path>:<line>: (error|warning|note): <msg>`
        let severities: [(token: String, sev: DiagnosticSeverity)] = [
            (": error: ", .error),
            (": fatal error: ", .error),
            (": warning: ", .warning),
            (": note: ", .note)
        ]

        for (tok, sev) in severities {
            guard let sevRange = line.range(of: tok) else { continue }
            let prefix = String(line[..<sevRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            // Swift Testing issue record lines start with `✘` - let test parser handle test summary, or extract location cleanly
            if prefix.hasPrefix("✘") || prefix.hasPrefix("✔") { continue }

            let rawMessage = String(line[sevRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            var message = rawMessage
            var inlineTarget = defaultTarget
            if let tRange = message.range(of: " (in target '"),
               let endParen = message[tRange.upperBound...].firstIndex(of: "'") {
                inlineTarget = String(message[tRange.upperBound ..< endParen])
                if let closeParen = message[endParen...].firstIndex(of: ")") {
                    message = String(message[..<tRange.lowerBound]) + String(message[message.index(after: closeParen)...])
                }
            }

            let parts = prefix.split(separator: ":", omittingEmptySubsequences: false)
            let nonFileToolNames: Set<String> = [
                "xcodebuild", "clang", "clang++", "ld", "swiftc", "swift-frontend",
                "swift-build", "libtool", "ibtool", "actool", "codesign", "dsymutil", "lipo"
            ]

            var filePath: String = ""
            var lineNum: Int?
            var colNum: Int?

            if parts.count >= 3,
               let l = Int(parts[parts.count - 2]),
               let c = Int(parts[parts.count - 1]) {
                filePath = parts.dropLast(2).joined(separator: ":")
                lineNum = l
                colNum = c
            } else if parts.count >= 2, let l = Int(parts[parts.count - 1]) {
                filePath = parts.dropLast(1).joined(separator: ":")
                lineNum = l
            } else if parts.count >= 2 && parts[parts.count - 1] == "global" {
                // Interface Builder storyboard/xib global diagnostic: `/path/to/Foo.storyboard:global: warning: ...`
                filePath = parts.dropLast(1).joined(separator: ":")
            } else if (prefix.contains("/") || prefix.contains(".")) && !nonFileToolNames.contains(prefix.lowercased()) {
                // Tool diagnostic anchored to a file/bundle path without line numbers:
                // e.g. `/path/to/Interface.storyboardc: error: The file “Interface.strings” couldn’t be opened...`
                filePath = prefix
            } else {
                continue
            }

            if filePath.isEmpty || nonFileToolNames.contains(filePath.lowercased()) {
                continue
            }

            filePath = relativize(filePath, workspaceRoot: workspaceRoot)
            var fixIts: [String] = []
            if let hint = extractFixItHint(from: message) {
                fixIts.append(hint)
            }

            return BuildDiagnostic(
                severity: sev,
                file: filePath,
                line: lineNum,
                column: colNum,
                target: inlineTarget,
                message: message.trimmingCharacters(in: .whitespaces),
                fixIts: fixIts
            )
        }
        return nil
    }

    private static func parseTopLevelToolError(from trimmed: String, defaultTarget: String?) -> BuildDiagnostic? {
        let prefixes = [
            "xcodebuild: error: ",
            "ld: error: ",
            "clang: error: ",
            "clang++: error: ",
            "swiftc: error: ",
            "swift-frontend: error: ",
            "swift-build: error: ",
            "libtool: error: ",
            "ibtool: error: ",
            "actool: error: ",
            "codesign: error: ",
            "dsymutil: error: ",
            "lipo: error: ",
            "error: "
        ]
        for p in prefixes {
            if trimmed.hasPrefix(p) {
                let msg = String(trimmed.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                // Ignore generic xcodebuild cascading cancellation noise
                if msg.hasPrefix("buildStopped") {
                    return nil
                }
                return BuildDiagnostic(
                    severity: .error,
                    target: defaultTarget,
                    message: msg
                )
            }
        }
        if trimmed.hasPrefix("Undefined symbols for architecture ") ||
           (trimmed.hasPrefix("Command ") && trimmed.hasSuffix(" failed with a nonzero exit code")) {
            return BuildDiagnostic(severity: .error, target: defaultTarget, message: trimmed)
        }
        return nil
    }

    private static func parseTestOutcome(from trimmed: String) -> TestCaseOutcome? {
        // XCTest: `Test Case '-[Suite testName]' passed (0.012 seconds).`
        if trimmed.hasPrefix("Test Case '"),
           let closeQuote = trimmed.dropFirst(11).firstIndex(of: "'") {
            let name = String(trimmed.dropFirst(11)[..<closeQuote])
            let rest = String(trimmed[trimmed.index(after: closeQuote)...])
            if rest.contains(" passed (") {
                return TestCaseOutcome(name: name, passed: true, durationSeconds: extractSeconds(from: rest))
            } else if rest.contains(" failed (") {
                return TestCaseOutcome(name: name, passed: false, durationSeconds: extractSeconds(from: rest))
            }
        }

        // Swift Testing: `✔ Test "name" passed after 0.002 seconds.` or `✘ Test "name" failed after ...`
        // Exclude summary footer lines (`✔ Test run with N tests ...` / `✘ Test run with N tests ...`).
        if trimmed.hasPrefix("✔ Test run with ") || trimmed.hasPrefix("✘ Test run with ") {
            return nil
        }
        if trimmed.hasPrefix("✔ Test ") && trimmed.contains(" passed after ") {
            let name = extractSwiftTestingName(from: trimmed, prefix: "✔ Test ", marker: " passed after ")
            return TestCaseOutcome(name: name, passed: true, durationSeconds: extractSeconds(from: trimmed))
        }
        if trimmed.hasPrefix("✘ Test ") {
            if trimmed.contains(" recorded an issue at ") {
                let parts = trimmed.components(separatedBy: " recorded an issue at ")
                let name = String(parts[0].dropFirst("✘ Test ".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                let detail = parts.count > 1 ? parts[1] : ""
                let locAndMsg = detail.split(separator: ":", maxSplits: 3)
                if locAndMsg.count >= 4 {
                    let loc = "\(locAndMsg[0]):\(locAndMsg[1]):\(locAndMsg[2])"
                    let msg = String(locAndMsg[3]).trimmingCharacters(in: .whitespaces)
                    return TestCaseOutcome(name: name, passed: false, failureLocation: loc, failureMessage: msg)
                }
                return TestCaseOutcome(name: name, passed: false, failureMessage: detail)
            } else if trimmed.contains(" failed after ") {
                let name = extractSwiftTestingName(from: trimmed, prefix: "✘ Test ", marker: " failed after ")
                return TestCaseOutcome(name: name, passed: false, durationSeconds: extractSeconds(from: trimmed))
            }
        }
        return nil
    }

    private static func extractSwiftTestingName(from text: String, prefix: String, marker: String) -> String {
        let stripped = String(text.dropFirst(prefix.count))
        if let r = stripped.range(of: marker) {
            return String(stripped[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return stripped
    }

    private static func extractSeconds(from text: String) -> Double? {
        let tokens = text.components(separatedBy: CharacterSet(charactersIn: " ()"))
        for i in 0 ..< tokens.count where tokens[i].hasPrefix("second") && i > 0 {
            if let v = Double(tokens[i - 1]) { return v }
        }
        return nil
    }

    private static func isCodeSnippetOrCaretLine(_ line: String) -> Bool {
        guard let pipeIdx = line.firstIndex(of: "|") else { return false }
        let left = line[..<pipeIdx].trimmingCharacters(in: .whitespaces)
        return left.isEmpty || left.allSatisfy(\.isNumber)
    }

    private static func extractFixItHint(from message: String) -> String? {
        let markers = ["did you mean ", "insert ", "replace ", "add ", "use ", "wrap "]
        let lower = message.lowercased()
        for m in markers where lower.contains(m) {
            return message
        }
        return nil
    }

    private static func formatNoteText(_ diag: BuildDiagnostic) -> String {
        if let f = diag.file, let l = diag.line {
            return "\(f):\(l): \(diag.message)"
        }
        return diag.message
    }

    private static func relativize(_ path: String, workspaceRoot: String?) -> String {
        guard let ws = workspaceRoot, !ws.isEmpty else { return path }
        let stdWS = URL(fileURLWithPath: ws).resolvingSymlinksInPath().path
        let stdPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if stdPath.hasPrefix(stdWS + "/") {
            return String(stdPath.dropFirst(stdWS.count + 1))
        }
        if path.hasPrefix(ws + "/") {
            return String(path.dropFirst(ws.count + 1))
        }
        return path
    }

    private static func encodeNDJSON(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

/// Formatters rendering `BuildExecutionReport` into token-optimized Agent text, JSON, or OASIS SARIF v2.1.0.
public enum HyperDiagnosticsRenderer {
    public static func render(report: BuildExecutionReport, format: OutputFormat) throws -> String {
        switch format {
        case .human, .agent:
            return renderAgentSummary(report: report)
        case .json:
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try enc.encode(report), as: UTF8.self)
        case .ndjson:
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            return String(decoding: try enc.encode(report), as: UTF8.self)
        case .sarif:
            return try renderSARIF(report: report)
        }
    }

    /// Token-optimized LLM summary (~20-35 lines) conserving >98% context tokens compared to raw `xcodebuild` stdout.
    public static func renderAgentSummary(report: BuildExecutionReport, maxErrors: Int = 12, maxWarnings: Int = 5) -> String {
        var lines: [String] = []
        let statusWord = report.succeeded ? "SUCCEEDED" : "FAILED (exit \(report.exitCode))"
        var casSegment = ""
        if let cas = report.casTelemetry {
            if cas.directL1MmapHit && (cas.actionHits + cas.actionMisses == 0) {
                casSegment = " | CAS: incremental up-to-date (0 recompiles)"
            } else {
                casSegment = String(
                    format: " | CAS: %d/%d hits (%.1f%%)",
                    cas.actionHits,
                    cas.actionHits + cas.actionMisses,
                    cas.hitRatePercent
                )
            }
        }

        lines.append(String(
            format: "[hyperbuild:%@] %@ in %.2fs | Target: %@ | Jobs: %d%@ | Raw log compressed: %d lines",
            report.profile,
            statusWord,
            report.durationSeconds,
            report.projectLabel,
            report.assignedJobs,
            casSegment,
            report.rawLinesProcessed
        ))

        if report.passedTestsCount > 0 || !report.failedTests.isEmpty {
            lines.append("TESTS: \(report.passedTestsCount) passed, \(report.failedTests.count) failed")
            for (idx, fail) in report.failedTests.prefix(maxErrors).enumerated() {
                let loc = fail.failureLocation.map { " @ \($0)" } ?? ""
                let msg = fail.failureMessage.map { " -> \($0)" } ?? ""
                lines.append("  ✘ [\(idx + 1)] \(fail.name)\(loc)\(msg)")
            }
        }

        if !report.errors.isEmpty {
            lines.append("ERRORS (\(report.errors.count) unique):")
            for (idx, err) in report.errors.prefix(maxErrors).enumerated() {
                let loc = formatLocation(err)
                let tgt = err.target.map { " [Target: \($0)]" } ?? ""
                lines.append("\(idx + 1). \(loc)\(tgt)")
                lines.append("   error: \(err.message)")
                for snip in err.codeSnippet.prefix(3) {
                    lines.append("   \(snip)")
                }
                for fix in err.fixIts.prefix(2) {
                    lines.append("   fix-it: \(fix)")
                }
                for note in err.notes.prefix(2) {
                    lines.append("   note: \(note)")
                }
            }
            if report.errors.count > maxErrors {
                lines.append("... and \(report.errors.count - maxErrors) additional unique errors.")
            }
        }

        if !report.warnings.isEmpty {
            if report.succeeded || report.errors.isEmpty {
                lines.append("WARNINGS (\(report.warnings.count) unique):")
                for (idx, warn) in report.warnings.prefix(maxWarnings).enumerated() {
                    lines.append("\(idx + 1). \(formatLocation(warn)): warning: \(warn.message)")
                }
                if report.warnings.count > maxWarnings {
                    lines.append("... and \(report.warnings.count - maxWarnings) more warnings.")
                }
            } else {
                lines.append("WARNINGS: \(report.warnings.count) unique (suppressed while errors remain)")
            }
        }

        return lines.joined(separator: "\n")
    }

    public static func renderSARIF(report: BuildExecutionReport) throws -> String {
        let allDiags = report.errors + report.warnings
        let results: [[String: Any]] = allDiags.map { diag in
            let level = (diag.severity == .error) ? "error" : "warning"
            var item: [String: Any] = [
                "ruleId": diag.target ?? "swift-clang-diagnostic",
                "level": level,
                "message": ["text": diag.message]
            ]
            if let file = diag.file {
                var region: [String: Any] = [:]
                if let l = diag.line { region["startLine"] = l }
                if let c = diag.column { region["startColumn"] = c }
                var phys: [String: Any] = [
                    "artifactLocation": ["uri": file]
                ]
                if !region.isEmpty {
                    phys["region"] = region
                }
                item["locations"] = [["physicalLocation": phys]]
            }
            return item
        }

        let sarif: [String: Any] = [
            "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
            "version": "2.1.0",
            "runs": [[
                "tool": [
                    "driver": [
                        "name": "HyperSwiftBuild",
                        "informationUri": HyperBuildAttribution.projectURL,
                        "version": "0.5.0"
                    ]
                ],
                "results": results
            ]]
        ]
        let data = try JSONSerialization.data(withJSONObject: sarif, options: [.prettyPrinted, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private static func formatLocation(_ d: BuildDiagnostic) -> String {
        switch (d.file, d.line, d.column) {
        case (let f?, let l?, let c?): return "\(f):\(l):\(c)"
        case (let f?, let l?, nil): return "\(f):\(l)"
        case (let f?, nil, _): return f
        default: return "<build>"
        }
    }
}
