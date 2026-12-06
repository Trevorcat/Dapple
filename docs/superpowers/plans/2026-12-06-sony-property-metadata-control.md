# Sony α7R V：取景信息层 + 远程控制 —— 实现规格（2026-12-06）

本文件是给实现 agent 的规格。仓库：`E:\projects\Dapple`（Flutter app 在 `app/`）。
参考材料是本地反编译的 Sony Creators' App（3.6.2）与 Transfer & Tagging（2.4.3），
位于 `tools/creators-app/decompiled/sources/` 与 `tools/creators-app/transfer-tagging/decompiled/sources/`
（被 gitignore，只读参考：**只能读、不能改、不能把 Sony 源码/二进制/凭据写入仓库**）。
所有实现必须是我们自己的代码 + 我们自己构造的合成测试数据。

## 已有实现（不要重写）

`app/lib/services/sony/sony_liveview.dart`：

- `SonyPtpSession`：PTP/IP 命令/事件通道。`_operation(code, params)` 处理 DataIn 相位的返回数据，
  目前用于 `0x9201`（SDIO_Connect）、`0x9202`（扩展信息/控制码集合）、`0x9209`（属性表）、`0x1003`（CloseSession）。
- `SonyDiscovery`、`SonyFrameStream`：SSDP 发现与取景 HTTP 帧流；`frameLength(header)`
  解析 16 字节小端头（图像 offset/size、元数据 offset/size），但**元数据段当前被丢弃**。
- `SonyPtpSession.propertyLiveViewUrl(bytes, controlCodes:)`：已经能完整解析
  `SDIO_GetAllExtDevicePropInfo`（uint64LE 记录数 + 类型化描述符），但只取 `0xD278` 取景 URL，其余记录丢弃。

## 本轮目标（三个独立模块，各自新文件 + 各自测试）

### A. `app/lib/services/sony/sony_properties.dart` + `app/test/sony_properties_test.dart`

把属性表解析成通用模型，供 UI 显示（光圈/快门/ISO/曝光补偿/WB/驱动模式/电池/剩余张数等）。

规格：

```dart
class SonyPropertyRange { final Object min, max, step; }   // form == 1
class SonyProperty {
  final int code;          // 例如 0xD278
  final String name;       // 由 EnumDevicePropCode 映射出的英文名；未知时为 '0xXXXX'
  final int type;          // PTP 数据类型 1..10，或 0xFFFF 表示 UTF-16LE 字符串
  final bool enabled;      // 记录里的 enabled 字节 1/2 视为可用
  final int form;          // 0 标量 / 1 范围 / 2 枚举
  final Object? current;   // int 或 String
  final Object? defaultValue;
  final List<SonyPropertyRange> ranges;  // form == 1
  final List<Object> values;             // form == 2
  bool get isString;
}
class SonyPropertyDataset {
  static SonyPropertyDataset parse(Uint8List bytes, {Set<int> controlCodes = const {}});
  final List<SonyProperty> properties;
  SonyProperty? byCode(int code);
  String? get liveViewUrl;                 // 0xD278（enabled 时）
  String? get exposureModeName;            // 可选便捷 getter，未知返回 null
}
class SonyDevicePropNames { static String? nameOf(int code); }
```

- 解析规则以 `sony_liveview.dart` 里 `propertyLiveViewUrl` 为基准（控制码集合里的 code 无值段，需要 `skip(4) + form`），
  必须保留原有对 `type == 0xFFFF`（计数 UTF-16LE 字符串，`countedUrl` 语义）以及 form 1/2 的处理。
- `nameOf` 从 `tools/creators-app/decompiled/sources/jp/co/sony/ips/portalapp/ptpip/base/transaction/EnumDevicePropCode.java`
  抄出 code→名字表（只抄枚举名与数值，不复制别的东西）。表可能很大：可以生成 const map。
- 测试：自构造字节序列覆盖 标量/字符串/范围/枚举/截断/尾随数据；断言 `liveViewUrl` 与 `propertyLiveViewUrl` 一致
  （不要依赖设备抓包）。

### B. `app/lib/services/sony/sony_frame_metadata.dart` + `app/test/sony_frame_metadata_test.dart`

解析取景帧元数据（AF 框 / 人脸 / 追踪 / 水平仪 / e-framing），供取景页叠加显示。

规格：

```dart
class SonyFrameRect { final int x, y, w, h; }
class SonyAfFrame { final int type, status, priority; final SonyFrameRect rect; }
class SonyFaceFrame { final SonyFrameRect rect; final int priority; }   // 字段以反编译为准
class SonyTrackingFrame { final SonyFrameRect rect; }
class SonyLevel { final int pitch, roll; }                              // 字段以反编译为准
class SonyEFramingFrame { final SonyFrameRect rect; final int type; }
class SonyFrameHeader { final int coordinateType; }
class SonyFrameMetadata {
  final SonyFrameHeader header;
  final List<SonyAfFrame> afFrames;
  final List<SonyFaceFrame> faceFrames;
  final List<SonyTrackingFrame> trackingFrames;
  final SonyLevel? level;
  final SonyEFramingFrame? eFraming;
}
class SonyLiveViewFrame {
  final Uint8List jpeg;              // 图像字节（不含 16 字节头）
  final SonyFrameMetadata metadata;
}
class SonyFrameMetadataParser {
  /// 输入为完整一帧（16 字节头 + 图像 + 元数据），按头里的 offset/size 切分。
  static SonyLiveViewFrame parse(Uint8List frame);
}
```

- 权威结构参考：`tools/creators-app/decompiled/sources/jp/co/sony/ips/portalapp/ptpip/liveview/dataset/`
  （`LiveViewDataset.java` 是总装，`frame/af/AfFrameInformation.java`、`Coordinate.java`、`Level.java`、
  `header/HeaderInformation.java`、`face/`、`tracking/`、`eframing/` 分项），以及现有 `frameLength()` 的 16 字节头。
- **必须防御坏数据**：越界/负数/超长一律抛 `FormatException`，不得让 UI 崩；图像段缺失也抛错。
- 测试：按反编译结构构造合成帧字节（图像段用任意字节占位），覆盖 AF 框坐标/状态、多 AF 框、无人脸、
  带水平仪、截断与畸形数据。

### C. `app/lib/services/sony/sony_control.dart` + `app/test/sony_control_test.dart`

远程控制命令构造器（本阶段只做命令编码 + 单元测试，不接传输层）。

规格：

```dart
class SonyControlCode {  // 全表，值来自 EnumControlCode
  static const s1Button = 53953;      // S1 半按
  static const s2Button = 53954;      // S2 全按（快门）
  static const requestOneShooting = 53959;
  // ... 其余按 EnumControlCode 补全
}
class SonyControlCommand {
  final int code;
  final int? flag;            // ENABLE 时为 1，否则 null
  final List<int> data;       // DataOut 相位负载（小端）
  List<int> get parameters;   // [code] 或 [code, 1]
  static SonyControlCommand pressS1();    // data = 2  (EnumControlValue.Down)
  static SonyControlCommand releaseS1();  // data = 1  (EnumControlValue.Up)
  static SonyControlCommand pressS2();
  static SonyControlCommand releaseS2();
  static SonyControlCommand shoot();      // RequestOneShooting
  static SonyControlCommand afAreaPosition(int x, int y);
  static SonyControlCommand remoteTouch(int x, int y);   // 如结构不同，按反编译调整并在文档注释里说明
}
```

- opcode：`SDIO_ControlDevice = 0x9207`（37383），`DataOutPhase`。
  参数数组：`[code]`，当 flag 为 `ENABLE` 时再追加 `[1]`；负载编码见
  `EnumControlCode.getData()`：S1/S2/AEL/AFL/MovieRec/FEL/NearFar = **2 字节小端**；
  `ProgramShift`/`ZoomOperation` = 1 字节；`AFAreaPosition`/`RemoteTouchOperation` = 4 字节（两个坐标各 2 字节，按坐标类型）。
- 语义参考：`ptpip/button/AbstractButtonWithVendorEvent.java`（press 用 `EnumControlValue.Down`=2、release 用 `Up`=1）、
  `ptpip/base/transaction/EnumControlCode.java`、`EnumControlValue.java`、`EnumFlagOfDevicePropertyOption.java`。
- 测试：断言每个命令的 opcode、parameters、data 字节；覆盖全部控制码表值与 decode。

## 硬性约束（三个模块共同）

1. **只允许新建**：`app/lib/services/sony/sony_properties.dart`、`sony_frame_metadata.dart`、`sony_control.dart`
   与对应 `app/test/*_test.dart`。不得修改任何现有文件；需要改现有文件时在报告里说明，不自行修改。
2. 不执行 git 操作（不 commit/stash/checkout/branch）；不改 `tools/creators-app/`；不联网。
3. 不新增第三方依赖；纯 Dart 实现。
4. 代码注释用英文，UI 文案（本阶段没有 UI）用中文。风格与现有 sony 代码一致（`dart format` 保持）。
5. 验证命令（在 `E:\projects\Dapple\app` 下）：
   - `..\tools\flutter\bin\flutter.bat test test\sony_<module>_test.dart`
   - `..\tools\flutter\bin\flutter.bat analyze lib\services\sony\sony_<module>.dart test\sony_<module>_test.dart`
   两者都必须通过。
6. 报告最后用中文小结：创建的文件、公开 API、测试结果、从反编译里**未能确认**的点（不要猜成事实）。

## 后续阶段（本轮不做，供参考）

阶段 2 由主会话负责集成：`SonyPtpSession` 暴露属性表与 `sendControl()`（DataOut 相位发送 + 事件/响应处理），
`SonyFrameStream` 交付 `SonyLiveViewFrame`；阶段 3 取景页 HUD + 遥控按钮 + 真机验证。
