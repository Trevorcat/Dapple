# Camera link architecture

Everything about talking to a camera lives under `app/lib/camera/`. Nothing camera-specific lives in `AppState`, and
nothing brand-specific lives anywhere but `camera/vendors/<brand>/`.

```
camera/
  core/        Vendor-neutral contracts: CameraDriver (pairing, provisioning, openLink), CameraLink (one connected
               camera: frames, settings, shutter, touch focus, record), CameraCapabilities, CameraSettings + SettingKey +
               SettingLabels, CameraRegistry, SecretStore, UserFacingFailure
  net/         LocalNetwork (the one address source), WifiLeases, RouteResolver (manual -> saved -> SSDP),
               SsdpDiscovery, NetworkPlatform (channel dapple/net)
  ptpip/       Generic PTP/IP packets and byte reader (any PTP/IP camera)
  receiver/    PhotoReceiver over three FTP backends: Android service, iOS LocalFtpBackend, macOS CameraFtpServer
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

The screens (`screens/camera/`, the home card) read `CameraState` and `ViewfinderState`, and what a camera can do from
`CameraCapabilities`: a dock item appears when the driver reads that setting, is editable when it can write it, the
shutter half-presses only when `halfPress`, tapping the picture focuses only when `touchFocus`, the record button only
in movie mode when `movie`. Copy uses `CameraDriver.displayName`.

Native: Android `net/NetworkPlugin.kt` (dapple/net: addresses, hotspot, camera Wi-Fi lease, lost events) and
`ble/BlePlugin.kt` (dapple/ble: scan with the driver's service/name filter, GATT read/write/notify, bonding, secrets);
the brand's GATT UUIDs and sequences are Dart (`vendors/<brand>/ble`). iOS mirrors the split (`DappleNetworkPlugin.swift`,
`DappleBlePlugin.swift`). The keystore file and alias names inside the secret store keep their original names so that
stored credentials survive the rename.

## Dependency rule (enforced by `app/test/camera_dependency_rule_test.dart`)
- Nothing outside `vendors/<brand>/` imports it, except `vendors/vendors.dart`.
- `core`, `session`, `viewfinder`, `net`, `ptpip`, `receiver` and the camera screens contain no brand names.
- Layers depend downwards: `net`, `ptpip`, `receiver` < `core` < `session`, `viewfinder` < `screens`.
- `camera/` never imports `state/` or `screens/`; `screens/`, `widgets/`, `state/` never import `vendors/` (except the
  registry list in production wiring), protocol, transport or discovery code.
- A vendor folder never imports another vendor, widgets, screens or state.
- No camera Dart file exceeds 412 lines.
