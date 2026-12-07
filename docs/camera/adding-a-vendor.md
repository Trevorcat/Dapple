# Adding a camera brand

The app talks to cameras only through `CameraDriver` / `CameraLink` (`app/lib/camera/core/`). A brand is one folder,
`app/lib/camera/vendors/<brand>/`, plus one line in `vendors/vendors.dart`. The dependency-rule test fails if brand code
leaks anywhere else. This is the checklist for Fujifilm (or any next brand); nothing of it exists yet.

## 1. Capabilities first
Decide what the camera can do and write it as `CameraCapabilities` (`core/capabilities.dart`): which `SettingKey`s are
readable, which settable, `halfPress`, `touchFocus`, `movie`, `liveView`, `autoTransfer` (FTP push to the phone),
`wifiModes`. The UI follows this object, so an honest answer here removes controls the camera does not have.

## 2. The driver
Create `vendors/<brand>/<brand>_driver.dart` implementing `CameraDriver`:
- `id` (stable, stored in the paired list), `displayName` (all copy uses it), `capabilities`, `setupSteps` (the titles the
  setup page shows; pairing and provisioning actions stay generic).
- Discovery and pairing: `scan()`, `pair()`, `disconnect()`, `phase`, `paired`, `changes`.
- Provisioning the phone into the camera: `configureAccessPoint`, `writeReceiver(ReceiverTarget)` (FTP server entry),
  `slots` (the camera's server list), `cameraAccessPoint` (direct Wi-Fi), `networkIdentity`, `prepareNetworkControl`.
- `descriptionCheck`: recognises the camera's UPnP description (SSDP discovery accepts a device when any driver does).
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
