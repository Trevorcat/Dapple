# Camera link architecture

Everything about talking to a camera lives under `app/lib/camera/`. Nothing camera-specific lives in `AppState` or the screens.

```
camera/
  net/        LocalNetwork (the one address source), WifiLeases, RouteResolver (manual -> saved -> SSDP),
              SsdpDiscovery, NetworkPlatform (channel dapple/net)
  sony/       ble/ (SonyBle, GATT channel dapple/sony), ptp/ (transport, session, liveview, control, properties),
              sony_profile.dart (the only reader/writer of the paired-camera profile)
  receiver/   PhotoReceiver over three FTP backends: Android service, iOS LocalFtpBackend, macOS CameraFtpServer
  camera_session.dart   CameraSession: thin orchestrator + one immutable CameraState snapshot
```

```
screens / AppState --> CameraSession --> SonyBle, WifiLeases, RouteResolver, PhotoReceiver, SonyProfileStore
                                              |          |            |              |
                                              sony/      net/         net/        receiver/ --> net/LocalNetwork
```

Each operation (connect, receive, viewfinder) carries one `Cancellation` token; `disconnect`/`stop` cancels the session scope.

Native: Android `net/NetworkPlugin.kt` (dapple/net: addresses, hotspot, camera Wi-Fi lease, lost events) and `sony/SonyBlePlugin.kt` (dapple/sony: GATT, pairing, secrets); `FtpBus.addresses()` reuses `net/LocalAddresses`. iOS mirrors the split (`DappleNetworkPlugin.swift`, `DappleSonyCameraPlugin.swift`).

## Dependency rule (enforced by `app/test/camera_dependency_rule_test.dart`)
- `camera/net` knows nothing about Sony, the receiver or the session.
- `camera/sony` knows nothing about Flutter widgets, AppState, screens, the receiver or the session.
- `camera/receiver` depends only on `net` and shared ingest types.
- `camera/` never imports `state/` or `screens/`.
- `screens/`, `state/`, `widgets/` import only the allow-listed camera files (the session, its state, and the value types they display); anything else fails the test.
- No camera Dart file exceeds ~412 lines.
