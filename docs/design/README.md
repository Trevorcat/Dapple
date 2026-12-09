---
id: dapple-design-index
type: index
status: draft
version: 0.1.0
updated: 2026-12-07
---

# Dapple 设计文档（新版）：UI 设计

Dapple 的 UI 设计文档按设计仓库的视觉语言与方法重写：陶瓷为底，琉璃作强调，宣纸承载文字；每个决定写出任务与妨碍、备选、原则、代价和证据。这是第一部分（UI：视觉基础与组件）。UX 要求（页面与任务的目标、流程、状态、失败与恢复、无障碍）是第二部分，已在 [ux/](ux/README.md) 写成 11 页（草稿，同样没有真机验证）。页面代码没有改动；`app/lib/theme/tokens.dart` 新增了一个页面尚未接入的令牌段。

**状态：草稿，交负责人过目。** 没有任何一项在 Flutter 构建或真机上验证过。

## 三层关系

| 层 | 写什么 | 在哪里 |
|---|---|---|
| 设计思想（为什么） | 立场、七条原则及检验问题 | 设计仓库 `docs/philosophy.md`、`docs/design-language.md`；Dapple 的 [design-philosophy.md](design-philosophy.md) 第 1–5 节与前者一致，保留 |
| 手册（怎么做） | 规则编号与规则正文 | 设计仓库 `docs/handbook/`；本文只引用编号和版本，不重述 |
| Dapple 文档（取什么值、什么场景） | Dapple 的取值与场景 | 本目录 `ui/` |

“设计仓库”指 `F:\projects\design`，只读引用。

## 本套文档

| 文件 | 内容 |
|---|---|
| [ui/color.md](ui/color.md) | 颜色角色、动态取色与琉璃色调、固定色、语义色、照片相关颜色、对比检查 |
| [ui/material.md](ui/material.md) | 陶瓷、琉璃、宣纸的取值与限制；每个界面用哪种材质；替代样式 |
| [ui/geometry.md](ui/geometry.md) | 平滑同心圆角表、间距、命中区、安全区 |
| [ui/typography.md](ui/typography.md) | 字号阶梯、中文规则、数字 |
| [ui/iconography.md](ui/iconography.md) | 自绘线性图标、胶卷盒图标、在材质上的着色 |
| [ui/motion.md](ui/motion.md) | 按压、运笔曲线、飞白、琉璃的闪、临界阻尼弹簧、触感、减少动态效果 |
| [ui/layout.md](ui/layout.md) | 照片舞台（DAT-02）、窗口类别、折叠屏版式 |
| [ui/components/actions.md](ui/components/actions.md) | 按钮、图标按钮、编辑器顶栏、快门 |
| [ui/components/selection.md](ui/components/selection.md) | 芯片、分段、开关、复选、坞 |
| [ui/components/continuous.md](ui/components/continuous.md) | 滑杆、强度条、盘面、数值尺、曲线、色轮 |
| [ui/components/panels.md](ui/components/panels.md) | 悬浮面板、底部面板、对话框、菜单、动作卡 |
| [ui/components/feedback.md](ui/components/feedback.md) | 提示条、进度、警示卡、空状态 |
| [ui/components/media.md](ui/components/media.md) | 照片格与徽标、选中、胶片条、直方图、对比 |
| [ui/components/lists-settings.md](ui/components/lists-settings.md) | 设置卡与行 |

令牌：`app/lib/theme/tokens.dart` 末尾的“新视觉语言”一节（`Ceramic`、`Paper`、`MatFixed`、`GlazeTones` / `buildGlaze`、`MatRadii`、`BrushCurve`、`MatMotion`）；测试 `app/test/mat_tokens_test.dart`。现有 `DC`、`Fx`、`Rd`、`Mo` 不动。依赖：`material_color_utilities ^0.13.0` 由传递依赖改为直接依赖，`pubspec.lock` 里的版本仍是 0.13.0。

## 上游版本（固定）

| 上游 | 版本 | 本文引用的规则 |
|---|---|---|
| 设计仓库提交 | `0020837` | — |
| 材质、几何与强调色 material-language | 0.3.2，试用 | MAT-01 至 MAT-07 |
| 视觉基础 visual | 0.1.2 | VIS-01 至 VIS-06 |
| 布局、输入与动效 layout-input-motion | 0.1.2 | LAY-01、LAY-02、INP-01、MOT-01、MOT-02 |
| 排版与内容 typography-content | 0.1.2 | TXT-01 至 TXT-05 |
| 数据与媒体 data-media | 0.1.3 | DAT-01 至 DAT-04 |
| 可访问性 accessibility | 0.1.2 | A11Y-01 至 A11Y-04 |
| 组件：动作 action | 0.1.2 | ACT-01 至 ACT-05 |
| 组件：选择 selection | 0.1.2 | SEL-01 至 SEL-04 |
| 组件：连续调节 continuous-control | 0.1.2 | ADJ-01 至 ADJ-06 |
| 组件：面板与对话框 panel-dialog | 0.1.2 | PNL-01 至 PNL-05 |
| 模式：任务反馈 async-feedback | 0.1.2 | ASY-01 至 ASY-05 |
| 模式：集合与导航 collection-navigation | 0.1.2 | COL-01 至 COL-05 |
| 模式：编辑与恢复 edit-recovery | 0.2.0 | EDT-01 至 EDT-05 |
| 文档规范 documentation | 0.1.2 | 页面栏目 |
| 设计思想 philosophy | 继承基线 0.2 | 七条原则 |
| Dapple 视觉盘点 dapple-visual-inventory | 0.1.0 | 类别一 / 二 / 三 |
| 参考原型 `prototypes/001-editor-style/interactive.html` | 0.15（议题记录） | 取材质与动效数值；布局数值不用 |
| Dapple 基线 | `c1f81d1`（本文写于其后的分离 HEAD） | — |

上游规则变动时，先看对应页的变更记录，再回来改本目录；本文不复制规则正文。

## 旧文档到新文档

旧文档不删除、不移动，页首已加“已被取代”横幅。

| 旧文档 / 章节 | 去向 |
|---|---|
| `guidelines.md` §0 总原则 | [ui/layout.md](ui/layout.md)（体宜、因地制宜）与各页“原则与取舍” |
| §1 原则（视觉层） | [ui/color.md](ui/color.md)、[ui/material.md](ui/material.md)（玻璃、单一蓝、Apple HIG 为主：替换） |
| §2 颜色 | [ui/color.md](ui/color.md)；`DC` 令牌仍在使用，新值在新令牌段 |
| §3 字体 | [ui/typography.md](ui/typography.md) |
| §4 间距、§5 圆角、§6 命中区、§7 安全区 | [ui/geometry.md](ui/geometry.md)、[ui/layout.md](ui/layout.md) |
| §8 图标 | [ui/iconography.md](ui/iconography.md)（图标清单仍以旧 §8 为准） |
| §9 动效 | [ui/motion.md](ui/motion.md) |
| §10.1 按钮 | [ui/components/actions.md](ui/components/actions.md) |
| §10.2、10.3、10.5、10.6、10.19 芯片、分段、开关、复选、图标格 | [ui/components/selection.md](ui/components/selection.md) |
| §10.4 滑杆、10.15 九格、10.16 调色盘 | [ui/components/continuous.md](ui/components/continuous.md) |
| §10.7、10.8、10.10 面板、菜单、导航 | [ui/components/panels.md](ui/components/panels.md) |
| §10.9、10.13、10.18 提示条、进度、警示卡 | [ui/components/feedback.md](ui/components/feedback.md) |
| §10.11 列表与卡片 | [ui/components/lists-settings.md](ui/components/lists-settings.md) |
| §10.12、10.14、10.17 照片格、直方图、胶片条 | [ui/components/media.md](ui/components/media.md) |
| §11 平台差异汇总 | 外观部分被 ui/ 取消（两平台一个样子）；剩下的平台要求（命中区、系统返回、安全区）在 geometry 与 layout |
| §12 无障碍 | 各组件页“无障碍”；对比在 color.md；页面级无障碍见 [ux/accessibility.md](ux/accessibility.md) |
| §13 文案规范 | **仍有效**；错误、空状态、进度、提示条的文案要求并入 [ux/recovery-feedback.md](ux/recovery-feedback.md)、[ux/library.md](ux/library.md) |
| §14 开放与缺陷 | 已并入各页“适用与依据” |
| §15 编辑器交互 v2 | 外观：continuous、panels、selection、motion、layout；行为（强度条含义、再点已选中、返回一层等）**仍有效**，已并入 [ux/editor.md](ux/editor.md) |
| §15.9 折叠屏版式、`foldables.md` | [ui/layout.md](ui/layout.md) |
| §16 审查清单 | 仍有效；`audit-2026-11.md` 的结论已并入 [ux/](ux/README.md) |
| `design-philosophy.md` | 仍是 Dapple 的设计思想；与设计仓库 `philosophy.md` 第 1–5 节一致（比对结果：只差文件头与第 6、7 节的归属说明），以设计仓库为较新来源 |
| `editor-panel.md` | 外观并入 continuous、panels；行为部分并入 [ux/editor.md](ux/editor.md)、[ux/editor-film.md](ux/editor-film.md) |
| `local-panel-redesign.md` | 方案推导属 UX，并入 [ux/editor-local.md](ux/editor-local.md)（方案 A / B 未决，见 ux/README Q1） |
| `publish-presets.md` | 数据研究（上限、尺寸、URL scheme），不属于 UI；保留在原处，[ux/publish.md](ux/publish.md) 引用它 |
| `requirements.md`、`local-adjustments.md`、`fold-editor-study.md` | 已被 [ux/](ux/README.md) 取代，文件顶部加横幅并保留为历史版本 |
| `audit-2026-11.md` | 历史审计记录，结论已并入 [ux/](ux/README.md)，文件顶部加说明 |
| `foldables.md` | 版式部分在 [ui/layout.md](ui/layout.md)，行为并入 [ux/adaptive.md](ux/adaptive.md) |

### 替换了什么、保留了什么

| 类别（设计仓库视觉盘点） | 内容 |
|---|---|
| 类别一，平台要求，保留 | 命中区 44 pt / 48 dp、系统返回与预测性返回、安全区、系统字体、随系统切亮暗、减少动态效果 |
| 类别二，照搬苹果，已替换 | 玻璃 → 陶瓷；单一蓝 → 动态取色琉璃；iOS 绿开关 → tertiary 琉璃；`#1C1C1E` 暗色灰 → 中性黑釉；iOS 圆角阶梯与胶囊 → 同心超椭圆；选中描边 → 凸起白瓷；26 白滑块 → 白瓷旋钮；大扩散阴影 → 釉面阴影；已改动蓝点 → 红色琉璃点；34 大标题 → 28 页面标题；iOS 黄星与色相条 → 自有取值；欠阻尼弹簧 → 临界阻尼 |
| 类别三，自己的，保留并发展 | 中性舞台、强调稀少、自绘线性图标与胶卷盒、中文三条、照片上不放玻璃（现推广为不放琉璃）、再点已选中 = 动作卡、删除用撤销、触感只在地标、跟手 1:1 与可打断、对比只有一种、折叠版式 |

## 已定的改动

这些是重写中对 Dapple 原有做法的改变（类别二的替换）。它们是采用设计仓库规则后的直接结果，不是单独的产品取舍，已定（dapple-ee，2026-12-07）：

1. 去掉 iOS 大标题，页面标题两端 28 / 34（[typography.md](ui/typography.md)）。
2. 去掉 Android 悬浮按钮，发布入口统一为选择栏里的 primary 琉璃（[actions.md](ui/components/actions.md)）。
3. 设置页两个平台合一（陶瓷卡 + 整行可点，[lists-settings.md](ui/components/lists-settings.md)）。
4. 破坏性确认按钮无填充，不用红色实心（[panels.md](ui/components/panels.md)）。
5. 弹簧改临界阻尼，三档刚度不变（[motion.md](ui/motion.md)）。
6. 缩略图上的“已调整”点用与各处相同的红色琉璃点（无白圈），基准帧星改白描边 / 琥珀填充（[color.md](ui/color.md)、[media.md](ui/components/media.md)）。
7. 非照片页面也用舞台色作底（[color.md](ui/color.md)）。
8. 编辑页悬浮面板四周内缩 8 dp，照片区每侧少 8 dp（[geometry.md](ui/geometry.md)）。

## 已定（dapple-ee，2026-12-07）

下面是首轮文档里列为问题的 15 条，现在都已决定。每条一句理由；需要设计仓库改规则的只有后面的“建议上游修订”。

| 编号 | 规则 | 决定 | 理由 |
|---|---|---|---|
| F1 | MAT-01 | `RoundedSuperellipseBorder` 算曲率连续，满足 MAT-01；网格缩略图为性能可回退到普通圆角（[geometry.md](ui/geometry.md)） | 规则要的是曲率连续，不是某条具体曲线；长网格的帧预算更重要 |
| F2 | MAT-04 | Android 12 及以上取系统当前的动态主题（经平台动态取色接口读系统色板与强调色种子），由它推出 primary 与 tertiary；其他提供系统主题色的平台同样取用；都没有时用默认种子 `#2F6656`（[color.md](ui/color.md)） | 琉璃的意义就是跟着用户的系统走；没有系统色的平台用 Dapple 自己的默认 |
| F3 | MAT-04 | TonalSpot 的输出照单全收，不设下限；交付时至少看四种主题 | 加下限等于自造一套色彩算法，成本高于偶发的色相接近 |
| F4 | MAT-05、MAT-06 | 亮色次要文字统一 `#66625A`（在所有亮色底上 ≥ 4.82）；暗色次要文字统一 `#ADA9A1`（所有暗色底 ≥ 4.63）；暗色凸起当前项上的字 `#F4F2EC`（4.63），次要文字不放在那里；已在令牌与测试同步 | 调文字色比改底色小，且各底上的对比都已算过 |
| F5 | MAT-02、MAT-03 | “琉璃不放在照片上方”指照片上方可操作的控件和按钮；缩略图角上的小标记允许：选中序号圆 = tertiary 琉璃，“已调整” = 与各处相同的红色琉璃点（无白圈）（[media.md](ui/components/media.md)） | 标记不是控件，不干扰照片的操作；同一个意思用同一个记号（体宜） |
| F6 | MAT-05 | 舞台色是每个页面的底 | 陶瓷要浮在同一个底上才成立 |
| F7 | MAT-02、VIS-02 | 保留 Dapple 自有的语义色，不改；“已改动”的红与错误红不拉开：一个是点，一个是图标加文字，形状不同（[color.md](ui/color.md) 1.4、1.5） | 形状线索已经区分，拉开色值反而多一套颜色 |
| F8 | MAT-03、MAT-02 | 宣纸用预生成的平铺图；真机上出现接缝或花纹，就退回纯宣纸底色 | 纹理是质感，不是必需；退路清晰 |
| F9 | MAT-02、MAT-06 | 内阴影自绘；帧预算超出时允许只画外影（[material.md](ui/material.md)） | 先保流畅，再保细节 |
| F10 | MAT-07 | 只在可滚动容器内，可点行落下 50 ms 后压下；其余固定控件立即压；真机验证（[motion.md](ui/motion.md)） | 避免每次滚动起手都闪一下；范围限定得很小 |
| F11 | MAT-07 | 橡皮筋允许（越界反馈），松手后临界阻尼回位（[motion.md](ui/motion.md)） | 让人知道到头了，比硬停好；无过冲，符合“不回弹” |
| F12 | MAT-06、VIS-04 | 高对比模式：描边 + 平涂琉璃；真机验证（[material.md](ui/material.md)） | 上游没有定义，这是最简单且可验证的做法 |
| F13 | SEL-02、MAT-02 | 当前且开启 = 凸起白瓷底 + 一枚 8 dp tertiary 琉璃点（[selection.md](ui/components/selection.md)） | 两条线索各占一个位置，不叠加 |
| F14 | MAT-03、A11Y-02 | iOS 44 pt、Android 48 dp | 平台下限 |
| F15 | EDT-05 | 屏幕阅读器焦点在提示上时计时暂停（[feedback.md](ui/components/feedback.md)） | 读屏用户比视觉用户慢，不能因此失去撤销 |

### 建议上游修订

下面三条是建议，不是问题：改的是设计仓库的规则文字或色值，Dapple 这边已按上表执行。

1. F5：MAT-03 澄清“琉璃不放在照片上方”指照片上方可操作的控件；缩略图角上的小标记不在其内，MAT-02 里“选中的照片”由此与 MAT-03 一致。
2. F14：A11Y-02 / MAT-03 的“44 以上”在 Android 上写作 48 dp。
3. F4：MAT-05 的次要文字与暗色凸起项文字色值按上表更换（亮 `#66625A`，暗 `#ADA9A1`，暗色凸起项上的字 `#F4F2EC`），否则原值在凹槽、舞台、暗色釉面顶端上不足 4.5:1。

## 方法检查表（methods/checklists.md）

对本套文档逐项核对。pass = 做到了；gap = 没做到或只做了一部分，并写明缺什么。

### 方案定稿前

| 项 | 结果 | 说明 |
|---|---|---|
| 1. 一句话说出谁、在做什么、被什么妨碍 | pass | 每个组件页“用途与选型”开头写“用户任务与妨碍”；基础页的决定表有“任务与妨碍”列 |
| 2. 比较过至少两个思路不同的方案，内容与状态相同 | gap | 备选来自旧版做法与上游议题已比较过的选项；没有用 Dapple 的真实内容做并排比较（方法卡 side-by-side 未做） |
| 3. 至少一条原则的检验问题实际排除或支持了某个方案 | pass | 如“素底点红”把“当前在哪”从颜色改为形；“计白当黑”对应 DAT-02 保持空带；“分寸”排除确认对话框 |
| 4. 选定方案的代价写明 | pass | 决定表有“代价与边界”列 |
| 5. 平台下限没有破：点击区、文字对比、字号放大、减少动态效果 | gap | 命中区与减少动态效果已写；文字对比发现 4 处不足 4.5，已按 F4 改色并重算（≥ 4.63）；字号 200 % 的实际表现没有测 |
| 6. 主内容没有被界面干扰：颜色、遮挡、亮度 | pass | 琉璃与宣纸大块不放照片上；缩略图角上的小标记（序号圆、“已调整”点）按 F5 解读为允许。长时间看照片时陶瓷面板亮度的影响仍是上游待验 |
| 7. 亮色和暗色都看过 | gap | 两种主题的数值都有、对比都算了；没有任何渲染图，没人在 Flutter 或真机上看过 |
| 8. 关键状态都画了：默认、按下、选中、已改动、等待、失败、空 | gap | 每页有状态表（文字），没有画；等待与失败在 feedback.md 描述 |
| 9. 负责人的决定和理由已记进讨论 | gap | 上游负责人决定已逐条引用；Dapple 侧的新决定（“已定的改动”8 条与 F1–F15）尚无讨论记录，由协调者追加到 002 |

### 沉淀为规则前

| 项 | 结果 | 说明 |
|---|---|---|
| 1. 规则只写在一个权威页面，其他页面只链接 | pass | 上游规则只引用编号；Dapple 值各在一页（圆角只在 geometry、旋钮影只在 material）。令牌代码镜像这些值，已在各页注明 |
| 2. 状态标对（工作稿 / 试用 / 已采纳），证据身份写明 | pass | 全部 draft；决定表的“证据”列区分负责人取舍、原型试用、规则推导、未验证 |
| 3. 每条规则能照做：条件、做法、可观察的结果；数值带单位 | gap | 大多数有；部分是提案值无依据（列表行 50 ms、焦点环 2 dp 的对比、高对比替代样式），已标“待测”或“临时” |
| 4. 通用做法和产品取值分开写 | pass | 本目录只写 Dapple 取值；通用规则引用设计仓库 |
| 5. 被推翻的旧规则保留历史并写明原因 | pass | 旧文档保留并加横幅；上表与各页“适用与依据”列出替换的旧条目与理由 |
| 6. 有“该怎么做 / 要避免什么”的对照例子 | pass | 每个组件页与基础页都有 |
| 7. 待验证项列出来了 | pass | 各页“验收与证据”与“已定”表；本页“未验证”小节汇总 |
| 8. 页末变更记录已更新 | pass | 每页都有 |
| 9. 讨论里写明“已沉淀到哪里” | gap | Dapple 侧没有讨论文件；由协调者在 002 里记录 |

## 未验证的东西（汇总）

- Flutter 里的全部：超椭圆边框的观感与开销、内阴影自绘、宣纸平铺纹理、飞白遮罩、落指即压、旋钮落影。
- 真机上的全部：折叠屏版式（旧文档就写明只在主机上用模拟窗口渲染）、暗色陶瓷下沿与舞台的区分、触屏实点。
- 计算值：对比数（2026-12-07，WCAG 相对亮度公式）；琉璃色值用 Dart `material_color_utilities` 0.13.0 算出，与上游网页原型用的 JS 0.3.0 没有逐值对照。
- 其他壁纸色下的琉璃与红色标记是否相撞。

## 第二部分（已做）

UX 要求在 [ux/](ux/README.md)：照片页、导入、编辑（含局部、成像）、发布、相机、设置、适配、恢复与反馈、无障碍，共 11 页，另有产品结构、对象模型与名称、待负责人确认的改动、两张方法检查表。下面是第二部分向设计仓库回馈的条目（F16 起）。

### 回馈设计仓库（第二部分）

| 编号 | 规则 | Dapple 的做法（已定） | 建议上游 |
|---|---|---|---|
| F16 | EDT-05、ASY-05 | 带撤销的提示 ≥ 8 秒，同区域操作与读屏聚焦时暂停，顶栏撤销常驻（待负责人确认 C1） | 无；规则已有。实现里 4000 ms 与注释 8 s 的差，是 Dapple 自己的问题 |
| F17 | COL-03 | 选择中改筛选，被筛掉的已选项从选择里去掉，顶栏计数立即更新 | 建议 COL-03 说明：选择与筛选冲突时，是去掉、保留并显示隐藏数，还是禁止改筛选 |
| F18 | EDT-01 | 基线表：原片 / 自动结果 / 当前 / 已保存 / 导出产物；“还原为自动结果”的范围含裁切与局部 | 建议 EDT-01 要求复位类动作写出范围（菜单项下一行小字） |
| F19 | EDT-02 | 粘贴 = 替换，同步 = 合并；两者用不同的词与对话框 | 建议 EDT-02 举例区分“替换”与“合并”两种范围语义 |
| F20 | ADJ-05、A11Y-01 | 二维盘面拆成两个可调节节点并保留“回到自动”；是否比“增减 + 自定义动作”更适合读屏，需要真机读屏实测 | 请上游给出二维盘面在 TalkBack、VoiceOver 下的推荐语义，或做实测 |
| F21 | ASY-01、ASY-03 | 推送式接收（相机推，总数未知）：进度条 = 当前这一张，状态行写“第 N 张” | 建议 ASY-01 说明总数未知时的诚实进度写法 |
| F22 | COL-05 | 封面小窗的判断是“宽 < 480 且高 < 520”；高而窄的外屏（351 × 805）仍走手机版式 | 建议 COL-05 把“小窗”定义写成尺寸条件，而不是“窄” |
| F23 | A11Y-03、MOT-02 | 批量到达聚合播报（3 秒无新增读一次）；触感只在地标、永远不是唯一反馈 | 建议 A11Y-03 给出批量聚合的节流建议值 |

这些回馈由协调者追加到设计仓库讨论；本目录不改设计仓库。

## 落地状态

每页是否已换到新材质（步骤 A 基础，B 编辑页，C 照片页 / 导入 / 工具，D 其余），证据在哪，哪些要真机。图都在 `app/test/goldens/`，**没有真机**，所有手感（按下、刷痕、实点）都待真机。

| 页面 | 已改版 | 证据 | 需要真机 |
|---|---|---|---|
| 构件与材质（陶瓷、凹槽、琉璃、宣纸、刷痕、落指即压、撤销提示） | 是（A） | `design/gallery_*`、`toast_over_photo_*`、`press_sequence` | 手感、动态取色、宣纸平铺 |
| 编辑页（含局部、成像、更多菜单、折叠版式） | 是（B） | `editor_v3/` | 手势、折叠屏实机、`editor.md` 走查 |
| 照片页、筛选、多选条、最近删除、导入入口、工具页、桌面照片库 | 是（C） | `library_v3/` | 相册原片恢复的系统对话框、滚动回位手感 |
| 发布页、完成页 | 是（D） | `rest_v3/*_publish_*`，`ux/publish.md` | 系统分享面板与各厂商返回值 |
| 相机管理面板、无线导入面板 | 是（D） | `rest_v3/*_camera_setup_*`、`goldens/camera/` | 配对、联网、覆盖槽位、热点 |
| 取景页 | 是（D） | `rest_v3/*_camera_vf_*`、`goldens/camera/` | 取景延迟、对焦手感、刻度尺手感 |
| 设置页（手机、宽窗、macOS 接收设置、FTP 密码对话框） | 是（D） | `rest_v3/*_settings_*`、`*_ftp_password` | 暗色卡与舞台的区分、读屏顺序 |
| 成像页、开源许可、编解码诊断、平台预设只读页 | 是（C / D） | `library_v3/`（成像）；许可与诊断为页栏与列表换色 | — |
| macOS 桌面编辑页工具栏、桌面照片库排序与搜索 | 是（D，Swift 未动） | 测试 `mac_editor_test`；无专门图 | macOS 实机 |

**有意保留的旧写法（原因）。** 字面白色：照片上的编号、勾、描边、对焦框、网格线、动态照片的分割线与合成工具的取样点——它们在任意照片上都要看得见（MAT-03 的“照片上的控件不是琉璃”，白是照片上的固定色，不是主题色）；取景画面的纯黑底（评价曝光的底，不是页面色）；缩略图网格的普通圆角矩形（F1，网格里的缩略图不用超椭圆）；`CircularProgressIndicator` 与 `LinearProgressIndicator`：只剩接收中的圆环（桌面照片库）与“卡住了”的无限进度条（工具任务对话框），由平台绘制但取令牌色，不是卡片或按钮；`Slider`：只剩 macOS 缩略图大小滑块，取令牌色；`showDialog` 的发布导出对话框与 `PopScope`：自己是陶瓷面，只是路由用平台的 `Dialog`。

## 原型对齐核对（模拟器）

2026-12-09，负责人在真机上反馈“切换动画不对、整个样式和原型没对齐”。在模拟器（dapple_n6，x86_64 发布包）上逐页对照原型 `001-editor-style/interactive.html`，亮暗各看一遍：首页、选择模式、设置、成像页、发布页、编辑器（顶栏、坞、光线面板）。证据在 `app/test/goldens/emu_audit/`。

| 组件 | 原型值 | 之前（真机 / 模拟器所见） | 之后 | 证据 |
|---|---|---|---|---|
| 首页底部标签栏 | 坞 = 一个凹槽 + 一块凸起（`.dock.well`，内边距 5，同心圆角） | 陶瓷胶囊 → 凹槽 → 凸起，三层，与编辑器坞不是同一个构件 | `FloatBar` 的标签模式直接是 `CeramicWell`（半径 30，内边距 5）+ `BrushIndicator(inset: 0)`（半径 25），舞台上不再垫胶囊；选择条仍是陶瓷胶囊，没有凹槽 | `home_before_light.png`，`home_after_light.png`，`home_dark.png`，`tab_switch_sheet.png`（凸起块 0.4 s 左右滑到新标签，带飞白拖尾） |
| 筛选行 | “更多筛选”固定右端；行上不出现半块芯片（负责人 2026-12-09） | 被切的芯片只露出一个字母（“R”），渐隐也读成毛病 | 量宽度，只露整块（全部必露，其后按顺序），放不下的整块进“更多筛选”面板最上面；收进去的筛选开着时“更多筛选”变琉璃并带数量；去掉渐隐。1.0 / 1.3 / 2.0 字号、亮暗都看过 | `filters_sheet.png`，`filters_big_text.png` |
| 成像页当前项 | 当前 = 凸起白瓷（selection.md） | 蓝色描边 + 浅底（旧的“一个蓝框”画法） | `BaseIcon(selected)` 站在 `CeramicRaised` 上，图标缩到 82 % 让块露出；不选的仍是平的图标 | `styles_before_light.png`，`editor_v2/v3_film_map_*.png`（已重生成） |
| 编辑器点照片隐藏界面 | 文档：沉浸时只留返回钮，再点照片恢复，系统返回先退出沉浸 | — | 核对为设计行为（editor.md、guidelines 顶栏一节、`onToggleImmersive`），可逆，未改 | 代码 `editor_controller.dart` `tap` / `back` |
| 切类别时盘面手柄与强度条 | 手柄 / 旋钮 0.46 s 运笔曲线滑向新值 | 新盘面一出现手柄就在新位置（跳） | `GlideSlot`（`brush.dart`）：新盘面从被替换那块盘的当前位置起步，滑向自己的值；两块盘同时在屏则不滑 | `pad_glide_after_sheet.png`（15 fps，约 0.4 s 滑到位），`dock_category_glide_sheet.png`（改前） |
| 更多筛选面板进出 | 面板进出 0.25–0.3 s | — | 滑入约 0.25 s，关闭约 0.2 s，遮罩同步；无需改 | `sheet_more_inout_sheet.png` |
| 首页 → 编辑器 | 页面 0.25 s 淡、0.3 s 位移 | — | 约 0.3 s 交叉淡入，无需改 | `screen_home_editor_sheet.png` |
| 开关旋钮 | 0.26 s 运笔曲线 | — | 约 0.25 s，起步慢、中段快，琉璃同步淡入；无需改 | `switch_knob_sheet.png` |
| 按下 | 按下 0.07 s、松手 0.18 s | — | 圆钮沉下去并变深，松手回位，无回弹；无需改 | `press_button_sheet.png`（30 fps） |
| 提示条 | 宣纸、0.2 s 淡入 | — | 宣纸纤维、淡入；无需改 | `toast_editor_light.png`，`toast_save_sheet.png` |
| 局部 / 裁切页（亮） | 同一套材质 | — | 与原型一致，无需改 | `local_panel_light.png`，`crop_light.png` |
| 成像页当前项（改后） | 凸起白瓷 | 蓝描边 | 凸起白瓷，图标缩 82 % | `styles_after_light.png` |
| 设置、发布、编辑器顶栏 / 坞 / 面板（亮暗） | 凹槽分段、琉璃开关、宣纸说明卡、白瓷旋钮、琉璃主按钮 | 与原型一致 | 未改 | `settings_light.png`，`publish_dark.png`，`editor_panel_dark.png` |

与原型有意不同（沿用本项目文档）：中文最小 12 号（原型 11）；字重不超过 600；标签栏高 60（坞 64）因为它悬浮在滚动内容上并保持与选择条同高；设置里的滑块默认值处没有琉璃段（填充从默认位置起，默认 = 当前时不画）。

没有核对到的：分段控件（发布页“比例”）的滑动这一轮没录（它与坞、标签栏用同一个 `BrushIndicator`，已在标签栏上录过）；相机设置页：模拟器的发布包没有相机画面（取景全黑），拍不到设置页，只能靠单元测试；屏幕录像约 10–30 fps，只能核对时长量级和先慢后快的形状，逐点曲线靠 `editor_dock_motion_test` 的数值检查。手感仍需真机。

## 适用与依据

适用：Dapple 的 UI 设计（视觉基础与组件）。依据：设计仓库的材质语言（试用）与手册（工作稿）、议题 002 的交接说明、视觉盘点。本套文档由 `dapple-ee` 会话的 Sonnet 子任务起草，尚无人审核。

## 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-07 | 新建：UI 设计文档第一部分、令牌段与测试；旧文档加横幅。 |
| 2026-12-07 | 第二部分：ux/ 11 页；旧文档横幅；F16–F23。 |
| 2026-12-08 | 页面改版步骤 A（基础）：主题、材质件、共享控件、宣纸提示条、画廊；各页“实现说明（Flutter）”更新。后续：编辑页（步骤 B）→ 其他页面。 |
| 2026-12-08 | 步骤 D：发布、相机、设置与其余页面换到新材质；新增“落地状态”。 |
| 2026-12-09 | 原型对齐核对（模拟器）：标签栏改为一凹槽一凸起，筛选行渐隐，成像页当前项用凸起白瓷。 |
| 2026-12-09 | 筛选行只露整块芯片、收进“更多筛选”；切类别手柄滑向新值（GlideSlot）；动效逐项核对（模拟器）。 |
