# 统一管线入口与格式事实映射

状态：只读源码审查；2026-11-29。本文件是审查 artifact，不是产品修改方案或已完成优化的声明。当前候选源码保持冻结。

本附件保留实施前路径快照；后续注册、分析和生命周期修改及运行证据见 [optimization-results.md](optimization-results.md)。

证据标签：**C**＝仓库代码可直接确认；**R**＝已有运行日志，本轮未重跑；**V**＝仍需在实际 App/独立 shared-library runner 中验证。静态 core 与 shared library 混链 checker 的全局变量、缓存、GPU provider 状态不能自动代表 App。

## 1. 先确认的初始化差异

1. **C：Android App 冷启动确实启动渲染 GPU 探测。** `MainActivity.configureFlutterEngine` 调用 `GpuProbe.start`：`app/android/app/src/main/kotlin/com/dapple/dapple/MainActivity.kt:67`。`GpuProbe` 在独立线程调用 `DappleViewNative.startGpu`，传入应用版本和设备指纹：`app/android/app/src/main/kotlin/com/dapple/dapple/GpuProbe.kt:20`、`:32`。JNI 调用 `dapple_gpu_configure` 和 `dapple_gpu_warmup`：`core/engine/present/view_jni.cpp:43`、`:44`。这不是“进入编辑器才开始所有 GPU 初始化”。
2. **C：这条 warmup 只安装渲染 provider，不安装 demosaic backend。** `dapple_gpu_warmup` → `gpu::startWarmup`：`core/src/capi/config.cpp:31`；后者只调用 `installProvider` 和 provider 的 `startWarmup`：`core/engine/exec/gpu_context.cpp:1105`。`installProvider` 的实体是 `installGpuProvider(&provider())`，不含 `demosaic::installGpuBackend`。
3. **C：普通 session open 有独立 demosaic 安装条件。** `dapple_session_open` 仅在 Full 或 `long_edge > 2048` 时调用 `installGpuBackend`：`core/src/capi/open.cpp:90`；region open 无条件安装该 backend（受 `DAPPLE_HAVE_GPU` 编译门控）：`core/src/capi/open.cpp:149`。
4. **C：直接合成入口没有同样的安装调用。** `dapple_session_open_merged` 分别调用 `mergeHdr`、`mergeFocus`、`stitchPanorama`：`core/src/capi/merge.cpp:99`、`:121`、`:134`、`:147`；三个文件 loader 直接调用 decoder，见 `core/src/hdr.cpp:857`、`core/src/focus.cpp:292`、`core/src/pano.cpp:546`。这里没有经过 `dapple_session_open` 的安装逻辑。
5. **C：backend 未安装时 demosaic 的 CPU fallback 是明确代码路径。** `g_backend` 初始为 null；`runNode` 只在 backend 非空、available、prefer 和 run 均成功时返回 GPU 结果，否则调用 CPU `demosaic`：`core/engine/nodes/demosaic/demosaic_session.cpp:14`、`:17`。
6. **V：不能仅由以上代码断定某次 App 合成真的用了 CPU 或 GPU demosaic。** 必须确认同一进程此前是否打开过 Full/region/>2048 session、GPU 开关、测量 verdict 与失败原因。尤其常规 2048 editor preview 本身不满足安装条件。

## 2. Dart → C API → 实际处理入口

普通 open/probe 使用 C API 的 function-static registry：`core/src/capi/session.cpp:41`。三个 merge 文件各有自己的 function-static registry，实例不同、decoder 类相同；共享的是 decoder 下游的 function-static mosaic/anchor cache，不是同一个 registry 对象（见第 4 节）。

| 入口 | 实际链路与源码位置 | CPU/GPU 与共享边界（C，除另标 V） |
|---|---|---|
| 入库后生成预览 | `AppState._develop` → `resolveSource` → `DappleSession.open(full:false,longEdge:2048)` → info/auto/analyze → exportJpeg。`app/lib/state/app_state.dart:1429`、`:1438`、`:1456`；FFI `app/lib/native/dapple_session.dart:250` → `core/src/capi/open.cpp:71` | 解码先发生，输出 JPEG 渲染后发生。GPU 能渲染预览不代表解码使用 GPU。该 develop session 独立于编辑器 SessionCache。 |
| 网格已有 JPEG 预览 | `PhotoArt` → `Image.file(photo.previewPath)`：`app/lib/widgets/photo_art.dart:90` | Flutter 图像加载路径，不经过当前 native EngineSession。不能把这部分首次显示耗时归给 RAW GPU 重建。 |
| RAW 翻页/打开时的 embedded preview | `SessionCache.preview` → `DappleSession.extractPreview` → `dapple_extract_preview` → `extractEmbeddedPreview`。`app/lib/services/session_cache.dart:145`；`core/src/capi/info.cpp:48`、`:56`；`core/src/decoders/libraw_decoder.cpp:932` | LibRaw thumbnail 获取 + stb JPEG 解码为 CPU 路径；它不是完整 RAW develop。preview 与后续 engine/session image 的生命周期不同。 |
| 编辑器主图 | `EditorEngine` → `app.sessions.get`；缓存 `_open.putIfAbsent(photo.id, _openNew)`；`_openNew` → `DappleSession.open(...2048)` + refreshCorrection。`app/lib/services/session_cache.dart:58`、`:66`、`:164`、`:175`、`:179`；`app/lib/services/editor_engine.dart:543` 调用 renderFrame | 同一 photo 可复用 Dart session future；native `DappleSession` 中的 EngineSession/result caches 随该 session 持有。常规 preview open 仍不保证 demosaic 安装。 |
| 编辑参数渲染 | FFI sessionRenderFrame → C API `renderFrame` → `s->engine.renderFrame(job,res)`。`core/src/capi/frame.cpp:83`、`:158`、`:186`、`:201` | C API 安装 render provider；runtime on 时提供 SourceStore。EngineSession 根据 provider/plan/capabilities 走 GPU，失败则现有 CPU executor。GPU 选择不能由 Dart `nativeOk` 推断。 |
| 原生 Texture 显示 | `GpuViewBackend` 绑定 session 并提交 frame request：`app/lib/services/gpu_view_backend.dart:27`、`:37`、`:39`、`:43`；首张 ui.Image 后尝试启动：`app/lib/services/editor_engine.dart:717` | 这是显示/渲染提交能力，不是 JPEG/RAW 压缩数据解码器；是否成功、GPU frame 的 photo/generation 归属仍需实际事件验证。 |
| 缩放区域 detail | `EditorEngine` 优先 `regionDetail`；`SessionCache.regionDetail` → `DappleSession.openRegion` → C API `dapple_session_open_region` → `decodeRawRegion`。`app/lib/services/editor_engine.dart:1028`；`app/lib/services/session_cache.dart:258`、`:308`；`app/lib/native/dapple_session.dart:273`；`core/src/capi/open.cpp:140` | 安装 demosaic backend，使用共享 mosaic cache；区域重建可选择 GPU/CPU。无 mosaic、lens-warp 等拒绝会进入 half-resolution detail fallback，见 `SessionCache._noRegion`：`app/lib/services/session_cache.dart:238`。 |
| 区域不可用/范围过大 | `SessionCache.detail/_openDetail` → Preview session 4096：`app/lib/services/session_cache.dart:193`、`:218`、`:223`；限制与拒绝：`:259`、`:267` | 会满足 >2048 backend 安装条件，但普通 Bayer preview 仍可能使用 CPU binning；X-Trans 大 preview 有独立 half reconstruction 分支。 |
| 最终相册/文件导出 | `AppState.exportStill` → export source resolution → `DappleSession.exportOneShot(full:true)` → C API open Full → export_jpeg[_hdr/_ex]。`app/lib/state/app_state.dart:1684`、`:1695`、`:1697`；`app/lib/native/dapple_session.dart:729`、`:744`；`core/src/capi/export.cpp:309` | Full open 可选 lazy mosaic/band source 或 whole decode。导出之后在现有 EngineSession/export engine/HAL 或 CPU renderBands 执行；不是把编辑器 2048 session 当作全分辨率原图。 |
| 合成工具预览 | ToolPage → MergeRequest → NativeMergeEngine isolate → sessionOpenMerged → 各 merge loader；结果 session 再 export JPEG。`app/lib/services/merge_engine.dart:154`、`:159`、`:170`、`:192` | 每次调用重新进入合成，结果 JPEG 阶段可走现有 GPU rendering；这不能证明前面的 HDR/focus/pano 融合已 GPU 化。autoPreview 仅显式 opt-in，几何 correction 仍受 allowlist。 |
| 合成最终结果 | `AppState._runMerge` 逐张 `resolveSource` 后提交 paths；`NativeMergeEngine` 调用 sessionSaveLinear(...dng)，最后关闭结果 session。`app/lib/state/app_state.dart:2125`、`:2141`、`:2152`；`app/lib/services/merge_engine.dart:199`、`:212`；`core/src/capi/merge.cpp:175` | 不复用编辑器 DappleSession；可命中 native mosaic/anchor cache，不能等同复用已解码 float/既有 GPU resident image。DNG 保存是单独 CPU 输出步骤，不是 engine 渲染。 |

### 三类合成本体的边界

- **C：工具 preview 会显式请求 Preview/900，输出再 export 900 JPEG。** `app/lib/screens/tools/merge_tool_page.dart:97`、`:103`、`:107`。普通 `session_export` 的 GPU 分支还有 `toneReach==1 && (outLongEdge<=0 || outLongEdge>=1500)` 条件：`core/src/capi/render.cpp:150`；因此不能因 provider ready 就认定该 900px export 调用了 GPU export。编辑器 frame API 是不同入口，不套用这个阈值。

- **C：focus**：`mergeFocus` loader 直接 decode，设置 quality/wantLongEdge，然后 resize；融合包含 OpenCV ECC、Laplacian、pyramid 和按帧 CPU accumulator。`core/src/focus.cpp:292`、`:300`、`:302`、`:307`，以及 `:73`、`:101`、`:127`、`:147`。没有 HAL/GpuGraph 的 merge session。原本已有 gray 的 `parallelRows`，不能将它误称成整条流程串行；后来未证实收益的 row-loop 候选已经撤回。
- **C：HDR**：`mergeHdr` 先 probe 元数据选基准，再 loader decode；RAW merge 为逐帧 streaming；display-referred 分支保留 OpenCV Mertens float stack。`core/src/hdr.cpp:857`、`:867`、`:876`；JPEG 分支在该文件 `mergeEngine` 内。当前 working-tree 的 base median/guide/keypoint cache 是独立未交付候选，不得与已安装基线混用。
- **C：panorama**：file entry 逐张完整 decode 并将所有 SourceImage 存入 frames，再调用 `stitchPanoramaImages`：`core/src/pano.cpp:546`、`:557`、`:559`。compose 使用 OpenCV `MultiBandBlender`，显式 `try_gpu=false`：`core/src/pano.cpp:428`。代码出现 Mat/UMat 不足以证明 HAL 或硬件 GPU 实际执行；OpenCV 自身可能的后端需要运行配置证据。

## 3. 注册表穷举与格式分支

**C：注册表只有两个 decoder，不是“LibRaw 支持什么，App 就自动接受什么”。** `DecoderRegistry::withBuiltins` 依次注册 LibRaw 与 JpegDecoder；find 按 canDecode 选择：`core/src/decoders/jpeg_decoder.cpp:373`、`:384`。

| 格式/布局 | 实际选择与 probe/embedded/reconstruction（C） | 后端边界/待核实 |
|---|---|---|
| `.arw .srf .sr2 .raf .dng .cr2 .cr3 .nef .nrw .orf .rw2 .pef .srw .3fr .iiq .erf` | 完整 canDecode 白名单：`core/src/decoders/libraw_decoder.cpp:698`；probe 仅打开 LibRaw/readMetadata：`:705`；decode 优先 mosaic 再 fallback：`:716` | 扩展名只确定 LibRaw entry，不能确定传感器布局或压缩算法。其他 LibRaw 支持但未列名的扩展名并未因此自动注册。 |
| Bayer CFA RAW | mosaic loader 识别 `filters > 1000`：`core/src/decoders/libraw_mosaic.inc:136`；Full → demosaicFull：`:512`；常规 preview → binnedOrientedPair：`:583` | 压缩解包由 CPU LibRaw；重建节点才可能 GPU。CPU binning 本身已有 parallelRows：`core/engine/nodes/demosaic/demosaic_session.cpp:141`、`:148`。 |
| Fuji X-Trans | `filters==9`，period6：`core/src/decoders/libraw_mosaic.inc:136`、`:247`；large preview 可用 halfOriented：`:582`；其内部走 runNode：`core/engine/nodes/demosaic/demosaic_session.cpp:175`、`:184` | half/full/region 有分开的 measured verdict。不能用 Full GPU verdict 推断所有 preview 都走 GPU。 |
| Sony ARW2 压缩 Bayer | 与 Bayer/mosaic 路径相同；行解压 patch 2：`cmake/Dependencies.cmake` 的 Local patch 2 段，修改 `sony_arw2_load_raw` | CPU/OpenMP 解压与后续 CPU/GPU reconstruction 是不同步骤；“多核解压”不是 GPU 解码。 |
| Sony YCC M/S、无 CFA 布局 | mosaic loader 对 `filters==0` 返回 None：`core/src/decoders/libraw_mosaic.inc:134`；随后回 LibRaw RGB 路径。Sony YCC tile patch 3 在 `cmake/Dependencies.cmake` 的 Local patch 3 段 | 无 Bayer/X-Trans demosaic 任务，不会因安装 demosaic backend 自动使用该 GPU kernel。当前 YCC 解压/转换仍 CPU/OpenMP；它与“RAW container 是否 lossless”不能简单画等号。 |
| monochrome / sRAW / linear RGB | mono metadata、无 CFA 标记：`core/src/decoders/libraw_decoder.cpp:235`、`:256`；输出接受1通道并扩 RGB：`:838`、`:851`、`:855` | whole fallback；preview quality 对 filters0 仍可能输出 full dimensions，随后 caller resize：`:869`。不可据 quality=Preview 推断低内存 half-size decode。 |
| mosaic DNG | 与 CFA 分支共用 mosaic/opcode/crop/orientation 处理；mosaic 元信息携带 OpcodeList3：`core/src/decoders/libraw_mosaic.inc:231` | region 和 preview 对 OpcodeList3 有拒绝/whole fallback：`:552`、`:655`、`:656`。Full lazy streaming 的适用条件须逐文件确认，不能把所有 DNG 算成同一路径。 |
| linear DNG | filters0 → no-CFA whole fallback。Dapple Linear Merge 的 gain 恢复和 anchor 分支见 `core/src/decoders/libraw_decoder.cpp:818` 及 `:882` | 没有 Bayer GPU reconstruction 可复用；DNG 输出能重开不代表它是 mosaic DNG。 |
| JPEG XL 压缩 DNG | mosaic 明确拒绝：`core/src/decoders/libraw_mosaic.inc:133`；LibRaw decoder 调 `decodeJxlDngFile`：`core/src/decoders/libraw_decoder.cpp:744`；libjxl decoder：`core/src/decoders/dng_jxl.cpp:104` | C：独立 libjxl CPU decode 分支；是否带该可选库、文件压缩布局与实际 fallback 成功须逐构建验证。普通 `.jxl` 未在上述注册表中。 |
| `.jpg .jpeg .png` | JpegDecoder canDecode：`core/src/decoders/jpeg_decoder.cpp:233`；probe readFile+stbi_info：`:238`；decode 使用 stb JPEG/PNG、8/16bit、颜色空间转换与 EXIF orientation | CPU decoder。probe 不是像素 decode，但当前会读取文件；不是 GPU parser。JPEG/PNG 的 GPU edit/render 是后续 EngineSession 阶段。 |
| HEIC/HEIF/TIFF/WebP/AVIF | 不在两 decoder 的 native 白名单；App `resolveSource` 的 `_convertExts` 列表及平台限制：`app/lib/state/app_state.dart:1324`、`:1329`。`MediaBridge.toPng16`：`app/lib/services/ingest.dart:56`；Android channel：`app/android/app/src/main/kotlin/com/dapple/dapple/MainActivity.kt:153`；实现：`app/android/app/src/main/kotlin/com/dapple/dapple/ImageTranscode.kt:51`、`:66` | 平台转换为 PNG 后才进入 JpegDecoder。Android API/codec 能力、保色与位深分支应单独记录；不能把 HEIC 系统硬解当成 native RAW GPU pipeline。原 EXIF source 在导出另行保留：`app/lib/state/app_state.dart:1717`。 |

**C：入口支持集合也不同。** Android gallery extension list 是 `arw/raf/dng/jpg/jpeg/heic/heif/png/webp`：`app/android/app/src/main/kotlin/com/dapple/dapple/PhotoPickPlugin.kt:141`；文件 picker 的 MIME 更宽：`:47`。所以必须区分“gallery 扫描能发现”“文件 picker 可选”“resolveSource 能转换”“native decoder 能打开”。

## 4. GPU/缓存/初始化究竟共享什么

| 对象 | 事实与位置 | 不应推导的结论 |
|---|---|---|
| App native library | Android FFI 打开 `libdapple.so`：`app/lib/native/dapple_bindings.dart:386`、`:390`；JNI 也 System.loadLibrary("dapple")：`app/android/app/src/main/kotlin/com/dapple/dapple/DappleViewNative.kt:8` | V：仍需运行时 module/build-id/SHA 确认。Dart isolate 的 `_instance` 是 Dart 侧静态值，不能以它推断 native provider 重建次数。 |
| native mosaic cache | function-static MosaicCache，初始700MiB：`core/src/decoders/libraw_mosaic.inc:316`；key 为文件大小和头/尾采样 hash：`:6`、`:16` | 同一 DSO 里不同 DecoderRegistry 可共享；它不是全文件内容 hash，也不等于完整 decoded RGB/session/GPU residency。 |
| anchor cache | anchorStore 与 key、cacheable 条件：`core/src/decoders/libraw_mosaic.inc:330`、`:369`、`:372`、`:377`、`:380` | 显式 reference / sibling JPEG 可使其不缓存。no-CFA fallback 并不自动获得与 mosaic 相同的 anchor cache 命中。 |
| embedded future handoff | decoder 在尝试 mosaic 前持有 future，拒绝后 fallback 复用：`core/src/decoders/libraw_decoder.cpp:716`、`:751`；mosaic handoff：`core/src/decoders/libraw_mosaic.inc:443` | 这是同一次 decode 内复用；不是跨 session 的 decoded JPEG 全局缓存。 |
| Dart SessionCache | `_open` 按 photo.id 复用 future；`_src` 复用解析后的文件路径：`app/lib/services/session_cache.dart:24`、`:66`、`:129` | merge loader 接收 paths，不接收 Dart session。进入编辑器后再合成可能仅使某些 native cache 变热，不能保证不再 decode。 |
| render EngineSession | 每 DappleSession 各有 interactive engine 和 exportEngine：`core/src/capi/session.h:86`、`:87` | 共享类/API 不等于共享每个 session 的 graph/result cache。 |
| GPU render Context | process-wide provider/sharedContext，epoch/rebuild：`core/engine/exec/gpu_context.cpp:119`、`:131`、`:1105`、`:1110`；复用接口 `core/engine/exec/gpu_executor.h:183`、`:192`、`:195` | 仅 render GPU provider 的共享设备；不涵盖下行独立 demosaic device。 |
| GPU resident source | `sourceStoreOf` call_once：`core/src/capi/render.cpp:32`；MemorySourceStore 新实例分配新 identity：`core/engine/exec/source_store.h:66`、`:70`、`:83` | 同路径在新 session 重开不等于同 SourceStore identity；新结果 session 不自动命中旧 editor GPU source。MemorySourceStore 本身引用 SourceImage，不在构造时深拷贝 RGB：`:88`。 |
| demosaic GPU device | **独立 device** 是代码明示：`core/engine/nodes/demosaic/demosaic_gpu.cpp:407`；DeviceBackend::ensure 使用 `hal::selectDevice`：`:596`；安装 process-static backend：`:620` | 复用了同 selection 算法、API 选择与部分配置，不是同 render Context/Core/GpuPool/device；不能声称零拷贝衔接。 |
| demosaic GPU verdict | runtime switch、available/prefer、CPU/GPU timing verdict：`core/engine/nodes/demosaic/demosaic_gpu.cpp:417`、`:428`；backend API 定义：`core/engine/nodes/demosaic/demosaic_backend.h:15`、`:18` | 有设备不等于被 prefer；文件布局、whole/region/half verdict 和 fallback 均影响最终节点。 |
| CPU executor | EngineSession fallback 通过既有 Planner/CpuExecutor：`core/engine/exec/engine_session.cpp:366`、`:389`、`:404`；公共并行原语：`core/src/parallel.h:310`、`:318` | OpenCV 内部和 LibRaw OpenMP 仍有自己的并行实现。不能把总线程数或 CPU 使用率当成统一 executor 已覆盖整个 decode/merge。 |

**C：EngineSession 的 GPU gate 还要求 source store 且不能是 outFloat。** `core/engine/exec/gpu_dispatch.cpp:66` 中 `!job.store || job.outFloat` 直接返回 false；同文件 `:73` 的 executor 获取还要求 provider enabled、generation 匹配，否则重建对应 GPU executor/cache。不是所有 EngineSession 方法都选择 GPU。

### 回退、取消与优先级也不是同一个机制

- **C：render GPU 回退**：`core/engine/exec/gpu_dispatch.cpp:93` 返回值区分成功、CPU 接管、强制 executor 失败和取消；`:114` 起的 transient 会释放 device copies/cache 并有限重试，DeviceLost 由 provider recover/rebuild 后回退。强制 GPU 失败可作为错误返回，不能描述成所有情况下都静默回 CPU。
- **C：demosaic GPU 回退**：backend available/prefer/run 不成功就 CPU `demosaic`，见 `core/engine/nodes/demosaic/demosaic_session.cpp:17`；独立 DeviceBackend 在 DeviceLost 时设置 `failed_`，本进程不再尝试该独立 device：`core/engine/nodes/demosaic/demosaic_gpu.cpp:472`。与 render Context 的 recover 机制不同。
- **C：会话/区域取消**：`dapple_session_cancel` 分别取消 session 的 interactive/export EngineSession：`core/src/capi/frame.cpp:408`；region 用 process atomic ticket：`core/src/capi/open.cpp:136`、`:140`，Dart wrapper：`app/lib/native/dapple_session.dart:300`。取消 API 可用不意味着 LibRaw 每个解压步骤都可即时中断。
- **C：合成取消**：`core/src/capi/merge.cpp:7` 将 progress 返回值与 cancel flag 汇入 MergeControl；focus/hdr/pano 在各自阶段/帧循环检查，例如 `core/src/focus.cpp:25`、`:297`，`core/src/hdr.cpp:715`，`core/src/pano.cpp:554`。不能把 merge cancel flag 与 editor latest-wins ticket 混作一个 generation。
- **C：优先级**：preview/detail 的 Dart open/openRegion 可设置 native threadBackground，见 `app/lib/native/dapple_session.dart:250`、`:273`；merge isolate wrapper `app/lib/services/merge_engine.dart:159` 没有对应 threadBackground 调用。render executor 按 interactive/background 分 DeviceTurn：`core/engine/exec/gpu_executor.cpp:173`。demosaic backend 则有自己的 mutex/device：`core/engine/nodes/demosaic/demosaic_gpu.cpp:460`。这里只确认机制分离，不推断它们实际造成了饥饿或速度损失。

### 需要运行区分的入口序列（V）

1. 新 App 进程，仅 startup render probe → 直接 Full merge：检查 render provider 与 demosaic backend 分别是否安装/创建，记录 fallback。
2. 新进程，普通 2048 editor preview → merge：分开验证 mosaic/anchor warm cache 与 backend 安装；不默认 GPU reconstruction 已 warm。
3. Full export / true-resolution region / >2048 detail 后再 merge：验证 backend 安装及 CPU/GPU verdict，另记录解包缓存命中。
4. 同一组 Sony no-CFA YCC 走上述序列：不应把无 demosaic 的解压误归到 Bayer GPU kernel。
5. 各序列均记录具体 native module SHA/build-id、API、epoch、provider 状态、node 实际 backend、force env/property 与 verdict cache key。模拟器只证明其自身路径，不能代表 N5 的性能/driver。
6. `dapple_gpu_status_json` 描述的是 render provider：`core/src/capi/config.cpp:39`、`core/engine/exec/gpu_context.cpp:1111`；它不能单独证明 demosaic backend 已安装。demosaic 的 backend pointer 与 measured verdict 是独立对象。若现有 App 日志不足以观测该对象，先标明缺口，不用混链 checker 状态填补。

## 5. 视频 / Live 的共享边界

- **C：封面与成片不是同一种入口。** live export 的 still 调 `exportStill`，clip 调 `LiveBridge.trim`：`app/lib/state/app_state.dart:1613`、`:1633`、`:1635`。`LiveBridge.trim(edit:...)` 可让编辑后每帧走 engine；未传 edit 与 stream-copy/平台编解码属于另一路：`app/lib/services/live_bridge.dart:247`、`:250`。
- **C：编辑 clip 的公共计算确实复用 EngineSession。** Kotlin `DappleVideoEdit` JNI 接口：`app/android/app/src/main/kotlin/com/dapple/dapple/ClipEdit.kt:87`、`:133`；JNI 调 `dapple_video_edit_*`：`core/engine/video/video_jni.cpp:32`、`:79`；C API 构建 VideoFrameSession：`core/engine/video/video_c_api.cpp:83`、`:115`；其 Impl 持 EngineSession，最终 `es.renderFrame`：`core/engine/video/video_frame_session.cpp:350`、`:419`。
- **C：float output 与 GPU rendering 还有分支。** video `wantFloat` 设置 `job.outFloat`，否则 `cfg.allowGpu` 才为当前帧构造 MemorySourceStore：`core/engine/video/video_frame_session.cpp:411`、`:415`。因此“视频也用 EngineSession”不能推导所有 clip 调用都 GPU 驻留。
- **C：当前 Android edited-clip 默认并未请求这项 GPU 能力。** `EditSpec.optionsJson()` 只写 camera/scene/still size 字段，没有 `allowGpu`：`app/android/app/src/main/kotlin/com/dapple/dapple/ClipEdit.kt:26`；该字符串传给 nativeOpen：`:158`。C API 将缺省 `allowGpu` 解析为 false：`core/engine/video/video_c_api.cpp:112`，`Config` 本身也默认 false：`core/engine/video/video_frame_session.h:65`。在这条已追踪的 Android caller 中，是“复用公共 EngineSession，但默认 CPU clip rendering”，不是 GPU 不存在。其他直接 C API caller 可以显式传不同 options，不能混为同一条 App route。
- **C：video 输入不经过 RAW DecoderRegistry/anchor。** 它将平台解码的 frame 转 SourceImage：`core/engine/video/video_frame_session.cpp:59`；video camera/anchor 边界有明确说明：`core/engine/video/video_frame_session.h:118`。容器解复用、硬件/软件视频解码与编码由平台 codec 路径处理，非 RAW demosaic。
- **C：Motion Photo 组装本身不是再渲染。** 已有 JPEG+MP4 → `writeMotionPhoto`：`app/lib/services/merge_engine.dart:254` → `core/src/capi/motion.cpp:74`、`:81`。不能把封装耗时当作 shader 执行。
- **V：该 App/模拟器上各 codec ladder 和 clip 输出分支是否实际 GPU，要记录 ClipInfo、video frame route 与 render executor 日志；源码可用不等于特定 codec 的硬件路径已经执行。**

## 6. 已有运行证据与限制

以下只读取已有日志，未启动任何新运行。

- **R：Sony YCC 独立 LibRaw checker**：`tools/_dl/sony-ycc-green-device.log:1`、`:2` 中 serial readers=1、parallel readers=7，raw 6656×4608 与 RGB16 checksum 一致；`:3`、`:4` 短读均返回 -100009，`:5` 为18项无失败。这证明该样本的 CPU tile 并行与输出/错误契约；不证明 App provider、GPU context 或 renderer 使用状态。
- **R：preview handoff 独立 decoder checker**：`tools/_dl/preview-handoff-green-device.log:4`、`:5` 显示 preview/full async anchor 各1次，`:7` 为33项无失败。它证明一次 decode 内不重复提取的修复；runner 的静态/动态链接状态不能当成 App GPU 初始化覆盖证据。
- **R：真实 Sony 两图旧 profile**：`tools/_dl/focus-real2-baseline-profile.log:2` 明确 no-colour-filter-array fallback；`:3`、`:6` 分列 unpack、scale_colors、convert_rgb、make_mem_image/float copy、anchor。该历史输入没有执行 Bayer/X-Trans demosaic 的需求。它是旧 build 的阶段证据，不是本轮模拟器计时，也不是当前所有样本性能结论。

## 7. 本轮结论的边界

- 以上是入口/格式映射，不是全量性能报告；拷贝字节、PSS、upload/readback 和具体耗时由主会话另做 buffer/benchmark 审查。
- 可以确认初始化/设备/缓存并非全部共享；目前不能据此直接决定“合并设备”“全 GPU”或“并行更多”一定更快。
- 新共享 GPU merge kernels 尚未实现；GPU pyramid/accumulator 的预算与分层 parity 未完成。
- HDR/pano synthetic 的历史失败及未交付 HDR cache 候选必须分别记录；不能把它们标绿或与已安装 N5 基线混作一版。
- 本轮未执行 App、设备、ADB、安装、构建或新 benchmark。后续 runtime 验证须使用 App 实际 shared library 或纯 C API runner；混链 checker 的 process-static 状态单列。
