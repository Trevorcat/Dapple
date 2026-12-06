# Sony α7R V Implementation Plan

> **For agentic workers:** Use executing-plans and focused implementation subagents. Steps use checkboxes for tracking.

**Goal:** First-pair BLE provisioning for hotspot and FTP, plus wireless live view, on Android and iPhone.

**Architecture:** Shared Dart protocol/controller with native BLE/secret/hotspot adapters. Existing Android FTP plus a tested iOS foreground receiver. Shared bounded PTP/IP and HTTP live-view transport.

**Tech Stack:** Flutter/Dart sockets, Kotlin BluetoothGatt/WifiManager/Keystore, Swift CoreBluetooth/Keychain.

## Chunk 1: Protocol and platform seam

- [x] Add failing golden/transaction tests under app/test/sony_*.dart; verify failures with flutter test, then implement app/lib/services/sony/ and app/lib/platform/sony_camera.dart.
- [x] Android: SonyCameraPlugin + registration/permissions; serialized GATT, pairing lifecycle, notifications, Android local hotspot, encrypted credentials. Compile Kotlin and run relevant local tests.
- [x] iOS: DappleSonyCameraPlugin + registration/usage descriptions; CoreBluetooth serialized operations, Keychain and local network addresses; explicit unsupported automatic Personal Hotspot. Mac alias unresolved from Windows and WSL; user authorized deferring compilation.

## Chunk 2: Ingest and live view

- [x] Add loopback FTP tests before iOS foreground FtpBackend implementation; preserve existing inbox event schema and atomic publish, bounded uploads, safe paths and socket cleanup.
- [x] Add fake PTP/IP peer and fragmented stream tests, then implement handshake, DD/DID parsing, advertised local URL and frame reader. Use absolute root ignored research material for protocol facts.
- [x] Wire state/profile persistence and wireless UI; hide credentials by default, preserve explicit configuration confirmation, expose verified phases and first-frame state. Add widget coverage.

## Chunk 3: Verification and handoff

- [x] Run flutter analyze, focused Sony/FTP/widget tests and affected regressions; Android Kotlin compile/build; Mac iOS compile if available. 97 Dart tests and 7 Kotlin tests passed; default Android GPU/AI APK built. iOS compilation deferred with user approval.
- [x] Review for races, leaked credentials, fake success and unbounded allocations; fix actionable findings.
- [x] Document exact physical α7R V Android/iPhone pairing/FTP/live-view test steps and unresolved behavior. Keep reverse-engineering material ignored. Integrate branch into the user workspace only after checks.

Physical acceptance is still open: fresh-phone pairing, authenticated photo upload/import, and real live-view frames. Post-fix CC0B reconnect, user-approved slot9 configuration, actual hotspot join and FTP login have passed on Android. See docs/testing/sony-alpha7rv.md; a successful build or fake peer is not physical acceptance.

## Chunk 4: Physical-debugging corrections and camera AP direct viewfinder

- [x] Verify real ARW import and focus-bracket grouping (33/50 shown); separate that acceptance from incomplete camera batch counting the user chose to stop.
- [x] Diagnose repeated random phone AP creation and camera AP registry limit; use fixed encrypted identity on public Android 36.1 APIs, detect ROM overrides and stop retrying unsupported builds.
- [x] Add Android CAMERA_AP network requests with lease ownership, route restore and cancellation; validate native tests.
- [x] Match built-in and advertised Sony control descriptors; add a failing parser case before correction. Real 11746-byte firmware 4.00 dataset captured privately and replayed successfully; counted D278 URL without a NUL terminator now parses without truncation.
- [x] Complete shared BLE CAMERA_AP launch/read/cancel and page/state integration, including FTP mutual exclusion and actionable safe errors.
- [ ] Add matching iOS temporary Wi-Fi join and entitlements; verify compile/tests on Mac when available (host remains unresolved; user permitted deferral).
- [x] Run updated focused regressions/analyze/native checks and build Android package without requiring camera standby: 240 Dart tests, 126 Android native tests, 21 analyze targets; default GPU/AI APK and signature verification passed.
- [x] Conduct one bounded physical session: existing system phone hotspot, successful control and HTTP stream, two changing 1024x680 decoded JPEG frames, normal Stop and successful reopen. Mobile upstream Wi-Fi and Internet remain available. Five-minute stability and autofocus are still unverified.