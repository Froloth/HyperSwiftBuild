# 그림으로 이해하는 빌드 시간 74% 단축 원리

> **[사내 위키 홈으로 돌아가기](Home.ko.md)** · **[2. 팀 온보딩 & FAQ](Team-Onboarding-And-FAQ.ko.md)** · **[3. Xcode · VS Code · AI 에이전트 연동](IDE-Editor-And-Agent-Guide.ko.md)** · **[English Version](How-It-Cuts-Build-Time.md)**

iOS나 macOS 앱을 만들다 보면 누구나 겪는 익숙한 풍경이 있습니다. 브랜치를 바꿨더니 모듈이 꼬여서 `DerivedData`를 지우고 다시 빌드를 누릅니다. 맥북 팬은 비행기 이륙하듯 돌아가고, 15분 동안 커피를 마시거나 메신저를 보며 하염없이 기다리게 되죠.

처음 이 문제를 풀려고 했을 때 저희도 똑같은 생각을 했습니다.
**"그냥 Xcode에 있는 컴파일 캐시 옵션만 켜면 바로 해결되는 거 아닐까?"**

직접 334개 타겟짜리 대규모 실제 서비스 앱으로 실험해 봤습니다. 결과는 꽤 당황스러웠습니다. **15분 05초 걸리던 클린 아카이브가 11분 31초로 줄어드는 데 그쳤거든요.** 고작 23% 남짓 빨라진 셈입니다. 왜 코드 컴파일을 캐싱했는데도 여전히 11분 넘게 기다려야 했을까요?

---

## 한눈에 보기: Xcode 빌드 시간은 '양파 껍질'처럼 겹쳐 있습니다

<p align="center">
  <img src="../docs/assets/illustrations/pipeline-before-after.jpg" width="920" alt="과열되고 막힌 1차선 빌드 대기열이 중앙 캐시 금고를 거쳐 매끄러운 병렬 조립 라인으로 바뀌는 일러스트">
</p>

Xcode 빌드가 느린 이유는 딱 하나가 아닙니다. 가장 큰 덩어리(Swift/Obj-C 컴파일)를 덜어내는 순간, 그동안 뒤에 숨어 있던 **다른 외길 병목들이 새로운 대장 노릇**을 시작하기 때문입니다.

<p align="center">
  <img src="../docs/assets/diagrams/01-onion-bottlenecks-ko.svg" width="960" alt="순정 15분 05초 vs 단순 컴파일 캐시 11분 31초 vs HyperSwiftBuild 3분 54초 타임라인 도식">
</p>

위 그림의 두 번째 줄을 보면 이유가 한눈에 보입니다.
단순히 컴파일 캐시만 켜면 코드는 빨리 넘어오지만, **① 파일 11GB를 디스크에 새로 복사하느라 버벅이고**, **② 코어 1개가 작업 순서를 줄 세우느라 481초(8분!) 동안 나머지 코어 17개를 놀리고**, **③ 캐시가 전혀 안 되는 이미지 에셋(`Assets.car`)을 82초 동안 다시 굽느라** 시간을 다 까먹습니다.

HyperSwiftBuild는 프로젝트 파일을 한 줄도 고치지 않고, **이 6가지 병목을 한꺼번에 걷어내어 15분 05초를 3분 54초(-74.1%, 3.86배)** 로 줄입니다. 하나씩 그림으로 살펴보겠습니다.

---

## 원리 1. `DerivedData`를 지워도 멀쩡한 '외부 금고'와 0바이트 포인터 복제

<p align="center">
  <img src="../docs/assets/illustrations/vault-zerocopy.jpg" width="880" alt="빗자루로 작업 방(DerivedData)을 깨끗이 쓸어내도 오른쪽 외부 금고에서 포인터 광선만으로 블록을 즉시 복원하는 일러스트">
</p>

### 무엇이 문제였나요?
기본 Xcode는 힘들게 구워놓은 컴파일 조각, Apple SDK 모듈(`UIKit`, `SwiftUI` 등), 파일 스캔 기록을 전부 `DerivedData` 폴더 한 바구니에 넣어둡니다. 마치 **방을 청소할 때마다 귀중품이 든 금고까지 쓰레기통에 통째로 버리는 것**과 같습니다. CI 서버가 깨끗한 환경을 위해 매번 `rm -rf DerivedData`를 실행하는 순간, 어제 구워둔 캐시도 함께 날아갑니다.

설령 캐시가 남아 있어도 문제입니다. 수천 개의 결과물(약 11GB)을 새 빌드 폴더로 바이트 단위로 일일이 복사(write)하느라 빠른 SSD조차 숨이 턱 막힙니다.

### 어떻게 해결했나요?

<p align="center">
  <img src="../docs/assets/diagrams/02-vault-and-zerocopy-ko.svg" width="960" alt="외부 영속 금고 ~/.hyperbuild 와 APFS clonefile 제로카피 복원 도식">
</p>

1. **금고를 집 밖으로 이사시켰습니다 (`~/.hyperbuild`)**: `DerivedData` 바깥의 독립된 금고에 컴파일 캐시, 미리 구운 iOS SDK 모듈, SDK 파일 목록(`StatCache`)을 따로 보관합니다. 이제 `DerivedData`를 하루에 열 번 지워도 캐시는 100% 살아남습니다.
2. **파일을 복사하지 않고 '위치 명찰(포인터)'만 꽂습니다**: macOS의 APFS 파일시스템에는 `clonefile(2)`이라는 아주 똑똑한 기능이 있습니다. 1GB짜리 파일을 실제로 복사하는 대신, **"이 파일은 금고 저 칸에 있는 데이터랑 똑같아요"** 라고 이름표만 하나 찍어주는 방식입니다(Copy-on-Write). 여기에 메모리 직접 연결(`mmap`)까지 더해져서, 수 기가바이트짜리 프로젝트 폴더 전체를 복제하는 데도 **단 `2.33ms`(0.002초), 추가 디스크 사용량 `0바이트`** 면 끝납니다.

```mermaid
flowchart TD
    Wipe["rm -rf DerivedData 실행<br/>(작업 폴더 완전 초기화)"] --> Safe["~/.hyperbuild 외부 금고는 100% 무사함"]
    Safe --> Hit{"금고에 이미 구워둔<br/>산출물이 있나?"}
    Hit -->|있음!| ZeroCopy["APFS clonefile(2) & mmap<br/>바이트 복사 없이 포인터만 즉시 연결 (2.33ms)"]
    Hit -->|로컬에 없음| Hub["사내 중앙 캐시 허브(:9876) 조회<br/>멀티플렉싱 HTTP/2로 필요한 조각만 수신"]
    Hub --> SaveL1["로컬 금고에 저장 후 포인터 연결"]
```

---

## 원리 2 & 3. 8분짜리 '1차선 톨게이트' 허물기 + 잊혀진 이미지(`Assets.car`) 캐싱

컴파일 캐시를 켰는데도 아카이브가 11분 31초에 머물렀던 가장 큰 범인 두 명을 잡는 단계입니다.

<p align="center">
  <img src="../docs/assets/diagrams/03-wmo-highway-and-assets-ko.svg" width="960" alt="481초 단일 스레드 탐색 병목을 없애는 병렬 WMO 고속도로와 Assets.car 에셋 캐싱 도식">
</p>

### ① 481초(8분) 동안 코어 17개를 놀리던 외길 정체 해체
334개 타겟, 약 2만 개 파일이 있는 거대한 앱을 파일 단위로 쪼개서 빌드하면, Xcode 내부의 `SwiftDriverJobDiscovery`라는 단계가 **"어떤 파일이 어떤 파일을 기다려야 하는지"** 거대한 표를 만듭니다. 문제는 이 작업을 **스레드 단 1개가 혼자서 처리**한다는 점입니다. 18코어 맥 스튜디오에서 코어 1개만 8분(`481.1초`) 내내 땀을 흘리고, 나머지 17개 코어는 일감이 내려올 때까지 팔짱 끼고 구경만 하고 있었습니다.

HyperSwiftBuild는 헤드리스 CI/배포 빌드(`--profile ci`)를 넘길 때 자잘한 파일 단위 탐색 대신 **병렬 전체 모듈 그래프(`wholemodule` + `Parallel WMO`)** 와 공유 의존성 스캐너(`cache-build-session`)를 자동으로 켜고, CI에선 쓸모없는 백그라운드 에디터 색인(`Index Store`)을 꺼둡니다. (반면 개발자가 Xcode `⌘B`나 VS Code에서 작업하는 `--profile ide` 모드에서는 코드 점프 색인과 단일 파일 증분 디버깅·SwiftUI Previews를 똑똑하게 보존합니다!) 2만 개의 좁은 골목길이 큼직한 모듈 단위 다차선 고속도로로 바뀌면서, **481.1초 걸리던 줄 세우기 대기가 `0.0초`로 사라집니다.**

### ② 코드가 다 빨라지면 드러나는 숨은 시간 도둑: 아이콘과 스토리보드
Swift(`582초 → 11초`)와 Objective-C(`424초 → 5초`) 컴파일 시간이 98% 사라지고 나면, 평소엔 신경도 안 쓰던 **이미지 에셋 압축(`actool`, `82.49초`)** 과 **스토리보드 변환(`ibtool`, `24.11초`)** 이 전체 빌드 시간의 절반 이상을 차지하게 됩니다. Xcode의 기본 컴파일 캐시는 코드만 캐싱할 뿐 이미지나 스토리보드는 매번 처음부터 다시 굽기 때문입니다.

HyperSwiftBuild는 `hyperbuild-actool`과 `hyperbuild-ibtool`이라는 가벼운 대리인(Shim)을 끼워 넣습니다.

```mermaid
sequenceDiagram
    autonumber
    participant XB as Xcode 빌드 엔진 (llbuild)
    participant Shim as hyperbuild-actool
    participant CAS as HyperCAS 금고 (로컬/사내 허브)
    participant Real as 순정 Apple actool

    XB->>Shim: Images.xcassets 컴파일 요청
    Shim->>Shim: 모든 PNG/PDF 바이트 + 빌드 옵션으로 SHA-256 지문 생성
    Shim->>CAS: 이 지문으로 구워둔 Assets.car 있어?
    alt 이미 구워둔 에셋이 있을 때 (평소 99% 상황)
        CAS-->>Shim: 완성된 Assets.car 포인터 반환!
        Shim->>XB: clonefile 제로카피 복원 + llbuild 의존성(.d) 파일 생성
        Note over XB,Shim: 82.49초 걸리던 작업이 1.12초 만에 끝! (73.6배 가속)
    else 누군가 새 아이콘을 추가했을 때 (최초 1회)
        CAS-->>Shim: 아직 없음 (Cache Miss)
        Shim->>Real: 실제 actool 실행하여 새로 압축
        Real-->>Shim: 새 Assets.car 생성 완료
        Shim->>CAS: 다음 사람들을 위해 금고에 저장
    end
```

---

## 원리 4. 내 맥북과 CI 서버의 폴더 이름이 달라도 100% 적중하는 '경로 세탁기'

<p align="center">
  <img src="../docs/assets/illustrations/path-washer-stamp.jpg" width="880" alt="서로 다른 세 대의 컴퓨터에서 나온 제각각의 경로 종이띠가 중앙 프레스 기계를 통과해 완전히 똑같은 모양의 표준 타일로 찍혀 나오는 일러스트">
</p>

### 왜 남이 구운 캐시는 내 컴퓨터에서 자꾸 빗나갈까요?
컴파일러는 결과물(디버그 정보와 AST) 안에 파일의 **전체 절대 경로**를 적어 넣습니다.
* 민수 님 맥북: `/Users/minsu/Desktop/MyApp/Login.swift`
* 사내 CI 서버: `/tmp/ci-slot-2/MyApp/Login.swift`
* 재택근무 영희 님 외장 SSD: `/Volumes/FastSSD/ios/MyApp/Login.swift`

코드 내용은 토씨 하나 안 틀리고 똑같은데, 앞쪽 폴더 이름이 다르다는 이유만으로 컴파일러는 **"어? 처음 보는 파일이네!"** 하고 캐시를 버립니다. 게다가 macOS에는 교묘한 함정이 하나 더 있습니다. `/tmp` 폴더가 사실은 `/private/tmp`를 가리키는 심볼릭 링크(바로가기)라서, 누구는 `/tmp`로 적고 누구는 `/private/tmp`로 적는 바람에 같은 컴퓨터 안에서도 캐시가 어긋나곤 합니다.

<p align="center">
  <img src="../docs/assets/diagrams/04-path-washer-ko.svg" width="960" alt="세 대의 서로 다른 폴더 경로를 심볼릭 링크 추적과 표준 별명(/^ws, /^dd, /^objroot)으로 통일해 100% 적중시키는 도식">
</p>

HyperSwiftBuild(`v0.5.2`)의 **경로 세탁기**는 빌드가 시작되기 직전에 세 가지를 자동으로 처리합니다.
1. **POSIX `realpath(3)` + 심볼릭 링크 이중 매핑**: Foundation이 `/private`를 벗겨내는 함정까지 잡아내어 `/private/tmp/...` 물리 경로와 `/tmp/...` 심볼릭 경로 양쪽 모두를 동시에 정규화합니다.
2. **`-derivedDataPath` 생략 시 해시 역산 & 호스트 Swift Macro 경로 고정**: `-derivedDataPath`를 적지 않은 기본 빌드에서도 Xcode의 28자 MD5 Base-26 해시 폴더를 미리 계산해 `/^dd`로 연결하고, 비-macOS 타겟 빌드 시 호스트 매크로 실행 파일(`BUILD_DIR[sdk=macosx*]`)을 고정 경로로 핀 고정해 Xcode 27의 `-load-plugin-executable` 캐시 키 오염까지 완벽히 막습니다.
3. **표준 별명(Prefix Mapping) 덮어쓰기**: 누가 어디에 폴더를 만들었든 상관없이 프로젝트 폴더는 **`/^ws`**, `DerivedData`는 **`/^dd`**, 중간 빌드 폴더는 **`/^objroot`**, 호스트 매크로는 **`/^host_products`** 로 보이게 세탁합니다.

그 결과, **서로 다른 `DerivedData` 경로(`/tmp/dd1` → `/tmp/dd2`)나 사내 CI·재택 맥북 간에도 `3,713 / 3,713 (100.0%, 0 miss)` 단 한 건의 오차 없이 전수 적중**합니다.

---

## 원리 5. 똑같은 모듈 3번 중복 요리 막기(Singleflight) & 재빌드 도미노 끊기

팀 단위로 일할 때 흔히 벌어지는 두 가지 아까운 낭비를 잡는 기술입니다.

<p align="center">
  <img src="../docs/assets/diagrams/05-singleflight-and-cutoff-ko.svg" width="960" alt="Singleflight 분산 액터 중복 컴파일 방지 및 7ms API 시그니처 스캐너 도미노 차단 도식">
</p>

### ① 동시에 3번 요리하지 마세요: Singleflight 교통정리
개발자가 PR을 올리면 보통 CI 서버에서 **유닛 테스트**, **UI 테스트**, **릴리스 아카이브** 3개 작업이 **같은 초에 동시에** 시작됩니다. 아직 캐시 금고에 새 커밋의 결과물이 없으니, CI 서버 3대가 약속이라도 한 듯 똑같은 `CoreNetwork` 모듈을 각자 땀 흘리며 3번 컴파일합니다(이른바 Cache Stampede 현상).

HyperSwiftBuild는 Apple의 `swift-distributed-actors`로 묶인 `ActionCoordinator`가 주방장처럼 교통정리를 합니다.

```mermaid
sequenceDiagram
    participant R1 as CI Runner 1 (유닛 테스트)
    participant R2 as CI Runner 2 (UI 테스트)
    participant R3 as CI Runner 3 (아카이브)
    participant Mesh as ActionCoordinator (교통정리 액터)

    R1->>Mesh: CoreNetwork(키 8f94) 내가 구울게! (0.0초)
    Mesh-->>R1: 승인! 네가 대표로 컴파일해 (Lease 발급)
    R2->>Mesh: 나도 CoreNetwork(키 8f94) 구워야 해! (+0.1초)
    Note over R2,Mesh: 이미 Runner 1이 굽는 중 → Runner 2는 CPU 0%로 조용히 대기
    R3->>Mesh: 나도 CoreNetwork(키 8f94) 필요해! (+0.2초)
    Note over R3,Mesh: Runner 3도 중복 컴파일 없이 조용히 대기
    R1->>Mesh: 컴파일 완료! 금고에 넣었어
    Mesh-->>R2: 방금 완성됐어! 금고에서 바로 가져가
    Mesh-->>R3: 방금 완성됐어! 금고에서 바로 가져가
```

만약 대표로 컴파일하던 1번 서버가 중간에 네트워크가 끊기거나 꺼지더라도, 임대 시간(Lease Timeout)이 지나면 자동으로 다음 대기자가 이어받기 때문에 빌드가 멈춰 서는 일도 없습니다.

### ② 함수 안쪽 `print()` 한 줄 고쳤다고 앱 전체를 다시 빌드할 필요는 없으니까요
공통 모듈에 있는 함수 안쪽의 디버깅 로그 한 줄이나 주석만 살짝 고쳤는데, 그 모듈을 가져다 쓰는 상위 화면 타겟 100개가 도미노처럼 줄줄이 다시 컴파일되던 경험 있으실 겁니다.

`hyperbuild signature-hash`에 들어 있는 **API 껍데기 판별기(`SignatureCutoffScanner`)** 는 모듈 전체 Swift 파일을 단 **7밀리초(0.007초)** 만에 훑어서 주석, `private` 함수, 그리고 중괄호 `{ ... }` 안쪽의 실제 구현 코드를 싹 발라냅니다. 오직 **밖에서 보이는 함수 이름과 타입 모양(API 시그니처)** 만 지문으로 남기죠. 덕분에 "속살만 바뀌고 껍데기는 그대로네!"를 즉시 판별해 불필요한 하위 모듈 재빌드 도미노를 초기에 끊어낼 수 있습니다.

---

## 원리 6. Mac 1대에서 빌드 3개를 스왑 없이 돌리는 두뇌와 안전한 사내 캐시 허브

<p align="center">
  <img src="../docs/assets/illustrations/fleet-mesh-governor.jpg" width="880" alt="세 대의 Mac 서버가 균형 잡힌 게이지를 유지하며 단일 파이프로 허브에 캐시를 모으고, 오른쪽 개발자 노트북들은 방패 밸브를 거쳐 안전하게 받아가는 일러스트">
</p>

### ① 비싼 Mac CI 서버 1대를 3대처럼 쓰는 법 (`HostResourceGovernor`)
Mac Studio나 Mac mini 빌드 서버는 비쌉니다. 장비 한 대에 CI Runner를 1개만 띄우면 놀고 있는 시간이 아깝고, 그렇다고 순정 `xcodebuild`를 3개 동시에 띄우면 대참사가 납니다. 3개의 빌드가 서로 자기가 이 맥의 유일한 주인인 줄 알고 각각 18개씩, 총 **54개의 컴파일러(`swift-frontend`)를 한꺼번에 띄워 메모리를 다 삼켜버리기 때문**입니다. 결국 SSD 스왑(Swap)이 터지면서 1개씩 순서대로 돌릴 때보다 오히려 더 느려집니다.

<p align="center">
  <img src="../docs/assets/diagrams/06-governor-and-team-hub-ko.svg" width="960" alt="HostResourceGovernor 동적 스레드 배분 및 사내 캐시 허브 Read/Write 열쇠 분리 도식">
</p>

HyperSwiftBuild의 **메모리 신호등(`HostResourceGovernor`)** 은 새 빌드가 들어올 때마다 세 가지를 실시간으로 확인합니다.
* Apple Silicon의 **고성능 P코어와 고효율 E코어 개수**
* 지금 당장 스왑 없이 쓸 수 있는 **실제 여유 메모리(`host_statistics64`)**
* 기기가 뜨거워져 쓰로틀링이 걸리기 직전인지 알려주는 **발열 상태(`thermalState`)**

이를 계산해 혼자 돌 때는 `-jobs 18`을 다 주고, 2번째·3번째 빌드가 동시에 들어오면 `-jobs 14 / 9 / 6`처럼 차선을 넉넉하고 안전하게 나눠줍니다. 실제 측정 결과 **메모리 스왑 0바이트**로 Mac 1대에서 무거운 클린 빌드 3개를 **합산 88.38초(건당 실효 29.46초)** 만에 동시에 끝냈습니다. 같은 장비로 **4.86배 많은 빌드**를 처리하는 셈입니다.

### ② "누군가 로컬에서 실험하던 코드가 팀 캐시를 오염시키면 어쩌죠?"
사내 공유 캐시를 도입할 때 인프라 팀이 가장 걱정하는 부분입니다. HyperSwiftBuild는 **열쇠(토큰)를 두 개로 쪼개서** 이 문제를 깔끔하게 막습니다.
* **쓰기 열쇠 (`--write-token`)**: 오직 깨끗하게 격리된 **사내 CI 서버**에만 줍니다. 검증된 빌드 결과물만 중앙 허브에 올릴 수 있습니다.
* **읽기 전용 열쇠 (`--read-token`)**: **개발자 개인 맥북**에 배포합니다. 허브에서 빠른 캐시를 마음껏 받아올 수는 있지만, 내 맥북에서 임시로 고친 코드가 중앙 허브에 올라가는 일은 네트워크 입구에서 100% 차단됩니다.
* **2단 자동 창고 (L1 SSD + L3 사내 NAS)**: 허브의 빠른 1층 SSD(`--max-size-gb`)가 꽉 차면 오래 안 쓴 캐시부터 알아서 비워 디스크 풀 장애를 막고, 지워진 옛날 브랜치 캐시도 2층 대용량 NAS(`--l3-dir`)에 영구 보관해 두었다가 누군가 지난달 릴리스 브랜치를 열면 즉시 다시 꺼내 줍니다.

---

## 실제 단계별 줄어든 시간 성적표

71개 서브프로젝트, 19,954개 파일 워크스페이스에서 `DerivedData`를 완전히 지운 뒤 `xcodebuild -showBuildTimingSummary`가 찍어준 누적 CPU 연산 시간 비교입니다.

| 빌드 단계 | 작업 수 | 순정 클린 빌드 | **HyperSwiftBuild** | 줄어든 작업 시간 |
| --- | ---: | ---: | ---: | ---: |
| **Swift 코드 컴파일 (`SwiftCompile`)** | 864건 | 582.29초 | **11.45초** | **-98.0% (50.8배 빠름)** |
| **Obj-C / C / C++ 컴파일 (`CompileC`)** | 1,099건 | 424.16초 | **5.24초** | **-98.8% (80.9배 빠름)** |
| **이미지 에셋 압축 (`actool`)** | 2건 | 82.49초 | **1.12초** | **-98.6% (73.6배 빠름)** |
| **Swift 모듈 인터페이스 생성 (`SwiftEmitModule`)** | 70건 | 55.03초 | **0.81초** | **-98.5% (67.9배 빠름)** |
| **스토리보드 / XIB 컴파일 (`ibtool`)** | 11건 | 24.11초 | **3.58초** | **-85.2% (6.7배 빠름)** |

---

## 원리 7 (`v0.5.2`). 캐시가 0%인 '생애 최초 빌드(Cold Build)'와 무변경 증분 빌드까지 동시에 빠르게 만드는 법

일반적인 빌드 캐시 도구는 누군가 최초 1회 빌드를 끝낸 뒤부터만 빨라지고, 정작 **캐시가 하나도 없는 첫 빌드나 무변경 증분 빌드에서는 중복 업로드·세션 환경변수 오염 때문에 순정보다 느려지는** 한계가 있었습니다. `HyperSwiftBuild v0.5.2`는 4가지 기술로 전 구간을 동시에 가속합니다.

1. **로컬 이중 저장 `0 B` & L0 RAM Write-Behind 스토어 버퍼**: `local-only` 모드에서는 컴파일러가 `llvm-cas.noindex` 인프로세스 `mmap`만 직접 사용하고 데몬 L2 `cas-store` 중복 업로드를 건너뛰어 **L2 용량을 99.4%(`5.5GB → 33.83MB`) 절감**하고 최초 Cold 빌드 총 CPU 시간을 **51.0% 단축**합니다. 원격 Hub 모드에서는 256MB L0 인메모리 버퍼가 `0.01ms` 만에 비동기 적재를 처리합니다.
2. **Clean 전용 공유 스캐너 vs Warm 증분 빌드 자동 우회**: Clean 빌드에서는 `cache-build-session` 공유 스캐너로 2,271개 Clang 헤더 스캔 시간을 절반으로 줄이고, `XCBuildData/build.db`가 살아 있는 증분 빌드에서는 `LLVM_CACHE_BUILD_SESSION_ID` 세션 오염과 `-jobs` 스크립트 경합을 자동 우회해 **무변경 증분 빌드를 순정(`80.37초`)보다 빠른 `52.97초(-34.1%)`** 로 끝냅니다.
3. **병렬 WMO + Explicit Module 파이프라이닝 & 꼬리 병목 코어 몰아주기(`--adaptive-threads`)**: Xcode 명시적 모듈 그래프에서 타겟 간 장벽을 깨지 않으면서 병렬 WMO 처리량을 극대화하고, 막바지 거대 모듈에는 유휴 물리 코어를 집중 투입합니다.
4. **Apple SDK 사전 예열(`hyperbuild warmup`) · 고속 검증(`--fast-cold`) · 멀티 맥 분산 컴파일(`--rbe-worker` + `--distributed-compile`)**: Apple SDK 명시적 모듈 사전 예열, `dsymutil`/AppIntents 우회(`-54.5%` 첫 빌드), Run Script 해시 메모이제이션(`hyperbuild script-cache`), 그리고 사내 다중 Mac 코어 실시간 합산 RBE를 지원합니다.

---

## 다음 읽을거리

* 내 맥북과 우리 팀 CI 서버에 바로 붙여보고 싶다면 👉 **[2. 팀 온보딩 & 사내 CI 운영 가이드 (FAQ)](Team-Onboarding-And-FAQ.ko.md)**
* Xcode `⌘B`, Cursor / VS Code / Neovim, Claude Code 등 AI 에이전트에 연결하려면 👉 **[3. Xcode · VS Code · AI 에이전트 연동 완전 가이드](IDE-Editor-And-Agent-Guide.ko.md)**
* 실제 Swift 소스 코드의 어느 파일이 각 역할을 맡고 있는지 클릭하며 보고 싶다면 👉 **[인터랙티브 아키텍처 탐색기 (`docs/interactive-architecture.html`)](../docs/interactive-architecture.html)**
