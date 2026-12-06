# α7R V 自动连接与无线取景

用户已批准先接 Sony BLE 热点/FTP 自动配置，再实现无线取景，并要求 iPhone 一起推进。目标机型为 ILCE-7RM5；静态协议证据保存在主工作区忽略目录 tools/creators-app/ble-provisioning.md，不复制 Sony 源码。

实现分层：共享 Dart Sony 编码、GATT 事务、设备档案与错误处理；Android Kotlin / iOS Swift 只提供 BLE 和平台网络能力。现有 Android FTP 接收保留，iOS 增加前台 Dart socket FTP receiver，通过同一 FtpBackend 接入现有 ingest。无线取景由共享 Dart PTP/IP 初始化、设备描述解析、HTTP bounded frame reader 驱动 Flutter 图像显示。

跨平台 channel dapple/sony，事件 dapple/sony_events。方法：scan（返回 id/name 列表）、connect{id}、characteristics（返回 UUID 列表）、read{uuid}、write{uuid,value:Uint8List}、notify{uuid,enabled}、disconnect、createHotspot（Android，返回 ssid/password/ip）、networkAddresses（返回本机 IPv4 列表）、readSecret{key} / writeSecret{key,value} / deleteSecret{key}。事件为 notification{uuid,value}、disconnected{reason}。操作有超时且连接关闭会取消待处理请求。凭据不得进入日志或普通 profile JSON，Android Keystore 加密及 iOS Keychain 保存。

用户路径：从无线导入进入 Sony α7R V 设置；扫描、选择相机并接受系统与相机配对确认；Android 可创建本地热点，iPhone 提示在系统开启个人热点并在 App 保存一次 SSID/密码，也支持共同 Wi-Fi；读能力/槽位，先订阅通知，再依次写 AP/FTP 参数，收到相机结果才报配置完成。只复用选择的 Dapple 槽位，不覆盖其他服务器；配置完成与 FTP 已认证分别显示。iOS 前台 FTP 不宣称后台持续收图。

协议：service 8000cc00-cc00-ffff-ffff-ffffffffffff，paired EE service。FTP CC22 开始 04 00 00 slot 00、结束 04 00 00 00 01；UTF8/decimal-digit 字段用 uint16BE(length+2)+0000+payload。Wi-Fi CC72 start/end，CC73/74 SSID/password、75 auto-security、76 auto-IP、77 priority；CC71 与 CC21 结果格式不同。缺少所需 characteristic 明确报不支持；安全 AP 加密分支尚未完整，不伪装成功。配对 EE03 通知/EE04 read/EE01 command + bond，不能仅凭 GATT connected 报 paired。

取景：连接同网相机，优先从 FTP peer 地址和 DD/SSDP 发现，允许输入相机 IP 作为诊断/受限 iOS discovery 兜底；不要求 multicast 特殊 entitlement 才能用 unicast。验证 DD/DID 指向本地目标，创建 command/event TCP PTP/IP session，并按 Sony 初始化握手，取得设备宣布的 LiveViewUrl；不猜固定 liveview URL。HTTP 流小端16字节头严格验证 offset/size 和上限，剥离图像，UI 最多保留最新一帧。控制会话断线即关闭取景，取消操作和离页清理 socket/subscription；无凭据 URL 外连。首版不含遥控拍照/触摸对焦/USB取景。

补充契约：releaseHotspot 单独释放 native 持有的 reservation；BLE disconnect 不释放正在用于 FTP 的热点，显式停止/engine teardown 才释放。connect 返回 mtu/maxWriteLength；write 完整值过长时明确失败，不能自行按应用包分片。FtpEvent 增加 authenticated / clientDisconnected、peer 字段；TCP client count 与认证数独立，原生 Android FTP 同步该 schema。iOS 地址筛选允许 en0/bridge/pdp 等实际接口，但优先 Wi-Fi/热点，不把蜂窝 IPv4 当相机服务器地址。

测试：编码 golden、通知错误/超时/取消、fake GATT 次序与槽位复用、长 UTF8/MTU限制、断开后状态、真实 loopback FTP USER/PASS/EPSV/STOR 原子落盘及失败清理、PTP/IP fake peer 初始化和 fragmented HTTP 帧/越界/截断/取消、基本 widget 流程。Android Kotlin 编译、Flutter analyze/test；iOS 通过现有 Mac SSH 工具尝试 Swift/Xcode build。无法编译/真机缺口明确记录。

需真机节点：两端首次配对与能力表、AP/FTP 写入和重启持久化、热点重建、FTP实际上传、DD/DID/PTP握手、帧格式与取景、FTP/PTP同时使用约束。首次可运行版本准备后向用户请求具体设备验证。
