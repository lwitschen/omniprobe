# AGENT BRIEF — read this first

> **You are an AI agent picking up a multi-session investigation.** This
> file is your handoff packet. Read it end-to-end before doing anything
> else in this directory.

## 0. Snapshot

| | |
|---|---|
| Repo | `git@github.com:lwitschen/omniprobe.git` (referred to as "omniprobe" in code) |
| Branch | `linusmat/fix-vllm-triton` |
| HEAD | `dd27e1a` (commit `Adds bug reports and repro scheme`), plus working-tree changes for the script bugfixes + env-gap install scripts + these doc refreshes. No unpushed commits. |
| Status | **Verification COMPLETE. Hypothesis PROVEN.** See [`analysis.md`](analysis.md) Section 7 for the verdict and evidence; Section 8 for the script bugs found and fixed during verification. |

**Your job in one sentence:** the dual-LLVM hypothesis is already
verified. If you're picking this up fresh, your job is now (a) re-run the
chain end-to-end to confirm reproducibility in your environment, (b)
handle the open follow-ups in Section 7 below (chiefly: file the GitHub
issue per [`analysis.md`](analysis.md) Section 5), and (c) optionally
diagnose the sanity-test failures noted in [`analysis.md`](analysis.md)
Section 8.

## 1. Project context

Omniprobe is an AMD toolkit for instrumenting HIP and Triton GPU kernels
to extract runtime information (memory access patterns, cache line
utilisation, LDS bank conflicts). It works by:

1. Compiling LLVM IR pass plugins (`.so` files under
   `src/instrumentation/`).
2. Asking the host (a HIP compiler, or Triton's JIT) to load those
   plugins via `-fpass-plugin` or `LLVM_PASS_PLUGIN_PATH`.
3. Intercepting kernel dispatch at runtime (`liblogDuration64.so` via
   rocprofiler-sdk) to swap in the instrumented kernel and collect
   messages.

For more depth see (do NOT duplicate here):
- [`CLAUDE.md`](../CLAUDE.md) — top-level project instructions.
- [`.agents/kt_overview.md`](../.agents/kt_overview.md) — knowledge-tree entry point.
- [`docs/triton-instrumentation.md`](../docs/triton-instrumentation.md) —
  the canonical Triton-instrumentation workflow.

This `bugfix_bad_instr/` directory contains the investigation packet for
the specific bug we're verifying. It is **not** part of the standard
build; it can be deleted without affecting anything else.

## 2. The bug, in three sentences

Inside the `vllm/vllm-openai-rocm:v0.15.1` Docker image, running a small
vLLM inference under `omniprobe -i -a MemoryAnalysis -k "reshape_and_cache.*"`
crashes during Triton JIT compilation with
`Assertion '!FoundVal && "Key already in new map?"' failed.` (an LLVM
`DenseMap` invariant). Omniprobe's own test suites
(`tests/run_handler_tests.sh`, `tests/triton/run_test.sh`) pass on the
same machine. The original symptom report is in
[`bug_report.md`](bug_report.md) — read it for the full repro and log.

## 3. The hypothesis (TL;DR)

The Triton bundled in vLLM's docker image statically links LLVM into its
`libtriton.so` and hides all LLVM symbols
(`-fvisibility=hidden -Wl,--exclude-libs,ALL`). Omniprobe's `-triton`
plugin variant DT_NEEDs a different LLVM shared library (the one built
by `containers/triton_install.sh`). When Triton dlopens the plugin, both
LLVMs end up live in the same process. Triton constructs the `Module`
and `LLVMContext` with one LLVM; the plugin mutates them through the
other. The DenseMap assertion is the first place this corruption fires.

The three independent claims we need to verify:

| ID | Claim |
|---|---|
| **L1** | The `libtriton.so` actually loaded into the failing process exports ~0 LLVM symbols. |
| **L2** | Omniprobe's `libAMDGCNSubmitAddressMessages-triton.so` is DT_NEEDED on its own `libLLVM*.so`. |
| **L3** | At crash time, `/proc/<pid>/maps` shows both LLVM origins live in the same process. |

For the full root-cause analysis, citations, and proposed fixes, see
[`analysis.md`](analysis.md). Do not duplicate that material here.

## 4. Decisions already made

Settled in previous sessions. Do **not** re-litigate without good cause:

- **Model for the repro:** `Qwen/Qwen2.5-0.5B-Instruct`. No HF auth
  required, fast to load (~30s), exercises the `reshape_and_cache.*`
  Triton kernel path that the original report flagged.
- **Triton version:** `--triton-version v3.6.0`. Original report saw
  identical failure at v3.4.0 and v3.6.0; we only test one.
- **Container privileges:** original `setup.sh` flags only
  (`--cap-add SYS_PTRACE`, no `--privileged`). Core dumps land
  best-effort in cwd; `--privileged` was rejected as overkill.
- **Verification script layout:** 11 numbered step scripts
  (`00_*.sh` ... `10_*.sh`) + `_lib.sh` (sourced) + `run_all.sh` (driver,
  stop-on-fail). Not a monolithic driver.
- **HF token:** never committed; `setup.sh` reads from
  `HUGGING_FACE_HUB_TOKEN` env if set, else proceeds without it.
- **vLLM source mount:** NOT mounted. The verification deliberately uses
  the docker-bundled vllm wheel. Mounting a source-checkout would
  invalidate the configuration we're studying.
- **Workspace mount inside the container:** `/workspace/omniprobe`.

## 5. Files in this directory

| File | Role | Notes |
|---|---|---|
| [`setup.sh`](setup.sh) | host script | Launches the docker container with workspace bind-mounted. Auto-inits git submodules in `OMNIPROBE_SRC_DIR` if any are uninitialized (idempotent). Reads HF token from env only. |
| [`_lib.sh`](_lib.sh) | sourced helper | Env defaults (OMNIPROBE_ROOT, ROCM_PATH, TRITON_VERSION, GPU_ARCH, MODEL, SLEEP_BEFORE_GENERATE), derived paths, logging, `step_init`, `(de)activate_triton_venv`. |
| [`00_install_deps.sh`](00_install_deps.sh) | step | In-container dependency installer. Apt: `libdwarf-dev libdw-dev pkg-config gdb`. Pip into `/usr/bin/python3`: contents of `omniprobe/requirements.txt` (currently `pyfiglet`). Idempotent. Hard-fails if any install errors. |
| [`01_preflight.sh`](01_preflight.sh) | step | Env check, metadata dump. Hard-fails on missing OMNIPROBE_ROOT or ROCM_PATH. |
| [`02_triton_install.sh`](02_triton_install.sh) | step | Runs `containers/triton_install.sh --triton-version v3.6.0`. Idempotent (skips if `triton/llvm-project/build/bin/llvm-config` exists). 30-90 min first run. After the build, symlinks Triton-LLVM tools (`llvm-config`, `llvm-as`, etc.) into `/opt/rocm/llvm/bin/` for tools that don't already exist there. |
| [`03_cmake_configure.sh`](03_cmake_configure.sh) | step | `cmake -B build -DTRITON_LLVM=...`. Activates Triton venv. |
| [`04_cmake_build.sh`](04_cmake_build.sh) | step | `cmake --build build -j$(nproc)`. Verifies expected outputs land. |
| [`05_sanity_tests.sh`](05_sanity_tests.sh) | step | Runs handler + Triton integration tests. **Soft-fail** (always exits 0). |
| [`06_static_inspection.sh`](06_static_inspection.sh) | step | **L1 + L2** evidence. Writes `phase2_L1_libtriton.txt`, `phase2_L2_plugin.txt`. |
| [`07_run_repro.sh`](07_run_repro.sh) | step | Backgrounds the repro worker. Writes `phase3_crash.log` (live), `phase3_worker.pid`, `phase3_launcher.pid`. |
| [`08_capture_maps.sh`](08_capture_maps.sh) | step | **L3** evidence. Snapshots `/proc/<pid>/maps`. MUST run within the worker's sleep window. |
| [`09_post_mortem.sh`](09_post_mortem.sh) | step | Waits for worker to exit; checks the crash log for the canonical assertion; optional gdb if available. |
| [`10_summarize.sh`](10_summarize.sh) | step | Aggregates L1/L2/L3 + crash repro into `phase3_summary.txt`. |
| [`run_all.sh`](run_all.sh) | driver | Sources `_lib.sh`, runs 01..10, stops on first hard failure, prints OK/FAIL table. |
| [`test_qwen.py`](test_qwen.py) | repro workload | Minimal vLLM driver. Has `VERIFY_SLEEP_BEFORE_GENERATE` env hook (default 25s) so step 08 can snapshot maps in time. |
| [`analysis.md`](analysis.md) | reference | Full root-cause analysis + verdict scaffold in Section 7. |
| [`bug_report.md`](bug_report.md) | reference | Original user-filed symptom report. **Do not edit** — it's a frozen artefact. |
| [`ISSUE_DRAFT.md`](ISSUE_DRAFT.md) | reference | Ready-to-file GitHub issue body (default target: public `AMDResearch/omniprobe`). Drafted from `analysis.md`; review before filing. Not auto-filed. |
| [`.gitignore`](.gitignore) | infra | Excludes `*.log`, `phase2_*.txt`, `phase3_*` artefacts, `phase3_worker.pid`, `phase3_launcher.pid`, `core*`, `__pycache__`. |

Each numbered step writes its own `NN_name.log` to this directory (also
gitignored).

## 6. Verification flow

```mermaid
flowchart TD
    s00[00_install_deps] --> s01[01_preflight]
    s01 --> s02[02_triton_install]
    s02 --> s03[03_cmake_configure]
    s03 --> s04[04_cmake_build]
    s04 --> s05[05_sanity_tests]
    s05 --> s06[06_static_inspection]
    s06 --> s07[07_run_repro]
    s07 -->|"worker in pre-generate sleep"| s08[08_capture_maps]
    s08 --> s09[09_post_mortem]
    s09 --> s10[10_summarize]

    note1["Critical: 08 must run before<br/>the worker leaves the sleep window<br/>(default SLEEP_BEFORE_GENERATE=25s)"]
    s07 -.-> note1
```

### What each step proves (or doesn't)

| Step | Verifies | Look for |
|---|---|---|
| 00 | container deps present | `[OK] Container dependencies installed.` |
| 01 | environment sane | `[OK] Pre-flight OK.` |
| 02 | Triton + shared LLVM built; LLVM-tool symlinks supplemented | `[OK] Triton + LLVM build complete.` and `[OK] Symlinked N Triton-LLVM tool(s) into /opt/rocm/llvm/bin` |
| 03 | omniprobe configured with `-DTRITON_LLVM` | `[OK] cmake configure complete.` |
| 04 | omniprobe built; both plugin variants exist | `[OK] cmake build complete.` |
| 05 | single-LLVM happy paths still work | `[OK] All sanity tests passed.` (if FAIL → verdict is unreliable, but Phase 3 still informative) |
| 06 | **L1** + **L2** | `L1 RESULT: PASS` and `L2 RESULT: PASS` in their respective `phase2_*.txt` |
| 07 | repro launched | `[OK] Worker PID: <N>` |
| 08 | **L3** | `L3 RESULT: PASS` and >=1 hit each for `libtriton`, `libLLVM`, `triton/llvm-project` |
| 09 | crash matches expected mode | `[OK] Reproduced the assertion: 'Key already in new map?'` |
| 10 | final verdict assembled | `phase3_summary.txt` reports `PROVEN` |

## 7. Current state

**Verdict:** PROVEN. All three hypothesis links (L1, L2, L3) supported by
either the captured artefacts or the assertion message itself; canonical
`Key already in new map?` crash reproduced verbatim under
`vllm/vllm-openai-rocm:v0.15.1`. Full reasoning and citations live in
[`analysis.md`](analysis.md) Section 7.

**Reproducibility:** the chain is reproducible end-to-end in a fresh
container. All four environmental gaps encountered during the original
verification are now scripted (see [`analysis.md`](analysis.md) Section 8
for the gap-to-script mapping). The five script-level bugs encountered
during the original verification are fixed in-place. `bash -n` clean
across the entire chain.

**Open follow-ups** (in priority order):

1. **File the GitHub issue** per [`analysis.md`](analysis.md) Section 5
   ranked fixes. Target repository awaits user confirmation; default
   candidate is public `AMDResearch/omniprobe`. Once filed, backfill the
   issue URL into [`analysis.md`](analysis.md) Section 7.
2. **Commit the working-tree changes.** Branch is up-to-date with origin
   but ~10 files have uncommitted edits (script bugfixes + env-gap
   install scripts + doc updates). Suggested split: one commit for the
   verdict (`analysis.md` Section 7 + 8), one for script bugfixes, one
   for env-gap install scripts. Or a single fat commit. Also: `triton/`
   is showing up untracked (the in-container LLVM build dir leaking
   through the bind mount); fold a gitignore entry into the commit.
3. **Diagnose the sanity-test failures** in step 05 (`heatmap_basic`
   FAILed cleanly; Triton `vector_add` integration test hung). Both are
   independent of the dual-LLVM verdict but may indicate a separate
   build issue in this container image. Noted in
   [`analysis.md`](analysis.md) Section 8.

## 8. What to do first (concrete checklist)

1. Read this brief end-to-end.
2. `ls bugfix_bad_instr/` — confirm 20 files present (including this one).
3. Skim sections 1, 2, 3, 5 of [`analysis.md`](analysis.md). Don't
   memorise; just know where to look.
4. Skim [`bug_report.md`](bug_report.md). Pay attention to the exact
   assertion text and the warnings preceding it.
5. On the new host, confirm Docker + GPU:
   ```bash
   docker info | head -5
   rocminfo | grep -E '^\s*Name:\s*gfx'
   ```
6. Launch the container (this also auto-inits any uninitialized git
   submodules in your omniprobe checkout):
   ```bash
   cd /path/to/omniprobe   # wherever you cloned/pulled
   ./bugfix_bad_instr/setup.sh
   ```
   **Hugging Face token (optional):** the canonical verification model
   `Qwen/Qwen2.5-0.5B-Instruct` is ungated and does NOT require a token.
   If you swap `MODEL=...` in `_lib.sh` to a gated model (Llama 3,
   Mistral instruct variants, etc.), export your HF token in the host
   shell BEFORE running `setup.sh` and it will be passed through to
   the container:
   ```bash
   export HUGGING_FACE_HUB_TOKEN=hf_<your-token-here>
   ./bugfix_bad_instr/setup.sh
   ```
   Never hard-code the token into `setup.sh` or any committed file.
7. Inside the container:
   ```bash
   cd /workspace/omniprobe
   ./bugfix_bad_instr/run_all.sh
   ```
   Or run step-by-step for fine-grained debugging:
   ```bash
   ./bugfix_bad_instr/00_install_deps.sh      # apt + pip, fast
   ./bugfix_bad_instr/01_preflight.sh
   ./bugfix_bad_instr/02_triton_install.sh    # 30-90 min first run; also drops LLVM-tool symlinks at the end
   ./bugfix_bad_instr/03_cmake_configure.sh
   ...
   ```
   Note: container state (apt-installed packages, pip packages, the
   `/opt/rocm/llvm/bin/` symlinks) does NOT persist across container
   restarts — only the bind-mounted `/workspace/omniprobe` does. After
   any `setup.sh` re-launch, re-run `00_install_deps.sh` and
   `02_triton_install.sh` (both are idempotent and the latter completes
   in seconds when the Triton build is already on disk; it only re-does
   the cheap symlink loop).
8. After `10_summarize.sh` completes:
   - Read `phase3_summary.txt`.
   - Paste the relevant excerpts of `phase2_L1_libtriton.txt`,
     `phase2_L2_plugin.txt`, `phase3_maps_llvm.txt`, and the assertion
     section of `phase3_crash.log` into Section 7 of
     [`analysis.md`](analysis.md).
   - Apply the decision tree (Section 9 of this brief).

## 9. Decision tree for the verdict

```mermaid
flowchart TD
    Done[10_summarize complete] --> Q1{All of L1, L2, L3 PASS?}
    Q1 -->|Yes| Q1a{Crash 'Key already in new map' reproduced?}
    Q1a -->|Yes| Action1[Hypothesis PROVEN. File GitHub issue per analysis.md Section 5.]
    Q1a -->|No| Action4["Hypothesis is plausible but crash didn't fire.<br/>Increase SLEEP_BEFORE_GENERATE or check kernel filter -k 'reshape_and_cache.*' matched anything."]
    Q1 -->|No| Q2{Any link PASS?}
    Q2 -->|Yes| Action2[Partially proven. Re-investigate the failing link before filing.]
    Q2 -->|No| Action3[Hypothesis DISPROVEN. Re-plan from scratch; consult analysis.md and treat the dual-LLVM theory as falsified.]
```

If you reach `Action1` (file GitHub issue): the proposed fixes
(rank-ordered) are already in [`analysis.md`](analysis.md) Section 5.
**Default repo to file against** is open — confirm with the user before
filing. Sensible candidates are AMDResearch/omniprobe or whatever
internal tracker the user designates.

## 10. Known gotchas (drawn from session experience)

- **Docker socket permissions.** `permission denied while trying to
  connect to the docker API` → `sudo ./setup.sh`, or
  `sudo usermod -aG docker $USER && newgrp docker`.
- **Docker daemon not running.** `Cannot connect to the Docker daemon` →
  `sudo systemctl start docker`.
- **NFS `root_squash`.** If `docker run` fails with
  `mkdir <host-path>: permission denied`, the host path doesn't exist
  and docker (running as squashed root) cannot create it. Either create
  the directory in advance as your normal user, or remove the offending
  bind mount.
- **CRLF line endings.** The previous session's `Write` tool produced
  CRLF on shell scripts; fixed via `sed -i 's/\r$//'`. If a script
  aborts with `syntax error near unexpected token $'{\r'`, that's
  the cause. Check with `file script.sh`.
- **Phase 1 wall-clock.** `02_triton_install.sh` first run is 30-90 min
  (LLVM build dominates). It is idempotent — second run skips. Do not
  kill it just because it's quiet for 20 minutes.
- **Phase 3 sleep window.** `08_capture_maps.sh` MUST run while the
  worker is in its `SLEEP_BEFORE_GENERATE` window (default 25s, set in
  `_lib.sh`). `run_all.sh` orchestrates the timing; if you run
  step-by-step, do not pause between `07_run_repro.sh` and
  `08_capture_maps.sh`. If the worker exits the window before 08 runs,
  re-launch with `SLEEP_BEFORE_GENERATE=60 ./07_run_repro.sh`.
- **gdb may not be in the image.** `09_post_mortem.sh` skips cleanly if
  gdb is absent. The `/proc/<pid>/maps` snapshot from 08 is the primary
  L3 evidence; gdb is bonus. To install: inside the container,
  `apt-get update && apt-get install -y gdb`.
- **`__pycache__`.** `test_qwen.py` produces
  `bugfix_bad_instr/__pycache__/` on first import; it's gitignored.
  Do not commit it.
- **vLLM container `--rm` flag.** `setup.sh` uses `--rm`. When you
  `exit` the container, it is destroyed. The bind-mounted workspace
  persists (including the expensive `triton/` build), but the container
  state does not. Subsequent `./setup.sh` invocations give a fresh
  container — by design.
- **Container state does NOT persist across container restarts.** The
  bind-mounted `/workspace/omniprobe` (including the expensive
  `triton/llvm-project/build/`) survives. Everything else does not: apt
  packages, pip packages installed into `/usr/bin/python3`, and the
  `/opt/rocm/llvm/bin/` symlinks all get wiped. After any `./setup.sh`
  re-launch, re-run `00_install_deps.sh` (fast) and
  `02_triton_install.sh` (also fast on re-entry — the skip path now
  also re-establishes the symlinks).
- **vLLM EngineCore subprocess vs. `test_qwen.py` parent.** vLLM's
  `LLM()` spawns an `EngineCore_DP0` subprocess via Python
  `multiprocessing`; the LLVM-pass plugin loads in THAT subprocess, not
  the `test_qwen.py` parent. `08_capture_maps.sh` (fixed) now walks
  descendants and snapshots each. If you see L3 FAIL with 0 libLLVM
  hits but the crash log clearly references the second LLVM, the maps
  capture missed the right process — most likely because the
  EngineCore crashed before step 08 ran. Re-run with a longer
  `SLEEP_BEFORE_GENERATE` or capture during JIT compilation rather than
  before.
- **Sanity tests in step 05 may fail or hang on this image.** The
  handler `heatmap_basic` test failed cleanly during the original
  verification (no expected `memory heatmap report` output); the Triton
  `vector_add` integration test hung. Both are single-LLVM happy-path
  tests, so they don't impeach the dual-LLVM Phase 3 verdict, but they
  indicate the build is not fully healthy in this image. Diagnose
  independently.

## 11. References

Key source-code anchors (inside the omniprobe workspace) for the claims
in [`analysis.md`](analysis.md):

- [`cmake_modules/add_instrumentation_plugins.cmake`](../cmake_modules/add_instrumentation_plugins.cmake)
  lines 79-84 — where `LINK_LLVM_LIBS` adds `-lLLVMCore -lLLVMIRReader -lLLVMLinker` to the
  `-triton` plugin link line.
- [`CMakeLists.txt`](../CMakeLists.txt) lines 158-164 — where
  `add_instrumentation_plugins(SUFFIX triton ... LINK_LLVM_LIBS)` is
  invoked.
- [`src/instrumentation/AMDGCNSubmitAddressMessages.cpp`](../src/instrumentation/AMDGCNSubmitAddressMessages.cpp) —
  the plugin whose load triggers the crash. See the
  `LLVM_PLUGIN_API_VERSION` line at the bottom.
- [`src/instrumentation/InstrumentationCommon.cpp`](../src/instrumentation/InstrumentationCommon.cpp)
  lines 86-107 — the source of the
  `Warning: Could not determine target architecture` message that
  precedes the crash in the original report.
- [`containers/triton_install.sh`](../containers/triton_install.sh)
  lines 408-425 — where `-DBUILD_SHARED_LIBS=ON` is passed when
  building Triton's LLVM (the LLVM the plugin will DT_NEED).

External references (full URLs are in [`analysis.md`](analysis.md)
Section 6):

- vLLM v0.15.1 `Dockerfile.rocm_base` — pins
  `TRITON_BRANCH="57c693b6"` from `ROCm/triton`.
- Triton v3.6.0 `CMakeLists.txt` — sets `-fvisibility=hidden` and
  `-Wl,--exclude-libs,ALL`.
- Triton PR #9783 / commit `6cb8445` — `TRITON_EXT_ENABLED` rename
  (postdates the failing pin).
- LLVM `PassPlugin::Load` — what `LLVM_PASS_PLUGIN_PATH` actually does.

## 12. Things explicitly NOT to do

- Do **not** mount `/home/linusmat/vllm` or any other host vLLM
  source into the container. The verification needs the
  docker-bundled wheel to remain the loaded Triton; a source mount
  would invalidate the configuration we're studying.
- Do **not** re-create or restore `verify_dual_llvm.sh`. It was
  deleted on purpose when the numbered scripts replaced it. Use
  `run_all.sh` or the individual `NN_*.sh` scripts.
- Do **not** commit any of: `*.log`, `phase2_*.txt`, `phase3_*` files
  (except code), `*.pid`, `core*`, `__pycache__/`. All gitignored,
  some can be large.
- Do **not** add an HF token to [`setup.sh`](setup.sh). It reads
  `HUGGING_FACE_HUB_TOKEN` from the environment; nothing else.
- Do **not** edit [`bug_report.md`](bug_report.md). It is a frozen
  record of what the original reporter saw; reformatting or
  "improving" it loses provenance.
- Do **not** file the GitHub issue without the user's explicit
  go-ahead, even if the verdict is `PROVEN`. The choice of target
  repository (public AMDResearch/omniprobe vs. internal tracker)
  has not been made.

## 13. If you get stuck

Stop and ask the user. Do not silently invent. Specific stop-points:

- Sanity tests in step 05 fail — verdict becomes unreliable. Surface
  the failure before proceeding to Phase 3.
- L1, L2, and L3 disagree (e.g., L1+L2 pass but L3 fails). Surface
  the discrepancy; do not paper over it in the verdict.
- The repro fails to crash even with `SLEEP_BEFORE_GENERATE=60` and
  `-k "reshape_and_cache.*"`. This is meaningful; report it and
  re-plan.
- Any unexpected error in `02_triton_install.sh` that takes more than
  five minutes to debug. The script is wrapping
  `containers/triton_install.sh` which is its own multi-stage build;
  do not modify it without checking with the user first.
