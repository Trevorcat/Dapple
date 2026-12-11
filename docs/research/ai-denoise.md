# Dapple 端侧 AI 降噪调研（2026-12-11）

说明：每条结论附来源；标"不确定"的是我没能核实或属于估算。许可证以仓库 LICENSE 文件为准（用 gh api 读取），权重许可证通常继承代码/训练数据，需上线前再确认。

## 0. 现有 AI 层如何接入（只读了 ai.h）
- 来源：`core/ai/include/ai/ai.h`。`ai::Model::open("<id>")` 按 `.tflite/.ort/.onnx` 扩展名选运行时；`ai::run(model, vector<TensorView>, vector<Tensor>, RunOptions)`，输入 dims 必须完整（动态维由 view 绑定）、数据类型 F32/U8/I32/I64，支持 cancel 标志和 releaseIdle。
- `tasks.h` 里的任务全是"整图缩到低分辨率→返回低分辨率平面"（人脸、姿态、分割、深度、点选）。降噪是全分辨率分块任务，不适合套这个模式，应另加一个 `denoiseTile(...)` 风格的接口（输入 float 线性 RGB 瓦片 + 噪声参数，输出同尺寸瓦片），由引擎的瓦片管线调用，`ai::run` 本身够用，不用改 backend。

## 1. 候选模型

| 模型 | 输入域 | 噪声图输入 | 规模 | 公开质量 | 许可证 | 预训练权重 |
|---|---|---|---|---|---|---|
| PMRID（旷视，ECCV20） | Bayer，打包成 RGGB 4 通道（半分辨率） | 否；用 k-Sigma 变换把各 ISO 映射到同一噪声空间，k、σ 由传感器标定 | 约 3.6 GMACs（论文口径，对应输入尺寸不明，不确定）；SD855 GPU 70.7 ms/MP；论文估 12MP 约 850 ms | 自建基准 39.76 dB（IMX586）；不是 SIDD | Apache-2.0（仓库 LICENSE，gh api 确认） | 有（PyTorch + MegEngine），但是为 IMX586 标定，换传感器要重标定/微调 |
| NAFNet（旷视，ECCV22） | sRGB（SIDD 的 sRGB 子集） | 否（盲降噪） | width32 约 17M 参数、width64 约 116M 参数（AI Hub 标 115.98M）；width64 约 65 GMACs@256²，width32 约其 1/4（推算，不确定） | SIDD：width32 39.97 dB，width64 40.30 dB | MIT（LICENSE 文件为 MIT，gh 显示 NOASSERTION 是因附带了 BasicSR 的 Apache 文本） | 有（SIDD width32/64）；LiteRT 社区已有 fp16 tflite（MIT） |
| Restormer | sRGB | 否 | 约 140 GMACs（见 NAFNet 对比） | SIDD 40.02 dB | MIT | 有 |
| SCUNet | sRGB，盲降噪/真实退化 | 否 | 大，端侧不现实 | 未查 | Apache-2.0 | 有 |
| SwinIR | sRGB，需噪声级别 | 经典版是 | 大，窗口注意力对 GPU 委托不友好 | 未查 | Apache-2.0 | 有 |
| DnCNN / FFDNet（cszn） | sRGB/灰度；FFDNet 吃噪声图 | FFDNet 是 | 小 | 经典老基线，真实噪声差 | 仓库未声明许可证（gh 无 license，视为不可商用，需联系作者）——标红 | 有 |
| CBDNet | sRGB，带噪声估计子网 | 内置估计 | 中 | 真实噪声老方法 | Apache-2.0 | 有 |
| RawNIND（Brummer, 2025） | Bayer 4 通道或线性 RGB（CFA 无关；X-Trans 先用 Markesteijn 去马赛克再转线性 Rec.2020） | 否 | U-Net，55 GMAC/MP（Bayer 半通道）、220 GMAC/MP（RGB 半通道）、875 GMAC/MP（RGB 全通道） | 论文用 MS-SSIM，不给 PSNR | 代码仓库 trougnouf/rawnind_jddc 为 GPL-3.0——标红，不可直接用/移植；数据集许可证我没读到（dataverse 页连不上，不确定） | 有，但跟随 GPL 仓库发布，不能当作可商用 |
| Zero-shot N2N（ZS-N2N 等） | 任意，单图在线训练 | 否 | 约两层小网络，质量远低于预训练模型 | 论文声称接近简单基线，不及监督模型 | 官方仓库未核实，第三方复刻多无许可证 | 无需权重，但要在设备上跑训练，不推荐 |
| Adobe Lightroom Denoise | 马赛克 RAW（Bayer、X-Trans），单个网络同时去马赛克+降噪，输出新 DNG | 未公开 | 需要 8GB 显存的桌面 GPU，闭源 | 不适用 | 闭源，只能参照思路 | 无 |

来源：
- PMRID 论文表格与延迟：https://ar5iv.labs.arxiv.org/html/2010.06935 ；摘要 https://arxiv.org/abs/2010.06935 ；仓库 https://github.com/megvii-research/PMRID
- NAFNet README（SIDD 39.9672/40.3045，MIT）：https://github.com/megvii-research/NAFNet ；论文：https://arxiv.org/abs/2204.04676 ；width64 参数量 115.98M：https://aihub.qualcomm.com/models/nafnet_denoise
- Restormer MIT：https://github.com/swz30/Restormer ；SCUNet Apache-2.0：https://github.com/cszn/SCUNet ；SwinIR Apache-2.0：https://github.com/JingyunLiang/SwinIR ；CBDNet Apache-2.0：https://github.com/GuoShi28/CBDNet ；DnCNN/FFDNet：https://github.com/cszn/DnCNN 、https://github.com/cszn/FFDNet （无许可证）
- RawNIND：https://arxiv.org/html/2501.08924v2 ；GPL-3.0 代码：https://github.com/trougnouf/rawnind_jddc
- Adobe：https://blog.adobe.com/en/publish/2023/04/18/denoise-demystified （原文："designed and trained to perform both demosaicing and denoising in a single step"，仅支持 Bayer/X-Trans）
- LiteRT 社区的 NAFNet-SIDD fp16：https://huggingface.co/litert-community/NAFNet-SIDD-width32-LiteRT

要点：公开可商用的预训练权重几乎都在 sRGB 域（SIDD 手机传感器），或绑定特定传感器（PMRID），没有一个是"线性 RGB、ISO 自适应、全画幅/APS-C 相机"的现成可商用模型。想要好质量基本要自己训练或微调。

## 2. 放在哪里：去马赛克前还是后
- 去马赛克前（Bayer 打包）：计算量最省（RawNIND：55 对 220 GMAC/MP，约 4 倍差距），噪声统计最干净（泊松-高斯，k-Sigma 可精确稳定方差），PMRID 即此路线。缺点：X-Trans 是 6x6 排列，不能打包成 2x2 四通道，需要单独设计（Adobe 用一个同时去马赛克的网络解决，我们没有这个数据量）；还要改引擎 demosaic 节点之前的接口。
- 去马赛克后（线性 RGB）：与 CFA 无关，RawNIND 论文也把它作为"泛化到不同传感器"的方案；直接放在现有 nr 节点的位置即可，X-Trans 与 Bayer 同一条路径。缺点：去马赛克后噪声有空间相关性，计算量高 4 倍，要用我们自己的去马赛克生成训练数据，保证训练/推理一致。
- 建议：第一阶段放在去马赛克后的线性 RGB（场景线性、未做色调映射之前），Bayer 与 X-Trans 共用，工程改动最小。第二阶段若实测太慢，再给 Bayer 加一个打包 4 通道的快速模型，X-Trans 仍走 RGB 路径。（这是我的判断，非文献结论。）

## 3. 端侧性能
已核实的数据点：
- PMRID：SD855 GPU 70.7 ms/MP，12MP 约 850 ms（论文，2019 年芯片）。
- NAFNet-SIDD width32 fp16 LiteRT，256x256 单瓦片：Pixel 8a GPU 约 46 ms；Galaxy S26 GPU（ML Drift）37.3 ms，NPU（QNN/HTP）26.3 ms；GPU 图 2179/2179 节点全在 GPU；对 PyTorch 相关性 0.999999。首次 NPU 编译 66 s，加载 223 ms 对 GPU 1594 ms。（https://huggingface.co/litert-community/NAFNet-SIDD-width32-LiteRT ；S26 的芯片是否为 SM8850 我没核实，不确定）
- Google 的 LiteRT Qualcomm NPU 加速器官方支持 SM8850；支持 AOT 和设备端编译；Google 称 72 个模型里 NPU 延迟是 CPU 的 1~20%。（https://developers.google.com/edge/litert/next/qualcomm ；https://developers.googleblog.com/en/unlocking-peak-performance-on-qualcomm-npu-with-litert/ ）
- Qualcomm AI Hub 的 NAFNet-SIDD width64 页面标注"目前不支持任何芯片组"（说明大模型在 QNN 上有障碍，https://aihub.qualcomm.com/models/nafnet_denoise ）。
- AI Hub 上 Real-ESRGAN 在 8 Elite 的 NPU：float 约 37.6 ms，w8a8 约 12.5 ms（输入尺寸未标，仅作量级参考，https://huggingface.co/qualcomm/real-esrgan-x4plus ）。

估算（我的推算，非实测，不确定）：
- NAFNet-width32 级别（约 17M 参数）：按 S26 数据 37 ms/65536 像素 ≈ 570 ms/MP（GPU），NPU 约 400 ms/MP。24MP ≈ 14 s（GPU）/ 10 s（NPU）；61MP ≈ 35 s / 24 s；加 10~15% 重叠开销。N6 的 Adreno 840 应与 S26 同代，数字量级可信。
- PMRID 级别（轻量 U-Net，约 10~100 GMAC/MP）：SD855 的 70 ms/MP 乘以新一代 5~8 倍加速（估计）≈ 10~15 ms/MP，24MP 不到 1 s 理论值，实际含瓦片搬运、去马赛克后 RGB 比 Bayer 贵 4 倍，预计 24MP 约 3~6 s，61MP 约 8~15 s。
- 交互预览：不要对整图降噪。降噪在 100% 视图才看得出来，所以只对当前视口（约 2.6MP）降噪：轻量模型约 0.1~0.3 s，NAFNet-32 约 1.5 s。缩小到 2MP 全图预览时降噪效果不可见，应关闭，用现有 nr 节点即可。
- 量化：fp16 在 GPU 上实测几乎无损（上面相关性 0.999999）。int8/w8a8 能在 NPU 上快 2~3 倍（AI Hub 数据），但降噪对低位深极敏感（暗部噪声幅度只有几个 LSB），我没找到可靠的降噪专项数据，需自己测，默认用 fp16。
- 运行时：ORT 在安卓上走 GPU 没有好选择（NNAPI 已被弃用，我没核实当前状态，不确定），用 QNN EP 要单独打包；现有 LiteRT GPU 后端已就绪，且 LiteRT 有 QNN NPU 加速器，所以优先 LiteRT。

## 4. 训练/微调数据与噪声合成
- SIDD：官方站点称数据与代码为 MIT；5 款手机，噪声 RAW（.MAT/DNG）与真值配对，Small 160 对、Medium 320 对。（https://abdokamel.github.io/sidd/ ，仅为手机传感器，与大画幅噪声不同，需上线前再向官方核实许可证）
- SID（Sony A7S II + Fuji X-T2 的 RAW 配对）：仓库为 MIT，但数据集本身未声明许可证，页面写"研究项目"，商用不确定，需联系作者。（https://github.com/cchen156/Learning-to-See-in-the-Dark ）PMRID 的训练就用了其中 214 张 Sony 干净 RAW。
- ELD：仓库 MIT，数据集明说只做评估；提供标定噪声参数与合成代码，可作参考。（https://github.com/Vandermode/ELD ）
- RawNIND：含 2 款 X-Trans（Fujifilm X-T1/X-T2，124 场景）和 9 款 Bayer，共 310 场景；代码 GPL，数据集许可证未核实（不确定），需查 https://dataverse.uclouvain.be/dataset.xhtml?persistentId=doi:10.14428/DVN/DEQCIM 。
- 最稳妥路线：自己用相机拍/收集低 ISO 干净 RAW（自己有版权的图、公有领域图），用泊松-高斯合成噪声：x_noisy = k·Poisson(x/k) + N(0,σ²)，k、σ 对每台相机按 ISO 标定（拍 ISO 梯度的暗帧和平场，或读 DNG NoiseProfile；Sony/Fuji 的 RAW 里没有 NoiseProfile 时需要标定）。PMRID 和 ELD 都证明合成训练可以接近真实配对训练（PMRID 表 2：SID 配对 39.76，合成加测试集 39.97 dB）。然后用 Dapple 自己的去马赛克生成去马赛克后的噪声图，保证训练与推理一致。再叠加少量真实 RAW 配对微调（真值 = 多帧平均，PMRID 用 64 帧）。
- 噪声参数作为输入：每像素噪声标准差图 σ(x)=sqrt(a·x+b) 作为第 4 个输入通道（FFDNet/CBDNet 式），或做方差稳定变换（PMRID 的 k-Sigma）。两者都比盲降噪对 ISO 更稳；Dapple 的相机配置里应有或需要补 a、b。

## 5. 建议

- 模型：自训练的轻量 U-Net/NAFNet 变体（NAFNet 架构 MIT，可直接用 width 16~32 的结构；沿用 PMRID 的可分离卷积减小计算量），输入 = 线性 RGB（经方差稳定变换）+ 噪声图通道，残差输出；目标 <100 GMAC/MP、参数 <5M。避免 LayerNorm/注意力以便 GPU 委托全部节点上图。
- 先用现成权重做原型验证：NAFNet-SIDD width32（MIT）。输入需把线性 RGB 做 sRGB 编码，输出再还原，仅用来验证管线和肉眼效果，不作发行物（盲降噪，不识别我们的传感器，大概率欠降噪或拖影，不确定）。
- 插入点：去马赛克之后、色调/颜色编辑之前，线性场景域；替换（或叠加在）nr 节点之前。
- 运行时：LiteRT GPU（现有后端）首选，fp16；NPU（QNN AOT 编译）作为第二阶段选项，需要考虑首次编译 66 s，必须 AOT 预编译并随 App 分发。不用 ORT。
- 瓦片：模型固定输入 512x512（LiteRT GPU 对固定形状最稳，边缘用镜像填充），重叠 32 px 带 16 px 的羽化权重混合，输入输出保持 float16/32 线性，瓦片按行扫描，每瓦片 `ai::run` 之间检查 cancel 标志。
- UI：强度滑块 0~100，输出 = lerp(原图, AI 结果, s)，在线性域混合；可再加"保留细节/纹理"滑块，把 AI 结果与 nr 结果的高频残差混回。默认 50。强度变化不重跑网络（缓存 AI 输出瓦片，只重混合）；100% 视图只处理视口，导出时处理全图，进度可取消。
- 阶段计划：
  1. 主机原型（1~2 周）：Python 用 NAFNet-SIDD 做线性→sRGB 编码→降噪→还原；同时搭合成噪声 + 去马赛克训练管线，在 Sony ARW / Fuji RAF 上标定 a、b。产出：PSNR/视觉对比、候选架构的 MACs。
  2. 训练与导出：训练轻量模型，导出 ONNX→LiteRT（ai-edge-torch，Apache-2.0）fp16，在主机上用现有 LiteRT 后端验证与 PyTorch 一致（相关性应 >0.9999）。
  3. 模拟器：只验证接口、分块拼接、取消与内存（模拟器 GPU 速度不代表真机）。
  4. N6 实测：测 512 瓦片 GPU/NPU 单瓦延迟、61MP/24MP 总耗时、峰值内存与发热；验收线（建议）：24MP ≤10 s，61MP ≤30 s，视口预览 ≤1 s。未达标则切换到 Bayer 4 通道快速模型或降低 width。
  5. 发布前：确认训练数据与权重的许可证（SIDD、SID、RawNIND 数据集），避免引入 GPL 代码（RawNIND 仓库）。
