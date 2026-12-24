# How HyperSwiftBuild Cuts Clean Builds by 74% — A Visual Guide

> **[Back to Wiki Home](Home.md)** · **[2. Team Onboarding & FAQ](Team-Onboarding-And-FAQ.md)** · **[3. Xcode, VS Code & AI Agent Guide](IDE-Editor-And-Agent-Guide.md)** · **[한국어 버전](How-It-Cuts-Build-Time.ko.md)**

Every iOS and macOS developer knows the ritual: you switch branches, a module breaks, you run `rm -rf DerivedData`, hit Build, and listen to your MacBook fans spin like a jet engine for the next 15 minutes while you go make coffee.

When we started working on this, we asked the same obvious question everyone asks:
**"Why can't we just flip on Xcode's compiler cache flag and call it a day?"**

So we tested that on a real 334-target production iOS app. **A 15m 05s clean archive dropped to 11m 31s — barely a 23.6% improvement.** Even when the code itself was cached, developers were still waiting over 11 minutes! Why?

---

## The Big Picture: Xcode Build Time Is an Onion of Hidden Bottlenecks

<p align="center">
  <img src="../docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="Editorial illustration of an overheating single-file queue transforming through a vermilion cache vault into smooth parallel assembly lanes">
</p>

Xcode isn't slow because of one single thing. The moment you shrink Swift and Clang compilation by 98%, **other single-threaded bottlenecks that used to hide in the background suddenly take over your entire wait time** (Amdahl's Law in action).

<p align="center">
  <img src="../docs/assets/diagrams/01-onion-bottlenecks-en.svg" width="960" alt="Timeline comparison: 15m 05s Vanilla Xcode vs 11m 31s Naive Compiler Cache vs 3m 54s HyperSwiftBuild">
</p>

Look at Row 2 in the diagram above. With a naive compiler cache alone:
1. Your SSD burns time rewriting **11 GB** of cached artifacts back into `DerivedData`.
2. **One single CPU core spends 481 seconds (8 full minutes!)** sorting out per-file job dependencies while your other 17 cores sit idle.
3. Uncached asset catalogs (`Assets.car`) still burn **82.5 seconds** on a single thread.

HyperSwiftBuild peels away **all six layers together — with zero edits to your project files** — dropping that 15m 05s build all the way down to **3m 54s (-74.1%, 3.86x faster)**. Here is how each step works in plain English.

---

## Step 1. Move the Safe Outside the Room + Use Zero-Copy Pointers

<p align="center">
  <img src="../docs/assets/illustrations/vault-zerocopy.jpg" width="880" alt="Illustration of a broom sweeping a workspace room clean while a separate permanent vault projects instant pointer beams into the fresh room">
</p>

### What goes wrong in vanilla Xcode?
By default, Xcode stores your compiled cache blobs, prebuilt Apple SDK modules (`UIKit`, `SwiftUI`), and SDK file-scan tables inside `DerivedData`. **That's like keeping your family safe inside the trash bin — every time you tidy up the room (`rm -rf DerivedData`), you throw away all your cached work too.** Every clean CI run starts completely cold.

Even worse, when caches *are* restored normally, copying gigabytes of object files byte-by-byte thrashes your SSD.

### How HyperSwiftBuild fixes it

<p align="center">
  <img src="../docs/assets/diagrams/02-vault-and-zerocopy-en.svg" width="960" alt="External persistent vault ~/.hyperbuild and APFS clonefile(2) zero-copy diagram">
</p>

1. **An external vault (`~/.hyperbuild`)**: We move the LLVM CAS store, prebuilt SDK modules, and `SDKStatCache` pool completely outside `DerivedData`. You can wipe `DerivedData` ten times a day and never lose a single cached module.
2. **Pointers instead of byte copies (`clonefile(2)` + `mmap`)**: On macOS APFS, `clonefile(2)` creates a tiny filesystem pointer to existing blocks on disk without copying a single byte (Copy-on-Write). Restoring artifacts — or even cloning an entire multi-gigabyte repository into a fresh CI runner slot — finishes in **`2.33 ms` with `0 bytes` of extra disk space**.

```mermaid
flowchart TD
    Wipe["Run rm -rf DerivedData<br/>(Workspace wiped completely clean)"] --> Safe["~/.hyperbuild Vault Stays 100% Intact"]
    Safe --> Hit{"Artifact already in<br/>local vault?"}
    Hit -->|Yes!| ZeroCopy["APFS clonefile(2) & mmap<br/>Instant pointer link in 2.33ms (0 bytes copied)"]
    Hit -->|Not local yet| Hub["Pull from Team Cache Hub (:9876)<br/>Multiplexed HTTP/2 streams"]
    Hub --> SaveL1["Save to local vault & link pointer"]
```

---

## Steps 2 & 3. Tearing Down the 8-Minute Single-Lane Tollbooth + Caching `Assets.car`

These two optimizations explain why HyperSwiftBuild breaks past the 11-minute wall where naive compiler caches get stuck.

<p align="center">
  <img src="../docs/assets/diagrams/03-wmo-highway-and-assets-en.svg" width="960" alt="Replacing the 481s single-core job discovery queue with a parallel WMO highway and caching Assets.car">
</p>

### ① Turning 19,954 tiny side streets into a multi-lane highway
In a 334-target workspace with nearly 20,000 source files, building file-by-file forces Xcode's `SwiftDriverJobDiscovery` phase to figure out the dependency graph across tens of thousands of tiny tasks — **on a single thread**. On an 18-core Mac, Core 1 was pegged at 100% for **481.1 seconds (8 minutes)** while Cores 2 through 18 sat waiting for instructions.

When you run a headless CLI/CI build (`--profile ci`), `hyperbuild` automatically injects a parallel Whole-Module compilation graph (`wholemodule` + `Parallel WMO`), shares dependency scans via `cache-build-session`, and turns off background IDE indexing (`COMPILER_INDEX_STORE_ENABLE=NO`) that nobody needs on a CI server. (Meanwhile, interactive `--profile ide` builds inside Xcode `⌘B` or VS Code automatically keep your Index Store, incremental Debug rebuilds, and SwiftUI Previews intact!) **That 481.1-second single-core traffic jam drops straight to `0.0 seconds`.**

### ② Caching the hidden boss: App icons, images, and storyboards
Once Swift (`582s → 11s`) and Clang (`424s → 5s`) drop by 98%, single-threaded `actool` (**82.49s** to pack `Assets.car`) and `ibtool` (**24.11s** for storyboards/XIBs) suddenly become half of your remaining build! Xcode's built-in cache ignores resources completely.

HyperSwiftBuild slips in lightweight drop-in shims (`hyperbuild-actool` and `hyperbuild-ibtool`) via `ASSETCATALOG_EXEC` and `IBC_EXEC`:

```mermaid
sequenceDiagram
    autonumber
    participant XB as Xcode Build Engine (llbuild)
    participant Shim as hyperbuild-actool
    participant CAS as HyperCAS Vault (Local / Team Hub)
    participant Real as Apple actool

    XB->>Shim: Compile Images.xcassets
    Shim->>Shim: Hash every PNG/PDF byte + flags with SHA-256
    Shim->>CAS: Have we already built this exact Assets.car?
    alt Cache Hit (99% of builds)
        CAS-->>Shim: Return finished Assets.car pointer!
        Shim->>XB: Zero-copy clonefile + write llbuild binary .d info
        Note over XB,Shim: 82.49s single-core crunching finishes in 1.12s! (73.6x faster)
    else Cache Miss (Someone edited an icon)
        CAS-->>Shim: Not found yet
        Shim->>Real: Run real Apple actool once
        Real-->>Shim: Fresh Assets.car produced
        Shim->>CAS: Store in vault for everyone else
    end
```

---

## Step 4. The "Path Washer": Why Caches Hit 100% Across Different Machines

<p align="center">
  <img src="../docs/assets/illustrations/path-washer-stamp.jpg" width="880" alt="Three computers feeding differently shaped tangled path ribbons into a vermilion stamping press that outputs identical interlocking cache tiles">
</p>

### Why remote caches usually miss on developer laptops
Compilers bake full file paths right into debug symbols and AST blocks:
* Alice's MacBook: `/Users/alice/Desktop/MyApp/Login.swift`
* CI Runner Slot 2: `/tmp/ci-slot-2/MyApp/Login.swift`
* Bob's External SSD: `/Volumes/FastSSD/ios/MyApp/Login.swift`

Even though `Login.swift` is byte-for-byte identical, those different folder prefixes trick the compiler into thinking it's looking at three different files. Worse, on macOS `/tmp` is secretly a symlink to `/private/tmp` — a subtle mismatch that silently breaks naive prefix maps.

<p align="center">
  <img src="../docs/assets/diagrams/04-path-washer-en.svg" width="960" alt="Path Washer diagram resolving symlinks and stamping standard /^ws, /^dd, /^objroot aliases for 100% cross-machine hit rates">
</p>

Before launching `xcodebuild`, HyperSwiftBuild (`v0.5.2`) runs every path through a **Path Washer**:
1. **Dual POSIX `realpath(3)` + symlink canonicalization**: Emits both `/private/tmp/...` and `/tmp/...` mappings so Clang VFS overlays and Foundation paths never diverge.
2. **Deterministic omitted `-derivedDataPath` hashing & Host Swift Macro pinning**: Pre-computes Xcode's 28-character MD5 base-26 `DerivedData` directory even when `-derivedDataPath` is omitted, and pins `BUILD_DIR[sdk=macosx*]` via an idempotent `.xcconfig` on non-macOS Apple targets so Xcode 27's `-load-plugin-executable` flags stay invariant across `DerivedData` wipes.
3. **Stamps standard aliases**: Your project root becomes **`/^ws`**, `DerivedData` becomes **`/^dd`**, intermediates become **`/^objroot`**, and host macros become **`/^host_products`** for both Swift and Clang.

Result: **3,713 out of 3,713 tasks (100.0%, 0 misses)** hit cleanly across completely different `DerivedData` paths, machines, and networks.

---

## Step 5. Singleflight Traffic Control & Stopping Rebuild Dominoes

Two everyday team frustrations, solved together:

<p align="center">
  <img src="../docs/assets/diagrams/05-singleflight-and-cutoff-en.svg" width="960" alt="Singleflight distributed actor deduplicating parallel CI runner builds and 7ms API Signature Scanner stopping rebuild dominoes">
</p>

### ① Don't cook the same meal three times at once (Singleflight)
When a developer opens a PR, CI typically kicks off **Unit Tests**, **UI Tests**, and an **Archive build** at the exact same second on three different Mac runners. Because the new commit isn't cached yet, all three servers end up burning 100% CPU compiling the exact same modules in triplicate (a classic cache stampede).

HyperSwiftBuild connects runners with Apple's `swift-distributed-actors`. An `ActionCoordinator` acts as a traffic controller:

```mermaid
sequenceDiagram
    participant R1 as CI Runner 1 (Unit Tests)
    participant R2 as CI Runner 2 (UI Tests)
    participant R3 as CI Runner 3 (Archive)
    participant Mesh as ActionCoordinator Actor

    R1->>Mesh: I need CoreNetwork (key 8f94) at 0.0s
    Mesh-->>R1: Granted! You compile it once (Lease issued)
    R2->>Mesh: I also need CoreNetwork (key 8f94) at +0.1s
    Note over R2,Mesh: Already cooking on Runner 1 → Runner 2 waits at 0% CPU
    R3->>Mesh: I need CoreNetwork (key 8f94) too at +0.2s
    Note over R3,Mesh: Runner 3 also waits peacefully at 0% CPU
    R1->>Mesh: Done! Artifact published to vault
    Mesh-->>R2: Ready! Pull finished module immediately
    Mesh-->>R3: Ready! Pull finished module immediately
```

If Runner 1 loses network mid-build, a built-in lease timeout hands the baton cleanly to a waiting peer so builds never hang.

### ② Edited one `print()` statement inside a function? Stop the rebuild dominoes
Normally, adding a debug log or comment inside a foundational module triggers a domino effect that recompiles 100+ UI targets sitting above it.

`SignatureCutoffScanner` (`hyperbuild signature-hash`) scans an entire Swift module in **~7 milliseconds**, stripping away comments, `private` helpers, and `{ ... }` method bodies to hash **only the public API skeleton**. When the public contract hasn't budged, you know immediately that downstream targets don't need recompilation.

---

## Step 6. Running 3 Clean Builds on 1 Mac Without Swapping + Poison-Proof Team Hub

<p align="center">
  <img src="../docs/assets/illustrations/fleet-mesh-governor.jpg" width="880" alt="Three Mac mini/Studio servers with balanced gauges merging through a singleflight manifold into a central hub tower, serving developer laptops through a one-way shield valve">
</p>

### ① Turning 1 physical Mac runner into 3 (`HostResourceGovernor`)
Apple Silicon Mac Studio and Mac mini servers are fast, so teams often try putting 3 CI runner slots on one machine. With vanilla `xcodebuild`, all 3 builds assume they own the entire computer — spawning `3 × 18 = 54` `swift-frontend` compiler processes at once, blowing past Unified Memory, and grinding to a crawl in SSD swap hell.

<p align="center">
  <img src="../docs/assets/diagrams/06-governor-and-team-hub-en.svg" width="960" alt="HostResourceGovernor dynamic -jobs budgeting across 3 slots with 0 swap, plus Read/Write token separation and L1/L3 storage">
</p>

HyperSwiftBuild's `HostResourceGovernor` acts like a smart RAM traffic cop. Before each build starts, it checks Apple Silicon P-core/E-core counts, real reclaimable Unified Memory (`host_statistics64`), and thermal state, dynamically handing out budgets like `-jobs 14 / 9 / 6`. In real benchmarks, **3 heavy clean builds finished simultaneously in 88.38s total (29.46s effective per build — 4.86x throughput) with 0 bytes of swap.**

### ② Keeping dirty local edits out of the team cache
Nobody wants a teammate's half-finished local experiment accidentally uploaded to the company cache. HyperSwiftBuild separates credentials cleanly:
* **CI Runners get the Write Key (`--write-token`)**: Only trusted, clean CI pipelines can upload new artifacts to the central hub.
* **Developer Laptops get the Read Key (`--read-token`)**: Everyone downloads pre-warmed artifacts at full speed, while accidental local uploads are blocked at the door.
* **Two-Tier Auto-Cleaning Storage**: Fast L1 NVMe storage (`--max-size-gb`) automatically evicts old blobs so disks never fill up at 3 AM, while a deep L3 NAS/S3 folder (`--l3-dir`) remembers older release branches and promotes them back on demand.

---

## Where the Seconds Actually Disappeared

Cumulative CPU time reported by `xcodebuild -showBuildTimingSummary` on a 71-subproject, 19,954-file workspace right after `rm -rf DerivedData`:

| Xcode Build Phase | Tasks | Vanilla Clean | **HyperSwiftBuild** | Work Eliminated |
| --- | ---: | ---: | ---: | ---: |
| **Swift Compilation (`SwiftCompile`)** | 864 | 582.29s | **11.45s** | **-98.0% (50.8x faster)** |
| **Obj-C / C / C++ (`CompileC`)** | 1,099 | 424.16s | **5.24s** | **-98.8% (80.9x faster)** |
| **Asset Catalogs (`actool`)** | 2 | 82.49s | **1.12s** | **-98.6% (73.6x faster)** |
| **Swift Module Interfaces (`SwiftEmitModule`)** | 70 | 55.03s | **0.81s** | **-98.5% (67.9x faster)** |
| **Storyboards & XIBs (`ibtool`)** | 11 | 24.11s | **3.58s** | **-85.2% (6.7x faster)** |

---

## Step 7 (`v0.5.2`). Accelerating Both 0%-Cache First Builds and Daily Incremental Rebuilds

Traditional build caches only help *after* somebody has already built the project once — and often slow down 0%-cache cold builds (via duplicate cache writes) or daily incremental builds (via session environment variable churn). `HyperSwiftBuild v0.5.2` accelerates every build state simultaneously:

1. **Zero Duplicate Local Storage (`-99.4%` L2) & L0 Write-Behind Store Buffer (`~0.01 ms`)**: In `local-only` mode, compilers read/write directly via in-process `llvm-cas.noindex` `mmap` without duplicate gRPC compiler uploads (shrinking L2 storage from `5.5 GB` to `33.83 MB` and cutting 0%-cache cold CPU by **51.0%**). When syncing to a Remote Hub or L3 archive, the 256 MB L0 RAM buffer drains uploads asynchronously with zero compiler stall.
2. **Clean-Only Shared Scanner vs. Warm Incremental Bypass (`-34.1%` faster than vanilla)**: Uses `cache-build-session` on clean builds for ~2x faster Clang header scanning, then automatically bypasses it when `XCBuildData/build.db` is warm so `LLVM_CACHE_BUILD_SESSION_ID` never triggers `ProcessInfoPlistFile` cascades (`80.37s → 52.97s` steady-state incremental).
3. **Parallel WMO + Explicit Module Pipelining & Adaptive Core Bursting (`--adaptive-threads`)**: Preserves safe explicit-module inter-target barriers while maximizing WMO concurrency and bursting idle physical cores onto straggler targets.
4. **SDK Pre-Warming (`hyperbuild warmup`), Fast-Cold Profile (`--fast-cold`), & Multi-Mac RBE (`--rbe-worker` + `--distributed-compile`)**: Pre-seeds 130+ Apple SDK explicit modules, skips `dsymutil`/AppIntents/linker deduplication (`-54.5%` first build), memoizes `Run Script` phases (`hyperbuild script-cache`), and distributes hermetic compiles across LAN Mac runners.

---

## Next Steps

* Ready to set up your laptop or CI fleet? Read **[2. Team Onboarding, CI Operations & FAQ](Team-Onboarding-And-FAQ.md)**.
* Using Xcode `⌘B`, Cursor / VS Code, Neovim (`sourcekit-lsp`), or AI agents like Claude Code & Codex? Read **[3. Xcode, VS Code & AI Agent Integration Guide](IDE-Editor-And-Agent-Guide.md)**.
* Want to click through the live system map and jump straight to Swift source lines? Open the **[Interactive Architecture Explorer (`docs/interactive-architecture.html`)](../docs/interactive-architecture.html)**.
