(function () {
  "use strict";

  const INSTALL_COMMANDS = {
    brew: "brew tap froloth/tap && brew install froloth/tap/hyperbuild",
    curl: "curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash",
    source: "git clone https://github.com/Froloth/HyperSwiftBuild.git && cd HyperSwiftBuild && swift build -c release"
  };

  const WORKLOADS = {
    enterprise: {
      baselineSec: 143.16,
      remoteSec: 56.82,
      localSec: 49.58,
      multi3WallSec: 88.38,
      hitLabel: "5,148 / 5,148 (100.0%)"
    },
    multiplatform: {
      baselineSec: 12.84,
      remoteSec: 4.13,
      localSec: 3.48,
      multi3WallSec: 6.45,
      hitLabel: "310 / 310 (100.0%)"
    },
    swiftpm: {
      baselineSec: 14.69,
      remoteSec: 8.40,
      localSec: 7.76,
      multi3WallSec: 20.23,
      hitLabel: "342 / 342 (100.0%)"
    }
  };

  const ARCH_LAYERS = [
    {
      file: "Sources/HyperCASProtocol/CASMessages.swift",
      code: `// Binary-verified Xcode 27 libToolchainCASPlugin.dylib gRPC wire contract
public enum HyperGRPCPath {
    static let casGet     = "/compilation_cache_service.cas.v1.CASDBService/Get"
    static let casPut     = "/compilation_cache_service.cas.v1.CASDBService/Put"
    static let casLoad    = "/compilation_cache_service.cas.v1.CASDBService/Load"
    static let casSave    = "/compilation_cache_service.cas.v1.CASDBService/Save"
    static let kvGetValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/GetValue"
    static let kvPutValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/PutValue"
}

// Machine-independent path canonicalization injected automatically:
// $(PROJECT_DIR)=/^src  $(OBJROOT)=/^objroot  $(DERIVED_DATA_DIR)=/^dd`,
      noteEn: "Speaks Xcode's native sub-file LLVM CAS protocol directly over Unix domain sockets locally and HTTP/2 TCP across separate networks, deduplicating DWARF debug slices across targets.",
      noteKo: "Xcode 내장 libToolchainCASPlugin.dylib의 서브파일 LLVM CAS 프로토콜을 완벽 구현하여 DWARF 디버그 심볼과 AST 조각을 머신 및 경로에 무관하게 중복 제거합니다."
    },
    {
      file: "Sources/HyperDistributedMesh/ActionCoordinatorMesh.swift",
      code: `import Distributed
import DistributedCluster

public distributed actor ActionCoordinator {
    public typealias ActorSystem = ClusterSystem

    /// Coalesces N simultaneous identical module compiles into 1 execution.
    public distributed func acquireOrAwait(
        actionKey: Data,
        requesterID: String
    ) async -> Resolution {
        if let hit = completedCache[actionKey] { return .cachedValue(hit) }
        if inFlightActions[actionKey] != nil {
            coalescedWaitCount += 1
            return await suspendUntilOwnerPublishes(actionKey)
        }
        return .executeCompile(leaseID: registerLease(actionKey, requesterID))
    }
}`,
      noteEn: "Powered by Apple's swift-distributed-actors. When multiple PR runners request the same uncached module simultaneously, one compiles while peers await the resulting CASID with zero redundant CPU burn.",
      noteKo: "Apple swift-distributed-actors 기반 분산 액터가 동시 다발적인 동일 모듈 컴파일 요청(Cache Stampede)을 단 1회 실행으로 병합하여 클러스터 중복 연산을 원천 차단합니다."
    },
    {
      file: "Sources/HyperActoolShim/HyperActoolMain.swift",
      code: `// Eliminates single-threaded actool (82.49s -> 1.12s) via ASSETCATALOG_EXEC
let (actionKey, inputs) = try computeCatalogSHA256(flags: canonicalFlags, catalogs: xcassets)

if let manifest = try await casClient.lookupActoolManifest(actionKey) {
    // Zero-copy APFS clonefile(2) materialization of Assets.car + symbols
    for (relPath, casID) in manifest.compiledFiles {
        Darwin.clonefile(stagedCASBlob(casID), outputDir + "/" + relPath, 0)
    }
    writeLLBuildDependencyInfo(inputs: inputs, outputs: materializedFiles)
    exit(0)
}`,
      noteEn: "Once Swift and Clang hit 100% in CAS, single-threaded actool becomes the #1 critical-path bottleneck. hyperbuild-actool content-addresses .xcassets inputs and clones Assets.car in milliseconds.",
      noteKo: "컴파일러 태스크가 98% 제거된 뒤 남는 최대 임계 경로 병목인 단일 스레드 actool(82.5초)을 동일한 분산 CAS로 캐싱하여 1.1초 이내에 APFS 제로카피로 복원합니다."
    },
    {
      file: "Sources/HyperHostGovernor/HostResourceGovernor.swift",
      code: `public actor HostResourceGovernor {
    public func acquireSlot(request: SlotLeaseRequest) -> SlotLeaseResponse {
        let hw = MacHardwareTelemetry.sample() // sysctl P/E cores + Mach host_statistics64
        let baseSlots = hw.performanceCores + Int(ceil(Double(hw.efficiencyCores) * 0.65))
        let ramSafeCap = max(2, hw.availableMemoryMB / 550) // ~550 MB per swift-frontend
        let hostPool = min(Int(Double(baseSlots) * thermalFactor(hw.thermalState)), ramSafeCap)

        let perBuildJobs = max(2, Int(ceil(Double(hostPool) * 1.25)) / (activeLeases.count + 1))
        return grantLease(assignedJobs: perBuildJobs)
    }
}`,
      noteEn: "Prevents N * Cores swift-frontend explosions when running 3-6 concurrent CI builds on a single Mac Studio, delivering 4.86x clean-build throughput with zero Unified Memory swap thrashing.",
      noteKo: "단일 Mac Runner에서 다수의 동시 빌드를 돌릴 때 P/E 코어 비율, Mach 가용 메모리, 발열 상태를 실시간 계측해 -jobs 슬롯을 동적 분할함으로써 스와핑 없이 4.86배 처리량을 달성합니다."
    }
  ];

  const DEPLOY_SNIPPETS = {
    quickstart: `# 1. Install hyperbuild + hyperbuild-actool + hyperbuild-ibtool (v0.2.0)
brew tap froloth/tap
brew install froloth/tap/hyperbuild

# 2. Drop-in Clean Build acceleration (zero .xcodeproj or Tuist changes)
hyperbuild build -- \\
  -workspace MyApp.xcworkspace \\
  -scheme MyApp \\
  -destination "generic/platform=iOS Simulator" \\
  build`,
    hub: `# Run on a shared Mac mini / Mac Studio Hub (open TCP 9876 & 9877)
# Automatic L1 NVMe LRU eviction (--max-size-gb), L3 NAS/S3 archive, and separated Read/Write RBAC tokens
/opt/homebrew/bin/hyperbuild daemon \\
  --storage /var/lib/hyperbuild/cas-store \\
  --l3-dir /mnt/shared-nas/hyperbuild-l3 \\
  --max-size-gb 120 \\
  --read-token "$HYPERBUILD_READ_TOKEN" \\
  --write-token "$HYPERBUILD_WRITE_TOKEN" \\
  --tcp-bind 0.0.0.0:9876 \\
  --cluster-bind 0.0.0.0:9877

# Check live CAS hit rate, LRU evictions, RBAC status, and active cluster nodes
hyperbuild status --hub 127.0.0.1:9876 --token "$HYPERBUILD_READ_TOKEN"`,
    runner: `# Separate-network CI Runners authenticate with Write Token over TCP HTTP/2
# Use a canonical -derivedDataPath so SwiftPM resource bundle hashes match 100% across hosts
rm -rf /private/tmp/hb-dd/MyApp

hyperbuild build \\
  --remote-hub cache-hub.internal.example:9876 \\
  --mode read-write \\
  --token "$HYPERBUILD_WRITE_TOKEN" \\
  --max-size-gb 60 -- \\
  -workspace MyApp.xcworkspace \\
  -scheme MyApp \\
  -derivedDataPath /private/tmp/hb-dd/MyApp \\
  CODE_SIGNING_ALLOWED=NO \\
  build`,
    localdev: `# Developers authenticate with Read-Only Token (cryptographically blocked from polluting CI cache)
hyperbuild build \\
  --remote-hub cache-hub.internal.example:9876 \\
  --mode read-only \\
  --token "$HYPERBUILD_READ_TOKEN" -- \\
  -workspace MyApp.xcworkspace \\
  -scheme MyApp \\
  build

# Optional: Xcode GUI (.xcconfig) + Rattle-style Swift API Signature Early-Cutoff scan
hyperbuild xcode-config > HyperBuild.xcconfig
hyperbuild signature-hash Sources/CoreModule`
  };

  let currentLang = (navigator.language || "").toLowerCase().startsWith("ko") ? "ko" : "en";
  let currentInstallKey = "brew";
  let currentWorkloadKey = "enterprise";
  let currentArchIdx = 0;
  let currentDeployKey = "quickstart";
  let raceAnimFrame = null;

  function applyLanguage(lang) {
    currentLang = lang;
    document.documentElement.lang = lang;
    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.lang === lang);
    });
    document.querySelectorAll("[data-en]").forEach((el) => {
      const val = lang === "ko" ? el.getAttribute("data-ko") : el.getAttribute("data-en");
      if (val !== null) {
        el.textContent = val;
      }
    });
    renderArchInspector(currentArchIdx);
    updateCalculator();
  }

  function runChronometerRace() {
    if (raceAnimFrame) cancelAnimationFrame(raceAnimFrame);
    const maxSec = 143.16;
    const targets = [
      { barId: "bar-vanilla", timeId: "time-vanilla", sec: 143.16 },
      { barId: "bar-remote", timeId: "time-remote", sec: 56.82 },
      { barId: "bar-local", timeId: "time-local", sec: 49.58 },
      { barId: "bar-multi", timeId: "time-multi", sec: 29.46 }
    ];

    const durationMs = 2400;
    const start = performance.now();

    function tick(now) {
      const t = Math.min(1, (now - start) / durationMs);
      const eased = 1 - Math.pow(1 - t, 2.4);
      const simClock = eased * maxSec;

      targets.forEach((item) => {
        const cur = Math.min(item.sec, simClock);
        const pct = (cur / maxSec) * 100;
        const barEl = document.getElementById(item.barId);
        const timeEl = document.getElementById(item.timeId);
        if (barEl) barEl.style.width = pct.toFixed(2) + "%";
        if (timeEl) timeEl.textContent = cur.toFixed(2) + "s";
      });

      if (t < 1) {
        raceAnimFrame = requestAnimationFrame(tick);
      }
    }

    raceAnimFrame = requestAnimationFrame(tick);
  }

  function updateCalculator() {
    const w = WORKLOADS[currentWorkloadKey];
    const buildsPerDay = parseInt(document.getElementById("builds-slider").value, 10);
    const concurrency = parseInt(document.getElementById("slots-slider").value, 10);

    document.getElementById("builds-val").textContent = buildsPerDay.toLocaleString();
    document.getElementById("slots-val").textContent = concurrency + "x";

    // Effective per-build wall time scales from localSec (at 1x) down to multi-tenant throughput
    const multiFactor = concurrency === 1 ? 1.0 : (concurrency === 2 ? 1.85 : (concurrency === 3 ? (w.localSec / (w.multi3WallSec / 3)) : 2.05));
    const effectiveSec = w.localSec / multiFactor;
    const savedSecPerBuild = Math.max(0, w.baselineSec - effectiveSec);
    const savedHoursPerDay = (savedSecPerBuild * buildsPerDay) / 3600;

    // Peak 8-hour CI window fleet sizing (assuming 75% utilization target)
    const windowSeconds = 8 * 3600 * 0.75;
    const vanillaRunners = Math.max(1, Math.ceil((buildsPerDay * w.baselineSec) / windowSeconds));
    const hyperRunners = Math.max(1, Math.ceil((buildsPerDay * effectiveSec) / windowSeconds));

    const hostCores = 18;
    const pool = concurrency === 1 ? 16 : Math.ceil(16 * 1.25);
    const jobsPerSlot = Math.max(2, Math.floor(pool / concurrency));

    document.getElementById("calc-eff-time").textContent = effectiveSec.toFixed(2) + "s";
    document.getElementById("calc-eff-sub").textContent =
      currentLang === "ko"
        ? `순정 ${w.baselineSec}s 대비 -${((1 - effectiveSec / w.baselineSec) * 100).toFixed(1)}%`
        : `vs ${w.baselineSec}s baseline (-${((1 - effectiveSec / w.baselineSec) * 100).toFixed(1)}%)`;

    document.getElementById("calc-hours").textContent = savedHoursPerDay.toFixed(1) + "h";
    document.getElementById("calc-fleet").textContent = `${vanillaRunners} -> ${hyperRunners} Macs`;
    document.getElementById("calc-jobs").textContent = `-jobs ${jobsPerSlot}`;
    document.getElementById("calc-hit-sub").textContent =
      currentLang === "ko"
        ? `${hostCores}코어 기준 슬롯당 안전 할당 (${w.hitLabel})`
        : `Per slot on ${hostCores}-core host (${w.hitLabel})`;
  }

  function renderArchInspector(idx) {
    currentArchIdx = idx;
    const item = ARCH_LAYERS[idx];
    document.querySelectorAll(".arch-node").forEach((btn, i) => {
      btn.classList.toggle("active", i === idx);
    });
    document.getElementById("inspector-file").textContent = item.file;
    document.getElementById("inspector-code").textContent = item.code;
    document.getElementById("inspector-note").textContent =
      currentLang === "ko" ? item.noteKo : item.noteEn;
  }

  function copyText(text, btn) {
    navigator.clipboard.writeText(text).then(() => {
      const original = btn.textContent;
      btn.classList.add("copied");
      btn.textContent = currentLang === "ko" ? "복사됨" : "Copied";
      setTimeout(() => {
        btn.classList.remove("copied");
        btn.textContent = original;
      }, 1500);
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    // Language buttons
    document.querySelectorAll(".lang-btn").forEach((btn) => {
      btn.addEventListener("click", () => applyLanguage(btn.dataset.lang));
    });

    // Hero install tabs
    document.querySelectorAll(".install-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentInstallKey = tab.dataset.install;
        document.querySelectorAll(".install-tab").forEach((t) => t.classList.toggle("active", t === tab));
        document.getElementById("hero-install-cmd").textContent = INSTALL_COMMANDS[currentInstallKey];
      });
    });

    document.getElementById("hero-copy-btn").addEventListener("click", function () {
      copyText(INSTALL_COMMANDS[currentInstallKey], this);
    });

    document.getElementById("replay-race-btn").addEventListener("click", runChronometerRace);

    // Workload pills & sliders
    document.querySelectorAll(".workload-pill").forEach((pill) => {
      pill.addEventListener("click", () => {
        currentWorkloadKey = pill.dataset.workload;
        document.querySelectorAll(".workload-pill").forEach((p) => p.classList.toggle("active", p === pill));
        updateCalculator();
      });
    });

    document.getElementById("builds-slider").addEventListener("input", updateCalculator);
    document.getElementById("slots-slider").addEventListener("input", updateCalculator);

    // Architecture layer nodes
    document.querySelectorAll(".arch-node").forEach((node, idx) => {
      node.addEventListener("click", () => renderArchInspector(idx));
    });

    // Deployment tabs
    document.querySelectorAll(".deploy-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentDeployKey = tab.dataset.deploy;
        document.querySelectorAll(".deploy-tab").forEach((t) => t.classList.toggle("active", t === tab));
        document.getElementById("deploy-code").textContent = DEPLOY_SNIPPETS[currentDeployKey];
      });
    });

    document.getElementById("deploy-copy-btn").addEventListener("click", function () {
      copyText(DEPLOY_SNIPPETS[currentDeployKey], this);
    });

    document.getElementById("deploy-code").textContent = DEPLOY_SNIPPETS[currentDeployKey];
    applyLanguage(currentLang);
    runChronometerRace();
  });
})();
