<div align="center">

<img src="docs/assets/logo.svg" width="108" height="108" alt="HyperSwiftBuild 로고">

# HyperSwiftBuild

### 프로젝트 수정 0줄로 15분 05초 걸리던 대규모 Xcode 클린 Archive를 3분 54초(-74.1%)로 단축하고, 단일 Mac당 동시 CI 처리량을 4.86배로 끌어올리세요.

Xcode 내장 **LLVM Content-Addressable Storage (`libToolchainCASPlugin.dylib`)**, **APFS 제로카피 `clonefile(2)`**, 그리고 **`swift-distributed-actors`** Singleflight 분산 액터 오케스트레이션 위에 구축된 순수 Swift 6 차세대 빌드 가속 엔진입니다.

[English](README.md) · **한국어**

[![Latest release](https://img.shields.io/github/v/release/Froloth/HyperSwiftBuild?style=flat-square&label=release&color=FF5A26)](https://github.com/Froloth/HyperSwiftBuild/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-1A1D24?style=flat-square&logo=apple)](#설치-방법)
[![Xcode 26+](https://img.shields.io/badge/Xcode-26%2B%20%7C%2027-1A1D24?style=flat-square&logo=xcode)](#아키텍처)
[![Swift 6](https://img.shields.io/badge/Swift-6.1%2B-F05138?style=flat-square&logo=swift&logoColor=white)](Package.swift)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-D9381E?style=flat-square)](LICENSE)

**[공식 웹사이트](https://froloth.github.io/HyperSwiftBuild/)** · **[실측 벤치마크](#검증된-클린-빌드-실측-벤치마크)** · **[설치 방법](#설치-방법)** · **[원격 Hub 및 CI 연동](#별도-네트워크-원격-ci-runner-및-로컬-개발자-연동)** · **[아키텍처](#아키텍처)** · **[릴리스 다운로드](https://github.com/Froloth/HyperSwiftBuild/releases)**

<br>

<img src="docs/assets/benchmark-hero.svg" width="900" alt="HyperSwiftBuild 클린 아카이브 실측 차트: 334개 타겟 대규모 iOS Release Archive 순정 904.83초(15분 05초) 대비 234.47초(3분 54초, -74.1%, 3.86배 가속)">

</div>

<br>

## 왜 HyperSwiftBuild인가?

대규모 iOS/macOS 프로젝트를 운영하는 팀은 늘 가혹한 양자택일에 놓여 있었습니다. 매번 3-15분씩 걸리는 `xcodebuild` 클린 빌드와 Unified Memory 스와핑으로 신음하는 고비용 Mac CI 팜을 감수하거나, 수개월에서 1년 이상을 투입해 `.xcodeproj`, Tuist, CocoaPods, 에셋 카탈로그 파이프라인을 Bazel로 전면 재작성하는 길이었습니다.

**HyperSwiftBuild는 제3의 해법을 제시합니다.** 최신 Xcode 툴체인 내부의 `swift-driver`, `clang`, 그리고 `libToolchainCASPlugin.dylib`가 사용하는 서브파일 단위의 **LLVM CAS gRPC 프로토콜**을 순수 Swift 6로 구현하고, 머신/경로 독립적 Prefix Mapping 정규화, 단일 스레드 병목인 `actool`(`Assets.car`) 분산 CAS 캐싱(`ASSETCATALOG_EXEC`), `swift-distributed-actors` 기반 동시 중복 컴파일 원천 차단(Singleflight), 그리고 호스트 전역 CPU/메모리/발열 거버너를 하나로 통합했습니다.

**`BUILD` 파일 작성도, `.xcodeproj` 수정도 필요 없습니다. 기존 `xcodebuild` 명령 앞에 `hyperbuild build --` 만 붙이면 즉시 작동합니다.**

---

## 검증된 클린 빌드 실측 벤치마크

아래 모든 수치는 증분 빌드가 아니라 매 측정 직전 `rm -rf DerivedData`로 모든 중간 산출물과 로컬 컴파일 캐시를 **100% 완전 초기화한 클린 빌드** 기준입니다 (18코어 Apple Silicon Mac, Xcode 27.3 / Swift 6.4.4 실측).

### 1. 초대형 프로덕션 iOS 슈퍼앱 Release `archive` (334개 타겟, 71개 서브프로젝트, `-O` 최적화 + `771 MB` dSYM)

매 실행 직전 `rm -rf DerivedData` 및 `.xcarchive` 완전 삭제 후 메인 앱 + App Extension 6종 + WatchKit App + `771 MB` dSYM(`1.4 GB` `.xcarchive`) 전체 패키징을 완주한 실측치입니다:

| 클린 아카이브 측정 시나리오 (`rm -rf DerivedData`) | 벽시계 소요 시간 | 총 CPU 연산 시간 (`user + sys`) | 순정 대비 비율 (단축률) | 실측 캐시 적중률 및 핵심 병목 제거 내역 |
| --- | :---: | :---: | :---: | --- |
| **1. 순정 `xcodebuild archive` 클린 기준선** | **904.83초** (`15분 05초`) | `9,260.26초` | `100.0%` (기준) | 334개 전체 타겟 Release `-O` 컴파일, 에셋/스토리보드, `dsymutil` 전체 실행 |
| **2. HyperSwiftBuild v0.3.0 클린 `archive`** | **234.47초** (`3분 54초`) | **1,228.55초** (`-86.7%` CPU 절감, `7.54배` 연산 효율) | **25.9% (-74.1%, 3.86배 가속)** | 컴파일러 CAS **3,649 / 3,649 (100.0%)** + `actool`/`ibtool` **85 / 85 (100.0%)** 적중 (`DerivedData` 외부 L1 CAS/SDK 모듈 영속화 + 병렬 WMO 그래프로 `481초` 단일 스레드 `SwiftDriverJobDiscovery` 병목 제거) |

### 2. 별도 네트워크 원격 Hub 및 단일 Mac 멀티테넌트 동시 빌드 (71개 서브프로젝트 워크스페이스, Debug 스킴)

| 클린 빌드 측정 시나리오 (매 실행 전 `DerivedData` 완전 삭제) | 벽시계 소요 시간 | 순정 대비 비율 (단축률) | 실측 캐시 적중률 및 텔레메트리 |
| --- | :---: | :---: | --- |
| **1. 순정 `xcodebuild` 클린 빌드 (Baseline)** | **143.16초** | `100.0%` (기준) | 전체 Swift/Obj-C 모듈 및 에셋 카탈로그 풀 컴파일 |
| **2. 별도 네트워크 노드 (`TCP` 원격 Hub `read-only` 풀, 로컬 캐시 `0 B`)** | **56.82초** | **39.7% (-60.3%, 2.52배 가속)** | **5,148 / 5,148 (100.0%)** 적중, 멀티플렉싱 TCP HTTP/2로 `1.40 GB`(9,537 오브젝트) 복원 |
| **3. 로컬 개발자 클린 빌드 (로컬 L1 NVMe 제로카피 CAS)** | **49.58초** | **34.6% (-65.4%, 2.89배 가속)** | **5,148 / 5,148 (100.0%)** 적중, APFS `clonefile(2)` 즉시 스테이징 |
| **4. 단일 Mac 3중 동시 클린 빌드 (멀티테넌트 Runner 밀도)** | **3건 합산 88.38초** (1건당 실효 **29.46초**) | 순정 3회 순차(`429.48초`) 대비 **20.6% (4.86배 처리량)** | `HostResourceGovernor`가 `-jobs 14 / 9 / 6` 동적 배분, 총 `6.66 GB` 서빙, 스왑 0건 |

#### 빌드 단계별 누적 CPU 시간 단축 (`xcodebuild -showBuildTimingSummary` 실측)

| 빌드 단계 (Build Phase) | 태스크 수 | 순정 클린 빌드 | **HyperSwiftBuild 클린 빌드** | 제거된 CPU 연산량 |
| --- | :---: | :---: | :---: | :---: |
| `SwiftCompile` | 864 | 582.29초 | **11.45초** | **-98.0% (50.8배 가속)** |
| `CompileC` (Obj-C / C / C++) | 1,099 | 424.16초 | **5.24초** | **-98.8% (80.9배 가속)** |
| `CompileAssetCatalogVariant` (`actool`) | 2 | 82.49초 | **1.12초** | **-98.6% (73.6배 가속)** |
| `SwiftEmitModule` | 70 | 55.03초 | **0.81초** | **-98.5% (67.9배 가속)** |
| `CompileStoryboard` | 11 | 24.11초 | **3.58초** | **-85.2% (6.7배 가속)** |

### 3. 프로젝트 형태별 교차 검증

* **iOS + watchOS 멀티타겟 `.xcodeproj` (서로 다른 체크아웃 경로 A -> B 교차 클린 빌드)**: 순정 `12.84초` -> 콜드 캐시 첫 빌드 `8.98초 (-30.1%)` -> 타 경로 클린 빌드 **`3.48초 (-72.9%, 310/310 = 100.0% 적중)`**, APFS 워크스페이스 복제 **`2.33 ms`**
* **macOS 멀티패키지 `.xcworkspace` (4개 로컬 SwiftPM 패키지, 15개 스킴)**: 순정 `14.69초` -> 클린 빌드 **`7.76초 (-47.2%, 342/342 = 100.0% 적중)`**

---

## 설치 방법

HyperSwiftBuild는 외부 동적 프레임워크 의존성이 없는 **3개의 독립 실행형 바이너리(`hyperbuild`, `hyperbuild-actool`, `hyperbuild-ibtool`)** 로 배포됩니다.

### Homebrew 설치 (권장)

```bash
brew tap froloth/tap
brew install froloth/tap/hyperbuild
```

### 원클릭 cURL 설치

```bash
curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash
```

---

## 빠른 시작 및 별도 네트워크 원격 CI Runner 연동

### 1. 로컬 단독 가속 (오프라인 / Zero-Config)

```bash
hyperbuild build -- \
  -workspace MyApp.xcworkspace \
  -scheme MyApp \
  -destination "generic/platform=iOS Simulator" \
  build
```

### 2. 중앙 원격 캐시 허브 + 원격 Runner + 로컬 개발자 하이브리드 구성

```bash
# [중앙 허브 서버] TCP 9876(gRPC CAS) 및 9877(분산 액터 클러스터), L1 용량 상한(LRU GC), L3 영구 아카이브, Read/Write 분리 토큰 적용
hyperbuild daemon \
  --storage /var/lib/hyperbuild/cas-store \
  --l3-dir /mnt/shared-nas/hyperbuild-l3 \
  --max-size-gb 120 \
  --read-token "$HYPERBUILD_READ_TOKEN" \
  --write-token "$HYPERBUILD_WRITE_TOKEN" \
  --tcp-bind 0.0.0.0:9876 \
  --cluster-bind 0.0.0.0:9877

# [원격 CI Runner] write-token 인증을 통해 read-write 모드로 캐시 소비 및 신규 산출물 업로드
rm -rf /private/tmp/hb-dd/MyApp
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-write --token "$HYPERBUILD_WRITE_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp -derivedDataPath /private/tmp/hb-dd/MyApp build

# [로컬 개발자 Mac] read-token 인증을 통해 중앙 캐시 오염(Cache Poisoning) 위험이 원천 차단된 read-only 다운로드 수행
hyperbuild build --remote-hub cache-hub.example.com:9876 --mode read-only --token "$HYPERBUILD_READ_TOKEN" -- \
  -workspace MyApp.xcworkspace -scheme MyApp build

# [운영 및 분석 도구] 온디맨드 LRU 가비지 컬렉션 및 Rattle 스타일 Swift API 시그니처 해시 스캔
hyperbuild gc --max-size-gb 40
hyperbuild signature-hash Sources/MyCoreModule
```

---

## 아키텍처

* **`HyperCASProtocol`**: Xcode `CASDBService` 및 `KeyValueDB` gRPC 와이어 프로토콜 코덱
* **`HyperStorageEngine`**: 하드웨어 가속 SHA-256 CAS + APFS `clonefile(2)` 제로카피 스테이징 + LRU 자동 디스크 회수(`--max-size-gb`) + L3 영구 아카이브 티어(`--l3-dir`) + Bearer 인증 `NIOHTTP2` WAN 클라이언트
* **`HyperDistributedMesh`**: `swift-distributed-actors` 기반 Singleflight `ActionCoordinator` (동시 중복 컴파일 제거) 및 `RemoteCompileWorker` 원격 컴파일 분산 액터
* **`HyperHostGovernor`**: Apple Silicon P/E 코어, 가용 메모리(`host_statistics64`), 발열(`thermalState`) 기반 멀티테넌트 `-jobs` 동적 거버너, `APFSWorkspaceCloner`, Rattle 스타일 `SignatureCutoffScanner`
* **`HyperActoolShim` & `HyperIbtoolShim`**: `ASSETCATALOG_EXEC`(`Assets.car`) 및 `IBC_EXEC`(`.storyboardc`, `.nib`) 리소스 컴파일 분산 CAS 캐시 심

---

## Contributors

<!-- CONTRIBUTORS:START -->
<table>
<tr><td align="center"><a href="https://github.com/bbdyno" title="bbdyno"><img src="https://github.com/bbdyno.png?size=128" width="64" height="64" alt="bbdyno"><br><sub><b>bbdyno</b></sub></a></td></tr>
</table>
<!-- CONTRIBUTORS:END -->

## License & Attribution

[Apache License, Version 2.0](LICENSE) 라이선스 하에 배포됩니다. 라이선스 제4조(c) 및 제4조(d)항에 따라 소스 또는 바이너리를 수정하거나 재배포할 때는 각 파일의 저작권 고지와 [NOTICE](NOTICE) 파일의 원작자(**bbdyno**) 귀속 문구를 반드시 유지해야 합니다.
