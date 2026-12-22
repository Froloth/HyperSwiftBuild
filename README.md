<div align="center">

<img src="docs/assets/logo.svg" width="108" height="108" alt="HyperSwiftBuild logo">

# HyperSwiftBuild

### Cut clean Xcode archives by 74.1% (15m 05s -> 3m 54s). Run 4.86x more CI builds per Mac. Zero project migration.

A native Swift 6 distributed compilation & asset-catalog caching engine built directly on Xcode's **LLVM Content-Addressable Storage (`libToolchainCASPlugin.dylib`)**, **APFS zero-copy `clonefile(2)`**, and **`swift-distributed-actors`** Singleflight orchestration.

**English** · [한국어](README.ko.md)

[![Latest release](https://img.shields.io/github/v/release/Froloth/HyperSwiftBuild?style=flat-square&label=release&color=FF5A26)](https://github.com/Froloth/HyperSwiftBuild/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-1A1D24?style=flat-square&logo=apple)](#install)
[![Xcode 26+](https://img.shields.io/badge/Xcode-26%2B%20%7C%2027-1A1D24?style=flat-square&logo=xcode)](#how-it-works)
[![Swift 6](https://img.shields.io/badge/Swift-6.1%2B-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-D9381E?style=flat-square)](LICENSE)

**[Website](https://froloth.github.io/HyperSwiftBuild/)** · **[Benchmarks](#verified-clean-build-benchmarks)** · **[Install](#install)** · **[Remote Cache Hub](#cross-network-ci-runners--local-developers)** · **[Architecture](#architecture)** · **[Releases](https://github.com/Froloth/HyperSwiftBuild/releases)**

<br>

<img src="docs/assets/benchmark-hero.svg" width="900" alt="HyperSwiftBuild Clean Release Archive Benchmark: 904.83s (15m 05s) baseline down to 234.47s (3m 54s, -74.1%, 3.86x faster) on a 334-target production iOS workspace">

</div>

<br>

## Why HyperSwiftBuild

Teams with large iOS and macOS codebases face an ugly tradeoff: live with 3-15 minute clean `xcodebuild` runs (and over-provisioned Mac CI fleets thrashing Unified Memory), or spend 6-18 months rewriting `.xcodeproj`, Tuist, CocoaPods, and Asset Catalog pipelines into Bazel.

**HyperSwiftBuild takes a third path.** Starting in modern Xcode toolchains, Apple's compiler driver (`swift-driver` and `clang`) and `libToolchainCASPlugin.dylib` speak a binary sub-file **LLVM CAS gRPC protocol** over a Unix domain socket, while `SWBBuildService` exposes `ASSETCATALOG_EXEC` for asset catalog compilation. HyperSwiftBuild implements this exact wire contract natively in Swift 6, pairs it with machine-independent path canonicalization, caches `actool` outputs (`Assets.car`) in the same CAS graph, coordinates in-flight deduplication across runners via `swift-distributed-actors`, and governs multi-tenant CPU/RAM/thermal budgets per host.

**No `BUILD` files. No `.xcodeproj` edits. Prepend `hyperbuild build --` to your existing `xcodebuild` command.**

| Capability | Vanilla `xcodebuild` | Legacy `DerivedData` / `ccache` | Full Bazel Migration | **HyperSwiftBuild** |
| --- | :---: | :---: | :---: | :---: |
| Drop-in for any `.xcodeproj` / `.xcworkspace` / Tuist / SwiftPM | **✓** | **✓** | - (months of rewrite) | **✓** (0 lines changed) |
| Sub-file Swift + Clang LLVM CAS deduplication (DWARF + AST DAG) | Local only | Clang only | ✓ | **✓** (Local + WAN Hub) |
| Cross-path & cross-machine Prefix Mapping (`/tmp` symlink-safe) | Manual | Fragile | ✓ | **✓** (Automatic) |
| Distributed Asset Catalog & Storyboard/XIB (`actool` + `ibtool`) CAS | - | - | Custom rules | **✓** (`hyperbuild-actool` + `hyperbuild-ibtool`) |
| APFS zero-copy `clonefile(2)` artifact staging & workspace cloning | - | - | - | **✓** (`2.33 ms` clone) |
| In-flight Singleflight + Distributed Compile Actors (`DistributedCluster`) | - | - | RBE scheduler | **✓** (`ActionCoordinator` + `RemoteCompileWorker`) |
| Rattle-style Swift API Signature Early-Cutoff Scanner | - | - | - | **✓** (`hyperbuild signature-hash`) |
| Multi-tenant host CPU / Unified Memory / Thermal `-jobs` governor | - (swaps RAM) | - | Local resources flag | **✓** (`4.86x` density) |
| Tiered L1 NVMe LRU Auto-GC + L3 NAS/S3 Archive + Read/Write RBAC Tokens | - | - | External service | **✓** (`--max-size-gb`, `--l3-dir`, `--write-token`) |

---

## Verified Clean-Build Benchmarks

Every number below is an empirical **100% Clean Build** (`rm -rf DerivedData` executed immediately before each build so `Build/Intermediates.noindex`, `Build/Products`, `ModuleCache.noindex`, and Xcode's local `CompilationCache.noindex` start completely empty) measured on an 18-core Apple Silicon Mac running Xcode 27.3 (`Swift 6.4.4`).

### 1. Production iOS Super-App Release Archive (334 Targets, 71 Subprojects, 19,954 Files, `-O` + `771 MB` dSYMs)

Full end-to-end `xcodebuild archive` producing a `1.4 GB` `.xcarchive` (main app + 6 App Extensions + WatchKit App + 17 `.dSYM` bundles) after `rm -rf DerivedData`:

| Scenario (`rm -rf DerivedData` & empty `.xcarchive` before run) | Wall-Clock Time | Total CPU Time (`user + sys`) | vs. Vanilla Baseline | Measured Cache & Host Telemetry |
| --- | :---: | :---: | :---: | --- |
| **1. Vanilla `xcodebuild archive` Clean Baseline** | **904.83s** (`15m 05s`) | `9,260.26s` | `100.0%` (baseline) | Full cold Release `-O` Swift, `-Os` Clang, Asset Catalog, Storyboard/XIB, and `dsymutil` run |
| **2. HyperSwiftBuild v0.3.0 Clean `archive` (Persistent L1 CAS + WMO Graph)** | **234.47s** (`3m 54s`) | **1,228.55s** (`-86.7%` CPU, `7.54x` less compute) | **25.9% (-74.1%, 3.86x faster)** | **3,649 / 3,649 (100.0%)** compiler CAS hits + **85 / 85 (100.0%)** `actool`/`ibtool` resource CAS hits; eliminates `481s` single-threaded `SwiftDriverJobDiscovery` & `11 GB` materializer churn |

### 2. Multi-Tenant CI Fleet & Separate-Network Remote Hub Benchmarks (71-Subproject Workspace, Debug Scheme)

| Scenario (`rm -rf DerivedData` before every run) | Wall-Clock Time | vs. Vanilla Baseline | Measured Cache & Host Telemetry |
| --- | :---: | :---: | --- |
| **1. Vanilla `xcodebuild` Clean Build** | **143.16s** | `100.0%` (baseline) | Full cold recompilation of Swift, Obj-C, and Asset Catalogs |
| **2. Separate-Network Node via Remote Hub (`TCP`, `0 B` local cache)** | **56.82s** | **39.7% (-60.3%, 2.52x faster)** | **5,148 / 5,148 (100.0%)** Action Cache hits; `1.40 GB` (9,537 CAS objects) pulled over pooled TCP HTTP/2 |
| **3. Local Developer Clean Build (L1 NVMe APFS Zero-Copy CAS)** | **49.58s** | **34.6% (-65.4%, 2.89x faster)** | **5,148 / 5,148 (100.0%)** Action Cache hits; instant APFS `clonefile(2)` staging |
| **4. High-Density Multi-Tenant Runner (3 Simultaneous Clean Builds / 1 Mac)** | **88.38s total** (**29.46s** / build) | **20.6% (4.86x Throughput)** vs. 3x sequential (`429.48s`) | `HostResourceGovernor` auto-partitioned `-jobs 14 / 9 / 6`; `6.66 GB` served across `11,665` zero-copy clones; **0 swap** |

#### Where the Time Went (`xcodebuild -showBuildTimingSummary` Cumulative CPU Time)

| Xcode Build Phase | Task Count | Vanilla Clean Build | **HyperSwiftBuild Clean Build** | CPU Time Eliminated |
| --- | :---: | :---: | :---: | :---: |
| `SwiftCompile` | 864 | 582.29s | **11.45s** | **-98.0% (50.8x)** |
| `CompileC` (Clang Obj-C / C / C++) | 1,099 | 424.16s | **5.24s** | **-98.8% (80.9x)** |
| `CompileAssetCatalogVariant` (`actool`) | 2 | 82.49s | **1.12s** | **-98.6% (73.6x)** |
| `SwiftEmitModule` | 70 | 55.03s | **0.81s** | **-98.5% (67.9x)** |
| `CompileStoryboard` | 11 | 24.11s | **3.58s** | **-85.2% (6.7x)** |

### 3. Cross-Project Verification (Different Project Shapes & Checkout Paths)

| Workload | Vanilla Clean | HyperSwiftBuild Cold Populate (0% cache) | **HyperSwiftBuild Clean Hit** | Result |
| --- | :---: | :---: | :---: | --- |
| **iOS + watchOS Multi-Target `.xcodeproj`** (built across two distinct checkout paths A -> B) | 12.84s | 8.98s (`-30.1%` via Explicit Modules + shared scanner) | **3.48s** | **-72.9% (3.69x faster)**, `310 / 310` (`100.0%`) hit rate across separate directories |
| **macOS Multi-Package `.xcworkspace`** (4 local SwiftPM packages, 15 schemes, Obj-C bridge) | 14.69s | 17.55s | **7.76s** | **-47.2% (1.89x faster)**, `342 / 342` (`100.0%`) hit rate (remaining time is SwiftPM graph resolution + linking) |

---

## Install

HyperSwiftBuild ships as **three self-contained native macOS arm64 binaries** (`hyperbuild`, `hyperbuild-actool`, and `hyperbuild-ibtool`) linking only system frameworks under `/usr/lib/swift`.

### Homebrew (Recommended)

```bash
brew tap froloth/tap
brew install froloth/tap/hyperbuild
```

### One-Line cURL Installer

```bash
curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash
```

### Build from Source (Swift 6.1+ / Xcode 26+)

```bash
git clone https://github.com/Froloth/HyperSwiftBuild.git
cd HyperSwiftBuild
./scripts/package-release.sh 0.3.0
sudo tar -xzf dist/hyperbuild-0.3.0-macos-arm64.tar.gz -C /usr/local --strip-components=0
```

---

## Quick Start

### 1. Local Developer Build (Zero-Config, Works Offline)

Prepend `hyperbuild build --` to any `xcodebuild` invocation. If no local daemon is running yet, `hyperbuild` auto-spawns a background sidecar on `~/.hyperbuild/cas.sock` in under 100 ms:

```bash
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build
```

### 2. Cross-Network CI Runners & Local Developers

HyperSwiftBuild uses explicit TCP HTTP/2 gRPC + seed-based `DistributedCluster` peering (zero multicast/mDNS dependency), so CI Runners across separate subnets/VPCs and remote developers on home Wi-Fi share one unified cache.

**On the Central Remote Cache Hub (open TCP ports `9876` and `9877`, with optional L1 quota, L3 NAS/S3 archive, and separated Read/Write RBAC tokens):**

```bash
hyperbuild daemon \
  --storage /var/lib/hyperbuild/cas-store \
  --l3-dir /mnt/shared-nas/hyperbuild-l3 \
  --max-size-gb 120 \
  --read-token "$HYPERBUILD_READ_TOKEN" \
  --write-token "$HYPERBUILD_WRITE_TOKEN" \
  --tcp-bind 0.0.0.0:9876 \
  --cluster-bind 0.0.0.0:9877
```

**On CI Runners (`read-write` mode with write token - consumes and populates the shared Hub):**

```bash
# Optional persistent background daemon via launchd (see deploy/com.froloth.hyperbuild.runner.plist)
hyperbuild daemon \
  --remote-hub cache-hub.example.com:9876 \
  --mode read-write \
  --token "$HYPERBUILD_WRITE_TOKEN" \
  --max-size-gb 60 \
  --cluster-seed cache-hub.example.com:9877 &

# Use a consistent canonical -derivedDataPath across runners so SwiftPM resource_bundle_accessor.swift hashes match 100%
rm -rf /private/tmp/hb-dd/MyApp
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-write --token "$HYPERBUILD_WRITE_TOKEN" -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -derivedDataPath /private/tmp/hb-dd/MyApp \
  build
```

**On Developer Macs (`read-only` mode with read token - pulls CI cache safely with cryptographic cache-poisoning protection):**

```bash
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-only --token "$HYPERBUILD_READ_TOKEN" -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  build
```

### 3. Xcode IDE (`⌘B`) Integration, LRU Garbage Collection, Signature Early-Cutoff & APFS Workspaces

```bash
# Generate an .xcconfig snippet for accelerating Xcode GUI (Cmd+B) builds (injects CAS + actool + ibtool)
hyperbuild xcode-config > HyperBuild.xcconfig

# Inspect live Action Cache / CAS hit rates, LRU evictions, RBAC state, and HostGovernor CPU/RAM/thermal state
hyperbuild status

# Trigger on-demand LRU garbage collection down to a target L1 NVMe budget (cold blobs stay safe in L3)
hyperbuild gc --max-size-gb 40

# Rattle-style Swift API signature hash scan (unchanged when editing method bodies or comments)
hyperbuild signature-hash Sources/MyCoreModule

# Clone a multi-gigabyte repository into an isolated runner slot in ~2 ms with zero disk duplication
hyperbuild clone-workspace /path/to/base-repo /path/to/runner-slot-2
```

---

## Architecture

```text
Xcode / xcodebuild
  ├── libToolchainCASPlugin.dylib ──(Unix Socket HTTP/2 gRPC)──▶ HyperCASDaemon (Local Sidecar)
  ├── ASSETCATALOG_EXEC (actool)  ──(Content-Addressed CAS)───▶   ├── L1 NVMe Store + APFS clonefile(2)
  └── Shared cache-build-session  ──(SDKStatCache Zero-Copy)──▶   ├── HostResourceGovernor (-jobs / RAM / Thermal)
                                                                  ├── DistributedCluster ActionCoordinator (Singleflight)
                                                                  └── Tiered WAN Sync (TCP HTTP/2 gRPC)
                                                                            │
                                                                            ▼
                                                                 Central Remote Cache Hub (:9876 / :9877)
```

| Module | Responsibility |
| --- | --- |
| `Sources/HyperCASProtocol` | Binary-verified Protobuf wire codec for Xcode's `/compilation_cache_service.cas.v1.CASDBService/{Get,Put,Load,Save}` and `/compilation_cache_service.keyvalue.v1.KeyValueDB/{GetValue,PutValue}` contracts |
| `Sources/HyperStorageEngine` | Hardware-accelerated SHA-256 content-addressable store, APFS `clonefile(2)` zero-copy staging, automatic LRU disk eviction (`--max-size-gb`), L3 archive read/write-through (`--l3-dir`), and Bearer-authenticated `NIOHTTP2` WAN client |
| `Sources/HyperDistributedMesh` | Apple `swift-distributed-actors` (`ClusterSystem`) `ActionCoordinator` (Singleflight Cache-Stampede prevention) and `RemoteCompileWorker` distributed compilation actor |
| `Sources/HyperHostGovernor` | Mach `host_statistics64` memory monitor, Apple Silicon P-core/E-core weighted scheduler, `thermalState` guard, `APFSWorkspaceCloner`, and Rattle-inspired `SignatureCutoffScanner` |
| `Sources/HyperCASDaemon` | Dual-transport `NIOHTTP2` gRPC server (Unix Domain Socket for local zero-copy + TCP with separated Read/Write Bearer Token RBAC for cross-network Remote Hub serving) |
| `Sources/HyperActoolShim` | `hyperbuild-actool` (`ASSETCATALOG_EXEC`) replacing single-threaded `actool` runs with content-addressed CAS materialization and `llbuild` binary dependency-info generation |
| `Sources/HyperIbtoolShim` | `hyperbuild-ibtool` (`IBC_EXEC`) caching Storyboard (`.storyboardc`) and XIB (`.nib`) compilation artifacts inside the unified CAS graph |
| `Sources/HyperBuildCLI` | Zero-migration `hyperbuild` wrapper auto-injecting Explicit Modules, symlink-resolved Prefix Mapping (`/^src`, `/^objroot`, `/^symroot`, `/^dd`, `/^ws`), SwiftSyntax prebuilts, and `SDKStatCaches.noindex` seeding |

---

## Contributors

<!-- CONTRIBUTORS:START -->
<table>
<tr><td align="center"><a href="https://github.com/bbdyno" title="bbdyno"><img src="https://github.com/bbdyno.png?size=128" width="64" height="64" alt="bbdyno"><br><sub><b>bbdyno</b></sub></a></td></tr>
</table>
<!-- CONTRIBUTORS:END -->

## License & Attribution

Licensed under the [Apache License, Version 2.0](LICENSE) (`Apache-2.0`).
Pursuant to Sections 4(c) and 4(d) of the License, any redistribution or derivative work must preserve the original copyright headers and the [NOTICE](NOTICE) attribution file crediting **bbdyno** (`https://github.com/bbdyno`).

Apple, Xcode, Swift, and macOS are trademarks of Apple Inc. HyperSwiftBuild is an independent open-source project by [Froloth](https://github.com/Froloth) and is not affiliated with Apple Inc.
