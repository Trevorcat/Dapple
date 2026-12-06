# α7R V 无线连接真机验收

适用目标：Sony ILCE-7RM5，Android 与 iPhone。代码包含首次 BLE 配对、热点/AP 与 FTP 字段下发、配置复用、无线 PTP/IP/HTTP 取景，以及要求 SSH 时的 BLE CC17 凭据和 SHA256 主机指纹校验。

以下项目均是待执行的物理设备检查，不把 loopback/fake GATT 测试当真机结果。测试前记录相机固件、手机型号和系统版本。

## 首次连接与 FTP

1. 打开 Dapple，在首页相机卡片点击“连接设置”；已连接的相机可从同一卡片直接进入“实时取景”。
2. 在相机开启 Bluetooth 并进入配对。手机“查找 α7R V”，选择设备，确认手机和相机上的首次配对请求。确认 UI 仅在 Sony 配对结果成功后显示已配对。
3. Android：允许附近设备/本地热点相关权限，选择 Dapple 创建热点。iPhone：在系统设置开启个人热点，在 Dapple 保存一次准确 SSID/密码；也可两端使用共同 Wi-Fi。iPhone 接收保持前台。
4. 选择空闲 FTP 槽或已有 Dapple 槽。其他非空服务器不应被覆盖。点击自动配置，检查相机端 AP 和该 FTP 槽的参数，确认无需相机键盘输入账号密码。
5. 若相机 FTP 主开关未开启，首次在相机上开启它。代码会在支持时下发自动传输开关和选定服务器，但不能把“设置写入成功”当作已登录。
6. 拍摄一张 JPEG、RAW+JPEG、RAW；确认 FTP 已认证状态、接收进度、最终入库和 RAW/JPEG 配对。仅 TCP 建连或错误密码不得显示已认证。
7. 重启 App，保留相机配置：应复用配对，不再次发送首次 EE01 配对命令；参数不变复用已验证配置，手机 IP/热点参数变化则同步相应字段。
8. 清空相机上的 Dapple FTP 槽，再重连：必须重新写入，不能因手机缓存匹配而假报成功。非 Dapple 槽保持不变。
9. 关闭/打开相机与蓝牙；取消热点创建/配置中途；重复开始/停止；确认没有残留接收器或热点、没有挂死配对。显式停止后下一次恢复前台不应自行开启接收。

## 无线实时取景

1. 首页点击实时取景，默认“使用现有网络（推荐）”：复用手机热点或当前共同 Wi-Fi，不切换手机网络，不要求用户手动连接相机热点。以下仅适用于主动选择备用“相机热点直连”的情况：暂停 FTP 接收并关闭手机本地热点，经 BLE 启动相机热点后接受系统加入确认。停止取景只释放该连接，不自动恢复 FTP；需要收图时从连接设置恢复。也可选择“使用已配置的共同 Wi-Fi”，该路径只验证实际网络并开启 CCA3 手机控制，不下发 AP/FTP。相机地址优先用实际网关/已认证 peer，随后 SSDP；受限平台可输入实际相机地址，不猜取景 URL。
2. 检查真实 DD/DID 能力与控制会话响应。若需要 SSH，必须成功读取 BLE CC17 并验证其 SHA256 指纹，不能跳过验证。
3. 等待实际首帧再判断成功；记录首帧时间、图像尺寸、连续帧率、横竖屏、至少五分钟的稳定性。代码未承诺特定帧率/分辨率。
4. 拔掉网络/关闭相机/切后台后恢复：必须及时显示中断并关闭会话，而不是一直保留“实时画面”。快速停止后重开和返回页面不得被旧异步任务关闭新会话。
5. 检查取景与 FTP 收图是否可在当前相机模式同时使用。如果固件互斥，记录准确菜单/模式和响应码，不将它误诊为手机密码错误。

## 当前真机阻塞与暂停

2026-12-06 16:01 已停止手机 App，结束反复相机待机测试。后续先离线核对索尼原版的 CAMERA_AP 直连流程与 Dapple 差异，不要求相机保持开机；拿到可验证的修正版后再约一次有限真机测试。当前尚无取景首帧。

## 与原版连接路径的对照

原版 `CameraConnector.connectPtpIp` 区分 `VIA_AP` 和 `CAMERA_AP`，不能把两条链混用。

- `VIA_AP`：先确认共同接入点，再经 `ApBridgeHelper.setSmartPhoneControlSetting` 临时允许手机控制、`getUuidForWifiRemote` 获取相机标识，随后获取需要的 SSH 信息、M-SEARCH、PTP/IP 控制及 HTTP 取景。Dapple 目前实现的是这条路径；手机自身创建热点只是提供共同接入点的一种方式。
- `CAMERA_AP`：由相机提供无线接入点，手机加入相机网络。原版 Android `WifiConnection.connect` 使用公开 `WifiNetworkSpecifier`、`NetworkRequest` 和 `ConnectivityManager.requestNetwork`；当前 Dapple 没有接完整这条原生 Wi-Fi 加入流程。已作为用户主动选择的备用取景路径接入（BLE 启动、系统加入、网络租约与取消清理），尚待实际相机连接和取景首帧验证。它是独立取景连接选择，不是失败后静默切换网络。
- 原版 `DevicePropertyGetter` 读取 `SDIO_GetAllExtDevicePropInfo`，`DevicePropInfoDataset.valueOf` 解析属性和控制描述；`PtpIpCamera` 在 LiveViewUrl 属性启用时读取其当前字符串，交给 HTTP 取景下载器。Dapple 的 D278 属性解析必须与这些结构逐项核对，不能用猜测 URL 替代。

原版证据在忽略的 Creators App 3.6.2 反编译目录中，代码类与方法名用于本地复核。设备热点不兼容的实测只针对当前 OPPO 系统版本，不代表所有 Android 设备均忽略公开 API。

## 编译与诊断边界

- Android 默认 GPU/AI 配置的 `assembleDebug` 已构建成功。2026-12-06 已在 OPPO Find N5（PLP110）安装原包名 `com.dapple.dapple`、版本 `1.0.0-sony-alpha7rv`（2026120601），卸载旧包时保留数据，启动后原有照片仍可见。附近设备权限、扫描与该机身 BLE 连接已实测。此前手机已有该相机系统 bond，不能将本次结果当作全新手机首次配对验证。
- 三个真机问题已修复并复测：相机正常取景时重连读配对专用 EE04 返回 GATT 157，改为 CC0B 严格型号验证后重连成功；CC40 第10项为 exact NUL 结束行，不能当作空闲槽（其 CC22 开始命令被拒 GATT 144）；真实槽位提交返回 result=2/fields=0x10 表示端口错误，原版端口使用 String 重载，CC27 改为 UTF-8 端口文本后提交成功。
- 用户明确批准使用服务器9 · FTP9。修正版已通过 BLE 提交热点和该 FTP 槽的配置，相机已实际连接 Dapple 创建的热点并通过 FTP 登录；UI 显示服务器9 · Dapple 和“相机已登录，等待照片”。已实际接收 ARW 并入库，修正后已验证一组“对焦包围 · 33/50 张”；用户已删除相机余下照片，本次不继续核对整组数量。无线取景仍未获得真实首帧，不得标为通过。日志保持仅 UUID/status/结构标志，不记录凭据。
- 已实测 SSDP 发现、DD/DID 读取；一次完成 PTP/IP 认证与控制握手，收到 11744 字节属性数据，但属性解析失败，仍待修复并验证首帧。相机固件为 4.00。
- 反复重建随机本地热点导致相机返回 AP result=3/reason=4；原版错误映射为已注册接入点达到上限。已接入公开 API 36.1 的固定热点配置、优先迁移最后成功的 AP 并加密保存。但 OPPO Find N5 实测忽略请求，返回不同的 SSID、密码及安全类型；Dapple 检测到后停止，不继续添加 AP。固定热点在该设备上未通过，不能宣称支持。
- 最后一次统一验证：240 项 Dart 相关回归、126 项 Android 原生单测全部通过；21 个目标静态分析无问题；Android 默认 GPU/AI 的 assembleDebug 构建与 APK 签名校验通过。iOS 新增 Wi-Fi 租约仅静态复审，3 项 Swift policy 测试尚未运行，不算 NetworkExtension 集成验收。
- iPhone 的 CoreBluetooth/Keychain/网络适配和共享 Dart 逻辑已接入。相机热点加入使用 NEHotspotConfiguration 的 joinOnce，配置 Hotspot Configuration 与 Wi-Fi Info entitlements；可用 Mac 上仍需验证签名能力及 Swift 编译。Windows 没有 Xcode，且 Windows/WSL 均无法解析项目的 dapple-mac；用户已允许暂缓 iOS 编译。不得描述成已编译或已在 iPhone 跑通。
- iOS 个人热点不是 App 可自动开启的公开 API；首次在手机设置开启和保存网络信息仍需用户操作。前台 FTP 不能宣称后台永久接收。
- 真实失败需记录所处阶段、界面错误、固件和相机模式；不要在公开日志/截图中泄漏热点/FTP/SSH 密码。

REA、下载的两个 Sony App、反编译与原始证据位于主工作区 tools/creators-app/，保持 ignore；这里只保存自有实现的验收说明。

Android 构建需要安装 SDK platforms;android-36.1（仅提升 compileSdk，targetSdk 沿用原配置）。默认相机直连使用 API 29 起的公开 Wi-Fi 请求接口，不要求手机支持固定本地热点。

2026-12-06 后续实测：备用 CAMERA_AP 已经通过 BLE 启动热点、系统加入、实际网关取得；首次 SSDP 超时，第二次发现 dd.xml，HTTP 200（1349 字节），PTP/IP InitAck 与控制握手成功，随后 HTTP 取景请求抛出 HttpException 并关闭会话。没有收到或显示真实帧，不能判定取景成功。用户明确要求复用相机已连接的手机热点，因此已停止此路径测试，默认改回复用现有网络；连接切换不能作为取景问题的替代解决方案。