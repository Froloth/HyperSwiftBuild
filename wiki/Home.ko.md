# HyperSwiftBuild 사내 위키 & 비주얼 핸드북

> **한 줄 요약**: 프로젝트 파일(`.xcodeproj`, Tuist, SwiftPM)을 **단 한 줄도 고치지 않고**, 기존 빌드 명령 앞에 `hyperbuild build --`만 붙여서 **334개 타겟 클린 빌드를 14분 56초 → 2분 41초(-82.0%, 5.56배), 클린 아카이브를 15분 05초 → 3분 54초(-74.1%)** 로 줄이고, **무변경 증분 빌드까지 순정보다 34.1%(`80.37초 → 52.97초`)** 앞당기는 빌드 가속 도구입니다.

**[한국어 위키 홈](Home.ko.md)** · **[English Wiki Home](Home.md)** · **[인터랙티브 아키텍처 탐색기 열기](../docs/interactive-architecture.html)**

---

<p align="center">
  <img src="../docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="좁은 1차선 병목에 막혀 과열되던 빌드 블록들이 HyperSwiftBuild 금고를 거쳐 다차선으로 매끄럽게 조립되는 개념도">
</p>

## 누구를 위한 문서인가요?

사내 Confluence, Notion, 혹은 GitHub Wiki에 그대로 옮겨 팀 온보딩 자료로 쓸 수 있도록 작성했습니다. 딱딱한 논문 말투 대신 **실제 빌드할 때 내 맥북과 CI 서버 안에서 무슨 일이 벌어지는지** 그림과 쉬운 비유로 설명합니다.

| 문서 | 읽는 대상 | 다루는 내용 |
| --- | --- | --- |
| **[1. 그림으로 보는 빌드 시간 74% 단축 원리](How-It-Cuts-Build-Time.ko.md)** | iOS/macOS 개발자, 테크 리드, PM | 왜 단순히 캐시만 켜면 11분 31초밖에 안 줄어드는지, 6가지 숨은 병목을 어떤 순서로 없애는지 그림 10장과 순서도로 쉽게 풀어썼습니다. |
| **[2. 팀 온보딩 & 사내 CI 운영 가이드 (FAQ)](Team-Onboarding-And-FAQ.ko.md)** | 신규 입사자, 팀원, CI/인프라 담당자 | 내 맥북 3분 설치법, 사내 캐시 서버 보안(내가 짠 실험 코드가 팀 캐시를 오염시키지 않는 이유), 용량 관리 및 자주 묻는 질문 모음입니다. |
| **[3. Xcode · VS Code · Neovim · AI 에이전트 연동 가이드](IDE-Editor-And-Agent-Guide.ko.md)** | 전 개발팀, 에디터/AI 에이전트 사용자 | Xcode `⌘B` 무수정 글로벌/프록시 연동, VS Code·Cursor·Neovim 내장 BSP(`sourcekit-lsp`) & SweetPad 심, Claude Code·Codex·Antigravity용 MCP 서버 및 99% 토큰 압축 가이드입니다. |
| **[English: How It Cuts Build Time by 74%](How-It-Cuts-Build-Time.md)** | Global Engineering Teams | Full illustrated visual guide in plain, human English. |
| **[English: Team Onboarding & CI Operations Wiki](Team-Onboarding-And-FAQ.md)** | Developers & DevOps / Infra | Rollout playbook, security model, troubleshooting, and FAQ. |
| **[English: Xcode, VS Code, Neovim & AI Agent Guide](IDE-Editor-And-Agent-Guide.md)** | IDE, LSP & AI Agent Users | Zero-touch Xcode `⌘B`, native `sourcekit-lsp` BSP, SweetPad shim, and built-in MCP server playbook. |

---

## 바쁜 분들을 위한 30초 요약 도식

<p align="center">
  <img src="../docs/assets/diagrams/01-onion-bottlenecks-ko.svg" width="960" alt="순정 15분 05초 vs 단순 컴파일 캐시 11분 31초 vs HyperSwiftBuild 3분 54초 비교 도식">
</p>

```mermaid
flowchart LR
    Dev["개발자 또는 CI 서버<br/>hyperbuild build -- xcodebuild ..."] --> Wash["1. 경로 세탁기<br/>심볼릭 링크 정리 + /^ws 표준 별명"]
    Wash --> Gov["2. 메모리 신호등 (Governor)<br/>남은 RAM·코어 보고 -jobs 배분"]
    Gov --> WMO["3. WMO 다차선 그래프<br/>481초 외길 탐색 대기 → 0초"]
    WMO --> Code["4. 코드 & 에셋 금고 조회<br/>Swift · Clang · Assets.car · XIB"]
    Code -->|이미 구워둔 게 있음!| Clone["5. APFS 0바이트 포인터 복제<br/>복사 없이 2.33ms 만에 즉시 연결"]
    Code -->|처음 보는 코드| Single["5-B. Singleflight 교통정리<br/>여러 서버 중 1대만 대표로 컴파일"]
    Clone --> Link["6. 최종 링킹 & 앱 패키징<br/>15분 05초 → 3분 54초 완주!"]
    Single --> Link
```

---

## 바로 시작하기 (내 맥북에서 1분 테스트)

```bash
# 1. 설치 (외부 라이브러리 의존성 없는 깔끔한 실행 파일 4개만 설치됩니다)
brew tap froloth/tap
brew install froloth/tap/hyperbuild

# 2. 평소 쓰던 xcodebuild 명령어 앞에 'hyperbuild build --' 만 붙이면 끝!
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build

# 3. Xcode(⌘B), VS Code/Cursor, Neovim, Claude Code 등 편집기·에이전트까지 한 번에 연결하려면:
hyperbuild init --all
hyperbuild xcode setup --mode global
```

더 자세한 작동 원리가 궁금하다면 **[1. 그림으로 보는 빌드 시간 74% 단축 원리](How-It-Cuts-Build-Time.ko.md)** 문서부터 읽어보세요!
