<div align="center">

<img src="docs/assets/logo.svg" width="108" height="108" alt="HyperSwiftBuild logo">

# HyperSwiftBuild

### Cut 334-target clean Xcode builds by 82.0% (14m 56s → 2m 41s) and Release archives by 74.1% (15m 05s → 3m 54s). Beat vanilla incremental builds by 34.1%. Zero project edits.

Put `hyperbuild build --` in front of your existing `xcodebuild` command.<br>
An external persistent cache vault that survives `rm -rf DerivedData`, a parallel WMO graph that crushes single-threaded queues, asset & storyboard caching, and 100% cross-machine cache sharing — built natively in Swift 6.

**English** · [한국어](README.ko.md)

[![Latest release](https://img.shields.io/github/v/release/Froloth/HyperSwiftBuild?style=flat-square&label=release&color=FF5A26)](https://github.com/Froloth/HyperSwiftBuild/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-1A1D24?style=flat-square&logo=apple)](#install)
[![Xcode 26+](https://img.shields.io/badge/Xcode-26%2B%20%7C%2027-1A1D24?style=flat-square&logo=xcode)](#how-a-15-minute-clean-build-drops-to-3m-54s)
[![Swift 6](https://img.shields.io/badge/Swift-6.1%2B-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-D9381E?style=flat-square)](LICENSE)

**[Website](https://froloth.github.io/HyperSwiftBuild/)** · **[Visual How-It-Works](#how-a-15-minute-clean-build-drops-to-3m-54s)** · **[Team Wiki Handbook](wiki/Home.md)** · **[Interactive Diagram](https://froloth.github.io/HyperSwiftBuild/interactive-architecture.html)** · **[Benchmarks](#verified-clean-build-benchmarks)** · **[Install](#install)**

<br>

<img src="docs/assets/benchmark-hero.svg" width="920" alt="HyperSwiftBuild Clean Release Archive Benchmark: 904.83s (15m 05s) baseline down to 234.47s (3m 54s, -74.1%, 3.86x faster) on a 334-target production iOS workspace">

</div>

<br>

## Why We Built This

If you work on a large iOS or macOS app, you know the painful choice teams get stuck with: either accept 10–15 minute clean `xcodebuild` waits (and expensive Mac CI servers thrashing Unified Memory into swap), or spend half a year rewriting working `.xcodeproj`, Tuist, CocoaPods, and Asset Catalog setups into Bazel.

**There had to be a practical middle ground.**
Modern Xcode toolchains already speak a binary Content-Addressable Storage protocol (`libToolchainCASPlugin.dylib`) over a local socket and expose clean hooks for resource compilers (`ASSETCATALOG_EXEC`, `IBC_EXEC`). The catch? Turning on compiler caching alone barely gets you a quarter of the way there because hidden single-threaded bottlenecks immediately take over.

HyperSwiftBuild wraps your existing `xcodebuild` command — **zero `BUILD` files, zero `.xcodeproj` changes** — and removes all six bottlenecks together.

| Capability | Vanilla `xcodebuild` | Legacy `DerivedData` / `ccache` | Full Bazel Rewrite | **HyperSwiftBuild** |
| --- | :---: | :---: | :---: | :---: |
| Works directly on `.xcodeproj` / `.xcworkspace` / Tuist / SwiftPM | **✓** | **✓** | - (months of migration) | **✓** (0 lines changed) |
| Sub-file Swift + Clang LLVM CAS sharing (Local + Team Hub) | Local only | Clang only | ✓ | **✓** |
| 100% cache hits across different folder paths (`/tmp` symlink & Swift Macro safe) | Manual | Fragile | ✓ | **✓** (Dual `realpath` + Host Macro Pin) |
| Asset Catalog (`Assets.car`) & Storyboard/XIB caching | - | - | Custom rules | **✓** (`82.5s → 1.1s`) |
| Zero-copy APFS `clonefile(2)` artifact staging & workspace clones | - | - | - | **✓** (`2.33 ms` clone) |
| Singleflight deduplication across parallel CI runners | - | - | RBE scheduler | **✓** (`ActionCoordinator`) |
| Swift API Signature Early-Cutoff scanner (stops rebuild dominoes) | - | - | - | **✓** (`7 ms` scan) |
| Multi-slot RAM / CPU / Thermal `-jobs` governor (prevents swap) | - (swaps RAM) | - | Manual flag | **✓** (`4.86x` throughput) |
| Auto LRU disk cleanup + L3 NAS archive + Read/Write token safety | - | - | External service | **✓** |
| **0%-Cache Cold-Build Engine** (L0 Write-Behind + Parallel WMO + `warmup` + `--fast-cold`) | - | Slower on miss | Manual setup | **✓** (`-51.0%` CPU / **`-54.5%`** fast-cold) |
| **Multi-Mac Distributed Compilation (RBE)** across LAN Mac Runners | - | `distcc` (C only) | Cloud RBE cluster | **✓** (`--rbe-worker` + `--distributed-compile`) |
| Zero-touch Xcode GUI (`⌘B`) hook (IndexStore & Previews safe) | Built-in | Breaks clean | Breaks Previews | **✓** (`global` / `SWBProxy`) |
| Native `sourcekit-lsp` BSP server (VS Code, Cursor, Neovim, Zed) | - | - | Custom BSP | **✓** (`hyperbuild bsp`) |
| AI Agent MCP server + 99% log token compression (`--format agent`) | 50k-line spam | - | - | **✓** (`hyperbuild mcp`, 7 tools) |

---

## How a 15-Minute Clean Build Drops to 3m 54s

When we first tested flipping on a naive compiler cache on a 334-target production iOS app, **the 15m 05s clean archive only dropped to 11m 31s (-23.6%).** People were still waiting over 11 minutes!

Why? **Because Xcode build time is an onion.** The instant Swift and Obj-C compilation shrink by 98%, hidden single-threaded choke points that nobody noticed before suddenly eat up the entire clock.

<p align="center">
  <img src="docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="Editorial illustration showing congested raw build blocks passing through a precision vermilion vault into fast parallel assembly lanes">
</p>

<p align="center">
  <img src="docs/assets/diagrams/01-onion-bottlenecks-en.svg" width="940" alt="Timeline comparing 15m 05s Vanilla Xcode vs 11m 31s Naive Compiler Cache vs 3m 54s HyperSwiftBuild">
</p>

Here is what happens step-by-step the moment you run `hyperbuild build --`:

```mermaid
flowchart LR
    A["Start Build<br/>hyperbuild build --"] --> B["1. Path Washer<br/>Scrub mismatched paths into /^ws"]
    B --> C["2. RAM Traffic Cop<br/>Check free RAM & lease safe -jobs"]
    C --> D["3. WMO Highway<br/>481s 1-core job queue → 0s"]
    D --> E{"4. External Vault<br/>Code + Assets.car + XIBs"}
    E -->|"Already in vault!"| F["5. Zero-Copy Pointer<br/>Linked in 2.33ms · 0 bytes copied"]
    E -->|"New code"| G["5-B. Singleflight Mesh<br/>1 runner compiles, peers wait at 0% CPU"]
    F --> H["6. Final Link & Package<br/>Done in 3m 54s!"]
    G --> H
```

---

### 1. Move the Safe Outside the Room — External `~/.hyperbuild` Vault & Zero-Copy Pointers

By default, Xcode keeps its compiler cache and prebuilt Apple SDK modules inside `DerivedData`. Wiping `DerivedData` to fix a broken branch — or starting a clean CI job — is like throwing out your safe every time you sweep the room. And even when caches survive, copying gigabytes of object files byte-by-byte thrashes your SSD.

<p align="center">
  <img src="docs/assets/illustrations/vault-zerocopy.jpg" width="880" alt="Illustration of a broom sweeping a workspace clean while a separate permanent vault projects zero-copy pointer beams into the fresh workspace">
</p>

<p align="center">
  <img src="docs/assets/diagrams/02-vault-and-zerocopy-en.svg" width="940" alt="External persistent vault ~/.hyperbuild and APFS clonefile(2) zero-copy diagram">
</p>

HyperSwiftBuild keeps your LLVM CAS, prebuilt SDK modules, and `SDKStatCache` pool safely outside in `~/.hyperbuild`. Wipe `DerivedData` ten times a day — nothing is lost. When restoring files, macOS APFS `clonefile(2)` and `mmap` project lightweight filesystem pointers instead of copying bytes. Even cloning a multi-gigabyte repository into an isolated CI slot takes **`2.33 ms` and `0 extra bytes` on disk**.

---

### 2 & 3. Tear Down the 8-Minute Single-Lane Tollbooth + Cache `Assets.car`

These two steps break past the 11-minute wall where compiler-only caches stall out:

<p align="center">
  <img src="docs/assets/diagrams/03-wmo-highway-and-assets-en.svg" width="940" alt="Replacing the 481s single-core job discovery queue with a parallel WMO highway and caching Assets.car">
</p>

* **481s single-core traffic jam → 0s**: Building nearly 20,000 files one-by-one forces Xcode's `SwiftDriverJobDiscovery` phase to sort out a massive dependency table **on 1 CPU core for 8 full minutes (`481.1s`)** while 17 cores sit idle. HyperSwiftBuild automatically switches the build graph to parallel Whole-Module lanes (`wholemodule` + `Parallel WMO`), shares dependency scans via `cache-build-session`, and skips unnecessary CLI background indexing.
* **`Assets.car` from 82.5s → 1.1s**: Once code compiles drop by 98%, single-threaded `actool` (82.5s) and `ibtool` (24.1s) suddenly eat half your build. Our `hyperbuild-actool` and `hyperbuild-ibtool` shims fingerprint every image and storyboard with SHA-256; if no pixels changed, they skip repacking and zero-copy clone the finished `Assets.car` straight out of CAS (**73.6x faster**).

---

### 4. The "Path Washer" — 100% Cache Hits Even When Every Folder Path Differs

Compilers bake absolute file paths into debug info and AST blocks. Normally, `/Users/alice/Desktop/MyApp` on a laptop and `/tmp/ci-slot-2/MyApp` on a CI server look like completely different files — especially on macOS, where `/tmp` is secretly a symlink to `/private/tmp`.

<p align="center">
  <img src="docs/assets/illustrations/path-washer-stamp.jpg" width="880" alt="Three computers feeding tangled path ribbons into a vermilion press that outputs identical interlocking cache tiles">
</p>

<p align="center">
  <img src="docs/assets/diagrams/04-path-washer-en.svg" width="940" alt="Path Washer resolving symlinks and stamping standard /^ws, /^dd, /^objroot aliases for 100% cross-machine hit rates">
</p>

Before `xcodebuild` launches, HyperSwiftBuild resolves both physical POSIX `realpath(3)` (`/private/tmp/...`) and symlink (`/tmp/...`) variants, computes Xcode's deterministic 28-character MD5 base-26 `DerivedData` hash even when `-derivedDataPath` is omitted, pins host-built Swift Macro plugin executables (`BUILD_DIR[sdk=macosx*]`) so Xcode 27's `-load-plugin-executable` flags stay invariant across `DerivedData` directories, and maps machine-specific folders into standard aliases (`/^ws`, `/^dd`, `/^objroot`, `/^symroot`, `/^host_products`) for both Swift and Clang. What CI builds once hits **3,713 / 3,713 (100.0%, 0 misses)** across completely different `DerivedData` paths and developer MacBooks.

---

### 5. Singleflight Traffic Control & Stopping Rebuild Dominoes

<p align="center">
  <img src="docs/assets/diagrams/05-singleflight-and-cutoff-en.svg" width="940" alt="Singleflight distributed actor deduplicating parallel CI runner builds and 7ms API Signature Scanner stopping rebuild dominoes">
</p>

* **Singleflight (`ActionCoordinator`)**: When a PR kicks off UnitTest, UITest, and Archive runners at the same second, only the first runner compiles each new module; the other two wait quietly at 0% CPU and grab the finished artifact the moment it lands.
* **7ms API Signature Scanner (`SignatureCutoffScanner`)**: Strips comments, `private` helpers, and `{ ... }` method bodies in ~7 milliseconds so you can tell immediately whether a change touched the public API contract or just an internal `print()` line — cutting off cascading rebuild dominoes early.

---

### 6. Running 3 Clean Builds on 1 Mac Without Swapping + Poison-Proof Team Hub

<p align="center">
  <img src="docs/assets/illustrations/fleet-mesh-governor.jpg" width="880" alt="Three Mac servers with balanced gauges feeding a central hub tower via singleflight, while laptops pull safely through a one-way shield valve">
</p>

<p align="center">
  <img src="docs/assets/diagrams/06-governor-and-team-hub-en.svg" width="940" alt="HostResourceGovernor dynamic -jobs budgeting across 3 slots with 0 swap, plus Read/Write token separation and L1/L3 storage">
</p>

* **RAM Traffic Cop (`HostResourceGovernor`)**: Running 3 vanilla `xcodebuild` jobs on one 18-core Mac spawns 54 compiler frontends at once and thrashes SSD swap. Our governor samples live P/E cores, reclaimable Unified Memory, and thermal pressure to partition `-jobs 14 / 9 / 6` across slots — finishing 3 simultaneous clean builds in **88.38s total (29.46s effective per build, 4.86x throughput) with 0 bytes of swap**.
* **Poison-Proof Team Hub & Auto-Cleaning Storage**: CI runners hold `--write-token`; developer laptops hold `--read-token` so messy local experiments can never pollute the team cache. Fast L1 NVMe storage (`--max-size-gb`) auto-evicts cold blobs while L3 NAS storage (`--l3-dir`) preserves older release branches forever.

> **Want ready-to-share internal docs for Confluence, Notion, or GitHub Wiki?**
> * **[Visual Deep-Dive: How Build Time Drops by 74%](wiki/How-It-Cuts-Build-Time.md)** ([한국어](wiki/How-It-Cuts-Build-Time.ko.md))
> * **[Team Onboarding, CI Fleet Playbook & FAQ](wiki/Team-Onboarding-And-FAQ.md)** ([한국어](wiki/Team-Onboarding-And-FAQ.ko.md))
> * **[Xcode, VS Code / Cursor, Neovim & AI Agent Integration Guide](wiki/IDE-Editor-And-Agent-Guide.md)** ([한국어](wiki/IDE-Editor-And-Agent-Guide.ko.md))
> * **[Interactive Architecture Explorer (click nodes to inspect Swift source lines)](https://froloth.github.io/HyperSwiftBuild/interactive-architecture.html)**

---

## Verified Clean-Build Benchmarks

Every number below is an empirical **100% Clean Build** (`rm -rf DerivedData` executed immediately before each run so all intermediates, products, module caches, and Xcode local compilation caches start completely empty) measured on an 18-core Apple Silicon Mac running Xcode 27.3 (`Swift 6.4.4`).

### 1. Production iOS Super-App Clean Debug Build & Incremental Rebuild (334 Targets, Swift Macros + 2,271 Clang Tasks, `v0.5.2`)

End-to-end verification on a 334-target production iOS workspace (main app + 7 App Extensions + custom `swift-syntax` Swift Macro plugins) using the **zero-flag default command** (`hyperbuild build -- ...`):

| Scenario (334 Targets, Xcode 27.3 arm64) | Wall-Clock Time | Total CPU (`user + sys`) | vs. Vanilla Baseline | Measured Cache & Storage Telemetry |
| --- | --- | --- | --- | --- |
| **1. Vanilla `xcodebuild` Clean Build** | **896.34s** (`14m 56s`) | `6,699.67s` | `100.0%` (baseline) | `SwiftCompile` `9,918.6s` (3,562 tasks), `CompileC` `1,057.7s`, `actool` `163.2s`, `ibtool` `81.3s` |
| **2. HyperSwiftBuild `v0.5.2` Cross-`DerivedData` Clean (`/tmp/dd1` → `/tmp/dd2`, no flags)** | **161.17s** (`2m 41s`) | **975.89s** (`-85.4%` CPU, `6.87x` less compute) | **18.0% (-82.0%, 5.56x faster)** | **3,713 / 3,713 (100.0%, `0` misses)** [`3,647/3,647` compiler + `66/66` `actool`/`ibtool`]; `SwiftCompile` `9,918.6s → 34.6s` (**286x**), `CompileC` `1,057.7s → 22.0s` (**48x**), `actool` `163.2s → 3.2s` (**51x**) |
| **3. Vanilla `xcodebuild` No-Op Incremental Rebuild** | **80.37s** | `166.65s` | `100.0%` (incremental baseline) | 140 Run Script phases + 1 `ProcessInfoPlistFile` |
| **4. HyperSwiftBuild `v0.5.2` Steady-State Incremental Rebuild** | **52.97s** | `179.41s` | **65.9% (-34.1%, 1.52x faster)** | Automatically bypasses `cache-build-session` env churn (`ProcessInfoPlistFile`: `1` task) and `-jobs` `.git/index` script contention |
| **5. HyperSwiftBuild `v0.5.2` 0%-Cache First Cold Build** | **801.81s** | **3,285.37s** (`-51.0%` CPU) | **-10.5% wall / -51.0% CPU** | **0 B** duplicate compiler uploads to L2 in `local-only` mode (L2 resource store: **`33.83 MB`** vs `5.5 GB` in v0.5.1, **`-99.4%`**) |

### 2. Production iOS Super-App Release Archive (334 Targets, 71 Subprojects, 19,954 Files, `-O` + `771 MB` dSYMs)

Full end-to-end `xcodebuild archive` producing a `1.4 GB` `.xcarchive` (main app + 6 App Extensions + WatchKit App + 17 `.dSYM` bundles) after `rm -rf DerivedData`:

| Scenario (`rm -rf DerivedData` & empty `.xcarchive` before run) | Wall-Clock Time | Total CPU Time (`user + sys`) | vs. Vanilla Baseline | Measured Cache & Host Telemetry |
| --- | --- | --- | --- | --- |
| **1. Vanilla `xcodebuild archive` Clean Baseline** | **904.83s** (`15m 05s`) | `9,260.26s` | `100.0%` (baseline) | Full cold Release `-O` Swift, `-Os` Clang, Asset Catalog, Storyboard/XIB, and `dsymutil` run |
| **2. HyperSwiftBuild v0.3.0 Clean `archive` (Persistent L1 CAS + WMO Graph)** | **234.47s** (`3m 54s`) | **1,228.55s** (`-86.7%` CPU, `7.54x` less compute) | **25.9% (-74.1%, 3.86x faster)** | **3,649 / 3,649 (100.0%)** compiler CAS hits + **85 / 85 (100.0%)** `actool`/`ibtool` resource CAS hits; eliminates `481s` single-threaded `SwiftDriverJobDiscovery` & `11 GB` materializer churn |

### 3. Multi-Tenant CI Fleet & Separate-Network Remote Hub Benchmarks (71-Subproject Workspace, Debug Scheme)

| Scenario (`rm -rf DerivedData` before every run) | Wall-Clock Time | vs. Vanilla Baseline | Measured Cache & Host Telemetry |
| --- | --- | --- | --- |
| **1. Vanilla `xcodebuild` Clean Build** | **143.16s** | `100.0%` (baseline) | Full cold recompilation of Swift, Obj-C, and Asset Catalogs |
| **2. Separate-Network Node via Remote Hub (`TCP`, `0 B` local cache)** | **56.82s** | **39.7% (-60.3%, 2.52x faster)** | **5,148 / 5,148 (100.0%)** Action Cache hits; `1.40 GB` (9,537 CAS objects) pulled over pooled TCP HTTP/2 |
| **3. Local Developer Clean Build (L1 NVMe APFS Zero-Copy CAS)** | **49.58s** | **34.6% (-65.4%, 2.89x faster)** | **5,148 / 5,148 (100.0%)** Action Cache hits; instant APFS `clonefile(2)` staging |
| **4. High-Density Multi-Tenant Runner (3 Simultaneous Clean Builds / 1 Mac)** | **88.38s total** (**29.46s** / build) | **20.6% (4.86x Throughput)** vs. 3x sequential (`429.48s`) | `HostResourceGovernor` auto-partitioned `-jobs 14 / 9 / 6`; `6.66 GB` served across `11,665` zero-copy clones; **0 swap** |

#### Where the Time Went (`xcodebuild -showBuildTimingSummary` Cumulative CPU Time)

| Xcode Build Phase | Task Count | Vanilla Clean Build | **HyperSwiftBuild Clean Build** | CPU Time Eliminated |
| --- | ---: | ---: | ---: | ---: |
| `SwiftCompile` | 864 | 582.29s | **11.45s** | **-98.0% (50.8x)** |
| `CompileC` (Clang Obj-C / C / C++) | 1,099 | 424.16s | **5.24s** | **-98.8% (80.9x)** |
| `CompileAssetCatalogVariant` (`actool`) | 2 | 82.49s | **1.12s** | **-98.6% (73.6x)** |
| `SwiftEmitModule` | 70 | 55.03s | **0.81s** | **-98.5% (67.9x)** |
| `CompileStoryboard` (`ibtool`) | 11 | 24.11s | **3.58s** | **-85.2% (6.7x)** |

### 4. 0%-Cache Cold-Build Acceleration (`v0.5.2`) & Cross-Project Verification

Even when a project has **never been built before (0% project cache)**, `v0.5.2` accelerates first-time builds via **L0 RAM Write-Behind Store Buffering** (zero disk/network cache-write stall on misses), **Parallel WMO + Explicit Module Pipelining**, **Adaptive Long-Pole Core Bursting** (`--adaptive-threads`), **Apple SDK Pre-Warming** (`hyperbuild warmup`), **Fast-Cold Verification** (`--fast-cold` / `--profile fast`), **Run-Script Memoization** (`hyperbuild script-cache`), and **Multi-Mac Distributed Compilation** (`--rbe-worker` + `--distributed-compile`):

| Workload | Vanilla 0%-Cache Cold | `v0.5.0` Strict 0%-Cache Cold (`ci`, full dSYM) | `v0.5.0` `warmup` + `--fast-cold` (0% project cache!) | **`v0.5.0` Clean CAS Hit** |
| --- | --- | --- | --- | --- |
| **10-Target Layered Framework DAG** (`Release -O` + `dSYM`, 80 Swift files) | `13.92s` | **`11.49s` (`-17.4%`, zero write-behind tax)** | **`6.34s` (`-54.5%`, `2.20x` faster first build)** | **`4.52s` (`-67.5%`, `3.08x`)** |
| **iOS + watchOS Multi-Target `.xcodeproj`** (checkout path A -> B) | `12.84s` | **`8.98s` (`-30.1%`)** | — | **`3.48s` (`-72.9%`, `3.69x`)** |
| **macOS Multi-Package `.xcworkspace`** (4 local SwiftPM packages, 15 schemes) | `14.69s` | — | — | **`7.76s` (`-47.2%`, `1.89x`)** |

---

## Install

HyperSwiftBuild ships as **four self-contained native macOS arm64 binaries** (`hyperbuild`, `hyperbuild-actool`, `hyperbuild-ibtool`, and `hyperbuild-swb-service`) linking only system frameworks under `/usr/lib/swift`.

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
./scripts/package-release.sh 0.5.2
sudo tar -xzf dist/hyperbuild-0.5.2-macos-arm64.tar.gz -C /usr/local --strip-components=0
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

### 2. Team Cache Hub + CI Runners + Developer Laptops

HyperSwiftBuild uses explicit TCP HTTP/2 gRPC + seed-based `DistributedCluster` peering (zero multicast/mDNS dependency), so CI Runners across separate subnets/VPCs and remote developers on home Wi-Fi share one unified cache.

```bash
# [1. Central Remote Cache Hub] Open TCP :9876 & :9877, with 120 GB L1 auto-GC, L3 NAS archive, and Read/Write tokens
hyperbuild daemon \
  --storage /var/lib/hyperbuild/cas-store \
  --l3-dir /mnt/shared-nas/hyperbuild-l3 \
  --max-size-gb 120 \
  --read-token "$HYPERBUILD_READ_TOKEN" \
  --write-token "$HYPERBUILD_WRITE_TOKEN" \
  --tcp-bind 0.0.0.0:9876 \
  --cluster-bind 0.0.0.0:9877

# [2. CI Runners] Authenticate with Write Token to consume & populate the shared Hub
rm -rf /private/tmp/hb-dd/MyApp
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-write --token "$HYPERBUILD_WRITE_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp -derivedDataPath /private/tmp/hb-dd/MyApp build

# [3. Developer MacBooks] Authenticate with Read-Only Token (zero risk of local edits poisoning the shared cache)
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-only --token "$HYPERBUILD_READ_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp build
```

### 3. Xcode IDE (`⌘B`), VS Code / Cursor, Neovim / Zed (`sourcekit-lsp`), & AI Agents

```bash
# [1. Initialize Workspace] Generate .hyperbuild.toml, .bsp/hyperbuild.json (sourcekit-lsp), VS Code/Zed tasks, and MCP config
hyperbuild init --all

# [2. Xcode IDE (Cmd+B / Archive) Acceleration]
# - Option A (Optional 1-line #include? in .xcconfig + background launchd daemon; preserves IndexStore & Debug incremental builds)
hyperbuild xcode setup --mode xcconfig
# - Option B (Zero-touch global Dock-launched Xcode integration via OverridingXCConfigPath)
hyperbuild xcode setup --mode global
# - Option C (Launch Xcode with HyperSWBBuildService proxy bundle + HostResourceGovernor slot coordination)
hyperbuild xcode open MyApp.xcworkspace

# [3. Transparent xcodebuild PATH Shim] Zero-config acceleration for SweetPad, xcodebuild.nvim, Fastlane, and Tuist
hyperbuild shim install
export PATH="$HOME/.hyperbuild/shims:$PATH"

# [4. AI Coding Agents (Claude Code, Codex, Antigravity, Cursor, Paseo)]
# - Register built-in MCP server (.mcp.json), official SKILL.md, and Claude PreToolUse command rewrite hook
hyperbuild agent setup --claude
# - Token-optimized agent build & test (compresses 50,000+ raw xcodebuild lines into <30 lines of errors, snippets & fix-its)
hyperbuild build --profile agent --format agent
hyperbuild test --profile agent --format agent --only MyAppTests/CheckoutTests

# [5. GUI-Safe Remote Hub Credentials in macOS Keychain]
hyperbuild auth login --hub cache-hub.example.com:9876 --token "$HYPERBUILD_READ_TOKEN"

# [6. 0%-Cache Cold-Build Boost: SDK Warmup, Fast-Cold Verification, Script Memoizer & Multi-Mac RBE]
hyperbuild warmup --platforms macosx,iphonesimulator
hyperbuild build --profile fast --fast-cold --adaptive-threads
hyperbuild script-cache --name SwiftLint --input Sources --input .swiftlint.yml -- swiftlint lint --quiet
# Multi-Mac Distributed Compilation (pool idle Mac runners on :9877 to compile 0%-cache builds across multiple machines!)
hyperbuild daemon --rbe-worker 10.0.1.21:9877 --rbe-worker 10.0.1.22:9877
hyperbuild build --distributed-compile --adaptive-threads

# [7. Daily Diagnostics, L0 Store Buffer Flush, LRU GC, 7ms Signature Scan & 2.3ms APFS Zero-Copy Clones]
hyperbuild status
hyperbuild flush
hyperbuild gc --max-size-gb 40
hyperbuild signature-hash Sources/MyCoreModule
hyperbuild clone-workspace /path/to/base-repo /path/to/runner-slot-2
```

---

## Codebase Map

| Module | What It Does |
| --- | --- |
| [`Sources/HyperCASProtocol`](Sources/HyperCASProtocol) | Binary Protobuf wire codec for Xcode's `CASDBService` (`Get`, `Put`, `Load`, `Save`) and `KeyValueDB` (`GetValue`, `PutValue`) contracts |
| [`Sources/HyperStorageEngine`](Sources/HyperStorageEngine) | L0 RAM Write-Behind Store Buffer (`~0.01ms` miss puts), SHA-256 vault, APFS `clonefile(2)` zero-copy staging, LRU eviction, L3 NAS archive, and pooled `NIOHTTP2` client |
| [`Sources/HyperDistributedMesh`](Sources/HyperDistributedMesh) | `swift-distributed-actors` `ActionCoordinator` (Singleflight stampede prevention) and real `RemoteCompileWorker` RBE contracts |
| [`Sources/HyperHostGovernor`](Sources/HyperHostGovernor) | Apple Silicon P/E-core + Mach memory + thermal `-jobs` governor, `AdaptiveCoreBalancer` (Long-Pole WMO thread bursting), `APFSWorkspaceCloner`, and 7ms `SignatureCutoffScanner` |
| [`Sources/HyperCASDaemon`](Sources/HyperCASDaemon) | Dual-transport `NIOHTTP2` gRPC server, Read/Write Bearer RBAC, `RBEWorkerPool` multi-Mac load balancer, and `SandboxedToolchainCompileExecutor` |
| [`Sources/HyperActoolShim`](Sources/HyperActoolShim) | `hyperbuild-actool` (`ASSETCATALOG_EXEC`) caching `Assets.car` outputs in CAS with `llbuild` binary `.d` generation |
| [`Sources/HyperIbtoolShim`](Sources/HyperIbtoolShim) | `hyperbuild-ibtool` (`IBC_EXEC`) caching Storyboard (`.storyboardc`) and XIB (`.nib`) bundles in CAS |
| [`Sources/HyperProjectConfig`](Sources/HyperProjectConfig) | Context-aware `BuildProfile` (`ci`/`fast`/`ide`/`agent`/`preview`), `.hyperbuild.toml` (`[cold_build]`) parser, macOS Keychain token store, and container discovery |
| [`Sources/HyperDiagnostics`](Sources/HyperDiagnostics) | `HyperBuildOrchestrator`, `HyperToolchainWarmup`, `HyperScriptMemoizer`, `DistributedCompileLauncher`, and `agent`/`json`/`ndjson`/`sarif` renderers |
| [`Sources/HyperBSPServer`](Sources/HyperBSPServer) | Native Build Server Protocol v2.1 server unifying `sourcekit-lsp` indexing with L1 CAS & `SignatureCutoffScanner` early-cutoff |
| [`Sources/HyperMCPServer`](Sources/HyperMCPServer) | Built-in Model Context Protocol (`stdio`) server exposing 7 agent tools (`build`, `test`, `warmup`, `impact_scan`, `sandbox_clone`, `discover`, `telemetry`) |
| [`Sources/HyperSWBProxy`](Sources/HyperSWBProxy) | Zero-touch Xcode `SWBBuildService` transparent proxy bundle coordinating IDE builds with `HostResourceGovernor` |
| [`Sources/HyperBuildCLI`](Sources/HyperBuildCLI) | Unified `hyperbuild` CLI (`build`, `test`, `warmup`, `script-cache`, `compile-launcher`, `flush`, `init`, `xcode`, `bsp`, `mcp`, `shim`, `agent`, `auth`, `daemon`, `status`, `gc`) |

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
