<div align="center">

<img src="docs/assets/logo.svg" width="108" height="108" alt="HyperSwiftBuild 로고">

# HyperSwiftBuild

### 프로젝트 파일 수정 0줄. 334개 타겟 클린 빌드를 14분 56초 → 2분 41초(-82.0%, 5.56배), Release 아카이브를 15분 05초 → 3분 54초(-74.1%)로 줄이고, 증분 빌드까지 순정보다 34.1% 앞당기세요.

평소 쓰던 `xcodebuild` 명령어 앞에 `hyperbuild build --` 만 붙이면 됩니다.<br>
`DerivedData`를 지워도 살아남는 외부 금고, 8분짜리 외길 탐색 정체를 없애는 병렬 그래프, 이미지·스토리보드 통합 캐싱, 그리고 팀원 간 100% 캐시 공유를 하나로 묶었습니다.

[English](README.md) · **한국어**

[![Latest release](https://img.shields.io/github/v/release/Froloth/HyperSwiftBuild?style=flat-square&label=release&color=FF5A26)](https://github.com/Froloth/HyperSwiftBuild/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-1A1D24?style=flat-square&logo=apple)](#설치-방법)
[![Xcode 26+](https://img.shields.io/badge/Xcode-26%2B%20%7C%2027-1A1D24?style=flat-square&logo=xcode)](#어떻게-15분짜리-클린-빌드가-3분-54초가-되나요)
[![Swift 6](https://img.shields.io/badge/Swift-6.1%2B-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-D9381E?style=flat-square)](LICENSE)

**[공식 웹사이트](https://froloth.github.io/HyperSwiftBuild/)** · **[그림으로 보는 작동 원리](#어떻게-15분짜리-클린-빌드가-3분-54초가-되나요)** · **[사내 위키 핸드북](wiki/Home.ko.md)** · **[인터랙티브 구조도](https://froloth.github.io/HyperSwiftBuild/interactive-architecture.html)** · **[실측 벤치마크](#검증된-클린-빌드-실측-벤치마크)** · **[설치 방법](#설치-방법)**

<br>

<img src="docs/assets/benchmark-hero.svg" width="920" alt="HyperSwiftBuild 클린 아카이브 실측 차트: 334개 타겟 대규모 iOS Release Archive 순정 904.83초(15분 05초) 대비 234.47초(3분 54초, -74.1%, 3.86배 가속)">

</div>

<br>

## 왜 만들었나요?

큰 iOS/macOS 앱을 만드는 팀이라면 늘 비슷한 고민에 부딪힙니다. 브랜치를 바꾸거나 CI가 깨끗한 빌드를 돌릴 때마다 `DerivedData`를 날리고 10~15분씩 팬 돌아가는 소리만 듣거나, 아니면 몇 달씩 걸려 멀쩡한 `.xcodeproj`, Tuist, CocoaPods, 에셋 파이프라인을 통째로 Bazel로 뜯어고쳐야 했죠.

**그 중간에 바로 쓸 수 있는 현실적인 길이 필요했습니다.**
최신 Xcode 안에는 사실 컴파일 조각을 주고받을 수 있는 표준 통로(`libToolchainCASPlugin.dylib`)와 리소스 컴파일 후킹 지점(`ASSETCATALOG_EXEC`, `IBC_EXEC`)이 이미 들어 있습니다. 문제는 이 기능만 덩그러니 켜서는 기대만큼 빨라지지 않는다는 점이었습니다.

HyperSwiftBuild는 **Xcode 프로젝트 설정은 한 줄도 건드리지 않고**, 바깥에서 숨은 병목 6가지를 한꺼번에 정리해 줍니다.

| 비교 항목 | 순정 `xcodebuild` | 기존 `DerivedData` / `ccache` | Bazel 전면 전환 | **HyperSwiftBuild** |
| --- | :---: | :---: | :---: | :---: |
| 기존 `.xcodeproj` / Tuist / SwiftPM 그대로 사용 | **✓** | **✓** | - (수개월 재작성) | **✓** (수정 0줄) |
| Swift + Clang 서브파일 캐시 공유 (로컬 + 원격 허브) | 로컬만 | Clang 위주 | ✓ | **✓** |
| 컴퓨터·폴더 경로가 달라도 100% 적중 (`/tmp` 심볼릭 링크 & Swift Macro 해결) | 수동 설정 | 자주 깨짐 | ✓ | **✓** (이중 `realpath` + 매크로 경로 고정) |
| 아이콘·이미지(`Assets.car`) & 스토리보드/XIB 캐싱 | - | - | 별도 규칙 작성 | **✓** (`82.5초 → 1.1초`) |
| 파일 복사 없는 APFS 0바이트 포인터 복원 (`clonefile`) | - | - | - | **✓** (`2.33 ms`) |
| 여러 CI 서버의 동시 중복 컴파일 방지 (Singleflight) | - | - | RBE 스케줄러 | **✓** (`ActionCoordinator`) |
| 함수 안쪽만 고쳤을 때 재빌드 도미노 차단 판별기 | - | - | - | **✓** (`7 ms` 스캔) |
| Mac 1대 다중 빌드 시 메모리 스왑 방지 (`-jobs` 자동 배분) | - (스왑 폭발) | - | 수동 플래그 | **✓** (`4.86배` 처리량) |
| SSD 용량 자동 청소(LRU GC) + NAS 영구 보관 + 읽기/쓰기 키 분리 | - | - | 별도 서버 구축 | **✓** |
| **캐시 0% 최초 빌드 가속 엔진** (L0 Write-Behind + 병렬 WMO + `warmup` + `--fast-cold`) | - | 첫 빌드 시 더 느려짐 | 수동 구성 | **✓** (CPU `-51.0%` / 고속 **`-54.5%`**) |
| **멀티 맥 분산 컴파일 (RBE)** (사내 다중 Mac 코어 실시간 합산) | - | `distcc` (C 전용) | 클라우드 RBE | **✓** (`--rbe-worker` + `--distributed-compile`) |
| 프로젝트 무수정 Xcode(`⌘B`) · `sourcekit-lsp` BSP · AI 에이전트 MCP | 기본 IDE만 | 색인/프리뷰 충돌 | 별도 BSP/래퍼 | **✓** (`global` / `bsp` / `mcp` 7종 도구) |

---

## 어떻게 15분짜리 클린 빌드가 3분 54초가 되나요?

처음에는 저희도 *"그냥 Xcode 컴파일 캐시 옵션만 켜면 끝나는 거 아닐까?"* 하고 실험해 봤습니다.
334개 타겟짜리 앱에서 돌려보니 **15분 05초가 11분 31초로 줄어드는 데 그쳤습니다.** 생각보다 별로 안 빨라진 거죠.

이유는 간단했습니다. **Xcode 빌드 시간은 양파 껍질처럼 여러 겹의 병목이 겹쳐 있어서**, 코드 컴파일을 98% 줄이는 순간 뒤에 숨어 있던 외길 작업들이 새로운 시간 도둑으로 떠오르기 때문입니다.

<p align="center">
  <img src="docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="좁은 외길에서 막혀 과열되던 빌드 작업들이 중앙 금고를 거쳐 다차선으로 매끄럽게 조립되는 개념 일러스트">
</p>

<p align="center">
  <img src="docs/assets/diagrams/01-onion-bottlenecks-ko.svg" width="940" alt="순정 15분 05초 vs 단순 캐시 11분 31초 vs HyperSwiftBuild 3분 54초 비교 도식">
</p>

`hyperbuild build --`를 실행하는 순간 아래 6가지 일이 차례대로 일어납니다.

```mermaid
flowchart LR
    A["빌드 시작<br/>hyperbuild build --"] --> B["1. 경로 세탁기<br/>제각각인 폴더 경로를 /^ws 로 통일"]
    B --> C["2. 메모리 신호등<br/>남은 RAM 보고 스왑 안 나게 -jobs 배분"]
    C --> D["3. WMO 다차선 고속도로<br/>481초 걸리던 1코어 줄 세우기 → 0초"]
    D --> E{"4. 외부 금고 조회<br/>코드 + Assets.car + XIB"}
    E -->|"이미 구워둔 게 있음"| F["5. 0바이트 포인터 연결<br/>복사 없이 2.33ms 만에 복원"]
    E -->|"새로 구워야 함"| G["5-B. Singleflight 조율<br/>여러 서버 중 1대만 대표로 컴파일"]
    F --> H["6. 최종 링킹 & 패키징<br/>3분 54초 만에 완주!"]
    G --> H
```

---

### 1. 방을 치워도 금고는 버리지 않습니다 — 외부 금고(`~/.hyperbuild`)와 0바이트 포인터 복제

기본 Xcode는 컴파일 캐시와 iOS SDK 모듈을 전부 `DerivedData` 폴더 안에 넣어둡니다. 그래서 트러블슈팅하느라(혹은 CI가 클린 빌드를 하느라) `rm -rf DerivedData`를 치는 순간 애써 구워둔 캐시까지 쓰레기통에 함께 날아갑니다. 게다가 캐시에서 파일을 꺼내올 때도 수 기가바이트를 바이트 단위로 새로 복사하느라 SSD가 버벅입니다.

<p align="center">
  <img src="docs/assets/illustrations/vault-zerocopy.jpg" width="880" alt="빗자루로 작업 폴더를 쓸어내도 별도의 외부 금고에서 포인터 광선만으로 산출물을 즉시 연결하는 일러스트">
</p>

<p align="center">
  <img src="docs/assets/diagrams/02-vault-and-zerocopy-ko.svg" width="940" alt="외부 금고 ~/.hyperbuild 와 APFS clonefile 제로카피 복원 원리 도식">
</p>

HyperSwiftBuild는 금고를 아예 집 바깥(`~/.hyperbuild`)으로 빼둡니다. 이제 `DerivedData`를 하루에 열 번 날려도 캐시는 멀쩡합니다. 파일을 꺼내올 때도 실제 데이터를 복사하지 않고 macOS APFS의 `clonefile(2)`과 `mmap`으로 **"저 금고 칸에 있는 데이터랑 똑같음"** 이라는 이름표(포인터)만 톡 붙여줍니다. 수 기가바이트짜리 워크스페이스를 통째로 복제하는 데 **`2.33ms`(0.002초), 추가 디스크 용량 `0바이트`** 면 충분합니다.

---

### 2 & 3. 8분짜리 '1차선 톨게이트'를 허물고, 잊혀진 이미지(`Assets.car`)까지 캐싱합니다

단순히 컴파일 캐시만 켰을 때 빌드가 11분 31초에 멈춰 서 있던 결정적인 원인 두 가지입니다.

<p align="center">
  <img src="docs/assets/diagrams/03-wmo-highway-and-assets-ko.svg" width="940" alt="481초 단일 코어 작업 탐색을 없애는 WMO 다차선 고속도로와 Assets.car 에셋 캐싱 도식">
</p>

* **481초 외길 정체 → 0초**: 약 2만 개 파일을 낱개로 빌드하면, Xcode 내부(`SwiftDriverJobDiscovery`)에서 스레드 **단 1개**가 작업 순서를 줄 세우느라 **8분(`481.1초`)** 동안 나머지 17개 코어를 놀립니다. HyperSwiftBuild는 프로젝트 수정 없이 병렬 모듈 그래프(`wholemodule` + `Parallel WMO`)와 공유 스캐너를 자동 적용해, 2만 개의 좁은 골목길을 큼직한 다차선 고속도로로 바꿉니다.
* **아이콘·스토리보드 82.5초 → 1.1초**: 코드 컴파일이 순식간에 끝나면 평소엔 묻혀 있던 에셋 압축(`actool`, 82.5초)과 스토리보드 변환(`ibtool`, 24.1초)이 가장 큰 병목이 됩니다. `hyperbuild-actool`과 `hyperbuild-ibtool`이 이미지 바이트의 지문(SHA-256)을 찍어, 바뀐 그림이 없으면 무거운 재압축을 건너뛰고 금고에서 완성된 `Assets.car`를 바로 꺼내 놓습니다 (**73.6배 가속**).

---

### 4. 내 맥북과 CI 서버의 폴더 이름이 달라도 100% 맞는 '경로 세탁기'

컴파일러는 은근히 고집이 세서, 민수 님 맥북(`/Users/minsu/MyApp`)과 CI 서버(`/tmp/ci-slot-2/MyApp`)의 앞쪽 폴더 이름만 달라도 **"어? 처음 보는 파일이네!"** 하고 캐시를 버립니다. 특히 macOS에서는 `/tmp`가 사실 `/private/tmp`를 가리키는 심볼릭 링크라서 경로가 어긋나기 쉽습니다.

<p align="center">
  <img src="docs/assets/illustrations/path-washer-stamp.jpg" width="880" alt="세 대의 서로 다른 컴퓨터에서 나온 제각각의 경로 종이띠가 중앙 프레스 기계를 거쳐 똑같은 규격 타일로 찍혀 나오는 일러스트">
</p>

<p align="center">
  <img src="docs/assets/diagrams/04-path-washer-ko.svg" width="940" alt="심볼릭 링크 추적과 /^ws, /^dd 표준 별명으로 머신 간 100% 캐시 적중을 만드는 경로 세탁기 도식">
</p>

HyperSwiftBuild(`v0.5.2`)는 빌드 시작 직전에 POSIX `realpath(3)` 물리 경로(`/private/tmp/...`)와 심볼릭 경로(`/tmp/...`) 양쪽을 동시에 매핑하고, `-derivedDataPath`를 생략했을 때도 Xcode 고유 28자 MD5 Base-26 해시 경로를 사전 계산해 `/^dd`로 고정하며, 호스트 Swift Macro 실행 파일(`BUILD_DIR[sdk=macosx*]`)까지 정규화합니다. 덕분에 **서로 전혀 다른 `DerivedData` 경로(`/tmp/dd1` → `/tmp/dd2`)나 다른 맥북에서도 `3,713 / 3,713 (100.0%, 0 miss)` 단 한 건도 빗나가지 않고 전수 적중합니다.**

---

### 5. 같은 모듈을 서버 3대가 중복으로 굽지 않게 막고, 재빌드 도미노를 끊습니다

<p align="center">
  <img src="docs/assets/diagrams/05-singleflight-and-cutoff-ko.svg" width="940" alt="Singleflight 분산 액터 중복 컴파일 차단 및 7ms API 껍데기 스캐너 도식">
</p>

* **Singleflight 교통정리 (`ActionCoordinator`)**: PR을 올리면 유닛 테스트·UI 테스트·아카이브 서버 3대가 동시에 출발합니다. 3대가 똑같은 모듈을 각자 땀 흘리며 3번 컴파일하지 않도록, 1등으로 도착한 서버만 컴파일하고 나머지 2대는 CPU를 0%만 쓰며 잠깐 기다렸다가 완성본을 즉시 나눠 받습니다.
* **7ms API 껍데기 판별기 (`SignatureCutoffScanner`)**: 공통 모듈 함수 안쪽의 `print()` 로그나 주석만 바꿨을 때 상위 화면 100개가 도미노처럼 다시 빌드되는 걸 막기 위해, 0.007초 만에 `{ ... }` 속살을 발라내고 외부 공개 인터페이스(API 시그니처)가 바뀌었는지 즉시 판별합니다.

---

### 6. Mac 1대에서 빌드 3개를 스왑 없이 돌리는 두뇌와 오염 걱정 없는 팀 캐시 허브

<p align="center">
  <img src="docs/assets/illustrations/fleet-mesh-governor.jpg" width="880" alt="세 대의 Mac 서버가 균형 잡힌 게이지로 단일 파이프를 통해 중앙 허브에 캐시를 모으고, 팀원 노트북들은 방패 밸브를 거쳐 안전하게 받아가는 일러스트">
</p>

<p align="center">
  <img src="docs/assets/diagrams/06-governor-and-team-hub-ko.svg" width="940" alt="HostResourceGovernor 슬롯별 스레드 배분 및 사내 허브 Read/Write 열쇠 분리 도식">
</p>

* **메모리 신호등 (`HostResourceGovernor`)**: Mac 1대에서 순정 `xcodebuild` 3개를 동시에 띄우면 컴파일러 프로세스 수십 개가 한꺼번에 메모리를 삼켜 SSD 스왑 지옥에 빠집니다. 거버너는 실시간 P/E 코어 수, 남은 메모리, 발열을 재서 `-jobs 14 / 9 / 6`처럼 스레드 개수를 똑똑하게 나눠줍니다. 덕분에 **스왑 0바이트**로 3건을 동시에 돌려 **처리량을 4.86배**로 끌어올립니다.
* **읽기/쓰기 열쇠 분리 & 2단 자동 창고**: 깨끗한 CI 서버에만 쓰기 열쇠(`--write-token`)를 주고 개발자 노트북엔 읽기 전용 열쇠(`--read-token`)만 배포해 로컬 실험 코드가 사내 캐시를 오염시키는 사고를 막습니다. 빠른 1층 SSD(`--max-size-gb`)가 차면 오래된 순으로 자동 청소하고, 2층 사내 NAS(`--l3-dir`)에는 옛날 브랜치 캐시까지 영구 보관합니다.

> **사내 Confluence / Notion / GitHub Wiki에 바로 붙여 쓸 팀 온보딩 문서가 필요하신가요?**
> * **[그림으로 보는 빌드 시간 74% 단축 원리 (사내 위키 상세판)](wiki/How-It-Cuts-Build-Time.ko.md)**
> * **[신규 입사자 3분 세팅 & CI 서버 운영 가이드 · 단골 FAQ](wiki/Team-Onboarding-And-FAQ.ko.md)**
> * **[Xcode · VS Code / Cursor · Neovim · AI 에이전트 연동 완전 가이드](wiki/IDE-Editor-And-Agent-Guide.ko.md)**
> * **[브라우저에서 클릭하며 소스 코드까지 추적하는 인터랙티브 구조도](https://froloth.github.io/HyperSwiftBuild/interactive-architecture.html)**

---

## 검증된 클린 빌드 실측 벤치마크

아래 모든 숫자는 증분 빌드가 아니라 매 측정 직전 `rm -rf DerivedData`로 모든 중간 산출물과 로컬 컴파일 캐시를 **100% 완전히 비운 클린 빌드** 실측치입니다 (18코어 Apple Silicon Mac, Xcode 27.3 / Swift 6.4.4).

### 1. 대규모 실제 서비스 iOS 슈퍼앱 Debug 클린 빌드 & 증분 빌드 (334개 타겟, Swift Macro + Clang 2,271건, `v0.5.2`)

메인 앱 + App Extension 7종 + 커스텀 `swift-syntax` 매크로 플러그인을 포함한 334개 타겟 워크스페이스에서 **옵션 플래그 없는 순수 기본 명령(`hyperbuild build -- ...`)** 으로 측정한 전 구간 실측치입니다:

| 측정 시나리오 (334개 타겟, Xcode 27.3 arm64) | 실제 걸린 시간 (`real`) | 총 CPU 연산 (`user + sys`) | 순정 대비 성능 | 실측 캐시 적중률 및 스토리지 텔레메트리 |
| --- | --- | --- | --- | --- |
| **1. 순정 `xcodebuild` 클린 빌드 기준선** | **896.34초** (`14분 56초`) | `6,699.67초` | `100.0%` (기준) | `SwiftCompile` `9,918.6초`(3,562건), `CompileC` `1,057.7초`, `actool` `163.2초`, `ibtool` `81.3초` |
| **2. HyperSwiftBuild `v0.5.2` 교차 `DerivedData` 클린 빌드 (`/tmp/dd1` → `/tmp/dd2`, 옵션 없음)** | **161.17초** (`2분 41초`) | **975.89초** (`-85.4%` CPU 절감, `6.87배` 효율) | **18.0% (-82.0%, 5.56배 가속)** | **3,713 / 3,713 (100.0%, `0` miss)** [컴파일러 `3,647/3,647` + 리소스 `66/66`] · `SwiftCompile` `9,918.6초 → 34.6초` (**286배**), `CompileC` `1,057.7초 → 22.0초` (**48배**), `actool` `163.2초 → 3.2초` (**51배**) |
| **3. 순정 `xcodebuild` 무변경 증분 빌드** | **80.37초** | `166.65초` | `100.0%` (증분 기준) | 140개 Run Script + `ProcessInfoPlistFile` 1건 |
| **4. HyperSwiftBuild `v0.5.2` 무변경 반복 증분 빌드** | **52.97초** | `179.41초` | **65.9% (-34.1%, 1.52배 가속)** | Warm `build.db` 감지 시 `cache-build-session` 환경변수 오염 및 `-jobs` 스크립트 경합 자동 우회 (`ProcessInfoPlistFile` 1건 유지) |
| **5. HyperSwiftBuild `v0.5.2` 캐시 0% 최초 Cold Build** | **801.81초** | **3,285.37초** (`-51.0%` CPU 절감) | **벽시계 -10.5% / CPU -51.0%** | `local-only` 모드 컴파일러 L2 중복 업로드 **0 B** (L2 리소스 저장소 **`33.83 MB`** vs 구버전 `5.5 GB`, **`-99.4%`**) |

### 2. 대규모 실제 서비스 iOS 앱 Release `archive` (334개 타겟, 71개 서브프로젝트, `-O` 최적화 + `771 MB` dSYM)

매 실행 직전 `rm -rf DerivedData` 및 `.xcarchive` 삭제 후 메인 앱 + App Extension 6종 + WatchKit App + dSYM 17종(`1.4 GB` `.xcarchive`) 전체 패키징 완주 기록입니다:

| 클린 아카이브 측정 조건 (`rm -rf DerivedData`) | 실제 걸린 시간 | 총 CPU 연산 시간 (`user + sys`) | 순정 대비 단축률 | 캐시 적중률 및 사라진 병목 |
| --- | --- | --- | --- | --- |
| **1. 순정 `xcodebuild archive` 클린 기준선** | **904.83초** (`15분 05초`) | `9,260.26초` | `100.0%` (기준) | 334개 타겟 전체 Release `-O` 컴파일, 에셋/스토리보드, `dsymutil` 전체 실행 |
| **2. HyperSwiftBuild v0.3.0 클린 `archive`** | **234.47초** (`3분 54초`) | **1,228.55초** (`-86.7%` CPU 절감, `7.54배` 효율) | **25.9% (-74.1%, 3.86배 가속)** | 컴파일러 **3,649 / 3,649 (100.0%)** + 리소스 **85 / 85 (100.0%)** 적중 · `481초` 단일 스레드 탐색 병목 & `11 GB` 재복사 제거 |

### 3. 별도 네트워크 원격 허브 및 단일 Mac 3중 동시 빌드 (71개 서브프로젝트 워크스페이스, Debug 스킴)

| 클린 빌드 시나리오 (매 실행 전 `DerivedData` 완전 삭제) | 실제 걸린 시간 | 순정 대비 단축률 | 측정 메모 |
| --- | --- | --- | --- |
| **1. 순정 `xcodebuild` 클린 빌드** | **143.16초** | `100.0%` (기준) | 전체 Swift/Obj-C 모듈 및 에셋 카탈로그 풀 컴파일 |
| **2. 별도 네트워크 맥북 (로컬 캐시 `0 B`, 원격 허브에서 다운로드)** | **56.82초** | **39.7% (-60.3%, 2.52배 가속)** | **5,148 / 5,148 (100.0%)** 적중, 멀티플렉싱 HTTP/2로 `1.40 GB`(9,537개 조각) 수신 |
| **3. 로컬 개발자 클린 빌드 (로컬 L1 금고 제로카피)** | **49.58초** | **34.6% (-65.4%, 2.89배 가속)** | **5,148 / 5,148 (100.0%)** 적중, APFS `clonefile(2)` 포인터 즉시 복원 |
| **4. Mac 1대에서 클린 빌드 3개 동시 실행 (멀티슬롯 CI)** | **3건 합산 88.38초** (1건당 **29.46초**) | 순정 3회 순차(`429.48초`) 대비 **20.6% (4.86배 처리량)** | 거버너가 `-jobs 14 / 9 / 6` 자동 배분, 총 `6.66 GB` 서빙, **스왑 0바이트** |

#### 어느 단계에서 시간이 줄었을까? (`xcodebuild -showBuildTimingSummary` 누적 CPU 시간)

| 빌드 단계 | 작업 수 | 순정 클린 빌드 | **HyperSwiftBuild** | 줄어든 CPU 시간 |
| --- | ---: | ---: | ---: | ---: |
| `SwiftCompile` (Swift 소스 컴파일) | 864 | 582.29초 | **11.45초** | **-98.0% (50.8배)** |
| `CompileC` (Obj-C / C / C++) | 1,099 | 424.16초 | **5.24초** | **-98.8% (80.9배)** |
| `CompileAssetCatalogVariant` (`actool`) | 2 | 82.49초 | **1.12초** | **-98.6% (73.6배)** |
| `SwiftEmitModule` (모듈 인터페이스) | 70 | 55.03초 | **0.81초** | **-98.5% (67.9배)** |
| `CompileStoryboard` (`ibtool`) | 11 | 24.11초 | **3.58초** | **-85.2% (6.7배)** |

### 4. 캐시 0% 최초 빌드 가속(`v0.5.2`) 및 서로 다른 프로젝트 형태 교차 검증

프로젝트를 **생전 처음 빌드하는 캐시 0% 상태**에서도 **L0 RAM Write-Behind 스토어 버퍼**(캐시 적재 디스크 대기 `0ms`), **병렬 WMO + Explicit Module 파이프라이닝**, **Long-Pole 유휴 코어 몰아주기(`--adaptive-threads`)**, **Apple SDK 사전 예열(`hyperbuild warmup`)**, **고속 검증 프로파일(`--fast-cold` / `--profile fast`)**, **Run Script 해시 메모이제이션(`hyperbuild script-cache`)**, 그리고 **멀티 맥 분산 컴파일(`--rbe-worker` + `--distributed-compile`)** 로 최초 빌드 시간 자체를 대폭 단축합니다.

* **10-Target 계층형 프레임워크 DAG (`Release -O` + `dSYM`, 80개 Swift 파일)**: 순정 최초 빌드 `13.92초` → `v0.5.0` 완전 0% 엄격 Cold **`11.49초 (-17.4%, 적재 오버헤드 0ms)`** → `warmup` + `--fast-cold` 신규 프로젝트 첫 빌드(앱 캐시 0%) **`6.34초 (-54.5%, 2.20배 가속)`** → 클린 CAS 히트 **`4.52초 (-67.5%, 3.08배)`**
* **iOS + watchOS 멀티타겟 `.xcodeproj` (폴더 경로 A에서 굽고 → 전혀 다른 경로 B에서 클린 빌드)**: 순정 `12.84초` → 캐시 없는 첫 빌드 `8.98초 (-30.1%)` → 경로 B 클린 빌드 **`3.48초 (-72.9%, 310/310 = 100.0% 적중)`**, APFS 워크스페이스 복제 **`2.33 ms`**
* **macOS 멀티패키지 `.xcworkspace` (로컬 SwiftPM 패키지 4개, 스킴 15개, Obj-C 브리지)**: 순정 `14.69초` → 클린 빌드 **`7.76초 (-47.2%, 342/342 = 100.0% 적중)`**

---

## 설치 방법

외부 런타임 프레임워크 설치 없이 macOS 기본 시스템 라이브러리만 쓰는 **가벼운 실행 파일 4개(`hyperbuild`, `hyperbuild-actool`, `hyperbuild-ibtool`, `hyperbuild-swb-service`)** 로 설치됩니다.

### Homebrew 설치 (가장 간편)

```bash
brew tap froloth/tap
brew install froloth/tap/hyperbuild
```

### 한 줄 cURL 설치

```bash
curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash
```

### 소스에서 직접 빌드 (Swift 6.1+ / Xcode 26+)

```bash
git clone https://github.com/Froloth/HyperSwiftBuild.git
cd HyperSwiftBuild
./scripts/package-release.sh 0.5.2
sudo tar -xzf dist/hyperbuild-0.5.2-macos-arm64.tar.gz -C /usr/local --strip-components=0
```

---

## 바로 써보기 (Quick Start)

### 1. 내 맥북에서 혼자 바로 쓰기 (설정 0개, 오프라인 동작)

기존 `xcodebuild` 명령 앞에 `hyperbuild build --`만 붙이세요. 백그라운드 데몬이 안 떠 있으면 0.1초 안에 `~/.hyperbuild/cas.sock`에 알아서 켜집니다.

```bash
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build
```

### 2. 사내 중앙 캐시 허브 + CI 서버 + 팀원 맥북 연결하기

```bash
# [1. 사내 중앙 허브 서버] TCP 9876(캐시 gRPC) & 9877(Singleflight 클러스터), L1 120GB 자동 청소, L3 NAS 보관, 읽기/쓰기 키 분리
hyperbuild daemon \
  --storage /var/lib/hyperbuild/cas-store \
  --l3-dir /mnt/shared-nas/hyperbuild-l3 \
  --max-size-gb 120 \
  --read-token "$HYPERBUILD_READ_TOKEN" \
  --write-token "$HYPERBUILD_WRITE_TOKEN" \
  --tcp-bind 0.0.0.0:9876 \
  --cluster-bind 0.0.0.0:9877

# [2. 사내 CI 빌드 서버] Write 토큰으로 기존 캐시 재사용 + 새로 구운 결과물 업로드
rm -rf /private/tmp/hb-dd/MyApp
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-write --token "$HYPERBUILD_WRITE_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp -derivedDataPath /private/tmp/hb-dd/MyApp build

# [3. 개발팀 개인 맥북] Read-Only 토큰으로 오염 위험 없이 빠르게 받아만 쓰기
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-only --token "$HYPERBUILD_READ_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp build
```

### 3. Xcode IDE(`⌘B`), VS Code / Cursor, Neovim / Zed(`sourcekit-lsp`), AI 에이전트 연동

```bash
# [1. 워크스페이스 초기화] .hyperbuild.toml, sourcekit-lsp용 .bsp/hyperbuild.json, VS Code/Zed 태스크 및 MCP 설정 일괄 생성
hyperbuild init --all

# [2. Xcode GUI 앱 (⌘B / Archive) 연동]
# - 옵션 A: launchd 상주 데몬 + IDE 전용 ~/.hyperbuild/xcode/HyperBuild.ide.xcconfig 생성 (IndexStore 및 증분 디버깅 보존)
hyperbuild xcode setup --mode xcconfig
# - 옵션 B: 프로젝트 파일 수정 0줄로 Dock에서 실행한 Xcode 전체에 글로벌 적용 (OverridingXCConfigPath)
hyperbuild xcode setup --mode global
# - 옵션 C: SWBBuildService 프록시 번들 활성화 상태로 Xcode 실행 (백그라운드 에이전트와 HostResourceGovernor 슬롯 조율)
hyperbuild xcode open MyApp.xcworkspace

# [3. SweetPad, xcodebuild.nvim, Fastlane, Tuist 무수정 가속] 투명 xcodebuild PATH 심 설치
hyperbuild shim install
export PATH="$HOME/.hyperbuild/shims:$PATH"

# [4. AI 코딩 에이전트 (Claude Code, Codex, Antigravity, Cursor, Paseo)]
# - 내장 MCP 서버(.mcp.json), 공식 SKILL.md, Claude PreToolUse 명령 자동 변환 훅 설치
hyperbuild agent setup --claude
# - 5만 줄 이상의 원시 xcodebuild 로그를 30줄 이내의 핵심 에러/Fix-it으로 압축하는 에이전트 전용 빌드 & 테스트
hyperbuild build --profile agent --format agent
hyperbuild test --profile agent --format agent --only MyAppTests/CheckoutTests

# [5. GUI 앱용 원격 Hub 토큰 안전 저장 (macOS Keychain)]
hyperbuild auth login --hub cache-hub.example.com:9876 --token "$HYPERBUILD_READ_TOKEN"

# [6. 캐시 0% 최초 빌드 극한 가속: SDK 사전 예열, 고속 콜드 빌드, 스크립트 캐시 & 멀티 맥 분산 컴파일(RBE)]
hyperbuild warmup --platforms macosx,iphonesimulator
hyperbuild build --profile fast --fast-cold --adaptive-threads
hyperbuild script-cache --name SwiftLint --input Sources --input .swiftlint.yml -- swiftlint lint --quiet
# 사내 유휴 Mac 서버(:9877) 여러 대의 코어를 묶어 캐시 0% 최초 빌드를 실시간 분산 컴파일
hyperbuild daemon --rbe-worker 10.0.1.21:9877 --rbe-worker 10.0.1.22:9877
hyperbuild build --distributed-compile --adaptive-threads

# [7. 실시간 상태 조회, L0 스토어 버퍼 플러시, 용량 정리, 7ms API 시그니처 스캔, 2.3ms 제로카피 복제]
hyperbuild status
hyperbuild flush
hyperbuild gc --max-size-gb 40
hyperbuild signature-hash Sources/MyCoreModule
hyperbuild clone-workspace /path/to/base-repo /path/to/runner-slot-2
```

---

## 내부 모듈 구성

| 모듈 경로 | 맡고 있는 역할 |
| --- | --- |
| [`Sources/HyperCASProtocol`](Sources/HyperCASProtocol) | Xcode 내장 `CASDBService` 및 `KeyValueDB` 6개 gRPC 바이너리 프로토콜 코덱 |
| [`Sources/HyperStorageEngine`](Sources/HyperStorageEngine) | L0 RAM Write-Behind 스토어 버퍼(`~0.01ms` 즉시 응답), SHA-256 금고, APFS `clonefile(2)` 제로카피 복원, LRU 자동 청소, L3 NAS 연동 |
| [`Sources/HyperDistributedMesh`](Sources/HyperDistributedMesh) | `swift-distributed-actors` 기반 Singleflight(`ActionCoordinator`) 및 분산 컴파일 워커(`RemoteCompileWorker`) |
| [`Sources/HyperHostGovernor`](Sources/HyperHostGovernor) | P/E 코어·메모리·발열 기반 멀티슬롯 거버너, `AdaptiveCoreBalancer`(Long-Pole 유휴 코어 부스팅), 2.3ms 폴더 복제기, 7ms 시그니처 판별기 |
| [`Sources/HyperCASDaemon`](Sources/HyperCASDaemon) | 로컬 소켓 + 원격 TCP HTTP/2 서버, Read/Write 토큰 RBAC, `RBEWorkerPool` 멀티 맥 로드밸런서 및 샌드박스 컴파일 실행기 |
| [`Sources/HyperActoolShim`](Sources/HyperActoolShim) | `Assets.car` 에셋 카탈로그 컴파일 가로채기 캐시 심 + `llbuild` 의존성(`.d`) 생성 |
| [`Sources/HyperIbtoolShim`](Sources/HyperIbtoolShim) | `.storyboardc` / `.nib` 스토리보드·XIB 컴파일 캐시 심 |
| [`Sources/HyperProjectConfig`](Sources/HyperProjectConfig) | 컨텍스트 프로파일(`ci`/`fast`/`ide`/`agent`/`preview`), `.hyperbuild.toml`(`[cold_build]`) 파서, macOS Keychain 인증, 컨테이너 자동 탐색 |
| [`Sources/HyperDiagnostics`](Sources/HyperDiagnostics) | `HyperBuildOrchestrator`, `HyperToolchainWarmup`, `HyperScriptMemoizer`, `DistributedCompileLauncher`, `agent`/`json`/`ndjson`/`sarif` 포매터 |
| [`Sources/HyperBSPServer`](Sources/HyperBSPServer) | `sourcekit-lsp`용 네이티브 Build Server Protocol v2.1 서버 (`SignatureCutoffScanner` 조기 차단 결합) |
| [`Sources/HyperMCPServer`](Sources/HyperMCPServer) | AI 에이전트용 내장 Model Context Protocol(`stdio`) 서버 (`build`, `test`, `warmup` 등 7대 Tool) |
| [`Sources/HyperSWBProxy`](Sources/HyperSWBProxy) | 프로젝트 무수정 Xcode `SWBBuildService` 프록시 번들 및 거버너 세션 조율기 |
| [`Sources/HyperBuildCLI`](Sources/HyperBuildCLI) | 통합 `hyperbuild` CLI (`build`, `test`, `warmup`, `script-cache`, `compile-launcher`, `flush`, `init`, `xcode`, `bsp`, `mcp`, `shim`, `agent`, `auth`, `daemon`, `status`, `gc`) |

---

## Contributors

<!-- CONTRIBUTORS:START -->
<table>
<tr><td align="center"><a href="https://github.com/bbdyno" title="bbdyno"><img src="https://github.com/bbdyno.png?size=128" width="64" height="64" alt="bbdyno"><br><sub><b>bbdyno</b></sub></a></td></tr>
</table>
<!-- CONTRIBUTORS:END -->

## License & Attribution

[Apache License, Version 2.0](LICENSE) 라이선스 하에 배포됩니다. 라이선스 제4조(c) 및 제4조(d)항에 따라 소스 또는 바이너리를 수정하거나 재배포할 때는 각 파일의 저작권 고지와 [NOTICE](NOTICE) 파일의 원작자(**bbdyno**) 귀속 문구를 반드시 유지해야 합니다.

Apple, Xcode, Swift, macOS는 Apple Inc.의 상표입니다. HyperSwiftBuild는 [Froloth](https://github.com/Froloth)의 독립 오픈소스 엔지니어링 프로젝트이며 Apple Inc.와 제휴되어 있지 않습니다.
