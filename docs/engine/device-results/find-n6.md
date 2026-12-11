# OPPO Find N6 (SM8850, Adreno 840) device results, 2026-11-16

## 2026-11-16 (d8b6643 + floating bar 60 dp): first run on this phone

Release APK of the working tree (floating bar / dock 60 dp, built 21:4x, `install -r`), Find N6 3B163700HQ200000, outer screen (1140x2616, 520 dpi = 3.25 px/dp), taps and swipes only (resumed-activity check before every input), scripts and logs in `build/perf-1116n6/` (`open.sh`, `exp.sh`, `both.sh`, `none.sh`, `dr.sh`, `an_open.py`). SoC `ro.soc.model` SM8850. State: battery saver off (`low_power` 0), charging, battery 34 %, no thermal reading taken. Photo access: "全部照片和视频" (all). `debug.dapple.frame_profile` 1 (2 for the film pad traces), reset to empty. Public samples as `t62_{a6700.ARW, 7rm4.ARW, xs10.RAF, xt50.RAF}` (A6700 DSC00002, A7RM4 DSC00396, X-S10 compressed, X-T50 DSCF0118), scanned with `MEDIA_SCANNER_SCAN_FILE`. Backend: `exec=vulkan` in every frame line (device Adreno (TM) 840, shared present device); no GLES, `exec=cpu`, FATAL or ANR line in any log. Demosaic verdict at the first open: frame GPU 47 ms vs CPU 65 ms, region GPU 9 ms vs CPU 29 ms.

### Open to first frame (tap to the first `frame ... tier=` line, app restarted before each; 3 reps)
| file | ms |
| --- | --- |
| A6700 | 279 / 363 / 373 |
| A7RM4 | 418 / 462 / 450 |
| X-S10 | 562 / 511 / 504 |
| X-T50 | 605 / 601 / 683 |

(preview decode 167-436 ms of it; the X-Trans files are the slowest.)

### Full-size JPEG export (tap to the export log line; stage totals from the log)
| file | no film | N400C |
| --- | --- | --- |
| A6700 6240x4168 | 0.78 s: `export_jpeg` render 190, encode+write 250 | `export_stream` 1161 ms (stages: render 1065 = analyses 267 + GPU render 774; finish 58, write 37); peak 829 MB. Tap time not recorded for this one |
| A7RM4 9568x6376 | 1.43 s: `export_stream` 1336 ms (render 1259, GPU render 823, finish 55) | 2.70 s: 2618 ms (render 2472, GPU render 1781 with 628 ms waiting for the previous tile; finish 105); peak 1257 MB |
| X-S10 6246x4170 | 1.02 s: `export_jpeg` render 203, encode+write 135 | 2.19 s: 1602 ms (render 1512, GPU render 778; finish 72); peak 995 MB |
| X-T50 7752x5178 | 1.74 s: `export_jpeg` render 323, encode+write 373 | 2.82 s: 2366 ms (render 2217, GPU render 1132, finish 79); peak 1166 MB (the X-T50 carried the pad position left from the R100A test; its edit is not exactly the centre N400C) |

The largest stage is the render phase (analyses + windows + GPU + hand-off) in every film export, and for the non-film streamed A7RM4. Rows from the stage lines; the no-film whole-frame exports are render + encode only.

### Drags on the A6700 with N400C (`frame_profile` 1, interactive frames, 700 ms swipe, exec=vulkan, film=on, preview 810x541 throughout)
| pad | frames | cpu_ms first / rest p50 / p90 / max | frame interval p50 / p90 / max |
| --- | --- | --- | --- |
| exposure (光线 pad, horizontal) | 36 | 37.6 / 9.7 / 15.2 / 37.6 | 17 / 26 / 30 ms |
| colour pad (diagonal) | 45 | 18.2 / 7.7 / 13.2 / 19.3 | 13 / 22 / 29 ms |

One drag each, nothing repeated.

### Slide stock R100A on the X-T50 (成像 pad, `frame_profile` 2 `film_trace` luma_mean; no dimmed area on the pad in any position)
Horizontal swipe at constant height, 2 s (155 frames): luma_mean 0.442 start / 0.434 middle / 0.443 end (range 0.429-0.464), luma_med 0.412 / 0.404 / 0.404: the median is held; the right side is the denser picture. Vertical swipe at constant x from the bottom to the top, 2 s (153 frames): 0.452 (start, pad at the right end) / 0.414 middle / 0.518 end, lowest 0.362 near the bottom quarter; it rises towards 亮 as expected. Top end: sky pale blue, light but not clipped to white, leaves lighter; no hard highlight clipping seen at phone size.

### Floating bar (60 dp), outer screen at 3.25 px/dp
Capsule 195 px = 60 dp (home and editor). Ink above the icons / below the label: editor dock 36 / 34 px (11.1 / 10.5 dp), home 40 / 36 px (12.3 / 11.1 dp): the glyph and label boxes carry about 2 dp of their own air, so the box gaps are the designed 10 / 8 dp. The top is no longer cramped.

### Not measured
Thermal state, power; inner screen; sustained sessions; drags on the other three files; the GLES backend.

### Cleanup
Pushed files, `rm` of each export by exact path under `/sdcard/Pictures/Dapple/` (13 `t62_*` files), `rmdir /sdcard/Pictures/DappleT62`; `ls` of those two paths reports them absent. Prop reset (read back empty). Dapple stays installed; after the files were gone the library dropped its four entries.


## 2026-11-30: unified pipeline refactor, 35-frame full-resolution focus stack

Code under test: `bab2a05`. Release ARM64 shared library, Find N6 / Adreno 840,
Vulkan. Same 35 Sony ILCE-7RM5 lossless compressed v2 (M) ARW files as the
previous run, 6272 x 4180 output, base index 17, full quality, alignment enabled,
no long-edge reduction. The benchmark opens a fresh session, merges, exports a
900-pixel JPEG, saves a linear DNG, and renders a 1280 x 853 frame.

The retained old shared library was rerun immediately after the candidate using
the same benchmark, input manifest, options and environment. The old benchmark's
unused legacy pre-open call was rebound to `render_frame` so the harness links
against both versions; the measured `before=none` branch never executes it.
Both runs exited 0, used all 35 frames and reported no merge warnings.

| Measurement | Earlier old-version run | Old-version control now | Candidate |
| --- | ---: | ---: | ---: |
| Merge wall time | 36.153 s | 37.509 s | 36.919 s |
| Merge CPU time (summed threads) | 111.283 s | 121.450 s | 113.673 s |
| JPEG preview | 0.226 s | 0.268 s | 0.273 s |
| Linear DNG save | 1.333 s | 1.513 s | 1.496 s |
| Merge + preview + save | 37.713 s | 39.290 s | 38.688 s |
| Peak RSS | 780968 KiB | 784264 KiB | 780752 KiB |

Candidate merge time is 1.57% lower than the contemporaneous old-version control;
combined time is 1.53% lower. These are single runs, not a sustained-throughput or
statistical speedup claim. The earlier old-version run was faster than both
current runs, so comparisons should retain the contemporaneous control.

The old control's preview checksum matches its earlier run
(`6438033839410060340`), confirming the retained baseline. Candidate output uses
the revised numerical implementation and is not hash-identical. Separate fresh
N6 acceptance: HDR/panorama 182 checks, 0 failures; focus 87 checks, 0 failures;
same-geometry fusion max absolute error 1.13249e-6 (limit 2e-6), with the existing
RGBA mean <= 0.5 / p99 <= 2 gates preserved.

Candidate transfer counters after merge/export/frame: 35 source uploads,
11011123200 source upload bytes, zero full-host materializations, zero source
readbacks and zero spill reads/writes. Bounded guide/scalar and explicit archive
readbacks still occur; this is not a zero-copy claim. GPU status reported zero
fallbacks, transient failures and device losses.

Native logs are retained locally under
`tools/_dl/unified-gpu-audit/dsh-handoff/refactor-30min/B/` as
`root-final-real35.log`, `root-old-real35-control.log`, `root-close-final.log`,
and `root-close-focus4.log`. Logs and source photographs are not uploaded.


## 2026-12-11: where the 35-frame focus stack spends its time; tile edge check

Same bench binary, library (`bab2a05`) and 35 ILCE-7RM5 ARW files as 2026-11-30, `DAPPLE_PREFETCH_TIMING=1`, one run per edge, 20 s
apart, USB-powered, battery 44 %, thermal status 0 at the end. Output checksum `8594186369833060602` in every run (tile edge does not
change pixels).

Phase split of the 2026-11-30 run (36.9 s wall, 113.7 s CPU): GPU `accumulate` 20.2 s over 34 frames (0.59 s per frame, about 14 900
GPU passes in 426 submits per frame), `registration` 1.8 s, align stage 8.7 s wall with 35 s CPU, the one-ahead decode prefetch did
24.6 s of work in the background.

| `DAPPLE_FOCUS_TILE_EDGE` | merge wall | load / align / merge stage s | prefetched / sync (budget) | main thread blocked on decode |
| --- | ---: | --- | --- | ---: |
| 256 (default), 1st | 42.5 s | 36.1 / 9.1 / 20.0 | 31 / 3 | 6.9 s |
| 1024 | 52.0 s | 39.7 / 10.0 / 9.1 | 14 / 20 | 25.5 s |
| 512 | 41.3 s | 39.2 / 8.6 / 12.1 | 34 / 0 | 13.5 s |
| 256, last | 42.9 s | 39.3 / 9.1 / 22.4 | 34 / 0 | 4.3 s |

Reading: larger tiles cut the GPU merge stage (20-22 -> 12 -> 9 s) because the per-pass overhead dominates at 256, but the total
does not follow: the CPU RAW decode (LibRaw, about 1 s per frame, ~33 s of loader work) is the critical path, and at 1024 the larger
GPU working set (forecast 864 vs 719 MB) leaves no budget for the prefetch, so 20 frames decode synchronously. Wall today is 42-43 s
vs 36.9 s on 2026-11-30 at the same code: device state differs (warm, battery), so compare only within a day. A repeat in a different
order was cut short when the phone was disconnected. Next: decode two frames ahead / in parallel within the budget, then 512 tiles.
