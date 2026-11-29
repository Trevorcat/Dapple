# 审查交付后的修改与验证

本文件记录报告交付后的工作，不覆盖优化前基线。HDR 取消修复已通过隔离验证并采用到当前 `codex/unified-pipeline-audit` 工作区；原有未提交修改保留。未提交、推送或安装新产品 APK。

## HDR 缓存候选：第一轮配对测量

候选为审查前已有但未交付的 25 行 HDR cache 改动，非新建融合管线。固定 Android x86_64、`-O3`、CPU-only、Full quality、3 张 3000×2000 输入、align=true、longEdge=3000、900 px JPEG 与 DNG 保存。

每种格式按 base/current/current/base 顺序，4 个独立进程，每进程 2 次，总计各版本 4 次；非全冷磁盘测试。base 仅 HDR 对象为原始版本，其他对象保持一致。

| 输入 | base merge 中位数 | candidate merge 中位数 | base nativeTotal 中位数 | candidate nativeTotal 中位数 |
|---|---:|---:|---:|---:|
| linear DNG | 4.466328 s | 4.341202 s | 4.551576 s | 4.424857 s |
| JPEG | 5.307864 s | 5.078199 s | 5.372025 s | 5.141566 s |

初步表现为约 2.8% / 4.3% 的 nativeTotal 减少。RAW 样例分布仍部分重叠，不宣称这个小样本证明所有负载稳定提速。当前没有明显峰值 RSS 改善。

16 份输出 DNG 中，同一种输入的 base/candidate/重复运行 SHA256 全部一致；1280 px RGBA checksum 也一致。随后使用现有 `JPEG HDR reference` 在 3000×2250 上生成原始实现的 162000384 字节 full-float RGB + 配准报告 reference；candidate 两次重复比较 19 checks/0 failures，align off/on 的 maxabs 与 RMS 都为 0，metadata/report 检查通过。640×480 配准失败仍保留，没有调整断言。

证据：本机 `tools/_dl/pipeline-audit/hdr-cache-paired-results.json`、`hdr-cache-summary.json`、`hdr-cache-dng-sha256.txt`、`cache-pair-*.log`。

## HDR 阶段取消：红灯已复现

隔离 worktree：`E:/projects/Dapple/.worktrees/pipeline-cancel`，分支 `codex/pipeline-cancel`。仅覆盖当前 HDR 和 merge_tests 的原有修改作为起点，不重置原工作区。

新增 `hdr stage cancellation` 回归，覆盖 RAW/JPEG 的 load/align/merge、空 base 和已知不能配准的输入。先在原实现编译运行：39 checks、8 failures、退出 1。

已证实：RAW align 回调取消后仍通知 3 个后续阶段；RAW merge 后仍通知 2 个；JPEG merge 回调取消后甚至返回 success；取消也可能被 Empty base / 无可靠配准错误覆盖。这是语义失败，测试没有用时间阈值代替断言。

修复只在 HDR 的 11 个阶段通知后检查取消，返回精确 `cancelled`，没有修改正常路径的算子/报告时机，没有捆绑 GPU 或调度改动。绿灯：40 checks/0 failures；比红灯多 1 次检查是旧 JPEG merge 错误返回 success 时没有可检查的 error。

同 ABI、同库其他对象不变、同一份原有 HDR cache 的 current/cancelhdr/cancelhdr/current 配对，50 ms callback 取消预算：current 在 2.285909、2.275207 s 返回；fixed 在 0.252225、0.254236 s 返回。通知 align 后不再进入配准计算；剩余约 0.25 s 仍包含此前已经开始的读取/解码，并非实现了 LibRaw 内部即时中断。

正常路径回归：3000×2250 JPEG full-float+report 19 checks/0 failures，与原始 reference maxabs=0；HDR fusion 10/0、degenerate merge 4/0；HDR synthetic 仍为基线相同的 35 checks/3 failures，未伪称已修复去鬼影质量问题。

采用前严格验证 root 两文件旧 SHA，备份到 `adoption-before/`，再采用隔离 worktree 已验证文件。当前 HDR SHA256 `364FAE88D3CD22E9483FABBB4474A20274067B609416A86F3CCE3F6C01C62BDA`；tests SHA256 `297EDB4DABFBBB4B893A8C135CB98F6750621EC85AA502D597D1CCEB5DB9E606`。

采用后实际 App native target 重建成功（`adopted-native-build.log`）。从该构建产物单独 strip/push 后，纯动态 CAPI runner 确认加载 `adopted/libdapple.so`：取消 0.257901 s；正常 RAW HDR、900 px preview、DNG 保存均成功，1280 px checksum `2875609685871750111` 与此前原始/候选全部一致。此步骤验证实际构建产物，没有宣称旧 APK 已更新。

证据：`hdr-cancel-red.log`、`hdr-cancel-green.log`、`cancel-pair-*.log`、`hdr-large-reference-base.log`、`hdr-large-reference-current.log`、`hdr-large-reference-cancel-fixed.log`、`test-cancel-*.log`、`adopted-native-identity.json`、`adopted-hdr-cancel.log`、`adopted-hdr-normal.log`。

## GPU 自动选路的补充证据

Full-first，未强制节点，已有策略测得 frame GPU 78 ms / CPU 3 ms、region GPU 26 ms / CPU 1 ms，因此自动选择 CPU，合成 0.816633 s，显式 trim 后正常退出。这支持保留设备测量决策，不能把入口注册修复写成“强制 GPU 加速”。日志 `gpu-init-auto.log`。

## 合成入口的 GPU 初始化一致性：已采用

隔离 worktree `pipeline-gpu-init` 中仅修改 CAPI merge 入口与 demosaic backend 指针：合法 HDR/focus/pano 按 Full 或 longEdge>2048 条件调用现有 `installGpuBackend()`；非法 kind/count 保留原错误与无注册副作用。注册仍惰性建 device，runtime off、设备测量 verdict、CPU fallback 不变。所有 backend 指针读写改为 atomic acquire/release，避免注册与工作线程读取之间的裸指针数据竞争；未运行 TSan，不宣称它经过了竞争检测器验证。

TDD：原版静态单份 core/CAPI runner 45 checks/6 failures；新版 57/0（新增成功注册后才执行的 runtime-off 断言，所以总检查数增加）。随后把该回归加入真实 CMake target `dapple_merge_gpu_init_tests` / ctest 名称 `merge.gpu_init`，只链接一份静态 core/GPU 与同源 CAPI，不混 libdapple.so。实际 Android target 构建成功，strip 后在模拟器运行 57/0。临时开启的 `DAPPLE_BUILD_TESTS` 已恢复 OFF。

纯动态 App 库验证：cold forced-GPU 的 3 张 Bayer 明确运行 3 次 GPU demosaic，checksum `9175119126088941618` 与 Full-first forced-GPU 相同；auto cold 仍测量后选择 CPU，checksum `17875024125686585524` 与原 CPU 相同。自动策略首次探测有成本，因此这项是能力可达性/一致性修复，不宣称模拟器提速。CPU HDR、四张全景和真实 Sony 五张均成功；Sony checksum `5786808458133784515` 保持不变。

采用后实际 native App target 再编译；从该产物单独 strip/push 的 `adopted-gpu/libdapple.so` 也完成 cold forced-GPU，3 次 GPU node，checksum 同上，正常 trim/退出。GPU 关闭分支额外按实际 CAPI 编译命令 `-UDAPPLE_HAVE_GPU` 编译单 TU 成功；这不是完整 CPU-only 项目构建。

两次 ADB localhost 暂不可达的调用没有产生 benchmark 身份/结果，确认原 server 与 emulator 仍活着、无 benchmark 进程后，仅重跑失败调用；原失败日志保留，未把连接错误算作算法失败或测量结果。模拟器临时目录的六个大型无符号裁剪前 checker 在确认 host 原件存在后清理，释放约 1 GB；没有删除输入照片或结果。

证据：`gpu-merge-init-red.log`、`gpu-merge-init-green.log`、`gpu-fixed-forced-*.log`、`gpu-fixed-auto.log`、`gpu-fixed-cpu-hdr.log`、`gpu-fixed-cpu-pano-retry.log`、`gpu-fixed-sony5-retry.log`、`gpu-init-no-gpu-*`、`gpu-init-cmake-{on,build,off}.log`、`gpu-init-cmake-run.log`、`adopted-gpu-identity.json`、`adopted-gpu-cold.log`。

## 真实 Sony 五张的补充基线

在本机之前保留的 Sony ARW 副本中选择五个不同帧作为固定子集，记录输入 SHA256，只读复制到模拟器；不是 35 张完整栈，不将其线性外推为手机速度。Full/align=true/5000×3332，CPU-only，含 900 px JPEG 与 DNG，三次 nativeTotal 为 7.303969、7.191975、7.148391 s；merge wall 为 7.139506、7.027627、6.987141 s；峰值约 1277 MiB。三次 checksum 均为 `5786808458133784515`。

报告分段约 load 3.8–3.9 s、align 1.0 s、merge 2.0 s。已有 decode timing 显示每帧 LibRaw fallback 约 0.58 s：unpack 约 90 ms、scale_colors 约 98 ms、convert_rgb 约 68 ms、RGB16→float 约 170 ms、anchor 约 148 ms；caller resize/validation 还在其外。这是当前无 CFA 样本的 CPU 工作，不可归因于 demosaic GPU readback。日志 `sony-real5-baseline.log`、`sony-real5-decode-timing.log`。

## 景深 base 副本：已验证并采用

现有 accumulate 写回当前 RGB Laplacian，因此 base 先深拷贝，以免破坏随后配准、边界补全和重复帧判断需要的原图。allocation 回归在 base accumulate 阶段实际记录 1 次完整 RGB std::vector 分配（401×307，1477284 bytes），期望 0，红灯为 3 checks/1 failure。

先建立旧实现完整 float+关键报告 reference，覆盖负色、高光余量、奇数尺寸、平坦图和单层小图：write 24/0，旧版自身 repeat read 50/0、所有 changed/maxAbs/RMS 为 0。随后在现有 accumulate 内融合相减与累计，保留 base 不变并保留非 base 的及时释放；没有增加线程或另建融合管线。

绿色 allocation 为 3/0，完整 RGB vector 分配为 0；新版读取旧版 reference 50/0，五组 float 逐位相等；self 75/0。`self` 同时检查颜色/形状/报告不变量与确定性，并不被冒充为外部旧版 oracle；优化前后相等的依据是保存的旧版 reference 对照。

真实 Sony 五张、相同输入与 Full/5000/align=true 参数，base/candidate/candidate/base 四个独立进程，各重复两次：

| 项目 | base（4 次） | candidate（4 次） |
|---|---:|---:|
| merge wall 中位数 | 7.212611 s | 7.047543 s |
| 含900px预览+DNG中位数 | 7.377095 s | 7.230626 s |
| 首次 base 累计后累计 peakKiB | 1240256 | 1061272 |
| 全任务最高 peakKiB | 1339308 | 1339500 |

即该子集约 2% 端到端改善，两个配对块方向一致；不是手机速度保证。base 累计阶段峰值约少 174.8 MiB，但全任务峰值仍由后续解码/warp/scratch 决定，**未降低到比原来少 200 MB**。四份保留下来的 DNG SHA256 全部相同（`f8a67516afc821a6fd031afe3fe13d68acc951f6d10f8bfedb2c2cf919d8da01`），所有 RGBA checksum 为 `5786808458133784515`。

另以 3000×2000 linear/JPEG 合成子集各三次检查，checksum 均与 base 一致，中位 merge 时间约减少 3%。纯动态 `focus-capi-check` 12/12，通过文件输入、取消与原有质量契约。

采用前核对 root focus/CMake SHA 并备份，只采用 focus 重构、新测试与追加的独立 CMake target；没有覆盖原 targets。当前 focus SHA `269C4AF88EC33AA6EFE441ABF986877A52DC66DA1F6DB1DEF45CB7AD923E5228`（比隔离已测源仅多准确注释）。实际 CMake App 与 `dapple_focus_pyramid_tests` 构建通过，模拟器运行该 target 的 allocation 3/0、self 75/0；从实际 App native 产物生成 `adopted-focus/libdapple.so` 后，纯动态 CAPI 12/12 再次通过。`DAPPLE_BUILD_TESTS` 已恢复 OFF。新 ctest 名称 `focus.base_copy`、`focus.pyramid_reference`，本轮 Android 跨编译产物经 ADB 手动运行，不冒充 Windows 本地 ctest 已执行。

证据：`focus-copy-{red,green-allocation,green-reference,green-self}.log`、`focus-copy-reference-base-*.log`、`focus-copy-pair-*.log`、`focus-copy-paired-results.json`、`focus-copy-paired-output-sha256.txt`、`focus-copy-synthetic-*.log`、`focus-copy-capi-check.log`、`focus-copy-cmake-*.log`、`adopted-focus-identity.json`、`focus-adopted-capi.log`。

## 全景既有失败的补充定位

只在审查副本插入错误上下文，未修改产品算法或既有断言。竖构图 baseline 的两个失败均为 case 12：4 张、yaw −27/−9/9/27、HFOV 30°，cyl/sph 都在特征连通分量不足时失败，而非产出后旋转了90°。原始 synthetic 的 framesUsed/yaw 失败仍需继续分析，不能用本次定位宣称已修复。

证据：`pano-portrait-diagnostic.log`，74 checks/2 failures。此定位避免把“无法配准”错误修成方向或裁切改动。

## 非基准帧曝光分析：已验证并采用

`DecodeOptions` 新增默认 `true` 的 `computeExposureAnchor`。普通打开、编辑、区域和导出继续使用原默认；HDR 按 `pickBase` 结果、focus 按实际 middle/显式 base 只让非基准帧跳过这项元数据分析。像素重建、颜色、尺寸、几何、其他 metadata 和 pano 路径不变。没有通过全局环境开关影响整个 App。

false 在 mosaic anchor 图像需求、cache/key/reference 入口、embedded async、fallback async/attach、region 和 JXL attach 处短路，既不提取参考预览，也不填入或消费 anchor cache；晚些默认 true 仍能正常求值。基准帧的完整 anchor 继续复制到合成结果。

### ABI 与红绿验证

这是 C++ options 布局变更，不能混用新 decoder 与旧调用方。先创建包含所有当前用户改动的完整隔离 snapshot/worktree，再独立配置 Android x86_64/API29/Release/GPU/GLES/JXL/OpenCV；依赖使用已有离线源，首次完整构建约 825 项。red 仅有新字段默认值，decoder/merge 尚不使用它；green 在同一全新 ABI build 增量改变策略。

测试分三次建立红灯，最后完整 red 为 166 checks/73 failures：false 仍提取预览、错误填充 anchor；六组 HDR/focus 的 auto/0/2 base 均实际提取 3 次。随后实现最小 guards 与 loader 策略，完整 green **166/0**：

- Full/Preview Bayer、非 CFA synthetic 及真实 Sony：false 提取 0 次、anchor 未求值，浮点像素逐位相同、普通 metadata 不变；false→true / true→false 缓存语义正确。
- Bayer region：已缓存与未缓存两种状态都保持像素/普通 metadata，false 不消费缓存，后续 true 不被污染。
- HDR/focus × base -1/0/2：合成成功，实际 base 正确，只提取 1 次，结果完整 anchor 与独立默认 decode 一致。这里重复三次同路径只检查调用策略，未冒充三张/35张压力基准。
- JXL 产品分支已 guard，但没有对应新 fixture，运行覆盖限制保留。

### 同 ABI 的真实 Sony 配对

固定五个不同 ARW、Full、align=true、5000×3332、900px JPEG+DNG。red/green/green/red，四个进程、各两次；每版本共四次。

| 项目 | red | green |
|---|---:|---:|
| merge wall 中位数 | 6.936404 s | 6.353642 s |
| 含预览+DNG中位数 | 7.117639 s | 6.600873 s |
| process CPU 中位数 | 13.499766 s | 12.554833 s |
| 全程最高 peakKiB | 1339432 | 1339184 |

此子集约 **7.3% 端到端改善 / 8.4% 合成本体改善**；不是 Find N5 或35张耗时的外推。两组配对方向一致，保存时间存在波动，单独列出了 merge 时间。四份 DNG SHA256 全同 `f8a67516afc821a6fd031afe3fe13d68acc951f6d10f8bfedb2c2cf919d8da01`；全部 RGBA checksum `5786808458133784515`。峰值内存基本不变，本项收益来自避免计算。

纯动态 CAPI 另外通过 focus 12/12、HDR checksum `2875609685871750111`、实际 GPU demosaic checksum `9175119126088941618`；没有把静态 checker 的状态当作 App GPU 证明。

### 采用与实际 App 原生构建

采用前逐项核对 manifest 的旧 SHA，备份原文件；五个产品文件与新测试逐字节等于已测 worktree，CMake 只追加目标。实际 root native 完整依赖重编约 110 项，App 与三个持续回归 target 成功；模拟器运行实际 target：decode analysis 166/0、focus allocation 3/0、focus self 75/0、merge GPU init 57/0。`DAPPLE_BUILD_TESTS` 恢复 OFF。

从实际 App native 产物生成 `adopted-decode/libdapple.so` 后，动态 CAPI 12/12 再通过，真实 Sony5 checksum 仍相同。decode timing 明确显示基准帧 anchor 约152 ms、四个非基准帧均0 ms；其余解码步骤仍执行。未安装新 APK，最终打包随剩余后端工作一起验证。

证据：`decode-analysis-{red,merge-red,region-red,green}.log`、`decode-analysis-*-manifest.txt`、`decode-analysis-adoption-result.txt`、`decode-analysis-build-identity.log`、`decode-analysis-actual-commands.log`、`decode-anchor-pair-*.log`、`decode-anchor-{summary,paired-results}.json`、`decode-anchor-output-sha256.txt`、`decode-analysis-{capi,hdr-smoke,gpu-smoke}.log`、`decode-adopted-cmake-*.log`、`decode-adopted-regression-*.log`、`adopted-decode-identity.json`、`adopted-decode-{capi,sony5}.log`。

## 下一阶段的内存测量依据

在已采用 base-copy 优化的版本增加审查 runner 的 opt-in 阶段内存查询，未改变产品算法。真实 Sony5 的若干阶段瞬时 footprint 约604–872 MB，而累计最高 RSS 约1.28 GiB；额外分配预算仍为1536 MiB。`xstream::budgetBytes()` 的源码契约是“当前还可分配的额外字节”，不是整个任务最多只能占用1536 MiB。后续预取必须把当前计算还需要的 scratch、下一帧 decode 峰值和 GPU 共享内存余量一起纳入该公共预算，最多一帧在途，内存不足时回到串行。

证据：`sony-real5-stage-memory.log`、`core/src/export_stream.h` 的 budgetBytes 契约与 `computeBudget` 的 process room 计算。本项采样用于资源规划，不将带额外查询的运行混入无 instrumentation 性能分布。

## 仍待实施与验收

仍待完成：受预算约束的解码与计算重叠、其他必要数据搬运的改进，以及景深/全景的进一步性能工作。非基准 anchor 省除已完成，不能用这一项代替流水线重叠或全景输入生命周期改造。

全景完整持有 N 张 RGB 的问题仍待改造；后续应在同一融合引擎内解耦帧获取与算法，保留现有低分辨率特征/接缝及全尺寸像素路径，按公共内存预算决定保留或重新读取。不得为省内存悄悄降低输出质量，也不能把重复解码成本藏起来。GPU 公共算子/驻留与调度仍需按热点和端到端证据推进。已有配准/去鬼影失败的原因与影响继续追踪。每项单独建立测试与基线，不把局部修复当作整个性能 Goal 完成。

## Bounded shared frame prefetch — measured candidate (2026-11-29)

A process-wide one-frame permit overlaps the existing file loader with the same focus engine. No new demosaic/fusion algorithm or worker pool. In-memory input stays serial; `DAPPLE_MERGE_PREFETCH=off` skips probe/admission. Admission reuses xstream additional-headroom policy, source decode peak estimate, remaining foreground scratch (28 bytes/output pixel at the selected scheduling points), 128 MiB safety, and conservative unified GPU-owned bytes. Unknown/overflow/busy conditions fall back to ordered synchronous decode.

Frozen worktree dynamic library: unstripped SHA256 `B623C1C53BA5C9984F9E2875607923393FAD1580D629E768715D9CE9DBD7F36C`; stripped emulator copy SHA256 `A2402305D8DDBD39D2FF9C16AAE883145CB505613F97972E341B2181E6C5C80C`. Emulator x86_64, Full, CPU demosaic, align=true, 5000x3332. One unchanged library, separate processes in off/auto/auto/off order, two samples/mode. These small distributions establish a local paired result, not phone performance or a broad statistical guarantee.

| Input / measure | off mean | auto mean |
|---|---:|---:|
| Five distinct Sony ARW merge wall | 6.503270 s | 5.161324 s |
| Sony with 900px JPEG + linear DNG | 6.686968 s | 5.3438885 s |
| Sony process CPU | 12.717649 s | 12.668600 s |
| Sony highest process peak RSS | 1306488 KiB | 1895056 KiB |
| 35 unique synthetic JPEG merge wall | 35.9143815 s | 27.5224785 s |
| JPEG35 process CPU | 61.3193815 s | 62.3868195 s |
| JPEG35 highest process peak RSS | 1305752 KiB | 1598276 KiB |

Sony end-to-end improvement ~20.1%; JPEG35 merge ~23.4%. JPEG35 timing excludes saving and represents generated distinct sharp-band frames, not a 35-frame Sony RAW bracket. All 35 load stages, 34 align stages and 35 merge stages execute; 34 prefetch launches, no duplicate bypass. Non-timing reports match exactly across all four runs per set. Sony RGBA checksum `5786808458133784515`, JPEG35 `13535312212490361055`; saved Sony DNG off/auto SHA256 `f8a67516afc821a6fd031afe3fe13d68acc951f6d10f8bfedb2c2cf919d8da01`.

Resource tradeoff is explicit: more peak memory to hold one decoded frame and overlap decoder scratch; no claim of reduced whole-job peak. A 1 MiB additional-budget override rejects all four Sony speculative jobs, succeeds serially at 6.481397 s and reproduces the checksum. Helper covers process-wide permit, unknown/overflow budgets, ownership, exception identity, wrong-index result rejection, cancellation and slot release.

Regression executions on emulator: file wiring 34 checks/0 failures (red 34/1), helper 55/0, focus allocation 3/0, focus float reference self 75/0, decode analysis 166/0. JXL fixture coverage still missing. These executables are isolated static-core tests; performance/identity evidence above comes from a pure dynamic CAPI runner.

Cancellation audit with the same Sony input, progress fraction .18 (actual first merge callback .21): serial callback 2.163225 s -> returned cancelled 2.179775 s (16.55 ms); auto callback 1.974225 s -> returned cancelled 2.410276 s (436.05 ms). The destructor must join one already-running decoder; LibRaw has no interruption point within that call. Do not describe this as instantaneous cancellation or suppress this cost. Original error is preserved and no future outlives its loader captures.

Evidence under tools/_dl/pipeline-audit: focus-prefetch-{green-manifest,root-vs-worktree.diff,paired-results.json}, focus-prefetch-{sony,jpeg35}-[1-4]-*.log, focus-prefetch-sony-dng-sha256.txt, focus-prefetch-cancel-{off,auto}.log, focus-prefetch-lowbudget-sony.log, focus-prefetch-wiring-green.log, frame-prefetch-integrated-green.log, focus-prefetch-{pyramid-allocation,pyramid-self,decode-regression}.log. Root source adoption and actual App native/package verification remain separate gates; do not infer them from this worktree result.

### Root adoption / actual App native verification

All nine manifest paths were adopted only after checking previous root SHA or ABSENT and backing up originals; root bytes match the measured worktree. Actual Android App native dependency rebuild (78 targets) succeeded and DAPPLE_BUILD_TESTS returned OFF. New stripped actual App library SHA256 `8FCBF9282E1AFC381FC8E6FC0A9340E0472DC3207E387A3B174792123613D836`.

Emulator execution of actual build targets: helper 55/0; wiring 34/0; allocation 3/0; pyramid reference self 75/0; decode analysis 166/0; merge GPU initialization 57/0. Pure dynamically linked CAPI focus regression 12/12. Actual App shared library Sony5 confirmation launched four prefetch jobs, merge wall 5.126601 s, checksum unchanged. This is confirmation, not added to the separate-library ABBA distribution. No new APK has been installed yet; final app packaging and broader remaining work are still required.

Evidence: focus-prefetch-adoption-result.txt and backup; prefetch-adopted-{cmake-on,build,cmake-off}.log; adopted-prefetch-library-identity.json; adopted-prefetch-{helper,wiring,allocation,pyramid,decode,gpu-init,capi,sony5}.log.

Actual App dynamic forced-GPU CFA smoke also completed with normal exit after the audit runner's explicit trim, checksum 9175119126088941618 unchanged; see adopted-prefetch-gpu-smoke.log. This verifies GPU path compatibility, not GPU speed versus CPU.

## Panorama residency work: baseline and artifact storage

Before changing panorama products, actual App shared library adopted-prefetch was measured with Full, longEdge=3000, CPU, two repetitions: three distinct JPEG panorama nativeTotal 1.285122/1.369283 s, peak RSS 456556/458668 KiB; four linear DNG panorama 1.971724/1.866166 s, peak RSS 500560/520264 KiB. These are small successful fixtures, not a large-camera-set memory result. Reports and stage details are in pano-cache-before-{pano3_jpeg,pano4_linear}.log. Repeated results within the unchanged process have different output checksums; control OpenCV RNG before making pixel-parity claims. Do not misattribute this existing randomness to cache lifetime changes.

The emulator was down to 134 MiB storage. All 152 generated result files (2,582,633,980 bytes) were pulled into tools/_dl/pipeline-audit/guest-results-archive, then every SHA256 checked against the guest before removing only the generated .dng/.jpg copies in /data/local/tmp/dapple-audit/results. Original camera inputs, fixtures, reference binaries and user photos were untouched. Free emulator space became about 2.5 GiB. Archive verification and SHA manifests are retained in guest-results-archive-{verification,sha256}.txt. Generated outputs can be inspected on the host; do not interpret their absence in that guest results directory as missing inputs or failed tests.

### Panorama cache red gate

Old-engine portrait3 JPEG reference write: 6 checks/0 failures. Read against the same untouched algorithm: 34 checks/2 failures, specifically no actual eviction/reload at 1 MiB additional cache budget. Cache-off, high-budget auto, low-budget auto and in-memory each reproduced all 5,235,540 RGB floats bit for bit (changed=0, maxAbs=0), critical report and selected base metadata bytes; file report paths matched usedIndices. The red target only adds zero-valued internal counters, not residency behavior. It does not yet cover EXIF rotation, heterogeneous sizes, cancellation or source mutation. Existing synthetic thresholds were unchanged.

Runner unstripped SHA256 `31FC0A120F628C65FDE82E36F5A33E8162DC41AF1FE5EB2527140F34C8EC818A`. Emulator reference is /data/local/tmp/dapple-audit/pano-cache/reference.bin. Evidence: pano-cache-reference-write.log, pano-cache-red.log, pano-cache-red-build.log. The reference is retained before any cache implementation so the green candidate cannot redefine its own expected output.

### Follow-up hotspot check: shared CPU row execution

Current focus.cpp still runs the final sharpness power pass, Laplacian weighted accumulation rows, invalid-warp replacement and reconstruction normalization rows serially (source loops at approximately 109, 134, 245 and 270). These are independent across rows, unlike accumulation across frames. core/src/parallel.h already provides persistent pool execution, worker exception propagation and nested inline execution; no additional pool is needed to test row parallelism. Its submit mutex serializes jobs: decoder prefetch and foreground processing can contend on the same pool, so arithmetic independence alone does not establish an end-to-end gain. A later separate candidate must preserve per-pixel floating operation order and cancellation, compare the prefetch-on path as well as serial baseline, and be measured before adoption. No row-parallel implementation has been made during panorama cache validation.

### Panorama residency intermediate green — not adopted

Worktree-only cache implementation passed the retained OLD-engine reference: 34/0, all four paths bit-identical over 5,235,540 floats, critical report/all ShotMetadata fields preserved. A separate Android no-OpenCV source-TU compile succeeded (not a full no-OpenCV link/build). Product math is shared through FrameStore/FrameRecord; independent geometry/meta remain valid after optional RGB eviction. Initial decode order is preserved. Scoped pins prevent eviction of active pixel storage; reload verifies sampled file key, size, mtime and actual dimensions/scene semantics. Reload uses original decoder/quality, suppresses only recomputation of exposure anchor, and contributes to secLoad rather than double-counting feature/compose clocks.

Frozen runner SHA256 `F5EB3493573E87DBC45283A82DA72DAF9C4B74335A0ACD80918F5980C879D0A8`; unstripped shared library `B6214928DD61E91761BBC76716F8C6CEA4F4CAECADEBD502489EEDEFB205DB69`. Archived stripped check/library under pano-cache-green. Root pano.cpp remains unchanged; no adoption or APK claims.

Pure dynamic CAPI, four distinct 3000x2000 linear DNGs, output3000, off/auto/auto/off separate-process pairing (two samples/mode):

| Budget / measure | off | auto |
|---|---:|---:|
| Forced 1 MiB additional budget, mean merge | 1.8934275 s | 3.494813 s |
| Forced budget, mean including JPEG+DNG | 1.948331 s | 3.550173 s |
| Forced budget, highest process RSS | 493828 KiB | 282592 KiB |
| Normal budget, mean merge (no saves) | 1.872508 s | 1.9093015 s |
| Normal budget, highest process RSS | 493508 KiB | 493688 KiB |

All eight non-timing reports match, framesUsed4, RGBA checksum `8927015360557836256`. The forced-budget candidate saves about 42.8% peak RSS but costs about 82.2% end-to-end time. Normal-budget guard/probe overhead was about 2% in this small local sample. This is a memory/cost tradeoff, NOT an accepted universal speedup. Evidence: pano-cache-{green,nocv-compile}.log, pano-cache-pair-[1-4]-*.log, pano-cache-normal-[1-4]-*.log, pano-cache-paired-results.json.

To avoid repeatedly decoding full originals just to recreate small analysis images, the next separate candidate retains exact registration/seam gamma8 proxies when an original is actually evicted. No proxy resampling chain or lower-quality compose is allowed. The seam proxy stores its scale and is usable only if it matches the later first-kept-frame scale exactly; otherwise original-float fallback remains. Optional proxy allocation failure must fall back to reload, not fail the job.

New proxy red gate executed: 37 checks/3 failures, exactly missing featureProxyHits, seamProxyHits and at-most-one-compose-reload-per-input. Original 34 checks and old full-float reference remain green. Runner SHA256 `EE9F4D21F2EA71F8A4B9B8C024E791C9AF37E6F69E53D98EF6927ABABAA83B92`; evidence pano-proxy-red.log/build log and archived pano-proxy-red/check. Proxy implementation is authorized only in the isolated worktree; root adoption waits for correctness, edge cases and new performance/resource pairing.

### Exact analysis-proxy reuse — worktree green, adoption pending

Proxy candidate passed 37/0 against the OLD-engine full-float reference, including actual feature/seam hits and at most one full compose reload per original in the equal-size low-budget case. Runner SHA256 `B7966C96E95D864DBFCA171572246719271497AA8E1D23870F82803821084D99`; shared library `2E08A9F0BAC1B3C38662E6AAE062C826B5F5D2B8D1C92F6308E53E721A381CA5`. Archived stripped pair in pano-proxy-green. No change has been adopted to root pano.cpp.

Only an actual eviction creates optional gamma8 registration/seam proxies, directly from the original float formula. Used proxies are moved out and released; no chaining from registration proxy to seam proxy. Seam scale must exactly match the later first-kept-frame scale, otherwise original-float acquisition is retained. Optional proxy allocation errors fall back to reload (source-reviewed; failure injection is not yet covered). Metadata/geometry and full-size compose stay in the same engine.

Separate dynamic-library A/B/B/A, four linear DNGs, same 1 MiB forced additional budget, full quality/output3000 including900px JPEG+DNG: intermediate cache-only total3.547262/3.583641 s; proxy2.470994/2.524246 s. About29.95% lower mean end-to-end time than the cache-only intermediate, at essentially identical process peaks (about283000 KiB). It remains slower than the unrestricted all-inputs-resident baseline around1.95s: bounded retention costs one extra full decode when originals cannot be kept. No universal speedup claim.

Normal-budget same-library off/auto/auto/off merge: off1.897567/1.870616 s; auto1.894178/1.897560 s. Difference is about0.63% in this small sample, within the observed spread; earlier cache-only sample showed~2% overhead. More samples are required for any strong normal-path speed claim. All output checksums remain8927015360557836256, critical reports equal. Saved DNG SHA256 `daf3a9e49d77915a15644e4f6350fc701acf716f9b1da9f1a9642ca6d1752b36` identical between intermediate and proxy variants. Reported sequential-stage sum is within~1.5ms of merge wall; proxy work is assigned to features/seams and reload to load without double counting.

Evidence: pano-proxy-{green,pair-[1-4]-*,normal-[1-4]-*}.log, pano-proxy-paired-results.json, pano-proxy-output-sha256.txt. Edge tests (heterogeneous sizes, rejected first frame, actual EXIF rotation, cancel, deletion/replacement) are being added separately before root adoption. Existing failures and assertions remain unchanged.

### Panorama final adoption and actual App native gate

Final readability/persistent-test version passed the original reference37/0 and edge-self85/0. Edge results use two matched frames out of each three-photo mixed/EXIF fixture, matching the off baseline; dropped-first case uses indices1,2 and has seamProxyHits0, proving scale-mismatch fallback. Delete/replace callbacks report source-changed/unavailable before any compose reload; cancellation at features/blend starts no new reload. Real EXIF6 stored1500x1000 decodes upright1000x1500. Proxy OOM injection remains source-reviewed only.

Four adoption paths were verified against manifest ROOT old SHA/ABSENT, backed up and copied byte-for-byte from the tested worktree. Final pano.cpp SHA256 `1D03433BC5DA8116B7FD0B4DB57795C1E75E58C7DBBA90BCADD6126FC63EDE4C`. New persistent ctest entries are pano.cache and pano.cache_edges; edge-self atomically creates a unique output subdirectory, retaining existing artifacts. Android tests were run manually on the emulator, not presented as host ctest. MSVC/Apple dead-section test-link settings were only source-reviewed.

Actual App native build succeeded; tests option restored OFF. Stripped App library SHA256 `660EDC888F12F54CDF571F8FD9A671193159934DBD78550BA58F571C7EC0B4A6`. Actual build targets: pano old-reference37/0, pano persistent edges85/0, shared prefetch55/0, focus file wiring34/0, allocation3/0, pyramid75/0, decode analysis166/0 and merge GPU-init57/0 (512 checks total). Pure dynamic focus CAPI12/12. Actual App dynamic forced-budget4linear pano merge2.428191s, peak282644KiB, unchanged checksum8927015360557836256.

HDR smoke distinguished two inputs rather than comparing unlike checksums: actual linear DNG checksum2875609685871750111 is unchanged. Bayer HDR actual after-pano merge13.336630s/checksum13411652944898922737; the previous adopted-prefetch library on the SAME Bayer input gives13.642764s/the same checksum. The long bright-frame ECC phase also exists in the control; it is not evidence of panorama causing an HDR slowdown. These are smoke observations, not a new statistically paired optimization claim. Forced GPU focus CFA also passes with three actual gpu-node logs/checksum9175119126088941618; normal process exit uses the audit-only explicit device trim already documented.

Evidence: pano-cache-{final-manifest,root-vs-worktree.diff,adoption-result}.txt/diff and backups, pano-final-{reference,persistent}.log, pano-adopted-{cmake-on,build,cmake-off}.log, adopted-pano-library-identity.json, adopted-pano-*.log, pano-control-hdr-bayer.log. The old-engine reference was pulled to host and SHA-verified (`5705a8f1fac54d180151fed5d96f967bc592f1d5f74d523647cb0173d7972520`). Final APK packaging/install remains pending.

### Next isolated focus row-execution experiment

A shared checked-row helper's serial stub passed16/17 contract checks and failed exactly actual worker participation (CHECKED_ROWS_THREADS1). Existing main/background pools and thread counts remain unchanged; no focus caller has been modified yet. Full per-row values, once-only coverage, caller-only checkpoints, tiny/nested inline behavior and non-std exception identity are covered. The small sleep in this contract fixture only forces scheduling and is not speed evidence. The current scalar focus implementation wrote an independent full-float reference before integration (24/0); saved as focus-checked-row-reference.bin. Only weighted Laplacian accumulation will be considered in the next causal trial, not the historical multi-file row-loop bundle.

### Checked-row candidate decision: NOT adopted

The common helper executed with4 worker/caller threads and passed17/0. Original small focus reference read50/0, allocation3/0, file-prefetch wiring34/0, prefetch helper55/0 and pure dynamic focus CAPI12/12 also passed. The original reference cases were below65,536 pixels, so they alone could not establish actual focus parallel-branch parity. An independent audit-only variant linked the actual OLD scalar root core archive, with only the first fixture enlarged129x97→513x385, wrote24/0; the candidate off/on read the OLD large full-float snapshot with100/0. All negative colors, headroom and critical report fields match exactly. This is stronger than a self-generated candidate reference. Reference identities/build recipe are retained in focus-rows-large-reference-identity.txt.

Sixteen separate-process runs: each set/prefetch condition uses rows-off/on/on/off, two samples/mode, Full/5000/align=true, same frozen candidate library. Sony prefetch-on includes900pxJPEG+DNG; other cohorts omit saves, so only within-cohort comparisons are made.

| Cohort | rows off wall mean | rows on wall mean | CPU off/on mean |
|---|---:|---:|---:|
| Sony5, prefetch on, incl saves | 5.2737135s | 5.261164s | 12.4929915 /12.867551s |
| Sony5, prefetch off, merge | 6.534931s | 6.5110525s | 12.7568205 /13.321208s |
| Unique JPEG35, prefetch on, merge | 27.4815315s | 27.101204s | 62.5307645 /66.076016s |
| Unique JPEG35, prefetch off, merge | 36.036242s | 35.844532s | 61.512563 /65.294135s |

Wall differences are only~0.24–1.38%; CPU cost rises~3–6%. With prefetch on, JPEG35 highest RSS also rises1567024→1659164KiB. All reports excluding timing match; Sony saved DNG SHA remainsf8a67516afc821a6fd031afe3fe13d68acc951f6d10f8bfedb2c2cf919d8da01. Tiny wall gains do not justify CPU/overlap-memory cost or extra production complexity. The entire checked-row/helper candidate is **not adopted**, including its new production helper and flag. Root focus SHA remains1D0EF6F7275F5F560D540F21F4B1F7CE66D47689B5D73ECE7F1019EBE15ECB6D, parallel.h47D0B87C86DD25353F741C153536B6544E9C23C1581D36969786983F5A869F9A. Frozen worktree and ignored audit artifacts remain available; no accepted earlier optimization was reverted. No further unmeasured row-loop expansion is planned in this goal.

This does not prove that more threads can never help a real phone; it shows why this particular emulator-backed candidate is not a supported improvement. Specific bandwidth/scheduling causes were not measured and are not asserted. Evidence: focus-checked-rows-{green-manifest,paired-results.json,root-vs-worktree.diff}; focus-rows-{sony,jpeg35,noprefetch-sony,noprefetch-jpeg35}-*.log; focus-rows-old-large-reference-{write,read}.log; parallel-rows-checked-{red,green}.log; focus-rows-green-*.log.

### Integrated regressions before final APK

Fresh Flutter full run1124 passed/1 skipped, exit0, about45s. All68 preexisting golden files were backed up;21 changed generated images were archived and originals restored with SHA checks. Final golden count68. See flutter-final-regression.log and flutter-final-goldens-{before.json,restoration.txt}.

A checker linked actual adopted root static core plus its CAPI objects, never libdapple.so, repeated the original algorithm filters. Results: HDR synthetic35/3, HDR fusion10/0, new HDR-stage cancellation40/0, pano synthetic22/3, portrait74/2, CAPI merge45/1/1skip, sequence33/0, JPEG capture14/0, preview handoff33/0, JPEG HDR reference5/1 and degenerate4/0. The ten original failures reproduce the exact same assertions and values after ignoring source-line shifts from added tests; all successful portrait canvas lines also match. No threshold was modified. These tests are not all green, and they do not establish App GPU singleton state. See test-final-*.log, native-final-regression-exits.json and native-final-baseline-failure-comparison.json.

Final APK build initially failed before compilation because PowerShell split an unquoted dotted Gradle property into a task name. The original failure log is preserved in final-apk-build-argument-error.log; quoted argument-array retry is running with the same x86_64/AUTO-AI/GPU/GLES configuration. Packaging/install/runtime identity remain outstanding at this checkpoint.

### Final APK identity, selected Gradle configuration and runtime verification

Gradle selected `app/build/.cxx/Release/4c6v5818/x86_64`, rather than the earlier explicitly reused `app/android/app/.cxx/Release/h55c614v/x86_64`. Both use the current root sources, Release O3, AUTO-AI, GPU/GLES; the packaged ELF is a different build and was NOT assumed equivalent merely from feature strings. Final APK SHA256 `F06FECBD7359F06D2D5306E1A69F5F71466CEF8DD898B5EBC98FD0891EEE4512`; its exact lib/x86_64/libdapple.so SHA256 `CF3EA23496FC77E80D52569F6ED0D82CE2F81254D4FC962CF65A1AC649A0E18B`. APK ABI list onlyx86_64; packagecom.dapple.dapple.audit, version1/1.0.0.

The final-config test targets were built against that actual Gradle build directory and executed again:512/0 across pano old reference37, persistent edges85, prefetch55, focus wiring34, allocation3, pyramid75, decode166 and GPU-init57. Tests option restored OFF. The exact library extracted from the APK—not an adjacent build output—also passes pure dynamic focus CAPI12/12, pano4linear checksum8927015360557836256, HDR linear2875609685871750111, real Sony5 checksum5786808458133784515 and forced GPU CFA9175119126088941618. Sony5 actual packaged confirmation inclJPEG+DNG5.173751s, saved DNG SHAf8a67516afc821a6fd031afe3fe13d68acc951f6d10f8bfedb2c2cf919d8da01. This single confirmation is not folded into earlier paired distributions. The first packaged pano smoke ran during host compilation, so its3.285804s is correctness/resource evidence only, not a fair timing comparison.

APK installed with replace/preserve-data to emulator-5580; installed base.apk SHA matches the delivered APK exactly (`final-installed-apk-identity.json`). Cold launch reports Statusok. Android binding explicitly opens libdapple.so with no desktop DAPPLE_LIB override; the running App maps its installed base.apk and logs actual dapple JPEG development/session rendering, Vulkan executor and NVIDIA present device. `/proc` APK mappings do not spell each inner .so name, so the record does not claim such a name was present in maps.

Actual UI smoke: a generated3000x2000 JPEG copied to a task-specific Downloads folder, scanned and imported through Android's real file picker; App native preview developed it and displayed the full photo. More menu opened, manual auto correction changed checkedfalse→true and showed its completion notice. The generated App copy was deleted through its confirmation dialog; gallery returned empty and the original Downloads fixture remained552063bytes. No owner originals or camera files were removed. Screens/XML and pid-filtered logs retained in final-{home,imported,editor-menu,auto-on,delete-dialog,after-delete}*, final-app-logcat.txt and final-app-maps-all.txt.

Build/install evidence: final-apk-build.log, final-apk-identity.json, final-apk-badging.txt, final-apk-install.log, final-app-launch.log. Final native gate: final-native-{cmake-on,tests-build,cmake-off}.log and final-native-*.log. Exact packaged dynamic gate: final-apk-{focus-capi,pano-smoke,sony5,hdr-smoke,gpu-smoke}.log. Final physical Find N5/Sony transfer, actual camera-format samples absent here, AI runtime/video stub limitations and unchanged baseline failures remain explicitly outside the claims of this emulator audit.

Final closure inspection: required report/attachment artifacts8/8 present; original owner-input hashes5/5 unchanged; final-config512 checks and exact APK dynamic12 checks freshly confirmed. Exact packaged HDR cancellation returns cancelled in0.268783s. Installed App remains alive after import/auto/menu/delete smoke, with no fatal, unhandled or Flutter widget/runtime exception markers in the pid-filtered log. Delivery and installed APK hashes match. See final-delivery-verification.txt and final-app-logcat-after-smoke.txt.
