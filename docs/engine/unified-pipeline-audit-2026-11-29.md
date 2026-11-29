# 统一处理管线审查：运行证据与优化门槛

日期：2026-11-29。状态：首轮完整审查报告；产品实现尚未开始。已证实与未验证事项分别列出，后续优化结果另记，不覆盖本轮基线。

本文件保留实施前基线。已完成的后续修改、受控对照和最终 APK 验收见[优化验收汇总](unified-pipeline-optimization-summary-2026-11-29.md)。

## 结论先行

现有工程共享了解码器类型、EngineSession、部分 CPU 算子、HAL 和缓存，但不等于所有入口共享同一个初始化过程、GPU 设备和驻留图像。HDR、景深、全景的融合主体目前是 CPU/OpenCV 实现；渲染器支持 GPU，不能据此认定融合也使用 GPU。

已运行验证的一个入口问题是：冷进程直接调用合成不会安装已有 GPU 去马赛克 backend；先 Full open 后合成才会使用它。这影响 Bayer/X-Trans 重建能力的可达性，**不能解释没有 CFA 的 Sony YCC 样本全部耗时**，也不能直接推出强制 GPU 一定更快。

三条合成路径需要分别优化。当前合成样例中，HDR 和开启对齐的景深明显受配准影响；全景有较多特征匹配工作，同时完整保留全部输入照片。GPU 化融合有价值，但若不处理解码、配准和数据生命周期，端到端收益会被限制。

本报告中的“代码事实”“运行证据”“待验证”分别标注。所有本轮数字来自电脑 Android 模拟器，绝不是 Find N5 速度预测。

## 1. 基线与可复现范围

- Git HEAD：`2e3e41f1e89ca6659120e608c732e135e447b783`；工作区包含此前用户功能和未提交修改，未重置。
- 模拟器：`DappleAudit35`，Android 15/API 35，原生 x86_64，4 vCPU、8 GB RAM，WHPX；宿主 RTX 4090。实际 Vulkan 选择为 NVIDIA 硬件，非 SwiftShader。桌面独立显存与手机统一内存架构不同。
- ADB：独立服务端口 5038，serial `emulator-5580`，避免另一套 ADB 的版本冲突。
- App：`com.dapple.dapple.audit`；Flutter debug，native **Release `-O3 -DNDEBUG -g`**。NDK `28.2.13676358`。历史手机 native `-O2` 不能与此当作同配置比较。
- APK SHA256：`2C2CE2A3765A3A664CAD36513D5206E725FADC1CA15DE165CAD56A5DD9239559`。
- APK x86_64 `libdapple.so` 与 `current/libdapple.so` 哈希一致：`5F7A8D48B176B0A113DE470884713214B40F933C112EA85C69446430BD1DBB91`。
- `current` 保留未交付 HDR 基准引导/特征缓存候选。本轮性能基线使用隔离的 `basehdr/libdapple.so`：只把 HDR 对象换回 HEAD 原始实现，其他对象、参数、C API 和依赖保持一致；原工作区和原 archive 不变。它不是“整个项目退回 HEAD”。
- 之前未证明收益的 row-loop 候选已归档撤回，不能再当作已安装版本。
- 此 x86_64 构建没有 AI runtime，FFmpeg 软件视频为 stub；不能宣称运行覆盖了对应能力。

权威记录位于 `tools/_dl/pipeline-audit/`：`baseline-manifest.json`、`native-sha256.csv`、`source-sha256.csv`、`worktree-status.txt`、`native-commands.log`、`baseline-commands.log`、构建/安装日志。该目录为本机审查工件，非产品输入。

### 测量方法

`capi-bench` 只动态链接 App 的实际 `libdapple.so`，通过 `dladdr` 打印加载路径；不混链静态 core 以推断 App 初始化。固定 Full quality、输出 longEdge、对齐选项，记录 merge wall、process CPU、900 px JPEG、DNG 保存、1280 px 校验渲染、进程峰值 RSS。

`nativeTotal` 包含合成、900 px JPEG 和 DNG 写盘，**不包含**最后用于校验的 1280 px 渲染。`peakKiB` 是进程累计峰值，可能包含前次运行保留的缓存和校验渲染，不是某阶段独占内存；不可把三次 RSS 相加。process CPU / wall 反映平均核使用量，不代表每个阶段都同样并行。

普通计时不启用 profiler，CPU 基线设置 `DAPPLE_GPU=0`；GPU 路径另测。simpleperf 使用 `task-clock:u`、500 Hz、DWARF 调用栈，单独采样；采样运行不混入无 profiler 性能分布。Children 百分比是包含子调用的 CPU 样本占比，互相重叠，不能相加或当作 wall/GPU 时间。

## 2. 实际入口与处理图

```mermaid
flowchart TD
  Import[导入 / FTP 入库] --> Develop[AppState._develop / Preview 2048]
  Edit[编辑器 / SessionCache] --> Preview[open Preview 2048]
  Detail[放大局部 / 最终导出] --> Full[openRegion / open Full]
  Merge[NativeMergeEngine isolate] --> CAPI[dapple_session_open_merged]
  CAPI --> HDR[mergeHdr]
  CAPI --> Focus[mergeFocus]
  CAPI --> Pano[stitchPanorama]
  Develop --> Dec[DecoderRegistry / LibRaw 或 JPEG decoder]
  Preview --> Dec
  Full --> Install[安装 demosaic GPU backend]
  Install --> Dec
  HDR --> Dec
  Focus --> Dec
  Pano --> Dec
  Dec --> Host[CPU SourceImage / float RGB]
  Host --> Engine[EngineSession / SourceStore]
  Engine --> CPU[CPU executor]
  Engine --> RenderGPU[GPU executor / HAL]
  HDR --> MergeCPU[CPU 对齐 / 融合]
  Focus --> MergeCPU
  Pano --> MergeCPU
  MergeCPU --> Result[合成 SourceImage / 结果 session]
  Result --> Engine
  Result --> DNG[CPU 线性 DNG 保存]
```

代码入口：`core/src/capi/open.cpp:71`、`:140`；`core/src/capi/merge.cpp:99`；`app/lib/services/merge_engine.dart:154`；`app/lib/services/session_cache.dart:164`；`app/lib/state/app_state.dart:1429`、`:1684`、`:2125`。

普通 Gallery 已生成的 JPEG 使用 Flutter `Image.file`，不重新走 native RAW develop。嵌入预览提取、2048 主图、局部 detail、最终 Full export 是不同的工作与生命周期，不能把它们的耗时统称“解码”。

### 格式与 CPU/GPU 分工

| 分支 | 解析、解包 | 像素重建/转换 | 后续渲染 |
|---|---|---|---|
| Bayer / Sony ARW2 CFA | LibRaw CPU；ARW2 有已有 OpenMP 行并行 patch | Full/region 的现有 demosaic 节点可按设备测量选 CPU/GPU；普通 Preview 可 CPU binning | EngineSession CPU/GPU |
| 富士 X-Trans | LibRaw CPU；压缩 strip 有已有 OpenMP patch | 已有 half/full/region GPU kernel 与 CPU fallback，分别缓存设备测量 verdict | 同上 |
| Sony 线性 YCC、无 CFA | mosaic loader 拒绝；回 LibRaw CPU 路径 | CPU YCC tile 解包/颜色处理，16-bit RGB 临时输出再转换 float；不需要 Bayer GPU demosaic | 同上 |
| mono / sRAW / linear RGB DNG | 无 CFA fallback | CPU；单通道扩 RGB；Preview 请求不保证真的半尺寸解码 | 同上 |
| mosaic DNG | 共用 CFA / crop / opcode 路径 | 某些 opcode、压缩、几何条件拒绝 region/stream，退回 whole | 同上 |
| JPEG XL 压缩 DNG | 特殊 libjxl 分支，取决于构建支持 | CPU decode；不是普通 CFA 快路径 | 同上 |
| JPEG / PNG | stb CPU decode（8/16 bit） | CPU 色彩/方向/缩放 | 同上 |
| HEIC 等平台格式 | resolveSource / Android transcode 后转 PNG | 系统 codec 能力须单列；native 白名单不直接支持全部格式 | 转换后同上 |

主要源码：`core/src/decoders/libraw_decoder.cpp:698`、`:716`、`:744`、`:818`；`core/src/decoders/libraw_mosaic.inc:133`、`:136`、`:512`、`:582`；`core/src/decoders/jpeg_decoder.cpp:233`、`:373`；`cmake/Dependencies.cmake` 的现有 LibRaw patch；`app/lib/state/app_state.dart:1324`。

LibRaw 和“能否使用 GPU”是两个层级：容器读取/压缩解包可以仍由 LibRaw CPU 完成，再由已有 GPU 重建或渲染节点接手。不能把“使用 LibRaw”解释成整个处理必须 CPU，也不能把“GPU 融合”解释成压缩 RAW 全部 GPU 解码。

## 3. 初始化、共享与实际 GPU 验证

代码事实：Android 启动会启动/预热 **render provider**，并非完全没有 GPU 初始化。`dapple_gpu_status_json` 也会安装 render provider。但 `installGpuBackend()` 的产品调用位于 Full/>2048 open 和 region open，merge loader 直接调用 decoder，不经过这条入口。

去马赛克 backend 维护自己的 HAL device，render executor 使用另一套 context；两者共用 HAL 选择逻辑而非同一设备对象。GPU demosaic 结果目前返回 CPU float RGB；后续 renderer 会重新建立 SourceStore/上传，尚非贯穿解码、合成和显示的单份 GPU 驻留图像。

### 运行证据：冷合成与 Full-first

同一 `basehdr` 动态库，3 张 3000×2000 Bayer DNG，focus align=false，`DAPPLE_GPU=1 DAPPLE_DEMOSAIC_NODE=gpu`，每次独立进程：

- 冷直接合成：render 状态 ready/Vulkan/NVIDIA，merge 0.849 s，没有进入 GPU demosaic 日志。
- Full-first：预先 Full open+render 成功；随后合成明确出现 3 次 `gpu node 3000x2000` 日志，merge 1.107 s。
- 单次稳定阶段日志约 110–112 ms/帧：CPU window build 100–101 ms，submit/wait 9 ms，readback hand-off 1 ms。**本样例不能把慢归因于 readback；CPU 窗口准备占主导。** 日志计时含交叠，不能机械相加推断所有传输成本。
- 这是用于证明路径可达性的强制 GPU 实验；单次结果不能作为选路策略或性能承诺。CPU/GPU 的输出 checksum 不相同，后续修改必须做 float 图像容差和画质比较，不能要求不合理的跨实现 byte hash 相等。
- Full-first 合成和校验均完成后，进程退出返回 134：`pthread_mutex_lock called on a destroyed mutex`。符号化堆栈为 `GpuDemosaic::~GpuDemosaic → VkDev::waitIdle → vulkan.ranchu processPipeInit`，发生于 `__cxa_finalize`。这是模拟器 GPU 驱动/静态销毁边界问题，尚不能认定是真机同样崩溃。该测试整体未通过，不能只拿 RESULT 当成功。显式资源 trim 对照仍待验证。

对照补充：同一动态库，成功关闭所有 session 后通过现有 `dapple_memory_trim(2)` 显式释放 demosaic device，再正常退出，返回 0。合成仍实际运行 GPU。这是审查 runner 的 opt-in 清理，不是产品驱动修复；日志 `gpu-init-full-trim.log`。释放后 mosaic cache、GPU free pool 均为 0，但 renderer 仍有约 27.8 MB 活跃 device memory，说明 trim 不等于销毁整个渲染 context。

证据：`gpu-init-none.log`、`gpu-init-full.log`、`gpu-init-full-crash.log`、`gpu-init-full-trim.log`。

### 共享矩阵

| 能力 | 已共享 | 未共享/限制 |
|---|---|---|
| DecoderRegistry | 相同 decoder 实现；下游部分静态 cache | C API open 与三类 merge 各自 registry 实例；不自动共享已解码 float 图 |
| Dart SessionCache | 同 photo 的 open Future / editor session | 合成提交文件路径，重新进入 loader；不是复用 editor float/GPU frame |
| mosaic / anchor cache | 进程内可复用缓存 | 无 CFA fallback 与支持条件不同；不能假定相同文件总会命中 |
| ThreadPool | core CPU 并行设施；已有 parallelRows | OpenCV 自身线程池、LibRaw OpenMP、异步 preview 不是统一的全局预算 |
| HAL | 后端选择、设备/资源抽象、部分公共算子 | demosaic 与 renderer device/context 独立；三类融合没有接 GPU merge graph |
| SourceStore | session 的 CPU 图引用与 render cache | 新 store identity 不等于按文件复用；GPU 重建结果会先读回 CPU |
| 预算 | export、mosaic cache、GPU pool 等已有预算 | cache 空闲上限不等于合成活跃分配总上限，尤其 pano 全帧容器 |

## 4. 缓冲区与重复工作

令 `P=W×H`，`N` 为帧数。float RGB 为 `12P` bytes，float 单平面为 `4P`，RGB16 为 `6P`，RGBA16F 为 `8P`。

```mermaid
flowchart LR
  File[压缩文件] --> Unpack[LibRaw 解包 / mosaic 或 RGB 工作区]
  Unpack --> CPU[CPU float RGB 12P]
  Unpack --> MosaicGPU[GPU CFA tile]
  MosaicGPU --> Readback[GPU读回 / CPU float RGB 12P]
  Readback --> CPU
  CPU --> Store[MemorySourceStore 引用同一张 CPU 图]
  Store --> Upload[转换并上传 RGBA16F 8P]
  Upload --> Render[GPU render intermediates]
  CPU --> Merge[CPU merge intermediates]
  Merge --> Output[CPU merged float RGB]
  Output --> Store
```

**已核对的必要区别：**

- `MemorySourceStore` 构造保存引用，`asMat` 是 view，并非整图复制。移动 `SourceImage` 到结果 session 也不是再复制全图。
- 无 CFA fallback 的 `dcraw_make_mem_image` 有 RGB16 临时；随后转 float。现代码在 float 分配前 `raw.recycle()`，不能错误地把所有 LibRaw 工作区都算成同一时刻仍存活。
- generic `resizeToLongEdge` 在无需缩放时按值返回也可能复制；必须按实际 caller 与移动语义逐处确认。
- focus 的 `ImageF working = base.linear` 是真实 `12P` 副本；重建 Mat → ImageF 也有复制。金字塔 RGB+权重累计约 `16×4/3×P`，5000×3332 时约 355 MB（十进制），还不含 base、当前输入、guide、warp、重建等。
- HDR RAW 为逐帧 streaming；JPEG Mertens 分支保留 gamma float stack。9 张约 26 MP 输入，仅 RGB stack 就约 2.8 GB（十进制），还不含原图和金字塔。
- pano 完整保留所有 SourceImage 后才特征/估计/compose；20 张 26 MP 仅输入 float RGB 约 6.24 GB，输出尺寸限制不能消除这部分。之后还有缩放、warp、mask、CV16S blender 输入与多频段金字塔。
- mosaic embedded anchor 已检查缓存才启动 future；不要再次“优化”一个已存在的避免重复提取逻辑。非 CFA fallback 的非基准帧 anchor 分析是否可省，必须先证明合成/元数据契约，不可直接删掉。

GPU 复制量不能只凭 RSS 变化测出。本轮 demosaic 有分段日志，CPU baseline 没有 GPU 上传/回读；完整 HAL 传输计数仍是后续 instrumentation 项，不把理论字节公式冒充实测总流量。

## 5. 三类合成的固定输入基准

程序化输入复用现有 tests 中的图像生成和 DNG writer，不使用用户照片。HDR 3 张 −2/0/+2 EV；focus 3 张不同清晰区域；pano 3/4 张已知 yaw。每个输入 roundtrip probe 验证尺寸、ISO、快门、光圈、EV。原 linear DNG writer 不保留完整曝光 EXIF，审查工具追加 EXIF 并验证；不可据此宣称产品 DNG writer 已保存完整元数据。

small 为 1536×1024；large 为 3000×2000。每案例 3 次同进程重复，属于首轮加缓存重复，**非三次全冷 I/O**。未运行 35 张真实相机栈，不能线性外推手机耗时。不得用重复同帧伪造 35 张融合压力：focus 代码会跳过完全相同输入的累计。

### 普通计时（CPU；中位数，秒）

| 输入 / 输出 longEdge | 对齐 | merge wall | 含预览+DNG | process CPU | 进程峰值 MiB |
|---|---|---:|---:|---:|---:|
| small focus linear /1536 | 关 | 0.278 | 0.315 | 0.311 | 190.5 |
| small focus JPEG /1536 | 关 | 0.252 | 0.282 | 0.416 | 158.4 |
| small HDR linear /1536 | 开 | 1.239 | 1.287 | 1.770 | 340.4 |
| small HDR Bayer /1536 | 开 | 3.402 | 3.442 | 4.488 | 349.6 |
| small pano 3 linear /1536 | — | 0.680 | 0.714 | 0.984 | 190.9 |
| small pano 4 linear /1536 | — | 1.034 | 1.064 | 1.565 | 209.3 |
| large focus linear /3000 | 关 | 1.074 | 1.147 | 1.206 | 516.9 |
| large focus JPEG /3000 | 关 | 1.012 | 1.078 | 1.659 | 485.4 |
| large HDR linear /3000 | 开 | 4.465 | 4.55 | 6.088 | 1103.2 |
| large HDR JPEG /3000 | 开 | 5.311 | 5.37 | 7.900 | 1070.8 |
| large pano 4 linear /3000 | — | 1.844 | 1.89 | 2.702 | 507.6 |
| large pano 4 JPEG /3000 | — | 1.737 | 1.77 | 3.234 | 489.0 |

完整 min/median/max、预览/保存与报告阶段数字见 `measurements.json`、`baseline-summary.json`、`large-summary.json` 及原日志。表中四舍五入不用于收益验收。

**失败不能删掉：** small HDR JPEG 的 frame 2 无可靠特征/相关性而失败（4.009 s），没有产出；相同生成规则 large JPEG HDR 成功。这反映当前配准对输入尺度/纹理的敏感性，尚未归因为产品算法 bug 或 fixture 不适用，不能降低断言后标绿。所有本轮 pano 3/4 运行的 framesUsed 均等于输入数量。

### HDR 专项

large linear 报告 load 约 0.52 s、align 约 3.68 s、merge 约 0.16 s；large JPEG align 约 4.09 s、fusion 约 0.75 s。报告计时边界不完整，尤其 JPEG secLoad 不包含所有非基准加载；使用外部 wall 为端到端权威，不能强行把 report 秒数加和当完整时间。

simpleperf JPEG HDR：9242 样本，丢失 0；`alignFrame` Children 38.91%、ECC 26.79%，warp 工作还分布在 OpenCV worker。原始报告包含 CPU decoder、Mertens、滤波和分配。融合不是当前样例唯一/最大问题。

代码确认原始 JPEG 分支重复计算 base median/registration；RAW/JPEG 都可能重复提取 base features。当前 worktree 的缓存候选尚未经过本轮配对性能与全部质量验证，不能先宣称已优化成功。ghost coarse-cell 写入存在归约关系，不能直接按行并行制造数据竞争。

### 景深专项

关闭对齐的 large linear 约 1.07 s：load 约 0.50、merge 约 0.51。另开对齐的采样运行共 6 次：merge wall 2.432–2.506 s，report align 1.375–1.427 s，load 0.500–0.561 s，merge 0.483–0.490 s。这两组用于区分路径，**不能把带 profiler 的差值当作纯对齐加速比例**。

补充无 profiler 的同输入、开启对齐 3 次：merge wall 2.509438、2.418694、2.399185 s，中位数 2.418694 s；nativeTotal 中位数 2.487714 s，峰值 521.0 MiB。三次 checksum 一致。日志 `focus-aligned-unprofiled.log`。

simpleperf：7192 样本，丢失 0；ECC Children 46.86%，`project_onto_jacobian_ECC` 18.53%，bilinear remap Self 20.66%。已有 OpenCV worker 与 core 并行工作，不是“完全单线程”；仍有明显串行依赖和低平均核占用。更高并行度需要配合内存预算、避免 OpenMP/OpenCV/core 多池过度竞争。

当前 file loader 内存约为 base+当前帧+金字塔/warp scratch，而不是所有 N 张 float 图。可研究有界预取以重叠解码/对齐/累计，但不能无界并行加载 35 张。已有 HAL 能力可用作后续共享 GPU pyramid/warp/accumulator 的基础；不能先另建一套色彩处理。

历史 Find N5：同首版库分别出现约 77.481、83.785 s；未交付候选出现约 90.461 s（加预览/保存约 90.845 s），小样本 ABBA 又没有一致恶化。没有当时的 CPU 频率、温度、系统负载等完整证据，**无法证明“多线程必然造成 77→90”或“显存拷贝造成”**。恢复后的当前源码和模拟器路径需独立评价。

### 全景专项

large 4 张 linear：load 约 0.55 s、features 约 0.29、estimate 约 0.37、compose 约 0.60。当前报告把匹配/估计/接缝/融合部分合并，具体子阶段 CPU 样本可看，但尚无每项独立 wall instrumentation。

simpleperf：11310 样本，丢失 0；`BestOf2NearestMatcher::match` Children 25.33%、core ThreadPool work 44.64%，匹配与图像准备都值得处理。MultiBandBlender 明确 `try_gpu=false`；此 OpenCV 构建 OpenCL 关闭，UMat 不意味着硬件 GPU。

额外对照：同样 large 输入，输出限至 1536，merge wall 1.528–1.588 s，峰值约 413.7 MiB；small 输入同输出约 1.03 s、209.3 MiB。输出变小仍保留原输入开销。此对照不是纯“缩放函数耗时”，但与源码中先完整 load 再限 compose 尺寸一致。

同一 baseline 多次全景 1280 px checksum 可变；配准/匹配和浮点执行顺序需要使用几何、有效覆盖、像素容差和视觉检查验收，不能拿一次 hash 或 framesUsed 单独证明画质。不得为性能测试强行接受丢帧。

## 6. 外部方案与可借鉴范围

[Deptheos 架构](https://github.com/ryanmitts/deptheos/blob/main/docs/architecture.md) 将 FramePrefetcher 的读取/解码与 GPU 对齐、累计、融合交叠；RAW 仍有 LibRaw/DNG SDK 路径，iOS 另有 host decoder。这证明“GPU 融合与 CPU 解码协同”可行，不证明所有压缩 RAW 都在 GPU 解码。可借鉴有界预取、持续 GPU 驻留、共享算子和阶段化性能观察；桌面宣传速度不能映射为手机承诺。

## 7. 回归、失败与未验证事项

- 本轮实际 App 动态库 focus C API checker：12/12 通过。
- Flutter 全量回归本轮 1124 项通过、1 项跳过，退出 0。测试覆盖 FTP 地址/密码/入库对账、删除、集合、自动处理策略与编辑器等已有场景，但不代替物理相机传输。测试生成的 21 张 golden 已按运行前备份恢复，未覆盖用户修改；日志 `flutter-regression.log`。
- 本轮静态算法 checker 用相同 CAPI 对象/依赖与隔离 baseline-core.a，未混链 libdapple.so，不用于证明 App GPU 状态。原始 HDR synthetic 35 checks/3 failures、pano synthetic 22/3 均复现；不能归因于 HDR 缓存候选。
- FTP、密码、多选删除、集合、自动处理和编辑器需要保留现有修复并运行相应测试；模拟器不能完成 Sony 相机无线传输/USB 用户授权的真机验收。
- GPU Full-first 的退出错误显式 trim 对照已正常退出；新入口初始化修复实施前仍需回归 CPU/GPU 选路、自动 verdict、质量和取消。
- Fuji/不同 DNG/mono/sRAW 的映射是代码覆盖，缺少全格式真实文件的本轮运行覆盖；不虚构测试素材。
- 目前没有本轮 Find N5 实时温度/频率/Adreno GPU trace，也没有 35 张完整真实输入可用；不可补写测量结果。
- 取消点存在于合成阶段/循环，不代表 LibRaw 单次长解压可即时取消；后续流水线必须保证取消后任务、缓冲区和文件归属正确。

### 本轮 native 回归明细

| 检查 | checks / failures / skipped | 结论 |
|---|---|---|
| HDR synthetic | 35 / 3 / 0 | moving patch、ghost fraction、deghost improvement 原始失败复现 |
| HDR fusion + errors | 10 / 0 / 0 | 通过 |
| pano synthetic | 22 / 3 / 0 | framesUsed、yaw 原始失败复现 |
| pano portrait | 74 / 2 / 0 | 两次 result 无值；历史 ARM 为 78/0，本轮 x86_64 原始 pano.cpp 无差异，失败原因未细分，不能宣称跨平台通过 |
| C API merge | 45 / 1 / 1 | pano 实际使用 2 帧而断言期望 3；其余通过；真实视频素材跳过 |
| sequence + burst evidence | 33 / 0 / 0 | 通过 |
| JPEG capture evidence | 14 / 0 / 0 | 通过 |
| decoder preview handoff | 33 / 0 / 0 | preview/full 各提取一次，均通过 |
| JPEG HDR reference | 5 / 1 / 0 | 640×480 开对齐失败，未完成后续 reference 比较；不得把缺少比较当作质量通过 |
| degenerate merge | 4 / 0 / 0 | 通过 |

对应日志 `test-base-*.log`。这里的失败全部是优化前基线，必须保留和追踪；不修改断言让结果变绿，也不把架构/素材差异随意归因为本轮新 bug。

### 取消响应的已证实问题

progress callback 在累计 wall ≥50 ms 时请求取消，同一 large 输入：focus 在 0.273 s、pano 在 0.154 s 返回 cancelled；HDR 在 2.292 s 才返回。HDR 在 0.417 s 的 align stage 已收到取消请求，之后仍完成对齐、ratio 与 deghost 才在下一轮检查。`makeControl` 只设置 atomic，HDR 的阶段通知没有立即检查它（`core/src/capi/merge.cpp:7`、`core/src/hdr.cpp:715`、`:739`）。因此除了不可打断的单次解码外，还存在**取消请求后继续进入下一项昂贵工作**的可消除延迟。日志 `cancel-focus.log`、`cancel-hdr.log`、`cancel-pano.log`。

## 8. 报告之后的最小实施顺序与验收

1. 先修入口初始化一致性：复用现有注册/选择机制，让直接合成可达已有能力；保留 runtime 开关、设备测量选择和 CPU fallback，**不强制 GPU**。测试冷/暖、Full-first、Preview-first、CPU-only、取消和驱动失败。
   同时将已证实的 HDR 阶段取消延迟作为独立小改动验收：请求取消后不得再开始下一项昂贵工作，不改变正常合成输出。不要把它与 GPU 改动捆绑比较。
2. 对未交付 HDR base cache 进行同 ABI/库、固定输入的 A/B/A/B 配对测试；验证 RAW/JPEG、对齐成功/失败、浮点输出、元数据和内存。收益不稳定则不交付。
3. 根据阶段证据消除不必要的整图副本/重复分析，并保留 base/anchor、线性色彩和高光契约。先证明确有重复，再改；不能把 alias 当 copy。
4. 引入有内存预算、取消和错误传播的预取/流水线重叠；复用现有调度基础，单独测量吞吐/峰值，避免多套线程池争抢。
5. pano 优先处理 full-input 生命周期和输出规划，保留全分辨率质量模式，再评估匹配/warp/blender 的公共 GPU 方案。
6. 对真正热点的 warp/pyramid/reduction/accumulation 扩展现有 backend 公共算子；先做 CPU/GPU parity 和显存预算，再测端到端收益。避免 CPU↔GPU 逐算子往返；不移植一个独立融合框架掩盖统一管线问题。

每项仅改变一个可解释因果因素。比较相同输入、质量、尺寸、对齐策略与重复配对分布；记录 CPU/实际 GPU 阶段、内存、传输、取消、失败和画质。没有稳定收益的候选撤回。报告交付后仍需完成这些必要优化及回归，Goal 不因报告存在而完成。

## 附件

- [逐入口、格式与缓存的源码映射](audits/2026-11-29/source-routes.md)
- [缓冲区生命周期、复制和设备共享图](audits/2026-11-29/buffers.md)
- [普通计时原始统计](audits/2026-11-29/measurements.json)
- [构建与库身份](audits/2026-11-29/baseline-manifest.json)
- [报告交付后的逐项优化和验证记录](audits/2026-11-29/optimization-results.md)

以上源码附件由审查任务生成，主会话复核关键路径；附件中标注的“待验证”不变成已测结论。性能日志、perf.data 和大体积输入保留在本机 `tools/_dl/pipeline-audit/`，后续验收须检查原始记录。
