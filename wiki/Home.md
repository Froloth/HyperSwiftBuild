# HyperSwiftBuild Internal Wiki & Visual Handbook

> **TL;DR**: Put `hyperbuild build --` in front of your existing `xcodebuild` command — with **zero edits** to your `.xcodeproj`, Tuist, or SwiftPM setup — and cut **334-target clean builds from 14m 56s down to 2m 41s (-82.0%, 5.56x)**, **clean Release archives from 15m 05s to 3m 54s (-74.1%)**, and **steady-state incremental builds by 34.1% (`80.37s → 52.97s`)**, while running **4.86x more CI builds per Mac**.

**[English Wiki Home](Home.md)** · **[한국어 위키 홈](Home.ko.md)** · **[Open Interactive Architecture Explorer](../docs/interactive-architecture.html)**

---

<p align="center">
  <img src="../docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="Editorial illustration showing congested raw build blocks passing through a precision vermilion vault into fast parallel assembly lanes">
</p>

## Why This Wiki Exists

This folder is written so engineering teams can drop it straight into **Confluence, Notion, or GitHub Wiki** as an internal handbook. Instead of throwing compiler buzzwords at people, every page explains **what is actually slowing Xcode down and how each bottleneck gets removed** using plain human language, illustrations, and diagrams.

| Wiki Page | Audience | What You'll Learn |
| --- | --- | --- |
| **[1. How It Cuts Build Time by 74% (Visual Guide)](How-It-Cuts-Build-Time.md)** | iOS/macOS Engineers, Tech Leads, PMs | Why "just turning on a compiler cache" only gets you from 15m to 11m 31s — and how peeling all 6 bottlenecks drops clean builds to 3m 54s. |
| **[2. Team Onboarding, CI Operations & FAQ](Team-Onboarding-And-FAQ.md)** | New Hires, Developers, CI/Infra Engineers | 3-minute laptop setup, Keychain remote hub auth, why local messy edits can never poison the shared CI cache, disk auto-cleanup, and daily FAQ. |
| **[3. Xcode, VS Code, Neovim & AI Agent Guide](IDE-Editor-And-Agent-Guide.md)** | All Developers & AI Agent Workflows | Zero-touch Xcode `⌘B` (`global` / `SWBProxy`), native `sourcekit-lsp` BSP server for VS Code/Cursor/Neovim/Zed, SweetPad shim, and built-in MCP server (`--format agent`). |
| **[한국어: 그림으로 보는 빌드 시간 74% 단축 원리](How-It-Cuts-Build-Time.ko.md)** | 한국어 개발팀 / 테크 리드 | 10장의 도식·삽화와 쉬운 비유로 풀어쓴 빌드 가속 원리 해설서. |
| **[한국어: 팀 온보딩 & 사내 CI 운영 가이드 (FAQ)](Team-Onboarding-And-FAQ.ko.md)** | 신규 입사자 / 인프라 담당자 | 로컬 적용법, 키체인 인증, 사내 허브 보안 및 단골 질문 모음. |
| **[한국어: Xcode · VS Code · Neovim · AI 에이전트 연동 가이드](IDE-Editor-And-Agent-Guide.ko.md)** | 편집기 & AI 에이전트 사용자 | Xcode `⌘B` 무수정 연동, 내장 BSP(`sourcekit-lsp`), SweetPad 심, AI 에이전트 MCP & 99% 토큰 압축 가이드. |

---

## The 30-Second Visual Picture

<p align="center">
  <img src="../docs/assets/diagrams/01-onion-bottlenecks-en.svg" width="960" alt="Timeline comparing 15m 05s Vanilla Xcode vs 11m 31s Naive Compiler Cache vs 3m 54s HyperSwiftBuild">
</p>

```mermaid
flowchart LR
    Dev["Laptop or CI Runner<br/>hyperbuild build -- xcodebuild ..."] --> Wash["1. Path Washer<br/>Resolve symlinks + stamp /^ws"]
    Wash --> Gov["2. RAM Traffic Cop<br/>Check cores & RAM, lease -jobs"]
    Gov --> WMO["3. WMO Multi-Lane Graph<br/>481s single-core queue → 0s"]
    WMO --> Code["4. Unified Vault Lookup<br/>Swift · Clang · Assets.car · XIB"]
    Code -->|Cache Hit!| Clone["5. APFS Zero-Copy Pointer<br/>Linked in 2.33ms · 0 bytes copied"]
    Code -->|First Time Seen| Single["5-B. Singleflight Coordinator<br/>1 runner compiles, peers wait at 0% CPU"]
    Clone --> Link["6. Final Link & Package<br/>15m 05s → 3m 54s done!"]
    Single --> Link
```

---

## Try It on Your Mac in 60 Seconds

```bash
# 1. Install (4 tiny self-contained macOS binaries — zero external runtime dependencies)
brew tap froloth/tap
brew install froloth/tap/hyperbuild

# 2. Prepend 'hyperbuild build --' to whatever xcodebuild command you already run
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build

# 3. Wire up Xcode (Cmd+B), VS Code/Cursor, Neovim (sourcekit-lsp), and AI Agents in seconds:
hyperbuild init --all
hyperbuild xcode setup --mode global
```

Ready to see what happens under the hood? Start with **[1. How It Cuts Build Time by 74% (Visual Guide)](How-It-Cuts-Build-Time.md)**.
