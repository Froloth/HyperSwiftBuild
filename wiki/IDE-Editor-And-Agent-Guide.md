# Xcode, VS Code / Cursor, Neovim & AI Agent Integration Guide

> **[Back to Wiki Home](Home.md)** · **[1. How It Cuts Build Time by 74%](How-It-Cuts-Build-Time.md)** · **[2. Team Onboarding & CI FAQ](Team-Onboarding-And-FAQ.md)** · **[한국어 버전](IDE-Editor-And-Agent-Guide.ko.md)**

Running `hyperbuild build --` in a terminal or CI pipeline is great — but during actual day-to-day work, developers spend most of their day **pressing `⌘B` in Xcode**, **editing Swift in Cursor, VS Code, Zed, or Neovim**, or **delegating build-and-test loops to AI coding agents like Claude Code, Codex, and Antigravity**.

This guide shows how to wire every editor and AI agent on your Mac into **one shared `~/.hyperbuild` cache vault and one `HostResourceGovernor` RAM budget** in under two minutes.

---

## First: Why IDEs, CI Servers, and AI Agents Need Different Driving Modes

A common trap is forcing exact CI flags onto an interactive developer laptop:
* On a **headless CI server (`ci` profile)**, nobody is clicking "Jump to Definition," so turning off background indexing (`COMPILER_INDEX_STORE_ENABLE=NO`) and compiling everything in Whole-Module mode (`wholemodule`) unlocks maximum clean-build speed.
* Inside an **interactive IDE (`ide` / `preview` profile)**, turning off the Index Store breaks **Jump to Definition, Find References, and autocomplete**, while forcing `wholemodule` on Debug targets hurts single-file incremental rebuilds, LLDB local variable inspection, and **SwiftUI Previews**.
* For an **AI coding agent (`agent` profile)**, dumping 50,000 raw `xcodebuild` log lines into standard output burns **100,000+ LLM context tokens** on harmless compile noise and hides the real error.

Starting in `v0.5.2`, `hyperbuild` automatically detects who triggered the build and switches across 5 profiles cleanly:

| Profile (`--profile`) | Triggered By | Code Intelligence (`IndexStore`) | Compilation Strategy | Output Stream |
| --- | --- | :---: | --- | --- |
| **`ci` (CLI default)** | Terminal `hyperbuild build` (including VS Code/Cursor integrated terminals), CI runners, `archive` | **Turned OFF (saves disk I/O)** | **Full Parallel WMO + Explicit Modules (`5.56x` faster)** | Unified L1+L2 build timing & CAS telemetry |
| **`agent`** | Claude Code, Antigravity, Codex, MCP tools | **Turned OFF (100% CAS key match with `ci`)** | **Full Parallel WMO (100% shared CAS with `ci` + reserves 1 interactive core)** | **50,000 lines → <30-line error & fix-it digest (`--format agent`)** |
| **`ide`** | Xcode `⌘B` (`.xcconfig`/proxy), `--profile ide`, `-showBuildSettingsForIndex` | **Kept ON (100% LSP & jump support)** | Preserves Debug incremental + shares L1/L2 CAS | Standard editor diagnostics |
| **`preview`** | SwiftUI Canvas / Previews | **Kept ON** | Preserves Dynamic Replacement + cached deps | Native Xcode Previews stream |
| **`fast`** | `--profile fast` / `--fast-cold` first builds | **Turned OFF** | **Bypasses `dsymutil`, AppIntents scan & `ld` dedup (`-54.5%` cold)** | Fast dev / PR verification |

```mermaid
flowchart TD
    subgraph Tools["Your Daily Developer & AI Stack"]
        XC["🍎 Xcode IDE (⌘B / Previews)"]
        VS["💻 VS Code / Cursor / SweetPad"]
        NV["⌨️ Neovim / Zed (sourcekit-lsp)"]
        AG["🤖 AI Agents (Claude / Codex / Antigravity)"]
    end

    subgraph Adapters["HyperSwiftBuild v0.5.2 Integration Surfaces"]
        XCHook["Global xcconfig & SWBBuildService Proxy<br/>(ide / preview profile)"]
        BSP["Built-in hyperbuild bsp Server<br/>(Unified LSP cache + 7ms Early-Cutoff)"]
        Shim["Transparent xcodebuild PATH Shim<br/>(Zero-config SweetPad · Fastlane · Tuist)"]
        MCP["Built-in hyperbuild mcp & --format agent<br/>(7 Agent Tools + 99% Token Compression)"]
    end

    Vault["🏦 Single Shared Vault (~/.hyperbuild) & 🚦 HostResourceGovernor"]

    XC --> XCHook --> Vault
    VS --> BSP --> Vault
    VS --> Shim --> Vault
    NV --> BSP
    NV --> Shim
    AG --> MCP --> Vault
    AG --> Shim
```

---

## Part 1. Accelerating Xcode GUI (`⌘B` / `⌘R` / Archive)

### Watch out: GUI apps launched from the macOS Dock ignore `.zshrc`!
When you click Xcode, VS Code, or Cursor in the macOS Dock or Spotlight, macOS does **not** load your `~/.zshrc` environment variables (like `$HYPERBUILD_READ_TOKEN`).

To make remote cache authentication work seamlessly across every GUI app, store your team's read-only hub token once in **macOS Keychain**:

```bash
# Safely store your team Read-Only token in macOS Keychain (never leaked in plaintext git files)
hyperbuild auth login --hub ci-cache-hub.internal:9876 --token "your-team-read-only-token"

# Optional: generate a shared .hyperbuild.toml in your project root
hyperbuild init --xcode
```

Next, pick **one of three Xcode integration modes** depending on your workflow:

| Mode | Project Edits | Best For | Command |
| --- | :---: | --- | --- |
| **A. Global Zero-Touch (`global`)** | **0 lines** | Everyday individual use — click Xcode in the Dock as usual and every project gets `⌘B` CAS acceleration automatically (`OverridingXCConfigPath` + `launchd` daemon) | `hyperbuild xcode setup --mode global` |
| **B. Optional `.xcconfig` (`xcconfig`)** | **1 line** in `.xcconfig` | Team-wide repos — add `#include?` once; teammates without `hyperbuild` installed build normally with zero errors | `hyperbuild xcode setup --mode xcconfig` |
| **C. `SWBBuildService` Proxy (`proxy`)** | **0 lines** | Heavy multitasking — wraps Xcode's internal `SWBBuildService` so `⌘B` coordinates live CPU/RAM slots with background AI agents | `hyperbuild xcode open MyApp.xcworkspace` |

### Common Xcode Commands

```bash
# [Option A] Zero project edits: install background LaunchAgent + enable global Xcode IDE acceleration
hyperbuild xcode setup --mode global

# Check live Xcode integration status anytime
hyperbuild xcode status

# Revert 100% cleanly back to stock Xcode in one command
hyperbuild xcode uninstall
```

> **Tip (Why `#include?` with a question mark is safe for teams)**: If you choose Option B and add this single line to your shared base `.xcconfig`, Xcode treats the `?` include as optional — developers with `hyperbuild` get instant acceleration, while machines without it silently ignore the line:
> ```xcconfig
> #include? "~/.hyperbuild/xcode/HyperBuild.ide.xcconfig"
> ```

---

## Part 2. VS Code, Cursor, Windsurf, Neovim & Zed

Developers building Apple apps outside Xcode usually run into two headaches:
1. You have to install external Python wrappers like `xcode-build-server` just to make `sourcekit-lsp` understand `.xcodeproj`, and its indexing flags don't share your build cache — forcing your Mac to compile modules twice.
2. Pressing "Build & Run" in **SweetPad** or **`xcodebuild.nvim`** calls raw `xcodebuild` behind your back, bypassing caching completely.

HyperSwiftBuild solves both out of the box with **`hyperbuild bsp`** and **`hyperbuild shim`**.

### Step 1: Bootstrap your workspace in one command

```bash
cd /path/to/MyApp
hyperbuild init --all
```

This generates:
* `.hyperbuild.toml` — discovered workspace/project, default scheme, and remote cache hub config.
* `.bsp/hyperbuild.json` — standard Build Server Protocol v2.1 manifest automatically picked up by **`sourcekit-lsp`** in VS Code, Cursor, Windsurf, Zed, Neovim, and Helix.
* `.vscode/tasks.json` & `.vscode/mcp.json` — ready-to-run `⇧⌘B` build/test tasks with `$swiftc` problem matchers plus native MCP server wiring.
* `.zed/tasks.json` — one-key build & test tasks for Zed.

### Step 2: Accelerate SweetPad, `xcodebuild.nvim`, Fastlane & Tuist with zero plugin changes

```bash
# Install the transparent xcodebuild wrapper into ~/.hyperbuild/shims/xcodebuild
hyperbuild shim install

# Prepend to your shell / editor PATH
export PATH="$HOME/.hyperbuild/shims:$PATH"
```

Whenever SweetPad, `xcodebuild.nvim`, `fastlane`, or `tuist` calls `xcodebuild`:
* Lightweight metadata queries (`-list`, `-showBuildSettings`, `-showdestinations`, `-version`, `-exportArchive`) pass straight through to Apple's `xcodebuild` with zero extra output so JSON parsers never break.
* Real compilation and test runs automatically route through `hyperbuild` with full L1/L2 CAS hits and `HostResourceGovernor` RAM protection.

### How `hyperbuild bsp` stops 300-target re-indexing lag

```mermaid
sequenceDiagram
    participant Editor as "Cursor / VS Code / Neovim"
    participant LSP as "sourcekit-lsp"
    participant BSP as "hyperbuild bsp (Native Swift)"
    participant Scan as "7ms SignatureCutoffScanner"

    Editor->>LSP: "Edit & save function body inside PaymentService.swift"
    LSP->>BSP: "JSON-RPC: textDocument/sourceKitOptions"
    BSP-->>LSP: "Shared IndexStore + ~/.hyperbuild SDK Explicit Modules"
    LSP->>BSP: "JSON-RPC: buildTarget/prepare (downstream targets)"
    BSP->>Scan: "Scan PaymentService apiSignatureHashHex (<7ms)"
    alt "Body-only edit (90% of coding edits)"
        Scan-->>BSP: "Public/internal API signature unchanged! (Early-Cutoff)"
        BSP-->>LSP: "Skip downstream re-prepare immediately!"
    else "Public/internal API contract changed"
        Scan-->>BSP: "New API signature detected"
        BSP-->>LSP: "Refresh module interface with CAS acceleration"
    end
```

---

## Part 3. AI Coding Agents (Claude Code, Codex, Antigravity, Cursor, Paseo)

Handing raw `xcodebuild` to an autonomous coding agent causes two painful bottlenecks:
1. **Context Window Exhaustion**: A single failed `xcodebuild` run dumps 20,000–60,000 lines of verbose compiler commands (`100K+` tokens), burning your context budget and burying the actual error.
2. **Parallel Subagent Swap Freeze**: Spawning 3–4 subagents to work on separate features in parallel triggers `4 × 18 = 72` `swift-frontend` processes at once, driving macOS into SSD swap.

### One-Command Agent Setup

```bash
hyperbuild agent setup --claude
```

This configures three layers automatically:
1. **Built-in MCP Server (`.mcp.json`)**: Connects `hyperbuild mcp` over `stdio` — zero Node.js or Python runtime required.
2. **Official Agent Skill (`.agents/skills/hyperbuild/SKILL.md`)**: Teaches Claude Code, Antigravity, Codex, and Cursor agents to run impact scans, zero-copy sandbox clones, and token-compressed builds automatically.
3. **`PreToolUse` Auto-Rewrite Hook (`.claude/settings.json`)**: Even if an LLM tries to run `xcodebuild -workspace ... build` out of pretraining habit, the hook transparently rewrites the command to `hyperbuild build --profile agent --format agent -- ...` before execution!

### The 7 Built-In MCP Tools (`hyperbuild mcp`)

| MCP Tool | What the Agent Uses It For | Why It Matters |
| --- | --- | --- |
| **`hyperbuild_discover`** | Inspect `.xcworkspace` / `.xcodeproj` / `Package.swift`, schemes, targets & simulators | Zero trial-and-error shell guessing |
| **`hyperbuild_warmup`** | Pre-warm Apple SDK Explicit Modules & external dependencies into CAS | Accelerates first builds on fresh checkouts |
| **`hyperbuild_build`** | Verify code changes with `agent` profile & Governor slot leasing | **Compresses 50,000 log lines into <30 lines of deduplicated errors & fix-its** |
| **`hyperbuild_test`** | Run targeted XCTest or Swift Testing cases (`only_testing`) | Returns exact failed assertions and `file:line` locations |
| **`hyperbuild_impact_scan`** | Check in ~7ms whether an edit changed module API signatures | Tells the agent when downstream targets don't need rebuilding |
| **`hyperbuild_sandbox_clone`** | Provision isolated workspaces for parallel subagents | **Clones multi-GB repos in `2.33 ms` (`0 disk bytes`) with 100% CAS sharing** |
| **`hyperbuild_telemetry`** | Check live CAS hit rate, active concurrent builds, free RAM & thermals | Lets orchestrator agents scale worker count safely |

### What the Agent Actually Sees (`--format agent`)

Instead of 48,000 lines of noise, the agent receives a crisp, actionable diagnostic digest under 500 tokens:

```text
[hyperbuild:agent] FAILED (exit 65) in 3.84s | Target: MyApp | Jobs: 10 | CAS: 1,418/1,420 hits (99.9%) | Raw log compressed: 48210 lines
ERRORS (1 unique):
1. Sources/Checkout/PaymentService.swift:84:29 [Target: CheckoutFeature]
   error: cannot convert value of type 'Decimal' to expected argument type 'MinorUnitAmount'
   84 |     let receipt = try gateway.charge(amount: cart.totalDecimal)
      |                                              ^~~~~~~~~~~~~~~~~
   fix-it: wrap with 'MinorUnitAmount(decimal: cart.totalDecimal)'
WARNINGS: 4 unique (suppressed while errors remain)
```

> Need machine-parsed output for CI bots or GitHub Code Scanning? Pass `--format json`, `--format ndjson`, or `--format sarif`.

### Running 4 Parallel Subagents on 1 MacBook with Zero Swap

```mermaid
flowchart LR
    Base["📁 Main Checkout<br/>(/Users/dev/MyApp)"] -->|"hyperbuild clone-workspace<br/>2.3ms · 0 extra bytes"| S1["🤖 Subagent 1 Sandbox<br/>(/tmp/agent-1)"]
    Base -->|"2.3ms · 0B"| S2["🤖 Subagent 2 Sandbox<br/>(/tmp/agent-2)"]
    Base -->|"2.3ms · 0B"| S3["🤖 Subagent 3 Sandbox<br/>(/tmp/agent-3)"]

    S1 -->|"Path Washer (/^ws)"| Gov["🚦 HostResourceGovernor & Singleflight<br/>(Auto-leases -jobs 6 / 6 / 6)"]
    S2 -->|"Path Washer (/^ws)"| Gov
    S3 -->|"Path Washer (/^ws)"| Gov

    Gov --> Vault["🏦 ~/.hyperbuild Shared Vault<br/>100% instant CAS sharing across<br/>all sandboxes despite different paths!"]
```
