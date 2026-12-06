# α7R V 自动连接与无线取景

用户已批准先接 Sony BLE 热点/FTP 自动配置，再实现无线取景，并要求 iPhone 一起推进。目标机型为 ILCE-7RM5；静态协议证据保存在主工作区忽略目录 tools/creators-app/ble-provisioning.md，不复制 Sony 源码。

实现分层：共享 Dart Sony 编码、GATT 事务、设备档案与错误处理；Android Kotlin / iOS Swift 只提供 BLE 和平台网络能力。现有 Android FTP 接收保留，iOS 增加前台 Dart socket FTP receiver，通过同一 FtpBackend 接入现有 ingest。无线取景由共享 Dart PTP/IP 初始化、设备描述解析、HTTP bounded frame reader 驱动 Flutter 图像显示。

跨平台 channel dapple/sony，事件 dapple/sony_events。方法：scan（返回 id/name 列表）、connect{id}、characteristics（返回 UUID 列表）、read{uuid}、write{uuid,value:Uint8List}、notify{uuid,enabled}、disconnect、createHotspot（Android，返回 ssid/password/ip）、networkAddresses（返回本机 IPv4 列表）、readSecret{key} / writeSecret{key,value} / deleteSecret{key}。事件为 notification{uuid,value}、disconnected{reason}。操作有超时且连接关闭会取消待处理请求。凭据不得进入日志或普通 profile JSON，Android Keystore 加密及 iOS Keychain 保存。

用户路径：根据真机反馈修正为首页相机卡直接提供连接设置和实时取景，记忆设备的取景入口不再经过导入菜单、FTP面板及Sony设置。扫描、选择相机并接受系统与相机配对确认；Android 可创建本地热点，iPhone 提示在系统开启个人热点并在 App 保存一次 SSID/密码，也支持共同 Wi-Fi；读能力/槽位，先订阅通知，再依次写 AP/FTP 参数，收到相机结果才报配置完成。只复用选择的 Dapple 槽位；用户明确确认后可替换指定具名槽位，其他服务器保持原样。配置完成与 FTP 已认证分别显示，取景只有真实画面到达后才显示出画面。USB入口优先、手动FTP入口和选择照片时的紧凑状态保留。iOS 前台 FTP 不宣称后台持续收图。

协议：service 8000cc00-cc00-ffff-ffff-ffffffffffff，paired EE service。FTP CC22 开始 04 00 00 slot 00、结束 04 00 00 00 01；UTF8/decimal-digit 字段用 uint16BE(length+2)+0000+payload。Wi-Fi CC72 start/end，CC73/74 SSID/password、75 auto-security、76 auto-IP、77 priority；CC71 与 CC21 结果格式不同。缺少所需 characteristic 明确报不支持；安全 AP 加密分支尚未完整，不伪装成功。配对 EE03 通知/EE04 read/EE01 command + bond，不能仅凭 GATT connected 报 paired。

取景：连接同网相机，优先从 FTP peer 地址和 DD/SSDP 发现，允许输入相机 IP 作为诊断/受限 iOS discovery 兜底；不要求 multicast 特殊 entitlement 才能用 unicast。验证 DD/DID 指向本地目标，创建 command/event TCP PTP/IP session，并按 Sony 初始化握手，取得设备宣布的 LiveViewUrl；不猜固定 liveview URL。HTTP 流小端16字节头严格验证 offset/size 和上限，剥离图像，UI 最多保留最新一帧。控制会话断线即关闭取景，取消操作和离页清理 socket/subscription；无凭据 URL 外连。首版不含遥控拍照/触摸对焦/USB取景。

补充契约：releaseHotspot 单独释放 native 持有的 reservation；BLE disconnect 不释放正在用于 FTP 的热点，显式停止/engine teardown 才释放。connect 返回 mtu/maxWriteLength；write 完整值过长时明确失败，不能自行按应用包分片。FtpEvent 增加 authenticated / clientDisconnected、peer 字段；TCP client count 与认证数独立，原生 Android FTP 同步该 schema。iOS 地址筛选允许 en0/bridge/pdp 等实际接口，但优先 Wi-Fi/热点，不把蜂窝 IPv4 当相机服务器地址。

测试：编码 golden、通知错误/超时/取消、fake GATT 次序与槽位复用、长 UTF8/MTU限制、断开后状态、真实 loopback FTP USER/PASS/EPSV/STOR 原子落盘及失败清理、PTP/IP fake peer 初始化和 fragmented HTTP 帧/越界/截断/取消、基本 widget 流程。Android Kotlin 编译、Flutter analyze/test；iOS 通过现有 Mac SSH 工具尝试 Swift/Xcode build。无法编译/真机缺口明确记录。

需真机节点：两端首次配对与能力表、AP/FTP 写入和重启持久化、热点重建、FTP实际上传、DD/DID/PTP握手、帧格式与取景、FTP/PTP同时使用约束。首次可运行版本准备后向用户请求具体设备验证。

同接入点手机遥控补充：取景前按原版 VIA_AP 流程订阅 CC0E、向 CCA3 写 `03 00 00 01`，仅匹配 type=11 且成功的通知后才完成临时手机遥控准备；按实际 BLE 连接缓存，断线失效。PTP/IP 使用安全存储中的稳定客户端身份，等待真实 InitAck，拒绝码不绕过。DD可没有取景URL，完整控制会话建立后从0x9209属性表的D278读取实际URL，仍验证相机IP与大小边界。

对焦包围补充：从真实Sony ARW序列长度、ordinal、ReleaseMode2及焦点位置变化识别同一组，允许实样中AutoISO带来的曝光变化并保留实际EV；不把所有Sony连拍都归为对焦包围。导入增量统一拍摄时间基准，并显示实际接收数/相机预计数、提供景深合成入口。检测版本4重扫旧缓存，保留手动取消归组记录。

实机反馈后的取景路径修正：默认复用相机已连接的手机热点或共同 Wi-Fi，保持手机现有上网连接，不要求用户手动加入相机 Wi-Fi。仅在用户明确选择备用 CAMERA_AP 路径时，由 BLE CC08 启动相机热点，订阅/读取 CC09 等待就绪，读取 CC06/CC07 与可选 CC0C，再由 Android WifiNetworkSpecifier / iOS NEHotspotConfiguration 加入；不下发 AP/FTP，不使用 VIA_AP 的 CCA3。取景页默认选择“使用现有网络（推荐）”；相机热点直连仅作为明确选择的备用项，不自动切换。直连前暂停 FTP 接收和自动恢复、释放手机热点，页面明确说明接收暂停；停止直连只释放该会话拥有的网络，不自动重新开启 FTP。用户要收图时从连接设置恢复。所有网络回调、取消和释放按 leaseId 归属，旧回调不能解绑新会话；pending 系统请求也须可取消，不允许离页后自动加入。

原生网络契约：joinCameraWifi{ssid,password,bssid?} → {ip,iface,cameraHost?,leaseId}；releaseCameraWifi{leaseId?}。cameraHost 只从真实网关获取，不猜固定地址；networkLost{leaseId,reason} 使页面关闭 PTP/取景。SSID/密码仅在内存传递，不写入取景档案或日志。Android 通过绑定进程路由支持后续 Dart sockets，结束恢复之前绑定；iOS 使用 joinOnce 并验证当前 SSID，移除由本次请求拥有的临时配置，不删除已存在的用户配置。iOS Hotspot Configuration/Wi-Fi Info capability 与签名需在可用 Mac 上编译验证。

Android 固定手机热点适配：仅使用公开 API 36.1，优先迁移最后成功的 AP 身份并加密保存，不随机回退。当前 OPPO 已实证忽略指定配置，记录系统版本对应的拒绝结果，避免同系统重复创建/写相机接入点；FTP 可使用用户开启的系统个人热点并保存一次网络信息。取景直连不依赖此手机热点能力。
真机协议补充：α7R V 固件4.00的D278可使用有长度但无NUL结尾的UTF-16 URL，必须保留末字符；其他属性字符串仍保留原校验与整体边界约束。手机同时具备上游Wi-Fi和个人热点时，未经已认证peer/本进程自有热点证明的网络不能按接口排序硬选；发现过程应遍历实际Wi-Fi接口。用户页默认隐藏手动网络/地址选项，底层错误和协议记录不直接作为产品文案。