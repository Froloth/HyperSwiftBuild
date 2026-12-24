# Xcode · VS Code / Cursor · Neovim · AI 에이전트 연동 완전 가이드

> **[사내 위키 홈으로 돌아가기](Home.ko.md)** · **[1. 그림으로 보는 빌드 단축 원리](How-It-Cuts-Build-Time.ko.md)** · **[2. 팀 온보딩 & CI 운영 FAQ](Team-Onboarding-And-FAQ.ko.md)** · **[English Version](IDE-Editor-And-Agent-Guide.md)**

터미널에서 `hyperbuild build --`를 쳐서 빨라지는 건 확인했는데, 막상 평소 일할 때는 **Xcode에서 `⌘B`를 누르거나**, **Cursor / VS Code / Neovim에서 코드를 고치거나**, **Claude Code · Codex · Antigravity 같은 AI 에이전트에게 빌드와 테스트를 맡기는 시간**이 훨씬 많습니다.

이 문서는 내가 어떤 편집기와 AI 도구를 쓰든 **단 하나의 외부 금고(`~/.hyperbuild`)와 메모리 신호등(`HostResourceGovernor`)을 100% 함께 쓰도록 연결하는 실전 가이드**입니다.

---

## 먼저 알아두기: 왜 '누가 빌드를 눌렀는지'에 따라 운전 모드가 달라져야 할까요?

처음에는 많은 분들이 **"CI 서버에서 74% 빨라졌던 옵션을 Xcode랑 VS Code에도 똑같이 고정해 버리면 되잖아?"** 라고 생각합니다. 하지만 그렇게 하면 당장 불편한 일이 생깁니다.

* **CI 서버(`ci` 모드)** 는 화면을 보는 사람이 없으니, 에디터 자동완성 색인(`Index Store`)을 끄고 앱 전체를 통째로 묶어(`wholemodule`) 달리는 게 무조건 이득입니다.
* 반면 **개발자가 편집기에서 일할 때(`ide` / `preview` 모드)** 색인을 꺼버리면 **`⌘+클릭` 코드 점프와 자동완성이 먹통**이 되고, Debug 빌드까지 통째로 묶어버리면 한 줄 고치고 LLDB 디버거로 변수를 찍어볼 때나 **SwiftUI Previews**를 띄울 때 오히려 손해를 봅니다.
* **AI 에이전트(`agent` 모드)** 는 사람처럼 수만 줄짜리 컴파일 로그를 스크롤하며 읽지 못합니다. 5만 줄 로그를 그대로 먹이면 **컨텍스트 토큰 10만 개가 한 번에 증발**해 버립니다.

그래서 `HyperSwiftBuild v0.5.2`는 누가 빌드를 불렀는지 자동으로 알아채서 **5가지 맞춤 프로파일**로 운전합니다.

| 프로파일 (`--profile`) | 언제 켜지나요? | 코드 점프 색인 (`IndexStore`) | 컴파일 방식 | 로그 출력 방식 |
| --- | --- | :---: | --- | --- |
| **`ci` (CLI 기본값)** | 터미널(VS Code·Cursor 내장 터미널 포함) 기본 `hyperbuild build`, CI 서버, `archive` | **끔 (디스크 I/O 절약)** | **병렬 WMO + Explicit Modules (`5.56배` 가속)** | 전체 타이밍 및 L1+L2 통합 캐시 성적표 |
| **`agent`** | Claude Code, Antigravity, Codex, MCP 호출 | **끔 (`ci`와 캐시 키 100% 호환)** | **병렬 WMO (`ci` 캐시 100% 공유 + 코어 1개 여유 예약)** | **5만 줄 → 25줄 핵심 에러/Fix-it 압축 (`--format agent`)** |
| **`ide`** | Xcode `⌘B` (`.xcconfig`/프록시), `--profile ide`, `-showBuildSettingsForIndex` | **켜둠 (자동완성 100% 유지)** | Debug 증분 빌드 보존 + 캐시 금고 공유 | 편집기가 읽는 표준 진단 출력 |
| **`preview`** | SwiftUI Canvas / Previews 렌더링 | **켜둠** | Dynamic Replacement 보존 + 의존성 캐시 | Xcode Previews 파이프 그대로 유지 |
| **`fast`** | `--profile fast` / `--fast-cold` 최초 검증 빌드 | **끔** | **`dsymutil` · AppIntents · 링커 중복제거 생략 (`-54.5%` 콜드)** | 초고속 로컬/PR 첫 빌드 검증 |

```mermaid
flowchart TD
    subgraph Tools["평소 우리가 쓰는 개발 도구들"]
        XC["🍎 Xcode 앱 (⌘B / Previews)"]
        VS["💻 VS Code / Cursor / SweetPad"]
        NV["⌨️ Neovim / Zed (sourcekit-lsp)"]
        AG["🤖 AI 에이전트 (Claude / Codex / Antigravity)"]
    end

    subgraph Adapters["HyperSwiftBuild v0.5.2 맞춤 연결 통로"]
        XCHook["글로벌 xcconfig & SWBBuildService 프록시<br/>(ide / preview 모드)"]
        BSP["내장 hyperbuild bsp 서버<br/>(LSP 자동완성 + 7ms 조기 차단)"]
        Shim["투명 xcodebuild PATH 대리인<br/>(SweetPad · Fastlane · Tuist 무수정 포섭)"]
        MCP["내장 hyperbuild mcp & --format agent<br/>(7종 에이전트 도구 + 99% 토큰 압축)"]
    end

    Vault["🏦 단일 외부 금고 (~/.hyperbuild) & 🚦 메모리 신호등 (HostResourceGovernor)"]

    XC --> XCHook --> Vault
    VS --> BSP --> Vault
    VS --> Shim --> Vault
    NV --> BSP
    NV --> Shim
    AG --> MCP --> Vault
    AG --> Shim
```

---

## Part 1. Xcode 앱(`⌘B` / `⌘R` / Archive) 연동하기

### 잠깐! Dock에서 클릭해 켠 Xcode는 내 `.zshrc`를 모릅니다
터미널에서는 `export HYPERBUILD_READ_TOKEN="..."`을 적어두면 잘 되지만, macOS 바탕화면 Dock이나 Spotlight에서 클릭해 실행한 GUI 앱(Xcode, VS Code, Cursor)은 터미널 환경변수를 물려받지 못합니다.

그래서 사내 원격 캐시 허브를 쓰는 팀이라면 **터미널에서 딱 한 번, 열쇠를 macOS 키체인(Keychain) 안전 금고에 등록**해 두세요.

```bash
# 사내 읽기 전용 토큰을 macOS Keychain에 안전하게 저장 (평문 파일 노출 걱정 0%)
hyperbuild auth login --hub ci-cache-hub.internal:9876 --token "사내-읽기전용-토큰"

# 프로젝트 루트에 공유 설정 파일(.hyperbuild.toml) 생성
hyperbuild init --xcode
```

이제 Xcode를 어떻게 실행하든 알아서 키체인에서 열쇠를 꺼내 사내 캐시 허브에 붙습니다. 팀 상황에 맞춰 아래 **3가지 방법 중 하나**만 고르세요.

| 연동 모드 | 프로젝트 파일 수정 | 특징 및 추천 상황 | 실행 명령어 |
| --- | :---: | --- | --- |
| **A. 글로벌 무수정 모드 (`global`)** | **0줄** | Dock에서 Xcode를 그냥 켜도 내 맥북의 모든 프로젝트 `⌘B`에 즉시 적용 (개인 개발자 **가장 간편**) | `hyperbuild xcode setup --mode global` |
| **B. 옵셔널 인클루드 모드 (`xcconfig`)** | `.xcconfig` **1줄** | 팀 레포 공통 `.xcconfig`에 `#include?` 한 줄만 추가 (`hyperbuild` 안 깐 팀원 맥북에서도 에러 없이 무시됨) | `hyperbuild xcode setup --mode xcconfig` |
| **C. 프록시 런처 모드 (`proxy`)** | **0줄** | Xcode의 내부 빌드 서비스(`SWBBuildService`)를 감싸서 실행 — **백그라운드 AI 에이전트와 RAM/코어 신호등까지 실시간 조율** | `hyperbuild xcode open MyApp.xcworkspace` |

### 가장 많이 쓰는 설정 예시

```bash
# [방법 A] 프로젝트 파일은 1바이트도 안 건드리고, 백그라운드 데몬(LaunchAgent) + Xcode 글로벌 연결 한 방에 끝내기
hyperbuild xcode setup --mode global

# 지금 연동 상태가 잘 켜져 있는지 확인하기
hyperbuild xcode status

# 만약 순정 상태로 완전히 되돌리고 싶다면 언제든 한 줄로 100% 원복됩니다
hyperbuild xcode uninstall
```

> **팁 (`#include?` 물음표의 마법)**: 방법 B를 택해 팀 프로젝트의 `Base.xcconfig` 맨 아래에 아래 한 줄을 적어두면, `hyperbuild`를 설치한 팀원은 즉시 가속을 받고 아직 설치하지 않은 팀원이나 외부 협력사 맥북에서는 Xcode가 조용히 건너뛰어 빌드가 절대 깨지지 않습니다.
> ```xcconfig
> #include? "~/.hyperbuild/xcode/HyperBuild.ide.xcconfig"
> ```

---

## Part 2. VS Code · Cursor · Windsurf & Neovim / Zed 연동하기

Xcode 밖의 모던 편집기에서 iOS/macOS 코드를 짤 때 가장 흔한 고통은 두 가지입니다.
1. 자동완성을 켜려고 파이썬 기반 외부 도구(`xcode-build-server`)를 따로 깔아야 하고, 빌드할 때 쓴 캐시와 자동완성(`sourcekit-lsp`)이 따로 놀아 **똑같은 모듈을 두 번씩 컴파일**합니다.
2. **SweetPad**나 **`xcodebuild.nvim`** 같은 확장 프로그램의 `Build & Run` 버튼을 누르면 내부에서 순정 `xcodebuild`를 불러버려 캐시 가속을 못 받습니다.

HyperSwiftBuild는 이 두 가지를 **내장 BSP 서버(`hyperbuild bsp`)** 와 **투명 PATH 심(`hyperbuild shim`)** 으로 한 번에 해결합니다.

### 1단계: 프로젝트 폴더에서 `init --all` 한 줄 실행

```bash
cd /path/to/MyApp
hyperbuild init --all
```

이 명령 한 줄이면 프로젝트에 딱 필요한 연결 파일들이 깔끔하게 만들어집니다.
* `.hyperbuild.toml`: 워크스페이스/스킴 및 사내 캐시 허브 주소 설정
* `.bsp/hyperbuild.json`: VS Code, Cursor, Zed, Neovim의 **`sourcekit-lsp`가 자동으로 찾아 읽는 내장 빌드 서버 명찰**
* `.vscode/tasks.json` & `.vscode/mcp.json`: 단축키(`⇧⌘B`) 하나로 `ide` 프로파일 빌드·테스트를 돌리고 에러 줄에 빨간 밑줄을 그어주는 태스크 + 에이전트용 MCP 설정
* `.zed/tasks.json`: Zed 편집기 전용 빌드/테스트 태스크

### 2단계: SweetPad · `xcodebuild.nvim` · Fastlane · Tuist까지 무수정 가속하기 (`shim`)

```bash
# ~/.hyperbuild/shims/xcodebuild 투명 대리인 생성
hyperbuild shim install

# ~/.zshrc (또는 편집기 터미널 PATH) 맨 앞에 추가
export PATH="$HOME/.hyperbuild/shims:$PATH"
```

이렇게 해두면 놀라운 일이 일어납니다.
* VS Code / Cursor에서 **SweetPad**의 시뮬레이터 실행 버튼을 그대로 눌러도,
* Neovim에서 **`xcodebuild.nvim`** 단축키를 그대로 눌러도,
* 기존 스크립트가 **`fastlane gym`** 이나 **`tuist build`** 를 실행해도,

중간에서 투명 대리인이 가로채어 `-list`나 `-showBuildSettings` 같은 단순 조회는 0.001초 만에 순정으로 통과시키고, 진짜 무거운 빌드만 `hyperbuild` 캐시 금고와 메모리 신호등을 태워 보냅니다!

### 왜 내장 `hyperbuild bsp`를 쓰면 에디터 자동완성이 훨씬 쾌적할까요?

```mermaid
sequenceDiagram
    participant Editor as "Cursor / VS Code / Neovim"
    participant LSP as "sourcekit-lsp (자동완성 두뇌)"
    participant BSP as "hyperbuild bsp (내장 서버)"
    participant Scan as "7ms API 껍데기 판별기"

    Editor->>LSP: "PaymentService.swift 파일 열기 & 함수 안쪽 코드 수정 후 저장"
    LSP->>BSP: "이 파일 컴파일 옵션 알려줘 (sourceKitOptions)"
    BSP-->>LSP: "~/.hyperbuild 금고의 SDK 모듈 + 공유 IndexStore 경로 전달!"
    LSP->>BSP: "이 모듈을 쓰는 상위 화면 타겟도 다시 준비해야 해? (buildTarget/prepare)"
    BSP->>Scan: "PaymentService의 공개 API 껍데기가 바뀌었나? (<7ms 스캔)"
    alt "함수 안쪽 구현만 바뀜 (평소 코딩의 90%!)"
        Scan-->>BSP: "API 시그니처 그대로임! (Early-Cutoff 발동)"
        BSP-->>LSP: "상위 타겟 재컴파일 건너뛰고 즉시 완료!"
    else "public/internal 함수 모양이 새로 바뀜"
        Scan-->>BSP: "새 API 감지됨"
        BSP-->>LSP: "캐시 가속으로 모듈 인터페이스만 빠르게 갱신 완료!"
    end
```

---

## Part 3. AI 코딩 에이전트 연동하기 (Claude Code · Codex · Antigravity · Cursor)

요즘은 AI 에이전트에게 *"결제 모듈 리팩터링하고 빌드랑 테스트 다 통과하는지 확인해 줘"* 라고 맡기는 일이 일상입니다. 그런데 순정 `xcodebuild`를 에이전트에게 그대로 쥐여주면 **두 가지 큰 사고**가 터집니다.

1. **5만 줄 로그 폭탄 (컨텍스트 오염)**: 빌드 한 번 실패했을 뿐인데 `CompileSwift normal arm64 ...` 로그 50,000줄이 쏟아져 나와 에이전트의 기억력(컨텍스트 윈도우 10만+ 토큰)을 순식간에 다 잡아먹고 정작 진짜 에러 줄을 놓칩니다.
2. **멀티 에이전트 스왑 패닉**: 욕심을 내서 서브에이전트 3~4개를 동시에 띄워 각각 기능을 짜게 하면, 에이전트 4개가 동시에 `xcodebuild`를 돌려 컴파일러 프로세스 70개가 뜨면서 맥북 전체가 멈춰버립니다.

### 1분 만에 끝나는 Agent-Native 세팅

프로젝트 루트에서 아래 한 줄만 실행하세요.

```bash
hyperbuild agent setup --claude
```

이 명령이 자동으로 세 가지를 세팅해 줍니다.
1. **`.mcp.json` 등록**: 에이전트가 셸 파싱 없이 깔끔한 JSON 도구로 빌드·테스트·샌드박스 복제를 호출할 수 있는 내장 **`hyperbuild mcp`** 서버를 연결합니다.
2. **공식 에이전트 지침서 (`.agents/skills/hyperbuild/SKILL.md`) 설치**: Claude Code, Antigravity, Codex, Cursor 에이전트가 작업 시작 전에 읽고 스스로 `hyperbuild` 최적 워크플로우를 따르게 합니다.
3. **자동 명령 변환 훅 (`.claude/settings.json` `PreToolUse`)**: 설령 에이전트가 옛날 습관대로 터미널에 `xcodebuild -workspace ... build`를 치더라도, 실행 직전에 훅이 가로채어 **`hyperbuild build --profile agent --format agent -- ...`** 로 똑똑하게 바꿔치기해 줍니다!

### 에이전트가 직접 쓰는 7가지 내장 MCP 무기 (`hyperbuild mcp`)

| MCP 도구 이름 | 에이전트가 언제 쓰나요? | 아껴주는 시간 & 토큰 |
| --- | --- | --- |
| **`hyperbuild_discover`** | 처음 들어온 저장소에서 어떤 스킴·타겟·시뮬레이터가 있는지 파악할 때 | 추측성 명령 실행 삽질 제거 |
| **`hyperbuild_warmup`** | 첫 빌드 전 Apple SDK 명시적 모듈과 외부 의존성을 미리 예열할 때 | 신규 체크아웃 첫 빌드 대기 단축 |
| **`hyperbuild_build`** | 코드 수정 후 컴파일 에러가 없는지 검증할 때 | **5만 줄 로그 → 25줄 핵심 에러 & Fix-it으로 토큰 99% 절약** |
| **`hyperbuild_test`** | 수정한 모듈의 유닛 테스트(`only_testing`)만 콕 집어 돌릴 때 | 실패한 어설션 위치와 이유만 정확히 추출 |
| **`hyperbuild_impact_scan`** | 내가 고친 코드가 공개 API를 건드렸는지 7ms 만에 확인할 때 | 함수 본문만 고쳤다면 전체 앱 재빌드 생략 판단 |
| **`hyperbuild_sandbox_clone`** | 병렬 서브에이전트 3~4개에게 독립된 작업 폴더를 나눠줄 때 | **수 GB 폴더를 `2.33ms`(디스크 0바이트) 만에 복제 + 캐시 100% 공유** |
| **`hyperbuild_telemetry`** | 지금 맥북 남은 메모리와 동시 빌드 개수를 확인할 때 | 호스트 과부하 전에 서브에이전트 수 자율 조절 |

### 에이전트 눈에는 로그가 얼마나 깔끔해지나요? (`--format agent`)

수만 줄의 잡음을 다 걷어내고 아키텍처 중복 에러까지 합쳐서 딱 아래처럼 핵심만 건네줍니다.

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

> 정적 분석 대시보드나 GitHub Code Scanning에 바로 올리고 싶다면 `--format sarif` 또는 `--format json`으로 출력할 수도 있습니다.

### 맥북 1대에서 병렬 에이전트 4개를 스왑 0바이트로 돌리는 비결

```mermaid
flowchart LR
    MainRepo["📁 원본 작업 폴더<br/>(/Users/dev/MyApp)"] -->|"hyperbuild clone-workspace<br/>각 2.3ms · 추가 용량 0B"| A1["🤖 에이전트 1 샌드박스<br/>(/tmp/agent-1)"]
    MainRepo -->|"2.3ms · 0B"| A2["🤖 에이전트 2 샌드박스<br/>(/tmp/agent-2)"]
    MainRepo -->|"2.3ms · 0B"| A3["🤖 에이전트 3 샌드박스<br/>(/tmp/agent-3)"]

    A1 -->|"경로 세탁 (/^ws)"| Gov["🚦 메모리 신호등 & Singleflight<br/>(-jobs 6 / 6 / 6 자동 배분)"]
    A2 -->|"경로 세탁 (/^ws)"| Gov
    A3 -->|"경로 세탁 (/^ws)"| Gov

    Gov --> Vault["🏦 ~/.hyperbuild 금고<br/>폴더 경로가 달라도 3개 에이전트가<br/>서로 구운 캐시를 100% 즉시 공유!"]
```

1. 각 에이전트가 `/tmp/agent-1`, `/tmp/agent-2`처럼 서로 다른 임시 폴더에서 작업해도, **경로 세탁기(`/^ws`)** 덕분에 원본 폴더의 캐시는 물론 옆 에이전트가 방금 구운 모듈까지 100% 공유합니다.
2. **메모리 신호등(`HostResourceGovernor`)** 이 실시간 남은 RAM을 보고 각 에이전트의 `-jobs` 스레드 수를 나눠주기 때문에, 에이전트 여러 개를 돌려놓고 전면에서 Xcode나 브라우저로 다른 일을 해도 내 맥북이 버벅이지 않습니다.
