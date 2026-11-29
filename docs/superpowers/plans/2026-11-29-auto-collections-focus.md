# Automatic processing, capture collections and focus stacking

> **For agentic workers:** Execute the work packages sequentially: urgent auto correction, native focus merge and its shared tool choice, then collection presentation. Use regression-first implementation and verify each package before integrating the next. Do not commit unrelated workspace changes or modify the formal design philosophy.

**Goal:** Make automatic correction optional and manually usable, present capture sequences as reversible collections, and provide real extended-depth-of-field merging through the existing tools.

**Architecture:** Arrival preferences initialize new photos; each photo owns its correction state thereafter. Sequence detection supplies library presentation collections without changing ownership or deleting originals. Focus stacking adds a native merge kind behind the existing session/progress/cancellation/DNG pipeline.

**Tech stack:** Flutter/Dart, native C++ image pipeline, existing OpenCV, Android arm64 profile build and connected Find N5.

## 1. Automatic correction (urgent bug)

- [x] Reproduce disabled toolbar/overflow when arrival processing is off; test new defaults, history and serialization.
- [x] Default new settings/photos to off; preserve explicit saved preferences and per-photo states. Decode legacy missing photo auto fields according to their previous effective arrival setting, then persist explicitly.
- [x] Remove arrival-setting gates from per-photo toggles, rendering, swatches and exports. Keep one undo step and preserve the current displayed frame until its replacement is ready.
- [x] Admit only tonal/colour correction keys. Automatic correction must never supply crop, straighten, rotation, flip, reshape or other geometry; preserve independently authored user geometry.
- [x] Verify model/controller/widget/render-identity tests, analyzer and actual device toggling.

Verified auto phase: 6 dedicated regressions, 52 related tests, analyzer clean. Installed `Dapple-20261129-auto-manual-profile.apk` using replace-install. Set the phone's arrival preference off through the UI and confirmed manual auto remains enabled; four native GPU toggles returned in 12.35–20.52 ms without clearing the frame. Device recording: `tools/_dl/dapple-auto-toggle.mp4`. Existing per-photo states and original files retained.

## Urgent interruption: FTP receive completed but no photographs appeared

The user tested a real 50-frame Sony focus bracket during this work. Server logs confirmed completed STOR and 226, but `FtpIngestSource.scan()` repeatedly returned only the oldest 100 entries. Those 100 were 99 excluded records and one known photo, so all newer files remained invisible. The phone had 202 completed files, including multiple differently suffixed capture sets. Sample SHA256 digests differed: these are not safe to deduplicate by basename or size.

- [x] Preserve original files and excluded choices; metadata backup in `tools/_dl/ftp-recovery-before`.
- [x] Full-inbox reconciliation independent of the paged source's 100-row limit; direct completed-event ingestion; coalesced reconciliation; resume independent of gallery permission; hidden partial filtering and safe disposal.
- [x] Five dedicated red-to-green regressions, 41 related checks and analyzer clean.
- [x] Installed `Dapple-20261129-ftp-recovery-profile.apk`. Library grew 23 to 125; FTP records grew 1 to 103, meaning 102 previously missed ARWs recovered. Excluded count remained 99 and none of those IDs reappeared. Actual `DSC00050_3` visible in UI; RAW previews 6272x4180 processing normally. No retransmission required.

Current temporary test data to clean after end-to-end tool verification: two `DAPPLE_TEST_FOCUS_LEFT/RIGHT.png` photos imported through the system file picker, source files at `/sdcard/Pictures/DappleChecks/`. Do not remove or rewrite the owner's FTP files. User confirmation that photographs now appear is pending asynchronously; continue independent collection work while monitoring RAW development.

Files: `app/lib/models.dart`, `app/lib/model/params.dart`, `app/lib/state/app_state.dart`, editor toolbar/overflow/controller and `app/lib/services/base_swatch_sources.dart`; focused auto regression tests.

## 2. Capture collections

User chose **collapsed cover with count by default**. Open the cover to browse all original members; allow whole-collection selection/composition and ungrouping without deleting photographs. Selection mode exposes individual originals to preserve existing delete/export semantics.

- [ ] Add a distinct burst kind; preserve bracket and panorama identities. Unknown detection kinds must not silently become panoramas.
- [ ] Extend detection conservatively: camera sequence evidence first; generic burst candidates require capture-time/setup/content evidence, never FTP arrival timing alone. Brackets retain priority. Split at sequence resets and camera/setup changes; prevent shared membership and accidental merging of neighbouring bursts.
- [ ] Version detection scanning so existing imports can be reconsidered; persist ungroup choices across rescans/restarts. Handle missing/deleted members without hiding surviving originals.
- [ ] Build presentation entries separately from the underlying photo library. Keep counts, dates, filtering and multi-selection correct; a photo appears once.
- [ ] Add collection cover/page using existing photo tiles and shared composition choice. Brackets can propose HDR; ordinary bursts must not be labelled HDR, panorama or focus stacks without evidence.
- [ ] Test parser boundaries, persistence, overlap/deletion, collapsed grid, opening, selecting all and ungrouping. Verify narrow/unfolded layouts.

Files: native sequence/merge serialization, `app/lib/services/detection.dart`, a small collection presentation helper/page, home grid, app detection persistence; focused native and Dart tests.

Collection implementation notes from the code audit:

- `detected1.json` currently persists scanned IDs, detected groups and dismissed suggestion cards. Add a separate ungroup preference; dismissing a suggestion must not accidentally hide photographs. A versioned scan invalidation should keep those user choices.
- `parseDetection` currently coerces every non-bracket kind into panorama. Accept explicit `bracket`, `panorama`, `burst`; drop unsupported kinds. `draftForGroup` and entry cards must not coerce a burst into panorama either.
- Existing Sony `FrameInfo` has sequence length, image/file ordinal and release mode; native JSON already exports them for RAW inputs. Prefer native sequence grouping after bracket detection and before panorama detection. Split on sequence ordinal resets, inconsistent length/setup, time gaps and incompatible ordinals; permit missing transferred members within a positively identified sequence without mixing successive bursts. Generic JPEG candidates need at least three same-second, consecutive-name, same-setup/exposure, content-confirmed captures. Never infer a burst from receive timestamps or adjacent names alone.
- Home currently grids `app.groups`/`PhotoGroup.photos` directly. Keep these underlying data/selection APIs intact; derive collection presentation entries across groups, place one cover at the newest member and omit hidden children. Drop empty visual date sections. In selection mode show original tiles, with whole-collection selection expanded to individual IDs.
- Cover: original photo art plus quantity/type label, tap opens collection; long-press selects its available originals. Collection page reuses PhotoTile, provides all-photo selection, shared composition picker and reversible ungroup. Individual edit/delete/export continue using original IDs.
- Collection viewing must stay within its member photos: add an optional viewer-ID scope to `openEditor`/`EditorPage` and pass it from collection tiles. Route every current `app.editable` use in the editor (navigation, filmstrip, neighbours, count and compact cover view) through one scoped getter. A null scope preserves existing library viewing; deleted/non-openable members are filtered. Do not regress the existing preview/paging/viewport fixes.
- A group with fewer than two surviving members becomes ordinary visible photos; rescan/deletion must not orphan hidden members. Overlapping or malformed persisted groups must not duplicate or hide library items.

Primary sequence-field reference reviewed: <https://github.com/LibRaw/LibRaw/blob/master/src/metadata/sony.cpp>.

## 3. Focus stacking

Use multiple photographs of the same static scene at different focus positions. Provide a separate 景深合成 choice in both import/tools and selection/collection composition. Preserve source files and add a separately editable merged result.

Progress: native implementation and Dart tool integration complete. Real APK's native library passed 12/12 C-API tests including affine scale/translation, low contrast, meaningful alignment failure and cancellation between stages. Complementary-focus recovered detail 21.26 vs sharp 21.25 / blurred 3.19; affine 5.21 vs sharp 5.64 / blurred 1.63. At 2048x1366, 2 and 12 frames both peaked around 281000 KiB (streaming verified); 5000x3334 two-frame processing peaked 1325628 KiB and took 3.58 s, excluding fixture generation. Temporary harnesses/logs are in `tools/_dl`.

Dart: six focus regressions and related 61 checks passed; explicit preview auto-policy has seven additional regressions/61 related checks. `MergeRequest.autoPreview` defaults false and only an explicit arrival preference enables preview correction; new result captures this choice and does not bake auto into its linear DNG. `Photo.isMerged` includes focus, with provenance/report persisted and excluded from sequence detection. Import menu and source picker were inspected on the real device. A complete App merge using the two synthetic imported fixtures is still pending; the real FTP interruption took priority.

- [ ] Add native `focus` merge kind and a report; reuse decoding, colour space, base-frame metadata, progress/cancellation and linear DNG output.
- [ ] Implement actual local-focus selection with spatial/multiscale blending. Optional alignment must address translation/scale (focus breathing); reject failed alignment with a useful error rather than silently misaligning. Keep base canvas; do not apply automatic processing or crop as part of stacking.
- [ ] Process source frames sequentially with bounded memory rather than retaining a full-resolution stack. Reuse the existing phone output-size policy; preserve linear colour and metadata.
- [ ] First prove failure of synthetic complementary-focus, uniform/identical, invalid dimensions/input and cancellation tests. Then prove recovered detail on both focus planes, finite colours and unchanged canvas. Add a public C-API test runnable against Android's built native library.
- [ ] Add ToolKind/PhotoKind result mapping, focus-specific options/help/checks, preview and final job handling. Same exposure is valid for focus stacking, unlike HDR; do not apply panorama assumptions.
- [ ] Test both tool entry points, option propagation, progress/cancel/failure, DNG provenance and selection order. Run native tests on the connected device and inspect a generated synthetic result.

Files: `core/src/focus.cpp`, `core/include/dapple/merge.h`, `core/src/capi/merge.cpp`, CMake/tests; Dart tool models, merge tool/launcher/import/selection entries and app job handling.

## Integration gate

- [ ] Focused checks for each work package and full Flutter suite after integration; analyzer and whitespace check. Restore only test-generated tracked golden changes to their pre-run state.
- [ ] Build optimized arm64 profile Dev APK, install with `adb install -r` using `D:/superdisplay/adb/adb.exe`, preserve user data.
- [ ] Test auto on/off with arrival processing off, repeated toggles and undo; inspect recording for blank/dark pulses. Confirm crop/rotation do not change.
- [ ] Exercise collection and focus tool UI with synthetic fixtures; no owner photos deleted or overwritten. Report actual quality/performance limits and any unverified real-camera sequences honestly.

Algorithm references examined: <https://docs.opencv.org/4.10.0/dc/dff/tutorial_py_pyramids.html> and <https://github.com/PetteriAimonen/focus-stack/blob/master/docs/Algorithms.md> (alignment, scale changes and focus-map limitations). No external code is vendored by this plan.

## Device acceptance and performance follow-up — 2026-11-29

The collection and focus implementation checklists above are now complete. Installed `tools/_dl/Dapple-20261129-collections-final-profile.apk` with replace-install, preserving the user's library. Full Flutter suite: 1121 passed, 1 skipped; analyzer clean. Native collection evidence: 28 burst checks, 14 JPEG capture checks and 5 sequence checks passed. Actual UI verified collapsed covers, opening a 35-member collection, selecting all 35, and the three composition choices including focus stacking.

The user's current 38 source photographs correctly form two camera sequences, not one: the 3-frame capture ends at timestamp 1795886697 (length 3, ordinal 2); the next capture starts at 1795886784 (length 50, ordinal 0), with 35 currently imported members through ordinal 34. Sony collision suffixes differ within the latter capture, so they are not used as identity for camera-metadata grouping. Read-only boundary evidence: `tools/_dl/collection-boundary-metadata.json`. Earlier 50-frame datasets and synthetic test library entries were deleted by the user; never resurrect excluded records.

FTP recovery was explicitly confirmed successful by the user. The 38-input focus stack completed on the phone: load 59.9822 s, alignment 18.2784 s, fusion 12.6472 s at 5000x3332. This exposes remaining CPU utilization work; it does not imply that the shared RAW decode pipeline automatically parallelizes the composition algorithm.

First measured optimization: hand off the already-running embedded-preview future when the mosaic path refuses a linear/no-CFA RAW. The regression first failed with two preview decodes for Preview and Full, then passed 33 checks after reuse. Focus C-API quality/cancellation regression remains 12/12. Same two actual ARWs: baseline wall 4.661716 s / load 2.96812849 s; handoff wall 4.383962 s / load 2.73493286 s. Both render checksum 5831107990092639655 at 1280x853; RSS 1328676 / 1321060 KiB. These are small-sample measurements, not a claim of total 38-frame speedup. Logs: `focus-real2-baseline-profile.log`, `focus-real2-handoff-profile.log`, `preview-handoff-green-device.log`.

Remaining: bounded within-image Sony YCC tile parallelism, followed by measurements before further changes. Do not parallel-decode 50 full-resolution frames or reduce color/output quality to hide latency. Formal design philosophy remains untouched.

### Parallelism research and second optimization stage

User explicitly asked why remaining work is serial and requested open-source/community research. Examined primary sources: focus-stack README/man page, Algorithms.md, src/worker.cc and src/focusstack.cc; https://github.com/ryanmitts/deptheos and its architecture link. focus-stack schedules dependency-ready tasks across workers and exposes threads/batchsize/OpenCL; Deptheos demonstrates GPU pyramid/depth/wavelet stacking. These are evidence of feasible parallel strategies, not measured Android performance claims or a decision to replace the color pipeline.

Installed the first combined optimization/collection APK `Dapple-20261129-collections-performance-profile.apk`; library remains 60 entries with burst 3 + burst 35. Full Flutter suite 1123 passed, 1 skipped; focused collection final 11/11 and analyzer clean. Native handoff 33, burst 28, JPEG capture 14, sequence 5 checks passed; focus C API 12/12. Two Sony samples each pass 18 raw checksum/parallel-reader/error checks. Actual unpack uses 7 readers; original RGB16 checksums match serial exactly.

Actual current 35-frame group, alignment ON, 5000x3332: first optimization wall 77.480509 s, load 37.5015841, align 17.2499835, fusion 21.7675476; rendered checksum 3777269429802496524; max RSS 1324952 KiB. CPU user 132.518581 + system 61.463375 over 77.800418 wall: about 2.5 CPUs averaged, so whole job is not fully parallel despite the 7-worker unpack stage. Benchmark excludes App preview/DNG write; source copies only under the dedicated temporary native test directory.

Next bounded step: parallelize independent row computations in focus weighting/accumulation/normalization, anchor preview averaging and output copy with existing persistent pool. Preserve per-pixel arithmetic and frame accumulation order, negative colors/headroom, and caller-only callbacks/cancellation checks. This adds no full image copies. A one-frame look-ahead pipeline is a separate possible stage: it needs an actual memory budget and safe ownership/cancellation, rather than 35 simultaneous decodes.

### HDR/panorama audit and GPU direction (user-authorized follow-up)

User requested that common capabilities join the existing backend pipeline and that HDR/panorama receive the same performance scrutiny. Reuse the CPU executor's sole ThreadPool primitive and GPU sharedContext/Core/DeviceGate/GpuGraph/GpuPool; do not create a merge-only context, executor or unbounded worker pool.

Read-only audit: HDR RAW is already streaming and its accumulation/normalization use parallelRows. JPEG HDR repeatedly recomputes the base median and registration guides. Panorama keeps every full-resolution float input until composition; 20x26 MP RGB alone is about 6.2 GB before working buffers. Its warp/mask/multi-band operations are GPU candidates; feature estimation, RANSAC, bundle adjustment and graph-cut contain solver dependencies. Merely increasing all loop thread counts is not a sufficient design.

Current loop experiment: 35 frames wall 77.734422 s, load 36.829, align 18.2140722, fusion 21.7354984, checksum unchanged. This is not a demonstrated speed gain over 77.480509 s. The common checked-row helper was consequently changed to one pool submission, caller-only checkpoints and a final checkpoint, rather than submitting each 64-row band; pending remeasurement. Its worker/caller/serial-cancellation regression passes 520 checks. Focus full-float/negative/headroom/caller-callback regression passes 11 checks; focus C API 12/12.

GPU migration design: common F32 Gaussian/Laplacian pyramid and weighted accumulation in an engine node family, persistent accumulation textures across input frames, one upload per frame and readback at finish only. Reuse background device turns and epoch/device-loss handling. Preserve signed linear RGB and values above 1; existing convert/resize GPU kernels use RGBA16F and cannot be passed off as F32. Exact OpenCV pyrDown/pyrUp border/odd-size semantics require impulse/edge/flat/negative/headroom parity tests before integration. At 5000x3332, accumulators and working images can approach a gigabyte; preflight with existing memory budget, and use CPU before starting when unsupported. Mid-run failure must never deliver a partial result; file-backed input can explicitly replay, consumed in-memory inputs cannot silently replay without retained ownership.

Validation currently found JPEG HDR snapshot mismatch and pre-existing-or-new HDR/panorama synthetic failures; baseline isolation is required before claiming correctness or shipping the new HDR changes. The already installed first optimization APK is unaffected.

### Rejected candidate and user correction

User challenged the 77 s to 90 s slowdown and required a concrete account of each change. The extra focus row-parallel/checkpoint refactor is NOT accepted as a performance improvement and was never installed. Shared single-submit candidate: compute 90.460839 s; preview 0.107229 s; DNG write 0.277285 s; total native App-equivalent 90.845474 s. Render checksum remains 3777269429802496524.

The installed first tile+handoff version remains `Dapple-20261129-collections-performance-profile.apk`. Repeating the exact same first native binary/group later took 83.785225 s (load 41.0930311, align 19.395263, fusion 22.2617933), so 77.48 must not be promised as invariant or compared causally against a single later run. Five-frame ABBA: first version 12.423563/12.695065 s, candidate 11.938495/12.200054 s; this does not establish why the 35-frame run worsened. Avoid attributing it definitively to a particular loop, synchronization or device load without profiling evidence.

On user correction, archive the unproven row-loop candidate before restoring only its owned source edits; preserve focus functionality, Sony patch, decoder handoff, FTP and collection work. Retain separate HDR base median/guide/feature cache edits in working tree pending their own acceptance, not as shipped work. Do not keep adding CPU micro-optimizations or report higher thread count as a result.

Theory stated to user: fusion-only GPU migration cannot beat the ~55 s remaining CPU stages if the 77 s profile is held fixed, even with zero fusion time. A 30–45 s complete-job goal requires GPU accumulation plus bounded overlap of decoding/alignment, and possibly lower decode/color/memory cost; it is an unmeasured engineering target, not a benchmark. Current merge is CPU-based, so repeated GPU host/device transfer has not been shown to be the cause. CPU intermediate conversions/copies remain relevant. Future GPU path must separately time upload/dispatch/wait/readback and preserve signed linear RGB/headroom.

Baseline isolation proved HDR synthetic 35 checks/3 failures and panorama synthetic 22 checks/3 failures occur unchanged with HEAD HDR+pano objects. Logs `baseline-hdr-synthetic.log`, `baseline-pano-synthetic.log`. They remain unresolved baseline quality/fixture issues, not green checks. Original OpenCV Mertens also varies by up to 8.35e-7 RGB within one process because its image accumulations are parallel and mutex-arrival-ordered. Reference test now permits RGB maxabs <= 2e-6 only; shape/metadata/report stay exact (NaN-aware). Tight reference passed 19 checks, report unchanged; this does not imply all HDR/panorama tests pass.
