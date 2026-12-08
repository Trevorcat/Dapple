# Sony 相机模拟器（桌面）

不用 α7R V 也能走完 Dapple 相机栈（发现、PTP/IP 会话、Sony 厂商协议、取景、属性读写、遥控快门、FTP 自动接收、断线重连）。
代码在 `app/tool/camera_sim/`（纯 Dart，直接 import 应用里的协议文件，所以模拟器和驱动不会悄悄各走各的；协议常量的独立核对见下文“与 AlphaWire 的对照”）。

## 它模拟什么

| 部分 | 内容 |
|---|---|
| PTP/IP（TCP 15740，命令 + 事件两条通道） | 初始化握手（含 Wi-Fi 配对拒绝）、GetDeviceInfo、SDIO OpenSession/Connect（阶段 1/2/3）、GetVendorCodeVersion（300 或 310）、GetExtDeviceInfo、GetAllExtDevicePropInfo（0x9209，D278 取景地址为“有计数、无结尾 NUL”的固件 4.00 形态）、SetExtDevicePropValue（0x9205）、ControlDevice（0x9207：S1、S2、一次拍摄、录像键、触摸对焦、取消触摸）、GetObjectInfo/GetObject（0xFFFFC001/2，AlphaWire 式客户端用） |
| 状态模型 | 曝光模式（M/P/A/S，A 档快门由机身决定、S 档光圈由机身决定）、ISO、快门、光圈、曝光补偿（范围形式）、白平衡、对焦模式、驱动模式、文件格式、电量、剩余张数、AF 状态；属性变化发出 0xC203，快门/按键发出 0xC222 |
| 取景 | HTTP `/liveview.jpg`：16 字节头 + JPEG + 焦点元数据（版本 104，坐标空间按 1024 放大），默认 320x240、20 fps，画面里是移动图案和帧计数；对焦框在 S1 或触摸后出现，`--af-lock-ms` 之后变为“合焦” |
| SSDP / UPnP | 回应 M-SEARCH（每个局域网地址一个 socket，LOCATION 为该地址），`/dd.xml`（DigitalImaging 服务、UDN）和 `/did.xml`（遥控 Enable、配对 Necessary/Unnecessary、SSH Disable） |
| FTP 客户端 | 每次快门把 `DSCxxxxx.JPG`（和/或 `.ARW`）推到 Dapple 的接收端：USER/PASS、TYPE I、PASV、STOR |
| 故障注入 | 断连（一次或反复）、响应延迟、拒绝/忙碌属性、下 N 个操作忙碌、快门事件报失败、AF 不锁、取景流中断、FTP 慢速、FTP 断链半截文件（Wi-Fi 丢失：静默后断开；或干净关闭数据连接）、FTP 控制连接在第一个文件后断开 |
| 代理 / 回放 | `proxy` 夹在手机和真机之间并写 JSONL trace，`replay` 用 trace 回答 |

## 运行

在 `app/` 目录（先 `source tools/env.sh` 或让 `dart` 在 PATH 上）：

```
dart run tool/camera_sim/main.dart --ssdp --ftp=<手机IP>:<端口> --ftp-user=<用户> --ftp-pass=<密码>
```

常用参数（完整列表 `--help`）：`--bind`、`--ptp-port`、`--http-port`、`--ssdp`、`--fps`、`--mode=M|P|A|S`、`--enum-style=wide|narrow`（uint32 或 uint16 枚举）、`--vendor-version=300|310`、`--shot-format=jpeg|raw+jpeg|raw`、`--auto-shot=秒`、`--pairing`，故障：`--drop-after=秒 [--drop-repeat]`、`--delay-ms`、`--refuse-prop=iso,wb`、`--busy-prop=…`、`--busy-ops=N`、`--shutter-fails`、`--af-lock-ms=N|never`、`--lv-drop-after-frames=N`、`--ftp-slow-ms`、`--ftp-abort-after-bytes[ --ftp-abort-clean]`、`--ftp-drop-control`。
运行中在控制台输入：`shoot`（拍一张）、`drop`（断开所有连接）、`status`、`set iso 800`、`quit`。

Windows 防火墙需允许 `dart.exe` 入站：TCP 15740、TCP 64321、UDP 1900（SSDP 要加入多播组）。

## 手机在同一局域网上的用法

相机 Wi-Fi 配对（BLE）和加入相机热点在 PC 上无法模拟，所以应用里的路线是“手动 IP”：

1. PC 和手机连同一个 Wi-Fi（同一个 /24，路由器不要开客户端隔离）。
2. PC 上运行模拟器，FTP 目标填手机上 Dapple 接收端的地址、端口和账号（手机端先打开相机无线接收，设置页显示这些值）。
3. 手机上用 debug 版 Dapple。`CameraSession.debugConnectToIp('<PC的IP>')`（仅 debug 构建，release 抛错）让取景走“手动 IP”路线：不做蓝牙配对、不做 SSDP，只按手动地址的规则取 `http://<PC的IP>:64321/dd.xml`，校验它是 Sony 相机、且手机和 PC 在同一 /24，然后开 15740 的 PTP/IP 和取景流。入口按钮由协调者接到 debug 菜单（不放在 screens/ 里）。
4. 不想指定 IP 时去掉 `debugConnectToIp`，只开 `--ssdp`：手机的 SSDP 发现会找到模拟器（`ST: ssdp:all`，Sony 描述校验通过），但取景前的 `ensurePaired` 仍要求蓝牙配对，所以走完整流程只能用真机；SSDP 本身由 `camera_sim_wire_test` 验证。

## 录制与回放（真机会话 → trace）

录一次真机会话，以后无真机也能复现：

1. 相机设为“智能手机控制”并加入和 PC 同一个 Wi-Fi（不是相机热点），先用手机和真机正常配对一次（相机要认得手机的 PTP 发起者 GUID，代理原样转发它）。
2. PC 上：`dart run tool/camera_sim/main.dart proxy --camera=<相机IP> --record=trace.jsonl`。
3. 手机用 `debugConnectToIp('<PC的IP>')` 连 PC：PTP/IP、HTTP 描述和取景流都经 PC 转发，相机地址在 D278 取景地址、`dd.xml`、SSDP 回复里被改写成 PC 的地址。
4. 做想复现的操作（改 ISO、半按、拍照、断开），在 PC 控制台输入 `quit` 结束。`trace.jsonl` 每行一条：`meta`、`ptp`（操作码、参数、数据出/入、响应码）、`evt`（事件）、`http`（描述文件）、`lvpath` + `lv`（取景帧，最多 200 帧）、`ssdp`。
5. 回放：`dart run tool/camera_sim/main.dart replay trace.jsonl [--ssdp]`。按“操作码 + 参数”匹配响应；同一操作重复出现时按录制顺序轮流给（例如 0x9209 每次给下一份属性）。**事件不回放**；录制里没有的操作回 OperationNotSupported。
6. trace 里含相机属性、序列号等，不要提交到仓库。

## 覆盖与硬件独有的部分

模拟器能验证：驱动到相机的字节级流程、属性/控制的编解码、取景帧与焦点元数据解析、快门序列与事件确认、拒绝/忙碌/断连时的诚实报错与重连、FTP 接收到入库的整条链路。

只能在真机上验证：

- BLE 配对和 BLE 写入热点/FTP 配置（`sony_ble*`）；加入相机热点（Android/iOS 的 Wi-Fi 租约）。
- 0x9205/0x9207 的“选项参数”（vendor ≥ 310 时附加的 1）相机是否真要，以及它的语义。
- 真实 AF 行为：锁定时间、对焦框几何、`status == 2` 是否就是“合焦”、焦点框第三个整数是高还是宽。
- 真实曝光相关限制（哪些模式下哪些属性可写）、驱动模式/文件格式的完整取值表（HEIF 等）、取景实际帧率和延迟。
- 控制描述符的载荷形式（见对照表第 9 行）；真机固件 4.00 的属性转储（debug 构建会存 `sony-properties-dump.bin`）可以一次性定论。
- 相机作为 FTP 客户端的真实细节：它用 PASV 还是 EPSV、是否保持控制连接、断网时怎么收尾。

## 与 AlphaWire 的对照

参照 [AlphaWire](https://github.com/watsonmw/alphawire)（MIT，C，面向 2020 年后的机型）核对了 `app/lib/camera/vendors/sony/**`；用到的常量和那条 SDIO_Connect 示例包保留了它的版权声明（`app/tool/camera_sim/NOTICE`）。

| 项目 | Dapple（之前） | AlphaWire | 更可能对的 | 处理 |
|---|---|---|---|---|
| 操作码 0x9201/9202/9205/9207/9209/9210/9216 | 相同 | 相同 | 一致 | – |
| 属性码 shutter D20D、F 值 5007、ISO D21E、补偿 5010、白平衡 5005、对焦 500A、驱动 5013、格式 D253、色温 D20F、模式 500E、录像 D21D、电量 D218、剩余张数 D249/D257、取景 URL D278 | 相同 | 相同（D249/D257/D278 只在它的名字表里） | 一致 | – |
| 控制码 53953…（S1、S2、一次拍摄、录像、触摸、取消触摸等） | 相同 | DPC_* 同值 | 一致 | – |
| ExposureProgramMode（500E）取值 | uint16：1 M、2 P、3 A、4 S；8/9 自动；31/32 视频 | 同时有 uint16 表和 uint32 表（0x00020003 = A…）；自动 0x8000/0x8001；视频 0x8050… | AlphaWire | 已改：取低 16 位，认 0x8000/0x8001 和视频值；旧猜测 8/9/31/32 仍可读 |
| ImageFileFormat（D253，uint8） | 1 JPEG、2 RAW、3 RAW+JPEG | 1 RAW、2 RAW+JPEG、3 JPEG、4 RAW+HEIF、5 HEIF | AlphaWire | 已改（HEIF 显示“其他”） |
| ISO 高字节 | 非零 = 多帧降噪 | 0 和 0x10 = 普通，1/2 = 多帧降噪 | AlphaWire | 已改 |
| CaptureMode（5013）uint32 值 | 只认 1、2 | 0x00010002 = 连拍 Hi，0x0001801x 连拍档，0x8003–5 自拍 | AlphaWire | 已改：按低 16 位识别单张/连拍/自拍 |
| 白平衡 | 缺 0x0005、0x8023、0x0003、0x8030 | 有 | AlphaWire | 补了 0x0005（荧光灯）、0x8023（自定义）；0x0003、0x8030 仍显示“其他” |
| 焦点框矩形整数顺序 | x、y、**高**、宽 | x、y、**宽**、高 | 不确定 | 未改，需真机（模拟器按我们的顺序发，对照测试把差异写进断言） |
| GetAllExtDevicePropInfo 参数 | `[0]` | protocol ≥ 300：`[增量 0/1, 含扩展 1]` | 可能 AlphaWire | 未改（我们的方式在固件 4.00 上能用）；真机再确认 |
| 0x9205/0x9207 的选项参数 | vendor ≥ 310 追加 `1` | 只发属性码一个参数 | 不确定 | 未改；真机上分别试 |
| 已知控制描述符的载荷 | 固定跳过 4 字节“保留” | 按描述符的类型读 default/current | 可能 AlphaWire（16 位类型时二者相同） | 未改；测试夹具是合成数据，需真机转储 |
| 取景通道 | HTTP（D278 URL） | PTP GetObject 0xFFFFC002（+GetObjectInfo） | 两者都存在 | 模拟器两种都提供 |
| 连接顺序 | GetDeviceInfo → OpenSession → 0x9201(1,2) → 0x9216 → 0x9202 → 0x9201(3) | OpenSession → 0x9201(1,2) → 0x9202 → 0x9201(3) → GetDeviceInfo → 0x9209 | 都行 | 我们的在真机上已跑通 |
| PTP/IP 初始化（GUID、UTF-16 名字、版本 0x00010000） | 相同 | 相同 | 一致 | – |

次要参考（只读，没复制代码）：libgphoto2 `camlibs/ptp2`、INDIGO `ccd_ptp`、petabyt/camlib。Alpha-Fairy 的 BLE 配对流程只作知识参考，属硬件独有部分。

## 模拟器发现的接收端问题（未改，记录）

- `LocalFtpBackend`（以及其它后端同理）把“数据连接干净关闭”当作文件结束：相机在传输中途干净关闭数据连接，半截文件会被当作完整照片入库。FTP 没有长度可校验，只有出错或超时才算失败。`camera_sim_flow_test` 里有一个 KNOWN LIMITATION 用例固定了这一行为；可考虑入库前检查 JPEG 的 FFD9 结尾。
- `LocalFtpBackend` 在 STOR 期间是 `await command(line)`，控制连接的关闭要等传输结束才被读到，所以“控制连接先断、数据连接后断”的半截文件也会被发布；Wi-Fi 静默丢失（模拟器 `--ftp-abort-after-bytes` 默认）靠 30 秒空闲超时才判失败。

## 测试

`app/test/camera_sim_*_test.dart`（每个用例 < 10 秒，模拟器在进程内监听 127.x 回环）：

- `camera_sim_link_test`：真实 `SonyDriver` + `SonyLiveView`：连接、读设置、改 ISO、取景含焦点框、触摸对焦、快门、拒绝/忙碌、断连。
- `camera_sim_flow_test`：`ViewfinderController` 重连、快门 → FTP → `FtpIngestCoordinator` 入库（RAW+JPEG 配对）、半截文件、控制连接断开、慢速、忙碌属性。
- `camera_sim_wire_test`：AlphaWire 的 SDIO_Connect 示例包、用 AlphaWire 的记录布局独立读属性集和帧、地址改写、SSDP、代理录制 → 回放。
- `camera_sim_debug_ip_test`：debug “连接到 IP”路线。
- `sony_settings_alphawire_test`：上表中已修的取值。
