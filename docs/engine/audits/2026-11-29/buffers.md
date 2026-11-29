# Buffer / ownership audit

Scope: pre-optimization working-tree snapshot, 2026-11-29. **C** = source fact; **V** = requires runtime instrumentation. This attachment is a source audit, not a runtime test claim. All paths are relative to the repository. [source-routes.md](source-routes.md) supplies the entry/format map. Later measurements and adopted lifetime/copy changes are recorded separately in [optimization-results.md](optimization-results.md); the historical buffer descriptions below are intentionally retained.

## Units and accounting

Let P=W×H, N=input count, Pj=pixels of pyramid level j, S=ΣPj (approximately 4P/3, use actual rounded dimensions for odd sizes), C=panorama canvas pixels. RGB F32 is **12P bytes**, RGBA F32 **16P**, RGBA F16 **8P**, RGB U16/S16 **6P**, mono F32 **4P**, mono U16 **2P**, mono U8 **P**. `ImageF` owns `std::vector<float>` with 3 channels (`core/include/dapple/image.h:12–18`); `Image8` owns RGB U8 (`:26–29`). These formulas exclude allocator capacity, headers, thread stacks, codec scratch, driver alignment, and caches. They are not measured RSS or sums of mutually exclusive peaks.

## Entry inventory

| Entry | Principal storage / lifetime | Ownership and transfer |
|---|---|---|
| Import / editor preview | Decoder produces reduced `SourceImage` RGB F32; session/cache retains it, analysis and display U8 are additional outputs | Dart `SessionCache` retains native sessions; source file resolution cache is a path cache, not decoded pixels (`app/lib/services/session_cache.dart:58,129,164–179`). Native source belongs to session (`core/src/capi/session.h:74`); see decoder branches below. |
| Full edit / detail zoom / region | Full or region RGB F32; cached mosaic may coexist; detail session and base preview can coexist | `core/src/capi/open.cpp:71,90,140,149`; explicit full/large/region opens install demosaic backend, ordinary render warmup does not. Region sizing is not proof of full-file decode avoidance for fallback formats. |
| Render / SourceStore → GPU | CPU RGB F32 remains session-owned; staging copies packed RGB; resident GPU RGBA16F plus graph temporaries/readback | `MemorySourceStore` is an alias, not another 12P allocation. GPU uploads are genuine copies/conversions, see below. |
| Still export | Existing source + potentially resized source; output RGB U8 / API RGBA8; streaming mosaic path is separate | `core/src/capi/render.cpp:172` asks export engine for shared resized source. Session has distinct editing/export engines (`session.h:86–87`), so shared source does not imply identical processed caches. Streaming full-source deferral is explicit (`session.h:130`). |
| Direct HDR / focus / pano, cold or after edit | Decoder calls and merge-owned frames; result moved into a new session | `core/src/capi/merge.cpp:99,121,134,147`; direct merge does not itself install demosaic backend. Edited-session render residents are not handed to merge loaders as input pixels. Process-global mosaic cache may still help compatible inputs. |
| Video / live | Platform frame → frame-local `SourceImage`; optional store/GPU path; frame outputs | `core/engine/video/video_frame_session.cpp:59,350,411–419`. This shares EngineSession machinery, not RAW decoder/mosaic ownership. Android ClipEdit caller does not set allowGpu; native default is false (`video_c_api.cpp:112`, `video_frame_session.h:65`). |

## Decoder storage and handoffs

### LibRaw RGB fallback (including actual no-CFA Sony YCC)

**C:** `core/src/decoders/libraw_decoder.cpp:833–865`: `dcraw_make_mem_image` returns separately owned 16-bit interleaved bitmap (6P RGB / 2P monochrome). A guard calls `dcraw_clear_mem`. LibRaw's internal buffers are recycled at `:843` **before** allocating output RGB F32 at `:848`; conversion writes another **12P** allocation, then `guard.reset()` releases bitmap at `:865`. Monochrome is expanded to three float channels. Thus bitmap + float overlap is at least 18P RGB / 14P mono at conversion, not two float copies; earlier LibRaw unpack/process peaks are a different phase and must be measured separately.

**C:** Embedded-preview future handoff is within one decode (`libraw_decoder.cpp:716,751`, `libraw_mosaic.inc:443`), avoiding duplicate extraction on mosaic rejection. It is not a process-global decoded JPEG cache. Accepted mosaic and fallback are alternative branches; do not sum both complete outputs as unconditional residency. Geometric correction/resize after conversion can create additional images (`libraw_decoder.cpp:868` onward); exact peak depends on options.

### Mosaic, demosaic and GPU round trip

**C:** Mosaic cache retains shared immutable sensor samples and optional full image (`core/engine/nodes/demosaic/demosaic_session.cpp:270–303`; process singleton/budget in `core/src/decoders/libraw_mosaic.inc:316–317`). Sensor U16 is nominal 2P plus metadata; cached full RGB is another 12P. This is a bounded cache, not guaranteed single-buffer residency. `demosaicFull` allocates host RGB F32 (`demosaic_session.cpp:134–137`). CPU binning/crop/orientation may allocate smaller outputs (`:141–148,191–233`); upright in-place crop has an explicit no-second-image branch (`:236`).

**C:** GPU demosaic owns a **separate HAL device** (`core/engine/nodes/demosaic/demosaic_gpu.cpp:407,596`), not render Context's device. Tile resources include staging/mosaic/algorithm planes/output plus **two** readback buffers (`:77,137–151`). Mobile tile edge is 512; candidate-plane comment is 68 bytes/pixel (`:606`), not total process memory. Readback texel is RGBA16F or RGBA32F (8 or 16 bytes/tile pixel), then conversion drops alpha into the caller's RGB F32 host image (`:341–395`). Readback conversion overlaps next tile; buffers are reused only after prior consumer joins. This is a real GPU→host transfer, not a GPU resident `SourceImage`.

**V:** Measure tiled device allocations and codec/cache coexistence rather than extrapolating 68P at full sensor resolution. F16/F32 choice and GPU acceptance depend on runtime calibration/backend status. A checker with another static copy of core cannot establish App backend installation.

## SourceStore / render GPU ownership

**C:** `core/engine/exec/source_store.h:66,71–76,88`: `MemorySourceStore` holds `const SourceImage&`; `window()` returns an offset pointer with source pitch; `image()` returns the same object. It allocates no pixel copy. Session creates wrapper once (`core/src/capi/render.cpp:32`); source must outlive it. New wrapper identities drive resident keys (`source_store.h:70,79,83`; `gpu_context.cpp:200`). Shared Context does not guarantee same-file cross-session resident reuse.

**C:** `core/engine/exec/gpu_core.cpp:111–138`: upload reads CPU RGB F32, copies bytes into mapped staging, at most ~24MiB per chunk (minimum one row); conversion shader writes destination GPU image. CPU copy is 12P total per upload, not necessarily 12P peak staging. `ensureStaging`/`ensureReadback` reuse per-command-slot resources (`:68,91`). Runtime slot count/capacity retained after large work affects actual peak. Resident input/render graph commonly uses RGBA16F (`gpu_context.cpp:70`), **8P**, distinct from CPU RGB F32 12P; shader/transient nodes may require multiple images. Do not call this an F32 merge accumulator path.

**C:** Shared render Context owns Core and pool; device-loss retired cores can intentionally remain to protect stale handles (`gpu_context.cpp:119–123`). Rendering source residency, graph temporaries, pool-free cache and exported presentation frames have different lifetimes. **V:** count actual formats, graph liveness and free/active pool bytes per job before assigning a memory saving to a proposed GPU merge.

## Merge algorithm buffers

### HDR RAW (scene-referred)

**C:** `core/src/hdr.cpp:653–654`: persistent numerator RGB F32 **12P** and denominator F32 **4P**, plus base source **12P**. Input loop decodes one frame at a time (`:720`); alignment may briefly overlap source and warped RGB F32 + U8 validity (`:735–749`), then explicitly releases unwarped source. Alignment registration/analysis/ghost guides add reduced or mono planes. Final output aliases numerator (`:816`), not an extra final RGB allocation. This is streaming in N; do not describe RAW HDR as holding an N-frame full-resolution stack. Decoder and global cache peaks still coexist with these buffers.

### HDR JPEG / display-referred

**C:** `core/src/hdr.cpp:580–592,628–640`: `toGamma` creates a **new CV_32FC3** per input, 12NP; `baseKeep = std::move(base.linear)` transfers ownership with no copy. Base RGB 12P remains separately from base gamma image. Per-input decode/alignment can overlap extra source/warp, then only gamma stack survives. `MergeMertens::process(stack,fused)` adds its own intermediate pyramids; `stack.clear()` occurs after process, before final inverse-gamma ImageF allocation. Fused CV_32FC3 and final RGB F32 overlap (24P); `clear()` does not establish allocator/OS RSS release.

**V:** OpenCV temporary allocation / pyramid peak is not fully specified by the API; inspect allocator trace before quoting an exact peak. The cache changes currently present in HDR are independent unshipped candidates, not proof of installed performance. Existing synthetic HDR failure cases were baseline-reproduced; this report does not declare them passing.

### Focus

**C:** `core/src/focus.cpp:164–189`: persistent base RGB 12P; `ImageF working = base.linear` is a genuine vector deep copy for consuming base pixels. Persistent accumulation is RGB F32 + mono F32 per level: **16S ≈ 21.33P** (not RGBA, and not N times this). One decoded frame is processed at a time (`:193–237`). Align creates a new warped ImageF 12P, mask 4P; invalid pixels are filled from base before pyramid construction (`:214–224`). No full-resolution frame stack is retained.

**C:** `focus.cpp:99–114` computes float gray-derived Laplacian, dx, dy, gradient and energy, several simultaneous 4P planes; energy survives as weights, other temporaries die on return. `:120–150`: `asMat(frame)` is an alias of current RGB, `pyrDown` allocates next, `pyrUp` allocates expanded, subtraction mutates the consumed frame. On first level replacement `frame = ImageF()` frees its vector once next-level storage is independent. Weights/validity are downsampled level by level. Reconstruction normalizes accumulation in place and releases finished levels (`:242–262`). `mergeutil::fromMat(rebuilt)` creates a final **12P copy**, overlapping rebuilt CV storage until return (`:266`). Base still lives during this phase.

**C:** `core/src/merge_internal.h:66–73`: `asMat` only builds cv::Mat headers over existing storage (including const wrapper); **fromMat allocates/copies**. Treating both as copies materially overstates pipeline copying. Focus RGB is float throughout fusion; negative colors and >1 headroom are not clamped by this storage path.

### Panorama

**C:** File loader retains `std::vector<SourceImage>` then moves it into stitcher (`core/src/pano.cpp:551–563`): **12ΣPi** persists through registration, seams and compose; move is not another pixel stack. `:164–166` adds reduced gamma U8 registration images (3P_reg each), descriptors/matches. Seam stage adds warped small U8 images/masks and converted float seam images (`:383–409`). These reduced sets coexist with original full-resolution sources.

**C:** Compose uses OpenCV CPU MultiBandBlender (`pano.cpp:428–434`), then per-frame scaled source if needed, warped RGB F32 (12Pwarp), masks (~Pwarp each), encoded CV_16SC3 (6Pwarp), feed (`:438–465`). `asMat(*src)` itself is not a copy. `blend` returns S16 RGB canvas (6C) plus U8 mask C (`:468–469`), then crop/output RGB F32 allocation (`:494–500`). Blender pyramids and internal accumulation are additional; 160MP guard explicitly estimates ~6GB blender state (`:368`), not a measured cap or allocator budget guarantee. Existing encoding maps linear range to a finite S16 representation (`:66–67`); a future float GPU port must not silently inherit this policy for RAW focus/HDR.

**V:** Exact blender retained pyramid count/types and ROI padding need OpenCV allocator instrumentation. Existing procedural pano failures match old baseline, so do not claim all generated pano fixtures currently use every frame.

## Linear DNG save / API output

**C:** `core/src/merge_io.cpp:176–187` holds RGB U16 rowBuf (6W) plus 64-row conversion chunk (**384W bytes**), writes chunks to file, and does not allocate a second full U16 RGB image. Quantization clamps at output serialization, not during float focus accumulation. Original float result stays session-owned. Return-image/export outputs are separate from this writer; do not infer API RGBA allocations from `Image8`'s RGB storage.

## Initialization / device / cache boundaries

```mermaid
flowchart TD
  Startup[Android GpuProbe startup] --> Warm[render configure / warmup]
  Warm --> RC[shared render Context / Core / HAL device A]
  RC --> RP[GpuPool / store-identity residents / staging slots]
  Full[Full or large / region session open] --> Install[installDemosaicGpuBackend]
  Merge[direct cold merged open] --> Dec[DecoderRegistry]
  Full --> Dec
  Dec --> MC[process mosaic cache / shared sensor buffers]
  MC --> Choice{mosaic accepted and backend preferred?}
  Choice -->|yes GPU| DG[demosaic backend / HAL device B]
  Choice -->|CPU or fallback| CPU[CPU demosaic or LibRaw RGB]
  DG --> RB[tile readback / host RGB F32]
  CPU --> Host[SourceImage RGB F32]
  RB --> Host
  Host --> SS[MemorySourceStore aliases source]
  SS --> Upload[staging memcpy / GPU convert]
  Upload --> RP
  Host --> MergeCPU[HDR / focus / pano CPU storage]
  MergeCPU --> Result[result SourceImage / new session]
  Result --> SS
  DC[Dart SessionCache / source-path cache] --> Full
```

**C:** Startup render warmup does not install demosaic backend (`MainActivity.kt:67`, `GpuProbe.kt:20–32`, `view_jni.cpp:43–44`, `gpu_context.cpp:1105–1110` versus `open.cpp:90,149`). Device A and B can select the same physical GPU but are separate logical device/resource owners. Direct cold merge decoder state depends on prior explicit installation, not merely App render warmup. A Sony YCC no-CFA fallback bypasses mosaic GPU regardless. These are source boundaries, not an assertion of current emulator/N5 GPU execution.

## Highest-value runtime checks for primary reviewer

1. Track real no-CFA fallback phase peaks separately: LibRaw unpack/process → 16-bit export → recycled internal buffers + float conversion; tie memory report/allocator measurements to stages, not an unconditional sum.
2. Validate demosaic install/device path and transfer cost in the **same dynamically linked process**: cold merge versus prior full-open; GPU readback plus subsequent render upload remains a real round trip even when SourceStore and asMat are zero-copy views.
3. Measure N-scaling by algorithm/format: focus and RAW HDR are frame-streaming, JPEG HDR and panorama retain full input-dependent storage. Include OpenCV internal pyramids, allocator retention and cache/pool bytes before proposing shared GPU residency or claiming a budget fit.

## Audit tool build verification (host compile only)

`build-merge-check.ps1` compiles existing `tests/merge_tests.cpp` with the existing shared-target CAPI object files and its static dependency list, without linking libdapple.so. This provides a single copy of core symbols, and cannot establish App GPU initialization. `llvm-readelf -d merge-check-x86_64` confirms no libdapple.so NEEDED entry.

`build-capi-bench.ps1` compiles `capi-bench.cpp` to **capi-bench-trim**, linking libdapple.so dynamically and no core archive/objects. ELF NEEDED confirms libdapple.so. Original binary/logs are not overwritten. The source prints MEMORY_DETAIL_BEFORE and MEMORY_DETAIL_AFTER using dapple_memory_report_json; only AUDIT_TRIM_AT_EXIT=1 opts into dapple_memory_trim(2) after the successful loop has closed all sessions. Defaults retain the existing trim behavior (none). Error paths still report/return their original errors; the tool does not suppress crashes or use _exit. This is diagnostic isolation, not a product shutdown fix or proof that trim cures the driver exit issue.

Both tools compiled successfully with Android x86_64 API29 NDK clang C++23/O3. No executable or benchmark was run by this audit helper. Runtime correctness, exit behavior and GPU status remain for the primary reviewer in the exclusively managed emulator.
