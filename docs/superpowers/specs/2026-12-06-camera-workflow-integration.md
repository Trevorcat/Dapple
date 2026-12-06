# 相机连接、自动收图与取景整合

用户已批准 2026-12-06 聊天中提出的设计：复用首页连接卡、现有底部面板、自绘图标、照片浏览与编辑；连接、自动收图、取景作为同一工作流。用户补充：连接后 FTP 传图出现回归，本次必须一并修复并验证，不能只做视觉替换。

## 已知回归与边界

- 真机持久化 `ftpEnabled=false` 已确认；此前备用相机热点流程调用 `setFtpEnabled(false)` 把临时暂停误存为用户偏好。普通取景不应停止接收，结束取景也不应更改用户的收图选择。
- 实际手机系统热点地址已由旧本地热点网段切换；相机服务器9最后写入的地址仍属旧网段。本次连接应发现实际相机、取得到该设备的真实本机源地址，再通过 BLE 更新已批准的 Dapple 服务器槽位；不重新生成账号密码，不重写已经可用的 Wi-Fi 配置。
- 已验证取景：现有手机系统热点、相机 4.00、真实变化的 1024x680 JPEG、正常停止/重开。首次配对、五分钟稳定性、取景与 FTP 同时传输仍需分项验收；iOS 编译继续按用户允许暂缓。

## 用户体验

1. 首页沿用紧凑 ConnCard（最小64），一个主要动作；未连接为连接相机，实际网络可用后为取景。接收状态/进度沿用现有数据，选择照片时收为一行。
2. 连接管理用现有风格底部面板。主要内容为相机、连接状态、自动收图；首次热点信息只保存一次。网络/服务器/诊断归入详情，覆盖非 Dapple 槽位的确认仍保留。
3. 取景页沿用 Dapple 画布、字级、图标按钮与表面；正常显示画面、状态、退出、最近收到的照片。缩略图回到现有浏览/编辑，入库、RAW/JPEG及对焦包围分组继续走现有 ingest。
4. 使用 `context.c`、`T/Sp/Rd`、`DIcon/DIconButton`、`PrimaryButton/SecondaryButton/ActionChip32/DSwitch`。现有24x24、2px圆头线条；需要取景图标时仅扩展现有 DI 集合。品牌只出现在设备名称，不引入另一套视觉语言。
5. 状态分别核实：蓝牙配对、实际可达、接收服务/认证、取景解码。首页不能把已配对当成网络已连，也不能用是否占有某个 Wi-Fi lease 推导取景是否运行。

## 生命周期与接口

- SonyConnection 继续拥有设备与网络/接收协调，AppState 保持既有 FTP backend、凭据、导入事件与设置。普通取景的关闭只关闭 PTP/视频；连接与接收保留。
- 增加 `connectAndReceive()` 用户动作：恢复 BLE，优先发现已存在的相机网络，取得实际本机源地址，开启既有接收器，复用凭据并同步已批准服务器槽位；原有网络已可用时不写 AP，不切换手机上网网络。
- 自动收图开关引用既有接收偏好；显式关闭才持久化关闭。临时暂停使用不改偏好的回调。连接动作明确开启收图，后台/前台恢复尊重用户随后选择。
- 取景阶段发布为共享的 idle/connecting/waitingForFrame/streaming/failed 状态；首次有效解码后才报 streaming。最近收到的照片来自 AppState，而不是另建 Sony 图库。
- 网络身份通过 BLE 相机 UUID 与设备描述相符验证；地址来自实际 HTTP/PTP socket，本机多网口不能猜 WLAN 排序。FTP 地址变化只更新必要字段；相机确认之前不能假报接收成功。
- 所有异步操作继续有 generation/cancel 与 owner 清理，旧页面不得停止新连接；错误只给准确可执行说明，不将平台异常载荷或凭据放进 UI/日志。


## Implementation boundaries and validation

The production route is `camera_flow -> SonyConnection -> SonyNetworkResolver`.
SonyNetworkResolver reads the paired camera's CCA2 UUID, enables the proven
remote connection, validates the discovered description's UDN, and returns the
actual HTTP socket source address with the description URL. Connection and
viewfinder preparation share a generation-scoped in-flight discovery. The
viewfinder receives that session and does not select a network independently.
The superseded prepareViewfinder hotspot-restoration path was removed; tests
that required that old behavior were replaced by shared-route and cancellation
regressions.

SonyConnection owns BLE provisioning, receiver configuration, and session
lifecycle. AppState retains its existing FTP listener, preferences, ingest and
photo navigation. One receiver-settings writer is used by explicit provisioning
and ordinary connection. Temporary network suspension does not change the
receive preference. Ordinary viewfinder start/stop never stops the receiver.
Existing hotspot provisioning remains an explicit device-detail action; the
default connection does not recreate AP records or switch phone Wi-Fi.

Validation on 2026-12-06: 259 related Flutter tests passed, targeted analysis
reported no issues, and the default Android :app:assembleDebug build succeeded.
The package was overwritten on the connected Android phone, retaining app data.
The current receive/preview sequence still requires a fresh physical photograph
and active camera. At install time the previous camera IP did not respond to a
bounded probe; no success is inferred from old photographs or BLE connection.
The OPPO automatic fixed-hotspot limitation and uncompiled iOS build remain
unchanged limitations.

### Physical check after camera wake (2026-12-06)

The phone's system hotspot had timed out while unused; it was re-enabled from
Android settings. The camera rejoined at 10.209.62.15 and the phone retained
192.168.50.139 upstream Internet (external ping succeeded). Current-route
identity discovery and BLE FTP configuration commit succeeded; receive
preference remained true and the native receiver listened on 2121. The integrated
viewfinder displayed a decoded, identifiable live camera scene, with PTP
handshake/property URL/HTTP 200 confirmed. Stop closed PTP with 0x1003 accepted
and left the receiver listening.

The user took one fresh test photograph during live view. No new inbox file or
FTP session was observed, including after stopping live view. Therefore FTP
reception and FTP/live-view coexistence are NOT marked verified. The camera's
FTP master switch and any camera-side error were requested next. Original-app
source does not establish that CCA3 ON disables FTP or that OFF restores it;
no speculative OFF command or function-mode change was sent.
