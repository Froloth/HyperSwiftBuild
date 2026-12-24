# Internal Team Onboarding, CI Operations & FAQ Wiki

> **[Back to Wiki Home](Home.md)** · **[1. How It Cuts Build Time by 74%](How-It-Cuts-Build-Time.md)** · **[3. Xcode, VS Code & AI Agent Guide](IDE-Editor-And-Agent-Guide.md)** · **[한국어 버전](Team-Onboarding-And-FAQ.ko.md)**

This page is a practical playbook for teammates setting up their MacBooks on Monday morning and for CI/infrastructure engineers running shared Apple Silicon build fleets.

---

## How Our Team Cache Flows

In a team setup, **CI runners build clean commits and populate the hub, while developer laptops pull pre-warmed artifacts in read-only mode**.

<p align="center">
  <img src="../docs/assets/diagrams/06-governor-and-team-hub-en.svg" width="960" alt="Multi-slot CI HostResourceGovernor and Poison-Proof Team Cache Hub diagram">
</p>

```mermaid
flowchart LR
    subgraph CI["CI Build Fleet (Holds Write Key)"]
        R1["Slot 1: PR Unit Tests"]
        R2["Slot 2: UI Tests"]
        R3["Slot 3: Release Archive"]
    end

    subgraph Hub["Central Cache Hub (:9876 / :9877)"]
        L1["Tier 1: Fast L1 NVMe<br/>(--max-size-gb auto-GC)"]
        L3["Tier 2: Shared NAS / S3<br/>(--l3-dir deep history)"]
        L1 <--> L3
    end

    subgraph Devs["Developer MacBooks (Hold Read-Only Key)"]
        D1["Office MacBook (CLI & ⌘B)"]
        D2["Remote Laptop (Home Wi-Fi / VPN)"]
    end

    CI -->|"Upload verified artifacts & dedupe"| Hub
    Hub -->|"Fast read-only pulls (0% poisoning risk)"| Devs
```

---

## Part 1. For Developers: 3-Minute Laptop Setup

You do **not** need to edit `.xcodeproj`, `Package.swift`, or Tuist manifests. Nothing touches `git status`.

### Step 1: Install the binaries

```bash
brew tap froloth/tap
brew install froloth/tap/hyperbuild
```

> No Homebrew? Run the one-line installer:
> `curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash`

### Step 2-A: Local standalone mode (zero config, works offline on a plane)

Just add `hyperbuild build --` in front of your normal `xcodebuild` command. If the local background daemon isn't running yet, it starts automatically on `~/.hyperbuild/cas.sock` in under 100 ms.

```bash
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build
```

* Your very first build populates your local `~/.hyperbuild` vault.
* From the second build onward — **even right after `rm -rf ~/Library/Developer/Xcode/DerivedData`** — artifacts restore via zero-copy pointers in a fraction of the time.

### Step 2-B: Connect to your team's Remote Cache Hub (recommended)

Store the team's read-only token once in **macOS Keychain**. (Unlike `~/.zshrc` exports — which GUI apps launched from the macOS Dock like Xcode and VS Code cannot see — Keychain credentials work everywhere automatically!)

```bash
# 1) Save your Read-Only token safely in macOS Keychain (once per laptop)
hyperbuild auth login --hub ci-cache-hub.internal:9876 --token "your-team-read-only-token"

# 2) Initialize .hyperbuild.toml, .bsp/hyperbuild.json (sourcekit-lsp), and editor tasks
hyperbuild init --all --hub ci-cache-hub.internal:9876

# 3) Run builds with zero extra flags — pulls verified CI artifacts in safe read-only mode!
hyperbuild build
```

### Step 3: Wire up Xcode (`⌘B`), VS Code / Cursor, Neovim & AI Agents

Connect every GUI IDE, editor plugin, and coding agent on your Mac to the same cache vault (see **[3. Xcode, VS Code & AI Agent Guide](IDE-Editor-And-Agent-Guide.md)** for full recipes):

```bash
# [Xcode GUI Cmd+B] Zero-project-edit global hook + launchd background daemon (preserves IndexStore & Previews)
hyperbuild xcode setup --mode global

# [SweetPad · xcodebuild.nvim · Fastlane · Tuist] Transparent xcodebuild PATH shim
hyperbuild shim install
export PATH="$HOME/.hyperbuild/shims:$PATH"

# [Claude Code · Codex · Antigravity · Cursor] Built-in MCP server + SKILL.md + PreToolUse auto-rewrite hook
hyperbuild agent setup --claude
```

---

## Part 2. For CI & Infrastructure Engineers: Fleet Playbook

### 1. Running the Central Cache Hub

Open two TCP ports on your internal network: **`9876`** (HTTP/2 gRPC artifact & KV store) and **`9877`** (Singleflight distributed actor cluster). Because peering uses explicit TCP seeds instead of multicast/mDNS, it works seamlessly across separate subnets and cloud VPCs.

```bash
hyperbuild daemon \
  --storage /var/lib/hyperbuild/l1-nvme \
  --l3-dir /Volumes/CorpNAS/hyperbuild-l3 \
  --max-size-gb 250 \
  --read-token "$HYPERBUILD_READ_TOKEN" \
  --write-token "$HYPERBUILD_WRITE_TOKEN" \
  --tcp-bind 0.0.0.0:9876 \
  --cluster-bind 0.0.0.0:9877
```

* `--max-size-gb 250`: Automatically evicts the least-recently-used L1 blobs whenever disk usage crosses 250 GB — no more 3 AM "CI Disk Full" pages.
* `--l3-dir`: Keeps evicted artifacts safe on shared NAS storage so hotfix branches from last month still hit 100%.
* Use [`deploy/com.froloth.hyperbuild.hub.plist`](../deploy/com.froloth.hyperbuild.hub.plist) to keep the hub supervised via `launchd`.

### 2. Running 3 concurrent CI runner slots on a single Mac

Use `hyperbuild clone-workspace` to spin up isolated per-slot checkouts from a local mirror in **2.33 ms** with zero extra disk usage:

```bash
SLOT_ID="${RUNNER_SLOT_ID:-1}"

rm -rf "/private/tmp/ci-slot-${SLOT_ID}" "/private/tmp/hb-dd/slot-${SLOT_ID}"
hyperbuild clone-workspace /Users/ci/mirrors/app-base "/private/tmp/ci-slot-${SLOT_ID}"

cd "/private/tmp/ci-slot-${SLOT_ID}"
hyperbuild build \
  --remote-hub ci-cache-hub.internal:9876 \
  --mode read-write \
  --token "$HYPERBUILD_WRITE_TOKEN" \
  --max-size-gb 80 -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -derivedDataPath "/private/tmp/hb-dd/slot-${SLOT_ID}" \
  build
```

`HostResourceGovernor` automatically coordinates `-jobs` across all active slots on that Mac so Unified Memory never swaps.

### 3. Checking live hit rates and host health

```bash
hyperbuild status
# Or inspect the central hub remotely (supports --json for Grafana/Datadog):
hyperbuild status --hub ci-cache-hub.internal:9876 --token "$HYPERBUILD_READ_TOKEN" --json
```

---

## Part 3. Frequently Asked Questions (FAQ)

```mermaid
stateDiagram-v2
    [*] --> Question
    Question --> StaleCache: "Could switching branches give me stale code?"
    Question --> CachePoison: "Could my messy local edits break teammates?"
    Question --> DiskSpace: "Will this eat up my laptop's SSD?"
    Question --> HubDown: "What if the cache hub goes offline?"

    StaleCache --> Safe1: Every source byte, SDK, compiler version & flag is SHA-256 hashed. Even 1 changed space produces a new key.
    CachePoison --> Safe2: Laptops only hold the Read-Only token; the hub rejects non-CI writes at the door.
    DiskSpace --> Safe3: Run 'hyperbuild gc --max-size-gb 30' anytime, and APFS clonefile uses 0 extra bytes on disk.
    HubDown --> Safe4: Builds never fail if the hub is unreachable — they fall back gracefully to local cache & normal compilation.
```

### Q1. Can switching branches ever serve me stale or mismatched build artifacts?
**No.** HyperSwiftBuild doesn't trust file timestamps. Both LLVM's sub-file CAS and our `actool`/`ibtool` shims compute cryptographic **SHA-256 digests** over exact file contents, compiler toolchain versions, SDKs, and command-line flags. Change a single character — even a space — and the hash changes immediately.

### Q2. What if I have hacky debug edits on my laptop? Can they pollute the shared cache for everyone else?
**Never.** Developer machines authenticate with `--read-token`. Even if someone accidentally passes `--mode read-write` on their laptop, the central hub rejects every write RPC (`gRPC status 7: Permission denied`). Only CI servers holding `--write-token` can publish to the shared hub.

### Q3. Will the local cache fill up my MacBook's SSD over time?
A default `30 GB` daemon quota is enforced automatically, and you can trim L2 or reset L1 toolchain CAS anytime:
```bash
hyperbuild gc --max-size-gb 30
# Or reset the L1 toolchain CAS after a major Xcode upgrade:
hyperbuild gc --max-size-gb 30 --reset-l1
```
Starting in `v0.5.2`, `local-only` mode never double-writes compiler artifacts into the L2 daemon store (keeping L2 around `~34 MB` solely for `actool`/`ibtool` resources), and APFS `clonefile(2)` Copy-on-Write pointers use zero duplicate disk blocks.

### Q4. If the company cache hub is down for maintenance or my Wi-Fi drops, will my build fail?
**No — builds never break when the hub is unreachable.** `TieredCASStore` transparently falls back to your local `~/.hyperbuild` store and standard Xcode compilation, and both `hyperbuild-actool` and `hyperbuild-ibtool` fall back cleanly to Apple's native tools if anything unexpected happens.

### Q5. Is it safe to wrap non-build commands like `xcodebuild -exportArchive` or `-showBuildSettings`?
Yes. `hyperbuild build` detects metadata and packaging-only flags (`-exportArchive`, `-list`, `-showBuildSettings`, `-version`, etc.) and passes them straight through to `xcrun xcodebuild` with zero daemon or lease overhead.

### Q6. Does enabling HyperSwiftBuild inside Xcode (`⌘B`) or VS Code break Jump-to-Definition, LLDB variable inspection, or SwiftUI Previews?
**Not at all.** Context-aware `BuildProfile` routing (`ci`, `ide`, `preview`, `agent`) only disables `COMPILER_INDEX_STORE_ENABLE` and forces `wholemodule` during headless CI/archive builds. In `ide` and `preview` modes, your Index Store, single-file Debug incremental compilation, and SwiftUI Canvas Previews stay 100% intact while dependencies hit the shared `~/.hyperbuild` CAS vault.

### Q7. Can AI coding agents like Claude Code, Codex, Cursor, or Antigravity use HyperSwiftBuild?
Yes — `hyperbuild` includes a built-in **Model Context Protocol (`hyperbuild mcp`)** server (exposing 7 tools including `hyperbuild_warmup`), an official **`SKILL.md`**, and a **`--format agent`** log compressor that shrinks 50,000 raw `xcodebuild` lines into a `<30`-line error & fix-it digest (saving >99% of LLM context tokens). Even better, parallel subagents can clone isolated workspaces in `2.33 ms` (`hyperbuild clone-workspace`) and build concurrently with 0 swap under `HostResourceGovernor`.

### Q8. What if nobody has built a brand-new project or Xcode version yet (0% cache cold build)?
`v0.5.2` cuts 0%-cache first-build total CPU by **51.0%** out of the box (eliminating duplicate local gRPC uploads): run `hyperbuild warmup` once to pre-seed Apple SDK explicit modules, pass `--fast-cold` (`--profile fast`) during local/PR compile checks to skip unnecessary `dsymutil`/AppIntents/linker deduplication (`-54.5%` faster first build), and optionally pool multiple LAN Mac runners via `--rbe-worker` + `--distributed-compile` to distribute compilation across machines.
