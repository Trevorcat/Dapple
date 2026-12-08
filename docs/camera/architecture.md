# Camera link architecture

Everything about talking to a camera lives under `app/lib/camera/`. Nothing camera-specific lives in `AppState`, and
nothing brand-specific lives anywhere but `camera/vendors/<brand>/`.

```
camera/
  core/        Vendor-neutral contracts: CameraDriver (pairing, provisioning, openLink), CameraLink (one connected
               camera: frames, settings, shutter, touch focus, record), CameraCapabilities, CameraSettings + SettingKey +
               SettingLabels, CameraRegistry, SecretStore, UserFacingFailure
  net/         LocalNetwork (the one address source), WifiLeases, RouteResolver (manual -> saved -> SSDP),
               SsdpDiscovery, NetworkPlatform (channel dapple/net), channelCall + ChannelDeadlines (every native
               call has a deadline), traceSwallowed (the one way an error is deliberately not propagated)
  ptpip/       Generic PTP/IP packets and byte reader (any PTP/IP camera)
  receiver/    PhotoReceiver over three FTP backends: Android service, iOS LocalFtpBackend, macOS CameraFtpServer;
               ftp_protocol.dart is the protocol core the three share (command parse, passive reply, path rules);
               each backend keeps only its transport. The platform layer (platform/*_services.dart) chooses the
               backend (WirelessSetup), AppState does not.
  session/     CameraSession (one immutable CameraState) over SetupFlow, ReceiveControl, ViewfinderLink and the shared
               LinkCore; PairedCameraStore (per driver + camera id, migrates the old single-camera profile)
  viewfinder/  ViewfinderController (ValueListenable<ViewfinderState>) over a CameraLink; touch mapping, reconnect
  vendors/     vendors.dart (the list of drivers: the one place that imports a vendor folder) and one folder per brand
    sony/      SonyDriver, SonyCameraLink, SonySettings (property codes -> SettingKey), SonyShutter (S1/S2 order),
               ble/ (GATT), ptp/ (Sony's PTP dialect: session, properties, 0x9205 writes, 0x9207 control, live view)
```

```
screens / AppState --> CameraSession --> CameraRegistry -> CameraDriver -> CameraLink
                          |    |              (vendors/<brand>/ implements both)
                          |    +-- WifiLeases, RouteResolver, PhotoReceiver, PairedCameraStore  (net/, receiver/)
                          +------ ViewfinderController -> CameraLink
```

Each operation (connect, receive, viewfinder) carries one `Cancellation` token; `disconnect`/`stop` cancels the session scope.

## Behaviour that is easy to break
- **Profile safety.** `CameraSession` writes the stored profile only after a successful read of it. A failed read sets an
  error, leaves the stored profile untouched and is retried by the next `initialize`.
- **Receiver lifecycle.** `PhotoReceiver.setEnabled/restart/acquire` are serialised: while one start/stop is applied, newer
  requests replace each other (only the latest on/off intent runs next, the latest remembered choice is still written) and
  every caller's future completes when the queue is drained. `acquire` waits for the operation in flight.
  `refresh` failures set `state.error`.
- **One event path.** `PhotoReceiver` is the only subscriber of the backend's event stream (`attach`). It folds state
  events into its state and republishes every event on `PhotoReceiver.events`; `FtpIngestCoordinator`
  (`services/ftp_ingest.dart`, held by AppState) listens there to create placeholders, progress and finished photos,
  reconcile the inbox listing and pair RAW + JPEG. `FtpBackend.clearError()` is part of the backend interface.
- **Several brands.** `SetupFlow.scan` runs every driver in parallel and independently; any result is shown, an error only
  when all drivers fail. `CameraRegistry.forDevice` returns null for an unknown driver id (never the first driver); the
  session refuses such a device with a message. Discovery (`SsdpDiscovery`, `RouteResolver`) asks
  `CameraRegistry.identify` and the route carries `driverId`, which opens the live link
  (`LinkEndpoint.driverId`). `CameraRegistry.dispose` disposes every driver even if one throws.
- **Deadlines and leaks.** Every native channel call goes through `channelCall` with a deadline (release/secret 10 s,
  scan 15 s, hotspot 40 s, GATT 40 s, connect/pairing/join 60 s). A release that fails or hangs is logged
  (`traceSwallowed`) and the `WifiLeases` chain continues, so the next join is never blocked and a release error never
  hides the failure that caused it. `CameraSession.dispose` also disposes `WifiLeases`; AppState owns one
  `NetworkPlatform`, passes it to the session and disposes its `LocalNetwork`. After a failed direct (camera Wi-Fi)
  live-view connect the paused photo receiver is resumed.
- **Swallowed errors.** `catch (_) {}` is not used under `camera/`: `traceSwallowed(where, error, stack)` prints and calls
  the optional `swallowedErrorHook` (tests, diagnostics). Handlers that act on the error (drop the link, close) stay as they are.

The screens (`screens/camera/`, the home card) read `CameraState` and `ViewfinderState`, and what a camera can do from
`CameraCapabilities`: a dock item appears when the driver reads that setting, is editable when it can write it, the
shutter half-presses only when `halfPress`, tapping the picture focuses only when `touchFocus`, the record button only
in movie mode when `movie`. Copy uses `CameraDriver.displayName`.

Native: Android `net/NetworkPlugin.kt` (dapple/net: addresses, hotspot, camera Wi-Fi lease, lost events) and
`ble/BlePlugin.kt` (dapple/ble: scan with the driver's service/name filter, GATT read/write/notify, bonding, secrets);
the brand's GATT UUIDs and sequences are Dart (`vendors/<brand>/ble`). The FTP receiver service is `receiver/FtpService.kt`
(+ `FtpServer.kt`), package `com.dapple.dapple.receiver`. iOS mirrors the split (`DappleNetworkPlugin.swift`,
`DappleBlePlugin.swift`; the camera Wi-Fi lease is `CameraWifiConnection` / `CameraWifiLeaseGuard`).

Persisted names that still carry the first release's brand are data, not code, and keep their byte values (legacy
compatibility): the Android keystore file `sony_encrypted_secrets` and alias `dapple.sony.secrets.v1`, the capability
cache `sony_platform_capabilities`, the pre-driver profile key `sony.alpha7rv.profile.v1` (`legacyProfiles`), the iOS Keychain
service `dapple.sony`. The hotspot identity moved to `camera.hotspot.stable.v1`; on first read it is copied from the old
`sony.hotspot.stable.v1` (the old entry is left in place).

## Dependency rule (enforced by `app/test/camera_dependency_rule_test.dart`)
- Nothing outside `vendors/<brand>/` imports it, except `vendors/vendors.dart`.
- `core`, `session`, `viewfinder`, `net`, `ptpip`, `receiver` and the camera screens contain no brand names.
- Layers depend downwards: `net`, `ptpip`, `receiver` < `core` < `session`, `viewfinder` < `screens`.
- Screens and widgets never import `receiver/`, `net/local_network.dart`, `net/network_platform.dart` or the other closed
  layers; the receiver values they show (`LocalAddress`, `FtpEvent`, `FtpIssue`, password helpers) are re-exported by
  `session/camera_state.dart`. `state/` may import only `receiver.dart`, `ftp_backend.dart`, `ftp_issue.dart`,
  `local_network.dart` and `network_platform.dart` from those layers (the backends themselves are chosen in `platform/`).
  (`widgets/desktop_photos.dart` is the one listed exception until the UI renovation moves its import.)
- `camera/` never imports `state/` or `screens/`; `screens/`, `widgets/`, `state/` never import `vendors/` (except the
  registry list in production wiring), protocol, transport or discovery code.
- A vendor folder never imports another vendor, widgets, screens or state.
- No camera Dart file exceeds 412 lines.
