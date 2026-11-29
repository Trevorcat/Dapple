# Unified Pipeline Audit Work Plan

> **For agentic workers:** The complete audit report was delivered before product implementation. Execute the active Goal's evidence-backed implementation phase one causal change at a time; preserve the audit baselines and do not treat partial optimizations as Goal completion.

**Goal:** Establish how every photography entry point actually uses CPU, GPU, caches and memory transfers, then propose measured fixes within the existing backend.

**Architecture:** Audit the existing DecoderRegistry, mosaic/demosaic nodes, EngineSession, CPU/GPU executors, HAL, source stores and merge entry points. Distinguish a shared API from shared initialization, execution, resources and residency. Do not introduce a second processing framework or assume that all work should execute on one processor.

**Tech Stack:** Flutter, Android emulator/x86_64, C++ core, LibRaw, OpenCV, existing Vulkan/GLES HAL and native test harnesses.

## Active Goal binding and completion checklist

This is the execution and acceptance plan for the active Goal in chat `01a1cb1d-ff2d-79c0-85eb-c41fb7e396d1`. The user has updated the actual Goal objective with the full eight-stage scope. Its authoritative text was read back through `get_goal`; this file supports execution and does not replace the Goal. Keep the full objective active through audit, report delivery, warranted optimization and regression verification.

- [x] Establish reproducible baseline and functioning emulator (Android 35 x86_64, WHPX, host RTX 4090 Vulkan; exact APK/library identity recorded).
- [x] Audit actual CPU/GPU execution and existing capability reuse for the complete unified pipeline (source coverage distinguished from runtime fixture coverage).
- [x] Audit buffer ownership, repeated conversion/copies, GPU upload/readback and residency (unmeasured full transfer counters explicitly listed).
- [x] Complete a separate HDR performance investigation with stage timings, CPU/GPU/threading, memory, transfers and correctness evidence; baseline failures retained.
- [x] Complete a separate focus-stack performance investigation with the same evidence, and examine the historical 77/90-second comparison without assuming causality.
- [x] Complete a separate panorama performance investigation with the same evidence, including retained full-resolution inputs and feature/solver/warp/seam/multi-band stages; per-substage wall instrumentation gaps listed.
- [x] Deliver the complete source-linked audit report and ordered minimal reuse/fix plan before product implementation (`docs/engine/unified-pipeline-audit-2026-11-29.md`, linked in user-facing commentary before first production change).
- [ ] Only then implement supported changes within existing infrastructure and verify correctness, resources and repeated paired end-to-end measurements. Label emulator limitations and remaining device-only checks explicitly.

## Current state and boundaries

- Existing camera/library/editor features remain the regression scope: FTP/password/reconciliation, collections, selection/deletion, manual/arrival auto policy, preview continuity, layout/motion, focus/HDR/panorama tools.
- First Sony tile + embedded-preview handoff optimization was installed and measured. The later unproven row-loop/checkpoint candidate was archived and reverted; the restored sources were built and exercised on the emulator. Do not reintroduce that candidate as an assumed optimization.
- HDR base median/registration/keypoint cache changes have since passed isolated old/new paired measurement and full-float/report parity; the original-HDR baseline remains archived separately. They are accepted in the current worktree but have not been installed on the absent phone.
- HDR moving-object and panorama synthetic tests have failures reproduced with original HDR/panorama objects. Track these explicitly; do not change thresholds to manufacture a pass.
- No new GPU fusion implementation has been delivered. Direct-merge demosaic initialization and atomic registration have been corrected and verified with the actual shared-library path. Frame-prefetch work is isolated under `codex/frame-prefetch`; format routing and shared memory admission must remain explicit.
- The phone is leaving the workspace. Do not depend on it for tests, installs or logs. Emulator measurements must not be presented as Find N5 performance or Sony-camera interoperability evidence.
- Keep the separate material/light interaction prototype and formal design philosophy out of this backend change.
- Preserve all unrelated dirty work, original photographs and excluded-library choices. No reset, uninstall, automatic commit or push.

## Stage 1 — Freeze a reproducible baseline and prepare the emulator

Files/surfaces: existing working tree, `tools/_dl/candidate-row-loops-archive`, `scripts/env.ps1`, `app/android/app/build.gradle.kts`, Android SDK/AVD configuration.

- [ ] Record the current change inventory and distinguish installed, reverted, unshipped and unresolved items.
- [ ] Isolate unshipped HDR cache candidates without overwriting the dirty workspace. Record source/archive identity, actual native optimization flags from `build.ninja`, and the native-library SHA inside each APK; the Flutter profile label alone is insufficient provenance.
- [ ] Complete compilation/regression verification of the reverted focus path without installing anything on the departing phone.
- [ ] Inventory SDK/emulator components and existing AVDs. The current SDK path has no `emulator/emulator.exe`; install the required component/system image if not present elsewhere.
- [ ] Use the existing `dapple.x86` / `dapple.abis` configuration for x86_64 rather than changing production ABI policy.
- [ ] Create/launch a compatible AVD, label host-GPU versus software rendering, and verify which native backends and libraries really load.
- [ ] Preserve reference inputs/output contracts and record build type, ABI, GPU backend, image count/size, alignment, auto policy and cache state for each test.

Output: baseline manifest, reproducible emulator launch/build instructions and a list of device-only verification gaps.

## Stage 2 — Trace actual paths for every entry point

Read: `core/src/capi/{open,merge,export,frame}.cpp` and actual neighboring entry points, `core/src/decoders/*`, `core/engine/nodes/demosaic/*`, `core/engine/exec/*`, `core/engine/hal/*`, `core/src/{focus,hdr,pano,merge_io}.cpp`, and their Dart callers.

- [ ] Trace import/preview, full editor open, zoom/region, export, focus, HDR and panorama from Dart through C API to actual backend calls.
- [ ] Trace shared video/live entry points where they use the same executors/resources; identify boundaries without redesigning those features.
- [ ] Separate file parsing/decompression, reconstruction, white balance/color conversion, resize/geometry, analysis, rendering, fusion and encoding.
- [ ] Cover Bayer, Fuji X-Trans, current Sony linear YCC, DNG and ordinary display-referred formats; record exceptions and fallbacks.
- [ ] Derive the complete format/operation inventory from DecoderRegistry and platform implementations, including probe, embedded preview, Sony ARW2 versus YCC, monochrome/sRAW, mosaic/linear/JXL DNG and platform image conversions. Mark unsupported paths explicitly rather than treating a format name as a single implementation.
- [ ] Compare cold-start direct-merge with open-editor-then-merge. Verify backend installation instead of assuming prior editor initialization.
- [ ] Audit GPU capability verdicts, force switches, failure fallbacks, cancellation, priority and cache invalidation.
- [ ] Verify whether demosaic and render actually share devices/contexts; the demosaic implementation currently documents a separate device.

Output: source-linked call graphs and a matrix of entry point × format × stage × actual CPU/GPU choice × fallback reason. Mark code facts, runtime observations and unverified hypotheses separately.

## Stage 3 — Audit buffer ownership and transfers

Read: source/mosaic/session/result caches, `gpu_core.cpp`, GPU upload/convert/readback, demosaic buffers, OpenCV adapters and merge intermediates.

- [ ] Track each important buffer's owner, format, dimensions, byte count, lifetime and consumers.
- [ ] Count CPU-to-CPU copies, integer/float conversions, RGB/RGBA packing, upload, GPU-local copy, readback and re-upload separately.
- [ ] Check full-frame versus tile/region execution, intermediate retention, duplicate preview/anchor work and cache reuse across entries.
- [ ] Classify each transfer as necessary, avoidable or unresolved, with source evidence and estimated/measured bytes.
- [ ] Audit memory budgets and active allocations, not merely free-pool cache limits; inspect panorama's retained full-resolution inputs.
- [ ] Preserve signed linear RGB, highlight headroom, orientation/crop, metadata and auto-policy contracts when evaluating alternatives.

Output: buffer-lifetime/transfer diagram and ranked duplication list. Do not call a GPU transfer a bottleneck when the observed path never executes it.

## Stage 4 — Validate and measure before proposing changes

The following are three separate required investigations, not optional examples under a generic profiling task:

- [ ] **HDR:** RAW and JPEG paths; load/decompress/color/resize, registration/base-feature reuse, deghost/weights, fusion and output; retained frame stack and common GPU/CPU capabilities.
- [ ] **Focus:** load/decompress/color/resize, alignment, guide/focus weighting, pyramid construction, accumulation/reconstruction and output; scheduling overhead and bounded overlap; historical timing provenance.
- [ ] **Panorama:** load, features, matching, camera estimation, projection/warp, exposure/seams, multi-band blending and output; input/scratch residency and canvas/output-size planning.

- [ ] Run existing functional, color, cancellation, collection and merge regressions on supported host/emulator targets.
- [ ] Reproduce and classify the existing HDR/panorama failures independently of optimization candidates.
- [ ] Exercise cold/warm cache and direct/editor-first entry sequences with explicit backend observations.
- [ ] Identify the exact library instance under observation. App-loaded shared libraries and static/dynamic mixed-link checkers can hold separate ThreadPools, backend registrations, contexts and GPU verdicts; never infer App sharing from an accidentally duplicated test-tool instance.
- [ ] Where existing diagnostics are insufficient, first report the missing observation; add only scoped instrumentation, without changing algorithms or scheduling.
- [ ] Record end-to-end wall time, CPU time, stage timings, allocation/transfer bytes and peak memory; for GPU paths separately record upload, dispatch, wait and readback.
- [ ] Use repeated paired/interleaved comparisons with fixed inputs/options. Report distributions and differences, not a best run or thread count alone.
- [ ] Treat emulator/SwiftShader runs as path/correctness/resource evidence. Retain actual-phone benchmarks as historical evidence with their limitations, not interchangeable results.

Output: evidence-backed bottleneck ranking and unresolved measurement gaps.

## Stage 5 — Report findings before implementation

- [ ] Present actual-path diagrams, CPU/GPU reuse matrix, copy/lifetime diagram and bottleneck evidence to the user.
- [ ] Explain where the current implementation is unified and where initialization, execution or residency diverges.
- [ ] Propose a minimal ordered change list: existing capability reuse first, unnecessary conversion/copy removal next, bounded overlap/shared GPU operators only where supported by the evidence.
- [ ] For each proposed change specify affected files, reusable backend component, quality/resource contract, expected benefit, validation and rollback.
- [ ] Do not promise an unmeasured 30–45 s result or start a replacement pipeline.
- [ ] Only after this report, execute one causal change at a time with before/after correctness and performance evidence; keep functional work and design-philosophy work separate.

The next user-facing deliverable is the audit report, not a new APK or an unsupported speed claim.

## Execution checkpoint — 2026-11-29

The report above has now been delivered in `docs/engine/unified-pipeline-audit-2026-11-29.md`. The original checklist is the audit specification, not a claim that work remains unreported. Measured changes, adoption gates, test limitations and remaining work are tracked in `docs/engine/audits/2026-11-29/optimization-results.md`.

Accepted after paired validation: HDR base-analysis reuse and cancellation checks; direct-merge GPU backend registration; focus base-copy removal and fused accumulation; nonbase exposure-anchor suppression; process-wide bounded one-frame focus file prefetch. App native builds and targeted emulator regressions passed. Final APK packaging and full completion audit remain outstanding.

### Next causal change: panorama source residency

1. Keep the current file decode order and loading progress. Record actual upright dimensions, metadata and color-space semantics independently of optional decoded RGB ownership. The in-memory entry cannot discard inputs it cannot reload.
2. Route both entries through one stitching engine. Geometry and final metadata use records; feature, seam and compose stages obtain scoped pixel pins. Never represent an evicted frame as a dimensioned ImageF with missing storage.
3. Reuse xstream's additional-headroom policy to evict reloadable cache entries before upcoming decode or scratch growth. Include safety and shared GPU memory. An insufficient optional cache budget must fall back to synchronous reload, not reject an otherwise valid panorama or lower its quality. Mandatory decoder/blender memory remains a separate limitation.
4. Reload with the same decoder/quality, without recomputing the exposure anchor; preserve initial metadata. Check file identity before/after reload and actual decoded dimensions/color semantics. Existing fileContentKey is sampled, not a full-file cryptographic mutation guarantee.
5. First preserve existing gamma8, warp, seam and blend math exactly. Do not add async loading, resample from registration proxies, or change quality in this patch. Reduced-image reuse is a separate optimization if measured reload overhead warrants it.
6. Before implementation, run a failing low-budget eviction/reload integration test and save an old-engine full-float/report reference. Control OpenCV RNG in paired correctness tests: unchanged baseline repeated stitching already produces different checksums without that control. Validate high-budget/off paths, actual file/in-memory parity and resource behavior; retain existing synthetic failures rather than changing thresholds.
7. After green: test orientation, heterogeneous sizes, cancellation, source replacement/removal and full-resolution detail; then pair end-to-end time and process memory with low/high budget. Adopt only with explicit benefits and disclosed reload cost. Rebuild the actual App library and repeat relevant regressions before final packaging.
