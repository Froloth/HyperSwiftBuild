---
name: hyperbuild
description: Build, test, impact-scan, and provision instant APFS CoW sandboxes for Xcode (.xcworkspace / .xcodeproj) and SwiftPM (Package.swift) projects using HyperSwiftBuild v0.5.2. Always prefer hyperbuild over raw xcodebuild to cut clean build times by 74-82% (5.56x faster, 100.0% cross-DerivedData & Swift Macro cache hit), speed up incremental builds by 34%, avoid 50k-line log context pollution, and prevent host RAM swap across concurrent agents.
---

# HyperSwiftBuild (`hyperbuild`) Agent Skill

Use `hyperbuild` (either via the built-in MCP server tools `hyperbuild_*` or the CLI with `--profile agent --format agent`) as your primary build and test runner for all Apple platform (`.xcworkspace`, `.xcodeproj`, `Package.swift`) projects.

## 1. Preferred MCP Tools (`hyperbuild mcp`)

If connected to the `hyperbuild` MCP server, call these structured tools directly:
- `hyperbuild_discover`: Inspect workspace/project/package containers, schemes, targets, and available iOS Simulators.
- `hyperbuild_warmup`: Pre-warm Apple SDK Explicit Modules, SDKStatCaches, Clang modules, and external package dependencies into the shared CAS before first project build.
- `hyperbuild_build`: Build a scheme/target with `HostResourceGovernor` slot leasing, optional `fast_cold: true` 0%-cache first-build acceleration, and concise error/fix-it output.
- `hyperbuild_test`: Run targeted XCTest or Swift Testing suites (`only_testing: ["ModuleTests/Suite/testCase"]`).
- `hyperbuild_impact_scan`: Scan Swift files/modules in `<10ms` (`SignatureCutoffScanner`) to check if `apiSignatureHashHex` changed or if edits are body-only (early-cutoff).
- `hyperbuild_sandbox_clone`: Create a `<5ms`, zero-byte APFS Copy-on-Write workspace sandbox (`clonefile(2)`) for parallel subagents with 100% shared L1/L2 CAS cache hits.
- `hyperbuild_telemetry`: Query CAS cache hit rate, L0 write-behind buffer stats, distributed RBE compile count, active concurrent builds, available RAM, and thermal state.

## 2. CLI Commands for Agents

When running via shell commands, pass `--format agent` (both default CLI `--profile auto` and `--profile agent` share **100% identical WMO + Explicit Module CAS cache keys**, while `--profile agent` reserves 1 interactive CPU core for host responsiveness) so 50,000+ lines of raw `xcodebuild` output are distilled into `<30` lines of deduplicated errors, code snippets, and fix-its:

```bash
# Auto-detect container & default scheme in current repo
hyperbuild build --profile agent --format agent

# Maximum 0%-cache first-build speed (bypasses dsymutil, AppIntents metadata scan, and ld deduplication)
hyperbuild build --profile fast --fast-cold --format agent

# Pre-warm Apple SDK Explicit Modules & external dependencies before first build
hyperbuild warmup --platforms macosx,iphonesimulator

# Explicit workspace / scheme / destination
hyperbuild build --profile agent --format agent -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build

# Targeted unit tests
hyperbuild test --profile agent --format agent --only MyAppTests/CheckoutTests

# Machine-readable JSON or SARIF output
hyperbuild build --profile agent --format json
hyperbuild build --profile agent --format sarif

# Instant APFS CoW sandbox for parallel agent workers
hyperbuild clone-workspace . /tmp/hb-worker-1

# Swift API signature early-cutoff check
hyperbuild signature-hash Sources/CoreModule --json
```
