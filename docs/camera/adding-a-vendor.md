# Adding a camera brand

The app talks to cameras only through `CameraDriver` / `CameraLink` (`app/lib/camera/core/`). A brand is one folder,
`app/lib/camera/vendors/<brand>/`, plus one line in `vendors/vendors.dart`. The dependency-rule test fails if brand code
leaks anywhere else. This is the checklist for Fujifilm (or any next brand); nothing of it exists yet.

## 1. Capabilities first
Decide what the camera can do and write it as `CameraCapabilities` (`core/capabilities.dart`): which `SettingKey`s are
readable, which settable, `halfPress`, `touchFocus`, `movie`, `liveView`, `autoTransfer` (FTP push to the phone),
`wifiModes`. The UI follows this object, so an honest answer here removes controls the camera does not have. Settings
the camera has beyond the common eight are declared in `vendorSettings` (see section 5).

## 2. The driver
Create `vendors/<brand>/<brand>_driver.dart` implementing `CameraDriver`:
- `id` (stable, stored in the paired list), `displayName` (all copy uses it), `capabilities`, `setupSteps` (the titles the
  setup page shows; pairing and provisioning actions stay generic).
- Discovery and pairing: `scan()`, `pair()`, `disconnect()`, `phase`, `paired`, `changes`.
- Provisioning the phone into the camera: `configureAccessPoint`, `writeReceiver(ReceiverTarget)` (FTP server entry),
  `slots` (the camera's server list), `cameraAccessPoint` (direct Wi-Fi), `networkIdentity`, `prepareNetworkControl`.
- `descriptionCheck`: recognises the camera's UPnP description (throws when it is not this brand). Discovery asks every
  driver in turn (`CameraRegistry.identify`); the route keeps the id of the one that accepted, and that driver opens the link.
- `importGuide` (optional): the camera's own menu steps for sending already-shot photos and the menu path of its FTP
  server entry. Screens show it; without one they show brand-free wording. Brand names live here, never in a screen.
- `openLink(LinkEndpoint)`: returns the connected `CameraLink`.
Raise failures that carry a plain message as `UserFacingFailure`; the session shows `userMessage` without knowing the brand.

## 3. Bluetooth / GATT
The native plugin (`dapple/ble`) is brand-free: it scans with the filter you pass (`services` full UUIDs, `names` fragments,
`fallbackName`) and offers connect, characteristics, read, write, notify, secrets. Put UUIDs and the pairing sequence in
`vendors/<brand>/ble/`, behind a small gatt interface like `SonyGatt` so tests use an in-memory fake. Do not add brand
constants to Kotlin or Swift. If a brand needs a different transport (Wi-Fi only, USB), a driver may skip BLE entirely.

## 4. PTP/IP
`camera/ptpip/` holds the generic packets (init command and event channels, operation/data/response packets, a byte
reader). Put the brand's init handshake quirks (GUID/name registration, session open, vendor operations such as property
get/set) in `vendors/<brand>/ptp/`; do not edit the generic transport for one camera. Keep operation encoders pure so they
can be byte-tested against captured traffic.

## 5. Settings map
Map the camera's property codes to `SettingKey` in `vendors/<brand>/<brand>_settings.dart`: build a `CameraSettings`
from the property dump (current value, the camera's own list of allowed values as `SettingOption(raw, text)`, `writable`,
a `reason` when not). Use `SettingLabels` for the text so a value reads the same for every brand ('1/250', 'F2.8',
'+0.7'). Never hard-code value lists the camera reports itself. Implement `setSetting(key, raw)` by writing the property;
throw `SettingRefused` when the camera rejects it.

`SettingKey` has the eight common keys as constants. A setting beyond them is `SettingKey.vendor('<brand>.<name>')`
(namespaced, interned: the same id is the same key). Declare it in `CameraCapabilities.vendorSettings` as
`VendorSetting(key, label, writable: ...)` and report it in `CameraSettings.items` like any other (label, current value,
the camera's own options); the dock and the menu render it without any widget knowing the brand, vendor settings
appear after the common ones in the second layer. `caps.reads(key)` / `caps.writes(key)` answer for both kinds.

## 6. The link
`vendors/<brand>/<brand>_link.dart` implements `CameraLink`: `open()` (start live view, read settings), `frames`
(JPEG + `FocusFrame`s normalised to the picture, `locked` when in focus), `refreshSettings`, `setSetting`, `halfPress`,
`release(fire, waitForFocus)` (the brand's shutter command order and timings), `touchFocus(Offset 0..1)` (map to the
camera's coordinate space), `cancelTouch`, `toggleRecord`, `close`. Commands are serialised by the controller; the link
only needs to be correct per call.

## 7. Register and migrate
- Add the driver to `defaultCameraRegistry` in `vendors/vendors.dart`.
- Paired cameras are stored per driver id + camera id (`PairedCameraStore`); nothing to do unless an earlier build stored a
  single-camera profile for this brand, in which case add its key to `legacyProfiles`.

## 8. Tests
- Capture real datasets and traffic from a physical camera; keep them as fixtures under `test/support/`.
- Byte-test every encoder; test settings parsing against the captured dataset; test the shutter order with a fake view
  (see `sony_camera_link_test.dart`, `sony_property_write_test.dart`, `camera_settings_test.dart`).
- The UI needs no new widget tests: `FakeCameraDriver` (`test/support/fake_camera.dart`) already drives every screen test,
  which is the proof that the screens depend only on `core/`.
- Run `camera_dependency_rule_test.dart`: no brand name in core/session/viewfinder/screens, no import of your folder from
  outside it.

## 9. Not in scope of a driver
Network leases, route discovery, the FTP receiver, ingest, the viewfinder controller (reconnect, decoding, touch mapping)
and all screens are shared. If a brand needs a change there, change it generically, behind a capability.

## 10. Worked example: Fujifilm (touches only `vendors/fuji/` and `vendors/vendors.dart`)
1. `vendors/fuji/fuji_driver.dart`: `id => 'fuji'`, `displayName => 'Fujifilm'`, `setupSteps`, `importGuide` (the FTP menu path and
   steps of the X series; the first brand name in copy lives here), `capabilities` with the common keys the camera exposes
   plus
   `vendorSettings: [VendorSetting(SettingKey.vendor('fuji.filmSimulation'), '胶片模拟'), VendorSetting(SettingKey.vendor('fuji.dynamicRange'), '动态范围')]`
   (the keys are `static final` in `fuji_settings.dart`; `CameraCapabilities` is built non-const because `vendor` is a factory).
2. `fuji_driver.dart` `descriptionCheck`: accept the X series UPnP description only; return the camera's UUID from
   `networkIdentity` if it publishes one. Pairing and provisioning use `ble/` or `ptp/` (HTTP/PTP-IP) inside `vendors/fuji/`.
3. `vendors/fuji/ptp/`: session open and property get/set on top of `ptpip/` (`PtpPacket`, `PtpByteReader`; the reader keeps
   received chunks and copies only what is read, so live-view frames do not cost a boxed int per byte).
4. `fuji_settings.dart`: map Fuji property codes to the common keys and to `SettingKey.vendor('fuji....')`; build `CameraSettings`
   with the camera's own option lists (`SettingOption(raw, text)`) and `writable`/`reason` per item.
5. `fuji_link.dart`: `CameraLink` with live view frames, `setSetting(key, raw)` switching on `key` (the common keys and the vendor ones),
   shutter/half press/touch focus per `capabilities`.
6. `vendors/vendors.dart`: `CameraDriver`s list `[SonyDriver(...), FujiDriver(...)]`. Nothing else: no screen, no session, no
   Kotlin or Swift constant. Scanning runs both drivers in parallel, discovery tells them apart by `descriptionCheck`, and a
   saved camera keeps its `driverId`.
7. Tests: byte tests of the encoders, settings parsing against a captured dump, `camera_dependency_rule_test.dart` (it fails if
   `fuji` leaks outside its folder) and a `FakeCameraDriver` run of `camera_multivendor_test.dart`-style cases for the pair.

`CameraSlot`, `ReceiverTarget` and `CameraProfile` are written in terms of "a numbered server entry in the camera" (`slot`,
`label`), "where to push photos" (`host/port/user/password`) and "what was remembered about the paired camera". A brand
with no server list returns `slots => const []`; one with a single entry uses slot 1. Brand-specific values go into the
profile only through the driver's own `apProfile`/`ftpProfile` strings, which core never interprets.
