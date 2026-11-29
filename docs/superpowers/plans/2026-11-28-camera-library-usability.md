# Camera and library usability implementation plan

**Goal:** Allow owner-chosen FTP passwords, keep editor controls reachable at every window width, support single/batch deletion including optional phone originals, and guide wireless batch transfer from the Sony camera.

**Confirmed choices:** The owner permits phone-original deletion and prefers wireless batch import. Camera-card originals are never deleted. Top controls should look smaller and adapt to the window, including folded phones and narrow slab phones.

**Architecture:** Reuse the existing FTP receiver and selection model. Add a separate Android media-deletion bridge that requests system consent, and a Dart deletion policy that distinguishes app-owned files from external originals. Keep entry removal and disk cleanup coordinated with session/queue lifetime. Library-only removal must survive subsequent rescans. Wireless import is camera-initiated FTP batch transfer, not remote browsing or an unsupported pull command.

## FTP passwords
- [x] Add protocol regression tests for short/simple, spaces, Unicode and empty passwords.
- [x] Preserve PASS arguments verbatim; reject only CR, LF and NUL, which FTP cannot represent as password data.
- [x] Add an edit dialog, persist the chosen password and restart an enabled receiver so the displayed password matches the listener.
- [x] Keep random generation as an optional action. Test save, cancel, persistence and literal spaces.

## Adaptive editor toolbar
- [x] Reproduce overflow and hit-test failures by tapping more across 320/360dp phones, Find N5 windows, portrait photos and landscape windows.
- [x] Reduce visual size while retaining >=44dp hit targets. Adapt to actual constraints; move secondary history actions into more when necessary.
- [x] Keep popup inside safe-area bounds and scrollable when short. Verify more opens and menu actions are reachable.

## Single and batch deletion
- [x] Define a deletion request/result with per-item success, cancellation and failure. Test managed-path boundaries, URI mapping, partial success and rescan suppression.
- [x] Provide Android MediaStore deletion with system consent (API 30+ batch request; API 29 recoverable consent), never broad storage access or camera-card deletion.
- [x] Default confirmation to deleting from Dapple; offer an explicit option for matching phone-album originals. Explain RAW/JPEG pairing and only remove confirmed-success items.
- [x] Remove selected entries, queued work, sessions and app-owned source/preview files. External library-only exclusions persist, and a deliberate manual import can restore a photo.
- [x] Add editor more-menu and multiselect deletion actions. Test cancel, success, partial failure and selection cleanup using fixtures only.

## Wireless batch import
- [x] Add a clear camera import entry to the import sheet, using the existing receiver.
- [x] Present current endpoint/credentials and Sony's batch-transfer steps, selecting camera-marked non-transferred images and desired RAW/JPEG targets.
- [x] Show received/arriving state. Do not promise that camera transfer history equals the Dapple library, or that the app can browse the camera wirelessly.
- [x] Test enabling receiver and UI state without a physical camera; finish with optional real-camera verification.

## Integration
- [x] Run targeted regression tests, Android unit tests, static analysis and an ARM64 debug build.
- [x] Install Dapple Dev with the session's matching ADB client; retain the existing separately signed production app and its data.
- [x] Check editor controls on the device and ask the owner to exercise password changes and batch camera transfer. Never delete owner photos during automated verification.

## Verification evidence

- Flutter: 1017 passed, 1 skipped (heavy-tag tests excluded); static analysis reports no issues.
- Android: 108 unit tests passed, zero failures/errors; ARM64 Dapple Dev APK built and installed with data retained.
- Find N5 expanded display: opened an existing photo and successfully tapped the more menu. No floating quick-action cluster; bottom workbench remains. Owner photos were not deleted.
- Owner acceptance still pending: password change with camera login, wireless non-transferred batch, and optional phone-original deletion/system consent. These require owner interaction; automated fixture/unit checks passed.
