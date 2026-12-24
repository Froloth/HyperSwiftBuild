(function () {
  "use strict";

  const INSTALL_COMMANDS = {
    brew: "brew tap froloth/tap && brew install froloth/tap/hyperbuild",
    curl: "curl -fsSL https://raw.githubusercontent.com/Froloth/HyperSwiftBuild/main/scripts/install.sh | bash",
    source: "git clone https://github.com/Froloth/HyperSwiftBuild.git && cd HyperSwiftBuild && ./scripts/package-release.sh 0.5.2"
  };

  const WORKLOADS = {
    debug334: {
      scaleMax: 950.0,
      ticks: ["0s", "190s", "380s", "570s", "760s", "896s"],
      baselineSec: 896.34,
      remoteSec: 198.40,
      localSec: 161.17,
      multi3WallSec: 285.00,
      hitLabel: "3,713 / 3,713 (100.0%, 0 misses)",
      remoteNoteEn: "Cross-DerivedData (/tmp/dd1 -> /tmp/dd2) + Swift Macros · 52.97s incremental (-34.1%)",
      remoteNoteKo: "교차 DerivedData (/tmp/dd1 -> /tmp/dd2) + Swift Macro · 증분 52.97초(-34.1%)"
    },
    archive334: {
      scaleMax: 950.0,
      ticks: ["0s", "190s", "380s", "570s", "760s", "905s"],
      baselineSec: 904.83,
      remoteSec: 278.40,
      localSec: 234.47,
      multi3WallSec: 392.10,
      hitLabel: "3,649 / 3,649 + 85 / 85 (100.0%)",
      remoteNoteEn: "334-target Release -O + 771 MB dSYMs via pooled HTTP/2 Hub",
      remoteNoteKo: "334개 타겟 Release -O + 771 MB dSYM 원격 Hub 복원"
    },
    enterprise: {
      scaleMax: 150.0,
      ticks: ["0s", "30s", "60s", "90s", "120s", "143s"],
      baselineSec: 143.16,
      remoteSec: 56.82,
      localSec: 49.58,
      multi3WallSec: 88.38,
      hitLabel: "5,148 / 5,148 (100.0%)",
      remoteNoteEn: "0 B local cache, 1.40 GB pulled over HTTP/2",
      remoteNoteKo: "로컬 캐시 0 B 상태에서 1.40 GB 원격 수신"
    },
    multiplatform: {
      scaleMax: 14.0,
      ticks: ["0s", "3s", "6s", "9s", "12s", "12.8s"],
      baselineSec: 12.84,
      remoteSec: 4.13,
      localSec: 3.48,
      multi3WallSec: 6.45,
      hitLabel: "310 / 310 (100.0%)",
      remoteNoteEn: "Separate checkout Directory B via TCP Hub",
      remoteNoteKo: "서로 다른 체크아웃 경로 B에서 원격 Hub 복원"
    },
    swiftpm: {
      scaleMax: 16.0,
      ticks: ["0s", "3.2s", "6.4s", "9.6s", "12.8s", "14.7s"],
      baselineSec: 14.69,
      remoteSec: 8.40,
      localSec: 7.76,
      multi3WallSec: 20.23,
      hitLabel: "342 / 342 (100.0%)",
      remoteNoteEn: "4 local SwiftPM packages + Obj-C bridge via Hub",
      remoteNoteKo: "4개 로컬 SwiftPM 패키지 + Obj-C 브리지 원격 복원"
    }
  };

  const ARCH_LAYERS = [
    {
      file: "Sources/HyperCASProtocol/CASMessages.swift",
      code: `public enum HyperGRPCPath {
    public static let casGet     = "/compilation_cache_service.cas.v1.CASDBService/Get"
    public static let casPut     = "/compilation_cache_service.cas.v1.CASDBService/Put"
    public static let casLoad    = "/compilation_cache_service.cas.v1.CASDBService/Load"
    public static let casSave    = "/compilation_cache_service.cas.v1.CASDBService/Save"
    public static let kvGetValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/GetValue"
    public static let kvPutValue = "/compilation_cache_service.keyvalue.v1.KeyValueDB/PutValue"
}

// Dual POSIX realpath(3) + symlink canonicalization & host-built Swift Macro pinning:
// $(PROJECT_DIR)=/^src  $(OBJROOT)=/^objroot  $(SYMROOT)=/^symroot  /private/tmp/dd=/^dd  /tmp/dd=/^dd`,
      noteEn: "Speaks the exact binary gRPC wire language of Xcode's built-in cache plugin, while resolving hidden /tmp -> /private/tmp symlinks upfront so cache keys match 100% across every teammate's Mac and CI server.",
      noteKo: "Xcode 내장 캐시 플러그인과 똑같은 언어로 대화하면서, macOS의 숨은 /tmp -> /private/tmp 심볼릭 링크 함정을 미리 풀어내 어느 맥북·CI 서버에서 빌드하든 100% 같은 캐시 지문이 나오게 맞춥니다."
    },
    {
      file: "Sources/HyperDistributedMesh/ActionCoordinatorMesh.swift",
      code: `public distributed actor ActionCoordinator {
    public typealias ActorSystem = ClusterSystem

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
      noteEn: "When a push kicks off UnitTest, UITest, and Archive jobs on 3 runners at the same second, only the first runner compiles each new module while peers wait quietly at 0% CPU — and SignatureCutoffScanner spots body-only Swift edits in 7ms.",
      noteKo: "PR을 올려 서버 3대가 동시에 빌드를 시작해도 1등 서버만 대표로 컴파일하고 나머지는 조용히 기다렸다 받아가며, 함수 안쪽 로그만 바꾼 경우 0.007초 만에 공개 API 불변을 알아채 불필요한 연쇄 재빌드를 막습니다."
    },
    {
      file: "Sources/HyperActoolShim/HyperActoolMain.swift",
      code: `let (actionKey, inputs) = try computeActionKey(
    canonicalTokens: canonicalFlags,
    inputDirs: catalogPaths
)

if let manifest = try await lookupManifest(key: actionKey, client: casClient) {
    for (relPath, casID) in manifest.compiledFiles {
        _ = try await restoreFileFromCAS(casIDBytes: casID, destination: outDir.appending(relPath))
    }
    try buildDependencyInfoBinary(inputs: inputs, outputs: written).write(to: depInfoURL)
    return 0
}`,
      noteEn: "Wraps Xcode's asset and storyboard compilers cleanly: if no image bytes changed, it skips 82.49 seconds of single-core PNG packing and zero-copy clones the finished Assets.car out of CAS in 1.12 seconds.",
      noteKo: "코드 컴파일 뒤에 숨어 있던 아이콘·이미지 압축(actool)과 스토리보드 변환을 가로채서, 바뀐 그림이 없으면 82.49초 걸리던 재압축을 건너뛰고 완성된 Assets.car를 1.12초 만에 금고에서 바로 꺼내 놓습니다."
    },
    {
      file: "Sources/HyperHostGovernor/HostResourceGovernor.swift",
      code: `public actor HostResourceGovernor {
    public func acquireSlot(request: SlotLeaseRequest) -> SlotLeaseResponse {
        let hw = MacHardwareTelemetry.sample() // sysctl P/E cores + Mach host_statistics64
        let baseSlots = hw.performanceCores + Int(ceil(Double(hw.efficiencyCores) * 0.65))
        let ramSafeCap = max(2, hw.availableMemoryMB / 550)
        let hostPool = min(Int(Double(baseSlots) * thermalFactor(hw.thermalState)), ramSafeCap)

        let perBuildJobs = max(2, Int(ceil(Double(hostPool) * 1.25)) / (activeLeases.count + 1))
        return grantLease(assignedJobs: perBuildJobs)
    }
}`,
      noteEn: "Checks real free Unified Memory, P/E core counts, and heat before each build so 3 concurrent CI jobs never swap SSD, paired with Read/Write token separation and automatic L1 SSD -> L3 NAS disk cleanup.",
      noteKo: "새 빌드가 들어올 때마다 남은 메모리와 P/E 코어, 온도를 먼저 확인해 3개를 동시에 돌려도 스왑이 터지지 않게 조절하며, 쓰기/읽기 열쇠 분리와 오래된 캐시 자동 청소까지 알아서 챙깁니다."
    },
    {
      file: "Sources/HyperMCPServer/MCPServer.swift",
      code: `// 1) Native sourcekit-lsp BSP v2.1 early-cutoff via SignatureCutoffScanner (<7ms):
if let scan = try? SignatureCutoffScanner.scan(path: target.directoryURL),
   preparedSignatureHashes[target.uri] == scan.apiSignatureHashHex {
    return earlyCutoffOK() // Skips downstream target re-prepare on body-only edits
}

// 2) Built-in MCP stdio tools + 99% token-compressed agent build diagnostics:
let report = try await HyperBuildOrchestrator.execute(options) // profile: .agent
return HyperDiagnosticsRenderer.renderAgentSummary(report: report)`,
      noteEn: "Connects every developer surface to one daemon: native Build Server Protocol for VS Code/Cursor/Neovim (preserving IndexStore & Debug incremental builds), zero-touch Xcode Cmd+B proxy, and 6 MCP tools for Claude Code & Codex.",
      noteKo: "VS Code·Cursor·Neovim용 내장 BSP 서버(자동완성 색인 및 증분 디버깅 보존), 프로젝트 수정 0줄 Xcode ⌘B 프록시, 그리고 5만 줄 로그를 30줄 에러·Fix-it으로 줄여주는 에이전트용 MCP 서버가 단일 바이너리에 통합되어 있습니다."
    }
  ];

  const DEPLOY_SNIPPETS = {
    quickstart: `# Install hyperbuild, hyperbuild-actool, hyperbuild-ibtool & hyperbuild-swb-service (v0.5.2)
brew tap froloth/tap
brew install froloth/tap/hyperbuild

# Pre-warm Apple SDK Explicit Modules once, then accelerate both 0%-cache first builds & clean rebuilds!
hyperbuild warmup --platforms macosx,iphonesimulator
hyperbuild build -- \\
  -workspace MyApp.xcworkspace \\
  -scheme MyApp \\
  -destination "generic/platform=iOS Simulator" \\
  build

# Fast-Cold first-build mode (-54.5% on brand-new checkouts; skips dsymutil, AppIntents scan & ld dedup)
hyperbuild build --profile fast --fast-cold --adaptive-threads`,
    hub: `# Dedicated internal Hub with 250 GB L1 NVMe quota, L3 NAS archive, and separated RBAC tokens
/opt/homebrew/bin/hyperbuild daemon \\
  --storage /var/lib/hyperbuild/l1-nvme \\
  --l3-dir /Volumes/CorpNAS/hyperbuild-l3 \\
  --max-size-gb 250 \\
  --read-token "$HYPERBUILD_READ_TOKEN" \\
  --write-token "$HYPERBUILD_WRITE_TOKEN" \\
  --tcp-bind 0.0.0.0:9876 \\
  --cluster-bind 0.0.0.0:9877

# Query live hit rates, LRU evictions, RBAC state, and cluster members
hyperbuild status --hub 127.0.0.1:9876 --token "$HYPERBUILD_READ_TOKEN"`,
    runner: `# Ephemeral multi-slot CI job: ~2.3 ms APFS zero-copy workspace clone + Write-Token sync
SLOT_ID="\${RUNNER_SLOT_ID:-1}"
rm -rf "/private/tmp/ci-slot-\${SLOT_ID}" "/private/tmp/hb-dd/slot-\${SLOT_ID}"
hyperbuild clone-workspace /Users/ci/mirrors/app-base "/private/tmp/ci-slot-\${SLOT_ID}"

cd "/private/tmp/ci-slot-\${SLOT_ID}"
hyperbuild build \\
  --remote-hub ci-cache-hub.internal:9876 \\
  --mode read-write \\
  --token "$HYPERBUILD_WRITE_TOKEN" \\
  --max-size-gb 80 -- \\
  -workspace MyApp.xcworkspace \\
  -scheme MyApp \\
  -derivedDataPath "/private/tmp/hb-dd/slot-\${SLOT_ID}" \\
  CODE_SIGNING_ALLOWED=NO \\
  build`,
    localdev: `# Save Read-Only token in macOS Keychain once (works in Dock-launched Xcode & VS Code!)
hyperbuild auth login --hub ci-cache-hub.internal:9876 --token "$HYPERBUILD_READ_TOKEN"

# Option A: Zero-project-edit global Xcode Cmd+B acceleration + background LaunchAgent
hyperbuild xcode setup --mode global

# Option B: Launch Xcode with SWBBuildService proxy (coordinates RAM/CPU with AI agents)
hyperbuild xcode open MyApp.xcworkspace`,
    agents: `# Bootstrap .hyperbuild.toml, .bsp/hyperbuild.json (sourcekit-lsp), and VS Code / Zed tasks
hyperbuild init --all --hub ci-cache-hub.internal:9876

# Transparent xcodebuild PATH shim for SweetPad, xcodebuild.nvim, Fastlane & Tuist
hyperbuild shim install && export PATH="$HOME/.hyperbuild/shims:$PATH"

# Wire up Claude Code / Codex / Antigravity (.mcp.json + SKILL.md + PreToolUse rewrite hook)
hyperbuild agent setup --claude
hyperbuild build --profile agent --format agent`
  };

  const params = new URLSearchParams(window.location.search);
  const queryLang = params.get("lang");
  let currentLang =
    queryLang === "ko" || queryLang === "en"
      ? queryLang
      : (navigator.language || "").toLowerCase().startsWith("ko")
        ? "ko"
        : "en";
  let currentInstallKey = "brew";
  let currentHeroWorkloadKey = "debug334";
  let currentWorkloadKey = "debug334";
  let currentArchIdx = 0;
  let currentDeployKey = "quickstart";
  let raceAnimFrame = null;

  function applyLanguage(lang) {
    currentLang = lang;
    document.documentElement.lang = lang;
    document.querySelectorAll(".lang-opt").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.lang === lang);
    });
    document.querySelectorAll("[data-en]").forEach((el) => {
      const val = lang === "ko" ? el.getAttribute("data-ko") : el.getAttribute("data-en");
      if (val !== null) {
        el.textContent = val;
      }
    });
    document.querySelectorAll("[data-href-en]").forEach((el) => {
      const url = lang === "ko" ? el.getAttribute("data-href-ko") : el.getAttribute("data-href-en");
      if (url) {
        el.setAttribute("href", url);
      }
    });
    renderHeroTimeboard(false);
    renderArchInspector(currentArchIdx);
    updateCalculator();
  }

  function renderHeroTimeboard(animate) {
    const w = WORKLOADS[currentHeroWorkloadKey];
    const effMulti = w.multi3WallSec / 3;
    const savedSec = w.baselineSec - w.localSec;
    const savedPct = ((savedSec / w.baselineSec) * 100).toFixed(1);
    const speedup = (w.baselineSec / w.localSec).toFixed(2);
    const remotePct = (((w.baselineSec - w.remoteSec) / w.baselineSec) * 100).toFixed(1);
    const multiFactor = ((w.baselineSec * 3) / w.multi3WallSec).toFixed(2);

    document.getElementById("hero-before-val").textContent = w.baselineSec.toFixed(2) + "s";
    document.getElementById("hero-after-val").textContent = w.localSec.toFixed(2) + "s";
    document.getElementById("hero-saved-val").textContent =
      `-${savedSec.toFixed(2)}s (-${savedPct}% \u00b7 ${speedup}x)`;
    document.getElementById("hero-hit-label").textContent = w.hitLabel;

    document.getElementById("delta-remote").textContent = `-${remotePct}%`;
    document.getElementById("delta-local").textContent = `-${savedPct}%`;
    document.getElementById("delta-multi").textContent = `${multiFactor}x`;

    const subRemote = document.getElementById("sub-remote");
    if (subRemote) {
      subRemote.textContent = currentLang === "ko" ? w.remoteNoteKo : w.remoteNoteEn;
    }
    const subMulti = document.getElementById("sub-multi");
    if (subMulti) {
      subMulti.textContent =
        currentLang === "ko"
          ? `1대에서 3건 동시 완주 합산 ${w.multi3WallSec.toFixed(2)}초 (메모리 스왑 0)`
          : `3 clean builds finished together in ${w.multi3WallSec.toFixed(2)}s (0 swap)`;
    }

    const scaleContainer = document.getElementById("tb-scale-ticks");
    if (scaleContainer) {
      const positions = [0, 20, 40, 60, 80, Math.min(96.5, (w.baselineSec / w.scaleMax) * 100)];
      scaleContainer.innerHTML = w.ticks
        .map((label, idx) => `<span style="left: ${positions[idx].toFixed(1)}%">${label}</span>`)
        .join("");
    }

    if (animate) {
      runChronographSweep();
    } else {
      if (raceAnimFrame) cancelAnimationFrame(raceAnimFrame);
      document.getElementById("playhead-clock").textContent = w.baselineSec.toFixed(2) + "s";
      document.getElementById("bar-vanilla").style.width = ((w.baselineSec / w.scaleMax) * 100).toFixed(2) + "%";
      document.getElementById("bar-remote").style.width = ((w.remoteSec / w.scaleMax) * 100).toFixed(2) + "%";
      document.getElementById("bar-local").style.width = ((w.localSec / w.scaleMax) * 100).toFixed(2) + "%";
      document.getElementById("bar-multi").style.width = ((effMulti / w.scaleMax) * 100).toFixed(2) + "%";
      document.getElementById("time-vanilla").textContent = w.baselineSec.toFixed(2) + "s";
      document.getElementById("time-remote").textContent = w.remoteSec.toFixed(2) + "s";
      document.getElementById("time-local").textContent = w.localSec.toFixed(2) + "s";
      document.getElementById("time-multi").textContent = effMulti.toFixed(2) + "s";
    }
  }

  function runChronographSweep() {
    if (raceAnimFrame) cancelAnimationFrame(raceAnimFrame);
    const w = WORKLOADS[currentHeroWorkloadKey];
    const scaleMaxSec = w.scaleMax;
    const endSec = w.baselineSec;
    const targets = [
      { barId: "bar-vanilla", timeId: "time-vanilla", sec: w.baselineSec },
      { barId: "bar-remote", timeId: "time-remote", sec: w.remoteSec },
      { barId: "bar-local", timeId: "time-local", sec: w.localSec },
      { barId: "bar-multi", timeId: "time-multi", sec: w.multi3WallSec / 3 }
    ];

    const playhead = document.getElementById("playhead-line");
    const clockEl = document.getElementById("playhead-clock");
    const rowsContainer = document.getElementById("chrono-rows");
    const durationMs = 2100;
    const start = performance.now();

    if (playhead) {
      playhead.style.display = "block";
    }

    function tick(now) {
      const t = Math.min(1, (now - start) / durationMs);
      const eased = 1 - Math.pow(1 - t, 2.1);
      const simSec = eased * endSec;

      if (clockEl) {
        clockEl.textContent = simSec.toFixed(2) + "s";
      }

      if (playhead && rowsContainer && window.innerWidth > 720) {
        const trackWidth = rowsContainer.clientWidth - 274 - 124;
        if (trackWidth > 0) {
          const px = (simSec / scaleMaxSec) * trackWidth;
          playhead.style.left = px.toFixed(1) + "px";
        }
      }

      targets.forEach((item) => {
        const cur = Math.min(item.sec, simSec);
        const pct = (cur / scaleMaxSec) * 100;
        const barEl = document.getElementById(item.barId);
        const timeEl = document.getElementById(item.timeId);
        if (barEl) barEl.style.width = pct.toFixed(2) + "%";
        if (timeEl) timeEl.textContent = cur.toFixed(2) + "s";
      });

      if (t < 1) {
        raceAnimFrame = requestAnimationFrame(tick);
      } else if (playhead) {
        setTimeout(() => {
          playhead.style.display = "none";
        }, 450);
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

    const multiFactor =
      concurrency === 1
        ? 1.0
        : concurrency === 2
          ? 1.85
          : concurrency === 3
            ? w.localSec / (w.multi3WallSec / 3)
            : 2.05;

    const effectiveSec = w.localSec / multiFactor;
    const savedSecPerBuild = Math.max(0, w.baselineSec - effectiveSec);
    const savedHoursPerDay = (savedSecPerBuild * buildsPerDay) / 3600;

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
    document.getElementById("calc-fleet").textContent = `${vanillaRunners} \u2192 ${hyperRunners} Macs`;
    document.getElementById("calc-jobs").textContent = `-jobs ${jobsPerSlot}`;
    document.getElementById("calc-hit-sub").textContent =
      currentLang === "ko"
        ? `${hostCores}코어 호스트 슬롯당 배분 (적중률 ${w.hitLabel})`
        : `Per slot on ${hostCores}-core host (${w.hitLabel})`;
  }

  function renderArchInspector(idx) {
    currentArchIdx = idx;
    const item = ARCH_LAYERS[idx];
    document.querySelectorAll(".chapter-item").forEach((btn, i) => {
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
      btn.textContent = currentLang === "ko" ? "복사 완료" : "Copied";
      setTimeout(() => {
        btn.classList.remove("copied");
        btn.textContent = original;
      }, 1400);
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    document.querySelectorAll(".lang-opt").forEach((btn) => {
      btn.addEventListener("click", () => applyLanguage(btn.dataset.lang));
    });

    document.querySelectorAll(".cmd-mode").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentInstallKey = tab.dataset.install;
        document.querySelectorAll(".cmd-mode").forEach((t) => t.classList.toggle("active", t === tab));
        document.getElementById("hero-install-cmd").textContent = INSTALL_COMMANDS[currentInstallKey];
      });
    });

    document.getElementById("hero-copy-btn").addEventListener("click", function () {
      copyText(INSTALL_COMMANDS[currentInstallKey], this);
    });

    document.getElementById("replay-race-btn").addEventListener("click", runChronographSweep);

    document.querySelectorAll(".tb-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentHeroWorkloadKey = tab.dataset.heroWk;
        document.querySelectorAll(".tb-tab").forEach((t) => t.classList.toggle("active", t === tab));
        renderHeroTimeboard(true);
      });
    });

    document.querySelectorAll(".wk-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentWorkloadKey = tab.dataset.workload;
        document.querySelectorAll(".wk-tab").forEach((t) => t.classList.toggle("active", t === tab));
        updateCalculator();
      });
    });

    document.getElementById("builds-slider").addEventListener("input", updateCalculator);
    document.getElementById("slots-slider").addEventListener("input", updateCalculator);

    document.querySelectorAll(".chapter-item").forEach((node, idx) => {
      node.addEventListener("click", () => renderArchInspector(idx));
    });

    document.querySelectorAll(".manual-tab").forEach((tab) => {
      tab.addEventListener("click", () => {
        currentDeployKey = tab.dataset.deploy;
        document.querySelectorAll(".manual-tab").forEach((t) => t.classList.toggle("active", t === tab));
        document.getElementById("deploy-code").textContent = DEPLOY_SNIPPETS[currentDeployKey];
      });
    });

    document.getElementById("deploy-copy-btn").addEventListener("click", function () {
      copyText(DEPLOY_SNIPPETS[currentDeployKey], this);
    });

    document.getElementById("deploy-code").textContent = DEPLOY_SNIPPETS[currentDeployKey];
    applyLanguage(currentLang);
    runChronographSweep();
  });
})();
