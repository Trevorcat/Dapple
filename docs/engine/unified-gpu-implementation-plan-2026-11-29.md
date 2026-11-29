# Unified GPU pipeline implementation and acceptance

Status: implementation in progress. The earlier audit and local CPU optimizations are not completion of this objective. The user reconnected the Find N6 on 2026-11-29; emulator and physical-phone artifacts/results remain separate. Astra's independent architecture review is recorded in `tools/_dl/unified-gpu-audit/astra-pipeline-review.md`.

## Required result

Every supported manufacturer's RAW uses format-specific parsing/unpacking and capability-specific sensor reconstruction, then the same canonical linear-image contract, SourceStore, device context, resource ownership, scheduler, merge operators, editor and export path. Sony/Bayer and Fuji/X-Trans are existing measured fixtures, not the scope boundary. Choose reconstruction and fallback by actual file capabilities (CFA/layout, decoded RGB, compression, precision and required corrections), never a manufacturer-specific main workflow. HDR, focus stacking and panorama must execute their bulk image operations through the existing EngineSession/HAL infrastructure. Installing a backend, running one GPU stage, or uploading the final CPU merge is insufficient.

CPU container parsing, unsupported compression codecs, small camera/registration solves, file encoding and explicit CPU consumers may remain CPU work. Every such boundary must be observable. GPU-eligible paths must not silently download complete reconstructed frames merely to upload them to the next GPU stage.

## Existing facilities to retain

- `core/engine/exec/gpu_executor.h`: shared Context/Core, DeviceGate/DeviceTurn, allocation pool and deferred destruction.
- `core/engine/exec/source_store.h`: identity, source windows, CPU fallback and reduced-source contract.
- `core/engine/exec/gpu_scheduler.h`: dependency analysis, transient images, command recording and submission splitting.
- `core/engine/nodes/demosaic/`: one Bayer/X-Trans descriptor and existing reconstruction kernels.
- `core/engine/nodes/resize/`, `gpu_common.*`, existing HAL shaders: reuse mathematically compatible operations; extend formats/boundaries where required.
- Existing HDR/focus/panorama orchestration and CPU implementations remain the reference and fallback. File and memory inputs must not acquire separate algorithm implementations.

## Measured structural breaks

1. `DeviceBackend::ensure()` in `demosaic_gpu.cpp` independently selects and owns a second HAL device.
2. `GpuBackend::run(...float* out...)` and `GpuDemosaic::run()` require reconstructed tiles to cross a GPU-to-host boundary for ordinary decoder output.
3. `SourceStore::window()` exposes host RGB only; renderer `ensureResident()` uploads it again.
4. Merge results are host `SourceImage` objects, and CAPI merge-to-editor handoff creates a host-backed store.
5. HDR accumulation/Mertens, focus pyramids/reconstruction and panorama warping/blending are CPU/OpenCV operations outside the common GPU execution graph.
6. Existing renderer upload/resize/film operations often use RGBA16F or different boundary/math conventions. They cannot silently replace FP32 merge operations.
7. `NativeMergeEngine._mergeStatic()` currently saves a DNG and closes the merge session; `AppState._runMerge()` enqueues the saved file for normal development. This discards native/device residency and reopens the result. Core-only device adoption cannot close this App-level break.

## Invariants

- One active runtime Context per selected backend/generation for reconstruction, merges and rendering. Explicit standalone HAL tests may still own test devices.
- Device operations acquire the existing DeviceTurn. Background jobs yield between bounded units; never serialize an entire 35-frame merge against interactive rendering.
- Device leases identify context, generation, extent, pixel format, color/scene semantics and completion/ownership. Stale or foreign-device handles are rejected before submission.
- Float32 merge intermediates preserve negative values and highlight headroom. Existing precision and image-quality thresholds remain unchanged.
- Device-owned pixels can be consumed without host materialization. CPU materialization is explicit, lazy and counted; metadata queries must not trigger it.
- Source identity and reconstruction recipes survive cache eviction/device loss. Resource retirement uses the owning generation, not whichever device is current later.
- Memory admission includes accumulators, pyramids, temporary images, decoder buffers and GPU allocations. Oversize images/sets use bounded windows or tiles rather than retaining all full-resolution frames.
- Cancellation and device loss propagate through the same typed engine contracts. Correctness cannot depend on unchecked fallback to a different algorithm.
- Preserve the accepted HDR gain/mask fixes, report-origin fix, corrected positive fixtures and retained difficult fixtures.

## Delivery sequence

- [x] A. Share reconstruction Context and device scheduling for Bayer and X-Trans. Remove runtime independent device selection, preserve direct HAL test usage, generation/loss recovery, trim and measured backend policy.
- [ ] B. Introduce an engine-owned device-image lease and SourceStore device-source seam. Support lazy host access and compatible-format device adoption in the renderer. Add transfer/resource counters.
- [ ] C. Reconstruct Bayer and X-Trans into the shared device-image destination. Apply crop/orientation without a full host round trip. Preserve one canonical image contract for CPU-decoded RGB/no-CFA sources: one initial upload when whole-resident admission fits, otherwise bounded uploads through the same SourceStore windows with actual overlap/bytes counted.
- [ ] D. Implement common FP32 image operators needed by all three merges: geometry-aware resampling/warp, OpenCV-compatible pyramid boundaries, scalar/image reductions, weighted accumulation, normalization and reconstruction. Register them in the existing engine/HAL graph and shader build systems.
- [ ] E. Move linear HDR and display-referred exposure fusion bulk operations onto those operators. Registration may read bounded guides and solve small transforms on CPU; full-resolution inputs and merge intermediates stay device-owned.
- [ ] F. Move focus sharpness, weight/image pyramids, accumulation and reconstruction onto the same operators. Stream frames/windows within the existing budget and cancellation rules.
- [ ] G. Move panorama full-resolution projection, exposure application and multi-band blend onto the same operators. Retain existing camera estimation, projection geometry, seam semantics and source-index reporting.
- [ ] H. Connect merge results to editor and export by SourceStore/device-image ownership transfer. Remove the mandatory host-result adaptation from the GPU route while retaining explicit legacy host-result APIs.
- [ ] I. Run the supported RAW capability/manufacturer matrix through direct open, direct merge, merge-to-editor, region and export. Keep Sony/Bayer and Fuji/X-Trans as measured reference fixtures and add representative supported formats from other manufacturers. Verify output, device/epoch, transfer counts, memory, cancellation, loss/recovery and unchanged CPU fallback.

No phase alone closes the objective. In particular A without B/C, or GPU merge computation followed by mandatory host/editor re-upload, is incomplete.

### Implementation batches

Implement and review coherent paths rather than building each helper independently:

1. **A–C: shared reconstruction through a real source consumer.** Shared device and scheduling, owned device-source lease, reconstruction destination, canonical crop/orientation/shadow processing, and a real FULL RAW CAPI-to-render path. Include loss/lifetime checks in the same GPU-enabled build. A small analysis guide must contain real pixels; GPU rejection must materialize the full source before CPU fallback, never render the guide as the full image.
2. **Source correctness and D/F: one canonical source and a bounded focus consumer.** First close the actual CFA-period/required-calibration gaps, separate source long-edge area sampling from geometric Lanczos sampling, and resolve the unchanged RAW full-float gate. Consume FULL-open export intent once at entry. Common input preparation, source windows and admission belong to the source layer; Focus retains only its algorithm-specific image policy. Plan consumer peak before choosing whole-resident input or bounded host windows. Run the smallest failing inputs and signed typed-source coverage before another complete matrix or performance run.
3. **H: complete the focus product slice.** Carry the completed SourceStore/session into App SessionCache, editor preview/external/region/effects and bounded archival/export without mandatory save/close/reopen. Coordinate unique ownership, view borrowing/drain, asynchronous replacement, cancellation, memory eviction and recovery. Fold guide/window/lease consumption into the existing FrameJob/executor and remove the separate lazy-RAW frame assembler as capabilities move; opening history must not choose the renderer.
4. **E/G using the same closed contract, then I across all consumers.** Migrate linear HDR, Mertens and panorama bulk operations through the same source preparation, budget, scheduler and compatible operators. Keep their original normalization, boundaries, projection/seam and report semantics; do not copy Focus's mixed producer/algorithm interface. Performance checks for **all four modes (focus, linear HDR, Mertens, panorama)** remain mandatory at original dimensions, frames and precision. Finish with all source-to-merge-to-editor/export transfer, quality, memory, cancellation, recovery and paired emulator/Find N6 checks. A successful focus slice does not complete E/G/I.

Current verified scope: the shared-source implementation was adopted into the main workspace from a byte-verified 27-file snapshot. Shared-device/lifecycle tests passed 55 checks, including interactive priority and epoch rebuild/retry. The device-source runner passed 298 checks, including real Sony A7R V ARW and Fuji RAF FULL opens through `dapple_session_render_frame`, positive GPU/guide/final-output counters, zero full-source RGB readback/upload/materialization, and comparison with the explicitly materialized legacy frame. Mean RGBA differences were 0.00414 (Sony) and 0.00641 (Fuji), within the unchanged 0.5 bound. Existing GPU demosaic parity/tile/half tests passed. Evidence: `tools/_dl/unified-gpu-audit/abc-results.json` and its referenced logs/manifests.

The same frozen source runner also passed 263 synthetic checks with `DAPPLE_GPU_API=gles`, including the FP32 shadow-floor alias path, crop/orientation, source adoption and ownership. This GLES run did not include real-file arguments.

The initial real-file test mistakenly called the legacy export API and observed untouched device-source counters. It was replaced with the actual frame API and required positive execution counters; its first 282/0 result is not evidence of real CAPI residency. The verified source route is currently natural-size FULL, supported no-opcode sources that fit the budget; unsupported effects and original export retain explicit legacy fallback. Device windows, merger migration and App handoff remain in progress. Physical Find N6 performance is not inferred from emulator checks.

## First implementation slice: shared reconstruction device

**Files:** existing `core/engine/nodes/demosaic/demosaic_gpu.{h,cpp}`, `demosaic_backend.h`, `core/engine/exec/gpu_executor.h` where a narrowly scoped existing-context seam is needed, and a dedicated regression under `tests/engine/gpu/` registered in `tests/CMakeLists.txt`.

1. Snapshot current tracked and nonignored untracked work into a new isolated worktree. Verify hashes of the four accepted correctness files. Do not reuse rejected decode-analysis prototypes.
2. Write a failing integration test that obtains the normal shared render Context, invokes Bayer and X-Trans reconstruction through the registered backend, and proves they use that same context/device generation. Test a runtime-off path without creating a device.
3. Replace runtime backend-owned `hal::selectDevice()` with the existing shared Context. Keep its lifetime until its node resources are retired. Do not add a second provider or scheduler.
4. Make reconstruction acquire/release existing DeviceTurns in bounded tile/submission units. Host preparation/conversion must not keep the device unavailable for an entire frame. Protect every HAL access, including resource setup, flush/invalidate, waits and destruction.
5. Detect context/epoch change before using cached node resources. Drop only reconstruction-owned resources on trim; do not destroy the common render device. Preserve explicit cancellation and loss behavior.
6. Verify Bayer and X-Trans full/region/half parity and the existing measured-node policy. Exercise reconstruction and rendering concurrently to detect unsynchronized HAL access and lock-order problems.
7. Build and run on the Android emulator with the actual GPU-enabled library and a single core/backend instance. CPU-only algorithm checker success is not evidence for this phase.

This slice still has a host-output adapter until B/C. Its temporary boundary remains counted and documented, not renamed as zero-copy.

### Review requirements for A

- Recovery/rebuild happens after releasing the device turn; these operations acquire the gate themselves. The low-level explicit-device runner must not independently acquire a second nested turn.
- Cached reconstruction owns the old Context and remembers the actual old HAL device. A Context may already point at a replacement Core; destruction still uses the old owner device under the owner gate.
- Every error/cancel/epoch-change path joins host conversion threads before mapped readback buffers are released. Buffer reuse joins its previous reader outside a device turn.
- Half output precision and X-Trans half-resolution reconstruction remain separate settings and retain their existing parity gates.
- Device/backend change invalidates in-process measurement verdicts. Persistent verdicts use a new scheduling-version key, and contended measurements remain provisional.
- Runtime-off checks do not create a Context. Unavailable/probing/lost states are reported rather than causing independent fallback device creation.
- Identity regression compares actual HAL device instances used by reconstruction and rendering, not only GPU model/capability strings.

### Device-source requirements for B/C

- A device-source lease carries owner-context identity and generation, pixel extent/window, format, linear color/scene semantics, completion and lifetime ownership. It does not expose an unowned raw image handle.
- Extend the existing SourceStore and engine source binding. Legacy host APIs explicitly request materialization; metadata and device consumers do not.
- FP32 reconstructed/merged images cannot be bound to shaders declaring incompatible RGBA16F storage images. Where the existing display graph requires FP16, perform a cached GPU conversion/resize rather than a host round trip; FP32 merge/export source remains available.
- Source reconstruction/host access must happen outside a held device turn. Store/context locks and callbacks must not introduce a gate-to-decoder-to-gate cycle.
- Single-image leases are insufficient for images above device dimensions/budget. Define window/tile ownership and coarse-pyramid retention before migrating large stacks.
- The current demosaic shaders already honor destination offsets (`u.io.yz`) for Bayer, fast/full X-Trans and half reconstruction. Reuse this capability for device destinations; do not add camera-specific copy kernels.
- Backend policy must distinguish host-output timing (including readback) from device-output timing. A legacy host verdict is not evidence that GPU reconstruction feeding a GPU merge is slower.
- Existing point/resize source bindings are samplers. Verify their actual FP32 sampling requirements and use a device conversion only where necessary, rather than assuming every RGBA16F working pass forces host conversion.

### App handoff requirements for H

- Keep the public `mergeHdr/mergeFocus/stitchPanorama` host-result contracts intact. Their CAPI device-result entry should share the same orchestration through a small internal typed source/result envelope carrying a SourceStore, metadata and the existing report. Do not return an empty `SourceImage` under the old documented host contract.
- Generalize session source readiness beyond `LazyFull`: a merged device source has no mosaic recipe, yet frame rendering, info, explicit CPU consumers and recovery must all work. Metadata must not trigger full materialization.
- Keep one owned host backing for explicit materialization, shared between the session and its store. Move the decoded/read-back RGB into that backing; do not retain one full RGB copy in DeviceSourceStore and copy a second into DappleSession. Preserve the device store/identity when archival encoding needs host pixels so the next editor frame adopts the existing device image. Strong backing ownership must outlive borrowed pointers; callbacks must not capture a resettable lazy-slot pointer or create a session/store ownership cycle.
- Modify existing `app/lib/services/merge_engine.dart`, `app/lib/services/session_cache.dart`, `app/lib/state/app_state.dart` and the existing native-session wrapper. Reuse SessionCache rather than introducing another decoded-image cache.
- Retain/transfer ownership of the completed native session to the main-isolate cache. A worker must not close a transferred session; a discarded/cancelled outcome must close it exactly once. Cover cancellation after native completion, failed preview/archive, and cache eviction.
- Native addresses may cross the isolate boundary only as an explicitly owned transfer value; attaching two finalizers or freeing an address while the cache uses it is forbidden.
- Preserve the native view binding contract during replacement/eviction: `dapple_view_bind_session(view, nullptr)` waits for its in-flight frame, while `DappleSession.close()` currently drains only Dart frame/swatch work. The view owns a borrowed session pointer, not a retained session. Normal editor disposal already unbinds first; cache adoption, detail eviction, cancellation and stale asynchronous cleanup must not close a still-bound native session. Reuse that binding/drain mechanism and cover replacement under an in-flight external frame.
- Generate preview/metadata from the completed session and avoid unconditionally reopening the archived DNG for development. Preserve the existing opt-in auto-processing and no-auto-crop behavior.
- Archival DNG encoding is an explicit host-output boundary where needed. It must not discard the still-valid device source and force an editor re-upload. After eviction/loss the saved result can supply a reconstruction recipe, checked against file identity.
- The archival boundary must also stay bounded: the existing `merge_io.cpp` already converts and writes rows in chunks, but its input is a full `SourceImage`, and the current device materializer simultaneously holds full RGBA staging, RGB host storage and the resident image. Extend the same writer with a SourceStore/band input, preserving its global headroom, validation, tags and quantization, instead of adding another writer or treating one shared host backing as sufficient memory control. Compare the archived bytes/pixels with the existing writer and test cancellation/write failure cleanup.
- SessionCache's existing four-entry limit assumes reduced editor sources. An adopted native-resolution merge must obey the same application memory policy; do not retain four full-resolution GPU results simply because the entry-count limit allows it. Reuse existing eviction/close mechanisms and prevent stale asynchronous cleanup from removing a newly adopted session or its temporary source.

## Operator and end-to-end acceptance

### Supported RAW coverage

The current LibRaw decoder registers `.arw`, `.srf`, `.sr2`, `.raf`, `.dng`, `.cr2`, `.cr3`, `.nef`, `.nrw`, `.orf`, `.rw2`, `.pef`, `.srw`, `.3fr`, `.iiq` and `.erf` in `core/src/decoders/libraw_decoder.cpp`. This includes the registered Sony, Fujifilm, Canon, Nikon, Olympus/OM, Panasonic, Pentax, Samsung, Hasselblad, Phase One and Epson containers, plus supported DNG producers such as Leica and camera/phone DNG sources. Extension registration alone does not establish support for every model/compression variant.

- Audit each registered RAW decoder entry against the same canonical source/merge/editor/export entry points. A brand may select format parsing, calibration or codec parameters, not a separate source-to-render workflow, Context or scheduler.
- Cover Bayer, X-Trans, no-CFA/linear RGB, crop/orientation, compression variants and required DNG corrections. A capability fallback must enter the same canonical contract and retain observable boundaries.
- Maintain a sample matrix with exact file/model/type, eligibility/fallback reason and executed checks. Mark missing samples as untested rather than claiming all manufacturers passed because two fixtures passed. Reuse existing public/local fixtures before downloading additional representative formats.
- Compare required format preparation with the independently retained LibRaw RGB route as well as the existing mosaic CPU node. Both GPU and CPU mosaic nodes can agree while omitting the same preprocessing: the pinned LibRaw performs Phase One black subtraction/calibration in `raw2image.cpp`, after `unpack()`, while the current `decodeRawMosaic` copies the unpacked `raw_image`. Check this with the selected P45+ IIQ fixture. Also audit zero-pixel repair, nonstandard CFA periodicity and DNG corrections before calling a source GPU eligible. Required preparation must feed the common canonical contract; silent omission is never an optimization.

### CPU reference constraints confirmed during implementation review

- `resizeToLongEdge` uses the fractional-footprint box calculation in `core/src/resize_rows.h`; the render Resize node uses separable Lanczos-3. A reduced analysis guide must not silently substitute the latter calculation.
- Existing `sepconv.comp` uses replicated edges and an sRGB luma coefficient set for its luma input mode. Focus uses ProPhoto luma and OpenCV reflect101. Extend the existing operation with explicit boundary/luma contracts rather than reusing an incompatible default.
- OpenCV `pyrUp_` in the pinned 4.12.0 source applies reflect101 in the doubled lattice. Its final horizontal even sample is `(previous + 7 * last) / 8`, and the final odd sample is `last`; reflecting the coarse input lattice directly gives a different edge result. Test odd and even target extents and single-pixel axes.
- Focus weights use log-luma, Laplacian ksize 3 plus 0.25 Sobel magnitude, Gaussian sigma 2, and energy to the fourth power. The base has a `1e-30` floor. Preserve the existing validity masking before weight-pyramid construction and during each level's accumulation.
- Mertens divides the gamma-domain input by 255, computes contrast/saturation/well-exposed weights plus `1e-12`, normalizes weights across all frames at full resolution, then builds their Gaussian pyramids. Normalizing independently at each level changes the algorithm. Its two-pass dependency must remain explicit under bounded memory.
- HDR color warping uses inverse-map Lanczos-4; focus uses inverse-map bilinear. Their mask interpolation, threshold and erosion contracts also differ.
- In particular HDR warps a uint8 mask of 255 with linear interpolation, rounds to uint8, erodes twice with the default 3x3 kernel, then accepts exactly 255. Focus warps float ones, thresholds at 0.999 and erodes once. A shared float threshold must not silently replace both. Panorama warps its uint8 validity mask with nearest interpolation and zero border, while color uses linear interpolation with BORDER_REFLECT.
- Panorama currently encodes a linear value of 4 to an 8000-range gamma-domain short, builds short Laplacian bands, and truncates weighted accumulation/normalization back to short. Preserve a compatibility mode and its reference quality tests when moving these operations onto shared GPU primitives; a float linear blend is not the same operation.
- Full-resolution memory is a first-order constraint: a 61 MP RGBA32F source is about 0.91 GiB. A focus RGBA32F color pyramid plus R32F weight pyramid approaches 1.52 GiB before inputs and temporaries. Do not allocate these for every input. Extend source windows and bound the simultaneously live fine-level tiles/coarse levels within the existing budget.
- The whole-picture shadow decision has an exact bounded-window early rejection: for `N` finite samples and `k=floor(0.995*N)`, seeing `N-k` samples with luma >= 0.03 proves the floor is disabled, regardless of unseen samples. A later windowed source can retain its initial tiles until this decision, avoiding an unconditional second reconstruction of ordinary photographs. Near-black frames require the full decision before publication. This is an implementation opportunity for the shared reduction/window work, not a measured optimization or a change to the threshold.

- New operator tests compare against the existing CPU implementation before switching production orchestration: odd/even extents, one-pixel edges, reflect101, negative channels, headroom >1, nonidentity transforms and off-origin windows.
- Reflect101 shader indices must avoid negative integer remainder operands: use the even symmetry of reflection, `abs(p) % positivePeriod`, then fold. GLSL leaves negative `%` operands undefined. The first shared-operator oracle exposed 38 failures from this issue; the corrected candidate passed 389 checks at the original tolerances, including a 16-pass group with one submit and one wait (`emulator-d-batched.log`).
- Existing HDR, focus and panorama quality/cancel/error tests continue to pass at their current thresholds. CPU reference output is retained independently from the GPU candidate.
- Test each intermediate pyramid level and final reconstruction; matching final mean brightness alone is insufficient.
- Cancel/failure/close acceptance must not create a later render or allocation just to make released resources disappear. `Core::retire` needs a subsequent fence; release a job's private handles and use the existing bounded deferred-collection mechanism once at the job boundary. Do not introduce per-tile drain waits or waitIdle. Preserve the successful result lease and other sessions' resources.
- Check a merged result after device generation loss, including after archival host preparation. A permanently stale `DeviceSourceStore::deviceImage()` must not force every future editor frame to CPU or leave the source unreadable. Reuse the canonical host/archive recipe and shared Context for recovery, keep source pixel identity/precision and original-owner retirement, and verify retired old-generation resources separately from current-device counters.
- Count device creations, uploads/downloads and bytes, full-host materializations, peak owned device/host bytes, passes and device-turn waits per operation.
- Include registration in the performance audit. `focus.cpp` currently calls three-scale `findTransformECC` on guides up to 1024 pixels, with up to 100 iterations per scale. The pinned OpenCV `modules/video/src/ecc.cpp` performs image/gradient/mask warps, means, covariance/Jacobian projections and Hessian reductions on every iteration; keeping only this reduced guide on CPU can still dominate a long stack. Reuse shared GPU warp/filter/reduction operations for that bulk work if it remains the bottleneck, retain the small affine/homography solve and original stopping/failure rules, and do not label all registration work a small CPU solve. Report registration, source preparation and fusion separately as well as overall wall time.
- For an eligible cold source -> merge -> editor sequence: the same runtime Context/generation is used; reconstructed GPU RGB has no mandatory full-frame download/re-upload; merge results enter rendering without host materialization. An explicit CPU export/consumer is reported as its own boundary.
- Verify the entry points the App actually uses, including ordinary preview opens at long edge 2048, higher-detail/region requests and the merged-session path. A natural-size FULL CAPI test is not evidence that the normal gallery/editor preview path adopted the same device source. Reuse existing half-resolution reconstruction and SourceStore views where eligible, preserve the original half/Bayer/X-Trans semantics, and record any remaining host reconstruction/upload boundary explicitly.
- Benchmark paired cold/warm emulator runs with fixed inputs/settings and both Bayer/X-Trans fixtures. Report time, CPU time, memory and transfer counts; do not extrapolate emulator timings to Find N6 or sum unrelated stage improvements.
- No speed gain is accepted by reducing output resolution, pyramid depth, input count, precision, or correctness thresholds. Document genuine hardware/codec fallback separately.
