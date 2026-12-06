# Sony 相机网络层重构（阶段 A：连接层硬化 + 单一网络模块）

仓库 `E:\projects\Dapple`，Flutter app 在 `app/`。目标：把"相机网络"的所有决策收进**一个模块**，
其它层只消费结果；补齐"已知 IP 快路"和可测试的发现策略，消除"这里坏那里坏"。

## 现状问题（必须解决）

- 发现（SSDP）、本机地址推导、XML 解析散落在 `app/lib/services/sony/sony_liveview.dart`（`SonyDiscovery`/`SonyDescription`），
  取景页/连接层各自调用；`sony_network.dart` 只有一个很薄的 `SonyNetworkResolver`。
- 发现只靠 SSDP 一条路：手机同时有家庭 Wi‑Fi + 5G 蜂窝 + 热点时，单个 anyIPv4 socket 改 multicast interface 发 M‑SEARCH 不稳，
  相机 HTTP 明明 200（已用 curl 验证过），却"连不上"。
- 没有已知 IP 快路：上次成功的相机 IP 已存（`SonyConnection.cameraHost`），但重连仍强制走 SSDP。

## 目标架构（单一网络模块，高低内聚低耦合）

新增/改造两个文件，**网络相关逻辑只允许在这两个文件里**：

1. `app/lib/services/sony/sony_discovery.dart`（新文件，从 `sony_liveview.dart` 迁出）
   - `SonyDescription`：DD XML 解析（从 `sony_liveview.dart` 原样迁出，行为不变）。
   - `SonySsdpDiscovery`：SSDP 发现，**每个候选本机地址单独 bind 一个 UDP socket** 发 M‑SEARCH
     （不再用 anyIPv4 + 反复 `IP_MULTICAST_IF`），收到回复的 socket 绑定的地址即"已证明可用"的本机地址；
     支持 `unicastHost`（直接对指定相机 IP 做单播 M‑SEARCH）、`expectedUdn` 校验、2 次退避重试、逐阶段 trace。

2. `app/lib/services/sony/sony_network.dart`（重写为服务）
   - `enum SonyRouteSource { manual, savedHost, ssdp }`
   - `class SonyCameraRoute { String cameraHost; String localAddress; Uri descriptionUrl; String? udn; SonyRouteSource source; }`
     `localAddress` 必须是**本机**地址（同 /24 匹配，唯一命中；绝不允许等于 cameraHost）。
   - `abstract class SonyNetworkPorts`（注入点，便于单测，生产实现放本文件内）：
     ```dart
     Future<List<String>> wifiAddresses();        // 候选本机 IPv4，热点优先
     Future<String?> savedCameraHost();           // 上次验证通过的相机 IP
     Future<void> remember(SonyCameraRoute r);    // 持久化（回调给上层）
     Future<String> httpGet(Uri url);             // 取 dd.xml（有大小/超时上限）
     void trace(String stage, [String detail]);   // debugPrint
     ```
   - `class SonyNetworkService`：
     `Future<SonyCameraRoute> resolve({String? manualHost, String? expectedUdn, bool refresh = false})`
     策略链，**每条都必须验证通过才返回**：
     1. `manual`：用户手填 IP → 校验 IPv4/非 loopback → 取 dd.xml + UDN 校验 + 本机同网段地址 → 返回；
     2. `savedHost`：`savedCameraHost()` 非空则直接 HTTP 取 dd.xml + UDN 校验（**不走 SSDP**）→ 成功即返回并 remember；
     3. `ssdp`：`SonySsdpDiscovery`，候选地址来自 `wifiAddresses()`，带 expectedUdn、重试；
     4. 全失败：抛 `SonyNetworkFailure`，带 `stage`（manual/saved_host/ssdp）+ `reason`，trace 里逐条记录。
   - 兼容层：保留现有 `class SonyNetworkResolver`、`class SonyCameraNetwork` 的公开签名（内部委托新服务），
     让现有调用方（`sony_connection.dart`、`sony_liveview.dart`、测试）**本轮不用改**。

## 约束

- 只允许修改/新建：
  - 新建 `app/lib/services/sony/sony_discovery.dart`
  - 重写 `app/lib/services/sony/sony_network.dart`
  - `app/lib/services/sony/sony_liveview.dart`：**只做"把 SonyDiscovery/SonyDescription 移出并改为 import"这一件事**，其余逻辑不动
  - 新建 `app/test/sony_discovery_test.dart`、`app/test/sony_network_service_test.dart`
  - 现有测试里因类迁移需要改 import 的文件（最小改动）
- **不要**改 `sony_connection.dart`、`sony_viewfinder_page.dart`、`app_state.dart`（下一阶段做）。不要改 `tools/creators-app/`。
- 不执行 git、不联网；不加依赖；英文注释。
- 测试要能在桌面 `flutter test` 跑：SSDP/HTTP 通过注入的 fake ports（`httpGet`、UDP socket 工厂）测，
  不依赖真实网络；覆盖：
  - 策略顺序：savedHost 成功则不发起 SSDP；savedHost UDN 不符则落到 SSDP；
  - manual 非法输入被拒；
  - localAddress 选择：同 /24 唯一命中、对端地址永不入选、歧义/缺失则失败；
  - SSDP 每个候选地址独立 socket、回复 socket 的地址作为本机地址、重试与超时；
  - `SonyNetworkFailure.stage/reason` 与 trace 内容。
- 验证命令（`E:\projects\Dapple\app`，依赖已解析，用 `--no-pub`）：
  - `..\tools\flutter\bin\flutter.bat test --no-pub test\sony_discovery_test.dart test\sony_network_service_test.dart`
  - 全量回归：`..\tools\flutter\bin\flutter.bat test --no-pub test\sony_network_identity_test.dart test\sony_transport_hardening_test.dart test\sony_liveview_test.dart test\sony_camera_network_test.dart test\sony_workflow_test.dart`
  - `..\tools\flutter\bin\flutter.bat analyze --no-pub lib\services\sony test`
  若报错自行修到全绿。

## 交付报告（中文）

文件清单、公开 API、策略链行为、测试结果、与旧 API 的兼容方式、剩余风险。
