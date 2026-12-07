---
id: dapple-design-index
type: index
status: draft
version: 0.1.0
updated: 2026-12-07
---

# Dapple 设计文档（新版）：UI 设计

Dapple 的 UI 设计文档按设计仓库的视觉语言与方法重写：陶瓷为底，琉璃作强调，宣纸承载文字；每个决定写出任务与妨碍、备选、原则、代价和证据。这是第一部分（UI：视觉基础与组件）。UX 要求（页面与任务的目标、流程、状态、失败与恢复）是第二部分，**尚未重写**。页面代码没有改动；`app/lib/theme/tokens.dart` 新增了一个页面尚未接入的令牌段。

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
| §12 无障碍 | 各组件页“无障碍”；对比在 color.md；完整的页面级无障碍要求待第二部分 |
| §13 文案规范 | **仍有效**，属 UX 要求，待第二部分重写 |
| §14 开放与缺陷 | 已并入各页“适用与依据” |
| §15 编辑器交互 v2 | 外观：continuous、panels、selection、motion、layout；行为（强度条含义、再点已选中、返回一层等）**仍有效**，待第二部分 |
| §15.9 折叠屏版式、`foldables.md` | [ui/layout.md](ui/layout.md) |
| §16 审查清单 | 仍有效，待第二部分与 `audit-2026-11.md` 一并重写 |
| `design-philosophy.md` | 仍是 Dapple 的设计思想；与设计仓库 `philosophy.md` 第 1–5 节一致（比对结果：只差文件头与第 6、7 节的归属说明），以设计仓库为较新来源 |
| `editor-panel.md` | 外观并入 continuous、panels；配方、映射、持久化等行为待第二部分 |
| `local-panel-redesign.md` | 方案推导属 UX，待第二部分 |
| `publish-presets.md` | 数据研究（上限、尺寸、URL scheme），不属于 UI；待第二部分决定归处 |
| `requirements.md`、`audit-2026-11.md`、`fold-editor-study.md`、`local-adjustments.md` | 未动（UX 与历史，第二部分处理） |

### 替换了什么、保留了什么

| 类别（设计仓库视觉盘点） | 内容 |
|---|---|
| 类别一，平台要求，保留 | 命中区 44 pt / 48 dp、系统返回与预测性返回、安全区、系统字体、随系统切亮暗、减少动态效果 |
| 类别二，照搬苹果，已替换 | 玻璃 → 陶瓷；单一蓝 → 动态取色琉璃；iOS 绿开关 → tertiary 琉璃；`#1C1C1E` 暗色灰 → 中性黑釉；iOS 圆角阶梯与胶囊 → 同心超椭圆；选中描边 → 凸起白瓷；26 白滑块 → 白瓷旋钮；大扩散阴影 → 釉面阴影；已改动蓝点 → 红色琉璃点；34 大标题 → 28 页面标题；iOS 黄星与色相条 → 自有取值；欠阻尼弹簧 → 临界阻尼 |
| 类别三，自己的，保留并发展 | 中性舞台、强调稀少、自绘线性图标与胶卷盒、中文三条、照片上不放玻璃（现推广为不放琉璃）、再点已选中 = 动作卡、删除用撤销、触感只在地标、跟手 1:1 与可打断、对比只有一种、折叠版式 |

## 需要负责人确认的改动

这些是重写中对 Dapple 原有做法的改变（类别二的替换），需要负责人确认：

1. 去掉 iOS 大标题，页面标题两端 28 / 34（[typography.md](ui/typography.md)）。
2. 去掉 Android 悬浮按钮，发布入口统一为选择栏里的 primary 琉璃（[actions.md](ui/components/actions.md)）。
3. 设置页两个平台合一（陶瓷卡 + 整行可点，[lists-settings.md](ui/components/lists-settings.md)）。
4. 破坏性确认按钮无填充，不用红色实心（[panels.md](ui/components/panels.md)）。
5. 弹簧改临界阻尼，三档刚度不变（[motion.md](ui/motion.md)）。
6. 照片上的“已调整”点改为徽标内白点，基准帧星改白描边 / 琥珀填充（[color.md](ui/color.md)）。
7. 非照片页面也用舞台色作底（[color.md](ui/color.md)）。
8. 编辑页悬浮面板四周内缩 8 dp，照片区每侧少 8 dp（[geometry.md](ui/geometry.md)）。

## 回馈设计仓库

下面每条是一个具体问题。协调者把它们追加到设计仓库 `discussions/002-dapple-adoption.md`，由负责人决定；本目录未改动设计仓库，也没有另立规则，下列“临时做法”只是为了让文档能写完。

| 编号 | 规则 | 问题与原因 | Dapple 的临时做法 |
|---|---|---|---|
| F1 | MAT-01 | Flutter（SDK 3.47.8）有 `RoundedSuperellipseBorder`，文档称其为“iOS 风格圆角”。它与 CSS `corner-shape: superellipse(1.6)` 是否是同一条曲线没有核对。MAT-01 要的是“曲率连续”还是那条具体曲线？另：超椭圆裁剪与阴影在 Flutter 的帧开销未测，长列表缩略图是否允许回退到普通圆角？ | 按“曲率连续”理解，用 `RoundedSuperellipseBorder`；缩略图与大面积裁剪允许回退（[geometry.md](ui/geometry.md)） |
| F2 | MAT-04 | Android 12 及以上具体取系统哪个颜色作种子（壁纸主色、`system_accent1_500`、还是 Material You 的 primary）？鸿蒙没有 Material 动态取色，是否也取默认种子 `#2F6656`？ | 取系统主色；鸿蒙与 Android 12 以下用默认种子（[color.md](ui/color.md)） |
| F3 | MAT-04 | 默认种子下 tertiary（“开启、生效”）是灰蓝 `#416276`，primary 是青绿；这是 TonalSpot 色相 +60° 的结果，是否是意图？其他壁纸色下 tertiary 可能很淡或与 primary 太近，是否需要下限（色度或与 primary 的色相差）？ | 不设下限，交付时人工看四种以上主题（[color.md](ui/color.md)） |
| F4 | MAT-05、MAT-06 | 次要文字 `#6C6860` 在凹槽 `#E7E5DE` 与舞台 `#E5E5E4` 上只有 4.40:1（小字号不到 4.5）；暗色次要文字在釉面顶端 `#3E3D3B` 上 4.11；暗色正文在凸起当前项 `#6E6D69` 上 4.31。是调文字色，还是调底色？ | 凹槽里未选标签 `#66625A`（4.82）；暗色凸起项文字 `#F4F2EC`（4.63）；釉面顶端 28 dp 内不放次要小字（[color.md](ui/color.md)） |
| F5 | MAT-02 与 MAT-03 | MAT-02 把“选中的照片”列入琉璃，MAT-03 又说琉璃不放在照片上方。上游原型发布页是在缩略图角上放一个琉璃序号圆。是否解读为“小面积、不透明、不盖住照片内容的琉璃标记允许”？同理，缩略图上的“已调整”标记（红色琉璃点不能放照片上）该是什么？ | 序号圆 24 dp 不透明 tertiary 琉璃；“已调整”用黑色半透明徽标内的白点（[media.md](ui/components/media.md)） |
| F6 | MAT-05 | “照片舞台”色是否也是非照片页面（设置、首页、发布）的页面底色？上游只写了照片舞台。 | 所有页面用舞台色（[color.md](ui/color.md)） |
| F7 | MAT-02、VIS-02 | 语义色（警告、错误、成功）和照片数据色（色相条、曲线通道、盘面冷暖）没有上游取值。建议在 VIS-02 或 MAT-05 补“数据色不随主题、不属于角色色”。已改动的红 `#C23A26` 与错误红相近，是否需要拉开？ | 见 [color.md](ui/color.md) 的 1.4、1.5 节：旧自有色重新核对对比；色相条用 HSL(色相, 78 %, 52 %) 公式 |
| F8 | MAT-03、MAT-02 | 宣纸提示条（撤销提示）在复杂照片上，靠 0.5 dp 接触影分离，是否够读？宣纸纹理在低分辨率屏幕、2x / 3x 屏上的接缝、内存与功耗怎样？ | 先按规则做，预生成平铺 PNG；照片上可读性待真机 |
| F9 | MAT-02、MAT-06 | 凹槽、按下、釉面内沿都是内阴影，Flutter `BoxShadow` 不支持内阴影，需自绘。是否允许在低端机降级为只画外影？ | 先自绘，未测开销（[material.md](ui/material.md)） |
| F10 | MAT-07 | “触碰即压下，不等确认”在可滚动列表里会让每次滚动起手都闪一下压状态。是否允许“列表里的可点行落下 50 ms 后才压下”？50 ms 无依据，待测。 | 列表行 50 ms，其余固定控件立即压（[motion.md](ui/motion.md)） |
| F11 | MAT-07 | “压下回位不回弹”是否也规定了拖过范围端点时的橡皮筋？橡皮筋本身是“越界再回来”。运笔曲线自带约 1 % 过冲，上游已允许；橡皮筋是否同属允许？ | 橡皮筋保留，松手后用临界阻尼弹簧回到端点，无过冲 |
| F12 | MAT-06、VIS-04 | 系统增强对比度 / 高对比模式下各材质的替代样式上游列为待验证，没有取值。 | 描边 + 平涂琉璃（亮 tone 30、暗 tone 90）的临时做法，未测对比（[material.md](ui/material.md)） |
| F13 | SEL-02、MAT-02 | “当前且开启”的项（正在调、且已开启的区域芯片）：凸起白瓷与琉璃两条线索如何叠加？上游没写。 | 凸起白瓷底 + 一枚 8 dp tertiary 琉璃点（[selection.md](ui/components/selection.md)） |
| F14 | MAT-03、A11Y-02 | MAT-03 要求“外扩到 44 以上”，Android 平台下限是 48 dp。上游写的“44 以上”在 Android 上是否应按 48？ | iOS 44 pt、Android 48 dp |
| F15 | EDT-05 | 8 秒是否包括读屏聚焦时的暂停？读屏用户在提示上聚焦时计时应暂停。 | 读屏聚焦也暂停（[feedback.md](ui/components/feedback.md)） |

## 方法检查表（methods/checklists.md）

对本套文档逐项核对。pass = 做到了；gap = 没做到或只做了一部分，并写明缺什么。

### 方案定稿前

| 项 | 结果 | 说明 |
|---|---|---|
| 1. 一句话说出谁、在做什么、被什么妨碍 | pass | 每个组件页“用途与选型”开头写“用户任务与妨碍”；基础页的决定表有“任务与妨碍”列 |
| 2. 比较过至少两个思路不同的方案，内容与状态相同 | gap | 备选来自旧版做法与上游议题已比较过的选项；没有用 Dapple 的真实内容做并排比较（方法卡 side-by-side 未做） |
| 3. 至少一条原则的检验问题实际排除或支持了某个方案 | pass | 如“素底点红”把“当前在哪”从颜色改为形；“计白当黑”对应 DAT-02 保持空带；“分寸”排除确认对话框 |
| 4. 选定方案的代价写明 | pass | 决定表有“代价与边界”列 |
| 5. 平台下限没有破：点击区、文字对比、字号放大、减少动态效果 | gap | 命中区与减少动态效果已写；文字对比发现 4 处不足 4.5 并给了临时值（F4）；字号 200 % 的实际表现没有测 |
| 6. 主内容没有被界面干扰：颜色、遮挡、亮度 | pass | 琉璃与宣纸大块不放照片上；唯一例外（小琉璃序号圆）已标出并回馈（F5）。长时间看照片时陶瓷面板亮度的影响仍是上游待验 |
| 7. 亮色和暗色都看过 | gap | 两种主题的数值都有、对比都算了；没有任何渲染图，没人在 Flutter 或真机上看过 |
| 8. 关键状态都画了：默认、按下、选中、已改动、等待、失败、空 | gap | 每页有状态表（文字），没有画；等待与失败在 feedback.md 描述 |
| 9. 负责人的决定和理由已记进讨论 | gap | 上游负责人决定已逐条引用；Dapple 侧的新决定（“需要负责人确认的改动”8 条）尚无讨论记录，由协调者追加到 002 |

### 沉淀为规则前

| 项 | 结果 | 说明 |
|---|---|---|
| 1. 规则只写在一个权威页面，其他页面只链接 | pass | 上游规则只引用编号；Dapple 值各在一页（圆角只在 geometry、旋钮影只在 material）。令牌代码镜像这些值，已在各页注明 |
| 2. 状态标对（工作稿 / 试用 / 已采纳），证据身份写明 | pass | 全部 draft；决定表的“证据”列区分负责人取舍、原型试用、规则推导、未验证 |
| 3. 每条规则能照做：条件、做法、可观察的结果；数值带单位 | gap | 大多数有；部分是提案值无依据（列表行 50 ms、焦点环 2 dp 的对比、高对比替代样式），已标“待测”或“临时” |
| 4. 通用做法和产品取值分开写 | pass | 本目录只写 Dapple 取值；通用规则引用设计仓库 |
| 5. 被推翻的旧规则保留历史并写明原因 | pass | 旧文档保留并加横幅；上表与各页“适用与依据”列出替换的旧条目与理由 |
| 6. 有“该怎么做 / 要避免什么”的对照例子 | pass | 每个组件页与基础页都有 |
| 7. 待验证项列出来了 | pass | 各页“验收与证据”与上表“回馈设计仓库”；本页“未验证”小节汇总 |
| 8. 页末变更记录已更新 | pass | 每页都有 |
| 9. 讨论里写明“已沉淀到哪里” | gap | Dapple 侧没有讨论文件；由协调者在 002 里记录 |

## 未验证的东西（汇总）

- Flutter 里的全部：超椭圆边框的观感与开销、内阴影自绘、宣纸平铺纹理、飞白遮罩、落指即压、旋钮落影。
- 真机上的全部：折叠屏版式（旧文档就写明只在主机上用模拟窗口渲染）、暗色陶瓷下沿与舞台的区分、触屏实点。
- 计算值：对比数（2026-12-07，WCAG 相对亮度公式）；琉璃色值用 Dart `material_color_utilities` 0.13.0 算出，与上游网页原型用的 JS 0.3.0 没有逐值对照。
- 其他壁纸色下的琉璃与红色标记是否相撞。

## 第二部分（尚未做）

UX 要求的重写：每个页面和任务的用户目标、妨碍、流程、状态、失败与恢复、无障碍，按手册组件与模式写；涉及 `requirements.md`、`audit-2026-11.md`、`editor-panel.md`、`local-panel-redesign.md`、`fold-editor-study.md`、`local-adjustments.md`，以及旧指南 §12、§13、§15 的行为部分。完成后才开始翻新页面。

## 适用与依据

适用：Dapple 的 UI 设计（视觉基础与组件）。依据：设计仓库的材质语言（试用）与手册（工作稿）、议题 002 的交接说明、视觉盘点。本套文档由 `dapple-ee` 会话的 Sonnet 子任务起草，尚无人审核。

## 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-07 | 新建：UI 设计文档第一部分、令牌段与测试；旧文档加横幅。 |
