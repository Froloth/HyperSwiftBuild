# 사내 도입 & 팀원 온보딩 위키 (로컬 개발자 · CI 운영 · FAQ)

> **[사내 위키 홈으로 돌아가기](Home.ko.md)** · **[1. 그림으로 보는 빌드 단축 원리](How-It-Cuts-Build-Time.ko.md)** · **[3. Xcode · VS Code · AI 에이전트 연동 가이드](IDE-Editor-And-Agent-Guide.ko.md)** · **[English Version](Team-Onboarding-And-FAQ.md)**

이 문서는 우리 팀에 새로 합류한 iOS/macOS 개발자와 사내 빌드 서버(CI)를 운영하는 인프라 담당자가 **복잡한 배경지식 없이 3분 만에 HyperSwiftBuild를 켜고 쓰는 방법**을 정리한 실전 핸드북입니다.

---

## 한눈에 보는 우리 팀 캐시 흐름도

사내 환경에서는 **"CI 서버가 밤낮으로 캐시를 구워 올리고, 팀원들은 읽기 전용으로 안전하게 받아만 쓰는"** 구조로 운영합니다.

<p align="center">
  <img src="../docs/assets/diagrams/06-governor-and-team-hub-ko.svg" width="960" alt="사내 CI 멀티슬롯 거버너와 Read/Write 분리형 중앙 캐시 허브 구조도">
</p>

```mermaid
flowchart LR
    subgraph CI["사내 CI 빌드 서버 (Write 열쇠 보유)"]
        R1["슬롯 1: PR 테스트"]
        R2["슬롯 2: UI 테스트"]
        R3["슬롯 3: Release 아카이브"]
    end

    subgraph Hub["사내 중앙 캐시 허브 (:9876 / :9877)"]
        L1["1층: 초고속 L1 SSD<br/>(--max-size-gb 자동 청소)"]
        L3["2층: 대용량 사내 NAS<br/>(--l3-dir 영구 보관)"]
        L1 <--> L3
    end

    subgraph Devs["개발팀 개인 맥북 (Read 전용 열쇠 보유)"]
        D1["사무실 맥북 (터미널 / ⌘B)"]
        D2["재택근무 맥북 (VPN / Wi-Fi)"]
    end

    CI -->|"검증된 새 캐시 업로드 & 조회"| Hub
    Hub -->|"깨끗한 캐시 초고속 다운로드 (오염 위험 0%)"| Devs
```

---

## Part 1. 일반 개발자용: 월요일 아침 3분 세팅 가이드

프로젝트의 `.xcodeproj`나 `Package.swift`, Tuist 설정은 **절대 건드리지 않아도 됩니다.** (Git에 실수로 커밋될 파일도 없습니다.)

### 1단계: 내 맥북에 설치하기

터미널을 열고 아래 두 줄만 입력합니다.

```bash
brew tap froloth/tap
brew install froloth/tap/hyperbuild
```

> Homebrew를 쓰지 않는 환경이라면 한 줄 스크립트로도 바로 설치됩니다:
> `curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash`

### 2단계-A: 사내 캐시 허브 없이 내 맥북 단독으로 쓸 때 (오프라인 가능)

평소 실행하던 `xcodebuild`나 Fastlane 내부 명령 앞에 `hyperbuild build --`만 붙여주세요. 백그라운드 데몬이 아직 안 떠 있으면 0.1초 만에 알아서 조용히 켜집니다.

```bash
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build
```

* 첫 번째 빌드는 캐시 금고(`~/.hyperbuild`)를 채우면서 평소보다 약간 빠르거나 비슷한 속도로 돕니다.
* **그다음부터는 `rm -rf ~/Library/Developer/Xcode/DerivedData`로 폴더를 통째로 날려버려도**, 금고에서 포인터만 꽂아 3배 이상 빠르게 끝납니다!

### 2단계-B: 사내 중앙 캐시 허브에 연결해 팀 캐시 받아 쓰기 (권장)

인프라 팀에서 공유받은 **읽기 전용 토큰(`HYPERBUILD_READ_TOKEN`)** 을 **macOS 키체인(Keychain)** 에 한 번만 등록해 두세요. (`.zshrc`에만 적어두면 Dock 아이콘을 눌러 켠 Xcode나 VS Code가 토큰을 읽지 못하지만, 키체인에 넣어두면 터미널·Xcode·VS Code 어디서든 100% 작동합니다!)

```bash
# 1) 사내 읽기 전용 토큰을 macOS Keychain 안전 금고에 등록 (최초 1회)
hyperbuild auth login --hub ci-cache-hub.internal:9876 --token "사내-위키에-공지된-읽기전용-토큰"

# 2) 프로젝트 루트에서 .hyperbuild.toml 및 에디터 설정 초기화
hyperbuild init --all --hub ci-cache-hub.internal:9876

# 3) 이제 복잡한 옵션 없이 바로 빌드하면 사내 허브 캐시를 read-only로 즉시 받아옵니다!
hyperbuild build
```

### 3단계: Xcode(`⌘B`), VS Code / Cursor, AI 에이전트까지 한 번에 연결하기

프로젝트 파일을 한 줄도 고치지 않고 내 맥북의 모든 편집기와 AI 에이전트에서 똑같은 캐시를 쓰려면 아래 명령어를 실행하세요. (상세 설정은 **[3. Xcode · VS Code · AI 에이전트 연동 가이드](IDE-Editor-And-Agent-Guide.ko.md)** 참고)

```bash
# [Xcode 앱 ⌘B 가속] 프로젝트 수정 0줄로 Dock에서 켠 Xcode 전체에 자동 적용 (IndexStore & Previews 완벽 보존)
hyperbuild xcode setup --mode global

# [SweetPad · xcodebuild.nvim · Fastlane · Tuist 가속] 투명 PATH 심 활성화
hyperbuild shim install
export PATH="$HOME/.hyperbuild/shims:$PATH"

# [Claude Code · Codex · Antigravity 연동] 내장 MCP 서버 + SKILL.md + 자동 변환 훅 설치
hyperbuild agent setup --claude
```

---

## Part 2. CI / 인프라 담당자용: 서버 구축 & 멀티슬롯 운영 레시피

### 1. 사내 중앙 캐시 허브 서버 띄우기

방화벽에서 TCP **`9876`**(캐시 전송용 HTTP/2 gRPC)과 **`9877`**(Singleflight 중복 컴파일 방지 클러스터) 포트 두 개만 열어주면 됩니다. 멀티캐스트(mDNS)를 쓰지 않아서 서브넷이나 VPC가 달라도 깔끔하게 붙습니다.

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

* `--max-size-gb 250`: 1층 NVMe SSD 사용량이 250GB를 넘어가면 가장 오래 안 쓴 파일부터 자동으로 지웁니다. **새벽에 디스크 꽉 차서 CI 멈추는 알람을 받을 일이 없습니다.**
* `--l3-dir`: 1층에서 지워진 캐시도 사내 NAS 2층 창고에 그대로 남아 있어서, 한 달 전 핫픽스 브랜치를 다시 빌드해도 즉시 1층으로 끌어올려 재사용합니다.
* 서버 재부팅 시 자동 실행하려면 저장소의 [`deploy/com.froloth.hyperbuild.hub.plist`](../deploy/com.froloth.hyperbuild.hub.plist)를 `/Library/LaunchDaemons/`에 등록하세요.

### 2. Mac CI 서버 1대에서 동시 빌드 슬롯 3개 돌리기

기존에 `git clone`으로 매번 수십 초씩 걸리던 작업 폴더 준비도 `hyperbuild clone-workspace`를 쓰면 **2.3ms(디스크 추가 점유 0바이트)** 만에 끝납니다.

```bash
SLOT_ID="${RUNNER_SLOT_ID:-1}"

# 1) 이전 슬롯 흔적 정리 후 원본 미러 저장소를 2.3ms 만에 제로카피 복제
rm -rf "/private/tmp/ci-slot-${SLOT_ID}" "/private/tmp/hb-dd/slot-${SLOT_ID}"
hyperbuild clone-workspace /Users/ci/mirrors/app-base "/private/tmp/ci-slot-${SLOT_ID}"

# 2) Write 열쇠로 빌드 실행 (-jobs 개수는 HostResourceGovernor가 남은 RAM을 보고 자동 조절!)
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

### 3. 지금 캐시가 얼마나 잘 맞고 있는지 확인하기

```bash
hyperbuild status
# 또는 원격 허브 상태 조회:
hyperbuild status --hub ci-cache-hub.internal:9876 --token "$HYPERBUILD_READ_TOKEN"
```

캐시 적중률(`hit rate`), 절약된 디스크 용량, 제로카피 횟수, 현재 동시에 돌고 있는 빌드 개수와 남은 메모리·온도까지 한 화면에 깔끔하게 나옵니다.

---

## Part 3. 팀원들이 가장 자주 묻는 질문 (사내 FAQ)

```mermaid
stateDiagram-v2
    [*] --> 질문선택
    질문선택 --> 캐시꼬임걱정: "브랜치 바꿨는데 옛날 코드가 섞이면요?"
    질문선택 --> 캐시오염걱정: "내 로컬 테스트 코드가 서버에 올라가면요?"
    질문선택 --> 용량걱정: "내 맥북 SSD 용량 다 먹는 거 아녜요?"
    질문선택 --> 장애걱정: "사내 캐시 서버가 점검 중이면 빌드 못 하나요?"

    캐시꼬임걱정 --> 안심1: 파일 내용 + 컴파일러 버전 + 옵션 전체를 SHA-256으로 대조해 1바이트만 달라도 새 파일로 인식합니다.
    캐시오염걱정 --> 안심2: 팀원 맥북은 Read-Only 열쇠만 쓰므로 허브 업로드 자체가 차단됩니다.
    용량걱정 --> 안심3: hyperbuild gc --max-size-gb 40 한 줄로 언제든 원하는 용량만 남기고 정리됩니다.
    장애걱정 --> 안심4: 허브 연결이 끊겨도 빌드 실패 없이 자동으로 로컬 캐시/순정 컴파일로 자연스럽게 넘어갑니다.
```

### Q1. 브랜치를 자주 왔다 갔다 하는데, 예전 브랜치 캐시가 잘못 섞여서 이상한 버그가 생기진 않나요?
**전혀 걱정하지 않으셔도 됩니다.** 파일 이름이나 수정 날짜(타임스탬프)만 대충 보고 재사용하는 옛날 방식이 아닙니다. 소스 코드 바이트 내용, import한 하위 모듈, Xcode/Swift 버전, 빌드 옵션 플래그, 심지어 `.xcassets` 안의 이미지 바이트까지 전부 합쳐 **암호화 해시(SHA-256 지문)** 를 만듭니다. 스페이스바 한 칸만 달라져도 지문이 완전히 바뀌기 때문에 잘못된 캐시가 섞일 확률은 수학적으로 0에 가깝습니다.

### Q2. 제가 로컬에서 `print("테스트")` 막 넣어둔 더러운 코드가 사내 캐시 허브에 올라가서 다른 팀원 빌드에 섞이면 어쩌죠?
**절대 올라가지 않습니다.** 팀원들에게 배포하는 `--read-token`은 읽기 전용 열쇠입니다. 누군가 실수로 `--mode read-write` 옵션을 주더라도 중앙 허브가 네트워크 입구에서 쓰기 요청을 즉시 거절(`gRPC Permission Denied`)합니다. 오직 깨끗한 Git 커밋만 빌드하는 CI 서버(`--write-token`)만 허브에 캐시를 등록할 수 있습니다.

### Q3. 쓰다 보면 내 맥북 SSD 용량이 점점 불어나지 않나요?
기본 데몬 쿼터(`30GB`)가 자동 적용되어 있으며, 용량이 신경 쓰일 때 터미널에서 언제든 아래 한 줄을 치면 오래 안 쓴 L2 캐시나 L1 툴체인 캐시를 깔끔하게 비워줍니다.
```bash
hyperbuild gc --max-size-gb 30
# Xcode 메이저 업데이트 후 L1 툴체인 CAS까지 초기화하려면:
hyperbuild gc --max-size-gb 30 --reset-l1
```
또한 `v0.5.2`부터 로컬 단독(`local-only`) 모드에서는 컴파일러 산출물을 L2 데몬에 중복 적재하지 않으며(리소스 심 `~34MB`만 저장), 파일을 꺼내올 때도 APFS `clonefile(2)` 제로카피를 써서 디스크 중복 낭비가 없습니다.

### Q4. 사내 캐시 허브 서버가 재부팅 중이거나 카페 와이파이가 끊기면 내 빌드도 에러 나고 멈추나요?
**아니요, 빌드는 절대 깨지지 않습니다.** 원격 허브가 응답하지 않으면 자동으로 내 맥북의 로컬 금고(`~/.hyperbuild`)만 보고 달리고, 에셋 심(`hyperbuild-actool`, `hyperbuild-ibtool`) 역시 아주 예외적인 상황을 만나면 즉시 순정 Apple `actool`/`ibtool`로 조용히 전환(Graceful Fallback)하도록 설계되어 있습니다. **"최악의 경우에도 순정 Xcode만큼은 무조건 성공한다"** 가 기본 원칙입니다.

### Q5. `xcodebuild -exportArchive`나 `-showBuildSettings` 같은 가벼운 명령어에도 붙여도 되나요?
네! 컴파일이 필요 없는 단순 조회·내보내기 명령어가 감지되면 데몬이나 슬롯 대여 과정을 거치지 않고 0초 만에 순정 `xcodebuild`로 바로 통과시킵니다. 기존 CI 스크립트의 `xcodebuild` 자리에 일괄 적용해도 안전합니다.

### Q6. Xcode `⌘B`나 VS Code에서 캐시를 켜면 자동완성(`⌘+클릭` 점프), LLDB 변수 디버깅, SwiftUI Previews가 깨지지 않나요?
**깨지지 않습니다.** 호출 주체를 자동 감지하는 **프로파일(`ci` / `fast` / `ide` / `preview` / `agent`)** 이 적용되어 있습니다. 헤드리스 CI 빌드(`ci`/`fast`)에서만 색인(`Index Store`)을 끄고 전체 모듈(`wholemodule`)을 강제하며, Xcode나 VS Code·Neovim에서 빌드할 때(`ide` / `preview`)는 코드 점프 색인과 단일 파일 증분 디버깅·SwiftUI Previews를 그대로 살려둔 채 외부 금고 캐시만 받아옵니다.

### Q7. Claude Code나 Cursor, Antigravity 같은 AI 코딩 에이전트가 빌드할 때도 효과가 있나요?
오히려 **AI 에이전트 환경에서 체감 효과가 가장 큽니다.** `hyperbuild agent setup --claude`를 실행해 두면 에이전트가 내장 `hyperbuild mcp`(7종 도구)를 쓰거나 `--format agent` 모드로 빌드하게 됩니다. 5만 줄짜리 `xcodebuild` 원시 로그를 **25줄 이내의 핵심 에러 + 코드 위치 + Fix-it 제안으로 압축해 토큰 소모를 99% 줄여주며**, 서브에이전트 3~4개가 동시에 `clone-workspace` 샌드박스에서 빌드해도 `HostResourceGovernor`가 메모리를 조율해 맥북이 절대 멈추지 않습니다.

### Q8. 아무도 빌드한 적 없는 완전 신규 프로젝트나 캐시 0% 최초 빌드도 빨라지나요?
네! `v0.5.2`부터 로컬 중복 업로드를 없애 **캐시 0% 최초 빌드 총 CPU 연산량을 51.0% 절감**했으며, 원격 Hub 모드에서는 **L0 RAM Write-Behind 스토어 버퍼**(디스크 대기 `0ms`)가 작동합니다. 여기에 `hyperbuild warmup`으로 Apple SDK 모듈을 미리 예열하고 `--fast-cold`(`--profile fast`) 옵션을 켜면 불필요한 `dsymutil`·AppIntents 스캔·링커 중복 제거를 건너뛰어 **신규 프로젝트 첫 빌드를 54.5%(2.20배) 앞당깁니다**. 사내에 여러 대의 Mac 빌드 서버가 있다면 `--rbe-worker` + `--distributed-compile`로 코어를 합쳐 분산 컴파일할 수도 있습니다.
