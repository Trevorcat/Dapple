# Editor Touch, Preview and Export Implementation Plan

> **For agentic workers:** REQUIRED: Use superpowers:subagent-driven-development (if subagents available) or superpowers:executing-plans to implement this plan. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make editor adjustments responsive, add standard photo/palette/slider touch gestures, and provide clear one-tap full-quality gallery export.

**Architecture:** Keep native color processing unchanged. Add explicit interaction boundaries and a latest-only preview pump in `EditorEngine`; keep gesture ownership in the affected widgets; centralize export snapshots and in-flight saves in `AppState`.

**Tech Stack:** Flutter 3.47.8, Dart 3.13.7, Android SDK 36, existing flutter_test tests, existing C++ engine through `DappleSession`.

Spec: `docs/superpowers/specs/2026-11-11-editor-touch-export-design.md`

---

## File map

- `app/lib/services/editor_engine.dart`: interaction/final render modes, latest-only pump, lazy original loading.
- `app/lib/services/editor_preview_queue.dart`: small testable latest-task queue with generation invalidation.
- `app/lib/widgets/controls.dart`: 56dp relative-drag `DSlider`, interaction callbacks, double-tap thumb reset.
- `app/lib/screens/editor/editor_widgets.dart`: larger eager-gesture `PalettePad`, compact reset, interaction callbacks.
- `app/lib/screens/editor/editor_page.dart`: zoom/pan/double-tap coordination, lazy compare, one-tap gallery save.
- `app/lib/screens/editor/editor_panels.dart`: wire slider/palette interaction callbacks and compact palette layout.
- `app/lib/models.dart`: original-dimension metadata and new export defaults.
- `app/lib/state/app_state.dart`: export quality override, atomic identity-safe cache, shared save tasks, source dimensions.
- `app/lib/model/catalog.dart`: readable export size descriptors.
- `app/lib/screens/library/settings_page.dart` and `app/lib/screens/publish/publish_page.dart`: explicit size choices and labels.
- `app/test/editor_test.dart`, `app/test/publish_test.dart`, `app/test/home_test.dart`: regression coverage.
- `docs/design/requirements.md`: bring affected requirements in line with implemented behavior.

## Chunk 1: Preview scheduling

### Task 1: Latest-only queue and interaction boundaries

**Files:**
- Create: `app/lib/services/editor_preview_queue.dart`
- Modify: `app/lib/services/editor_engine.dart`
- Modify: `app/lib/widgets/controls.dart`
- Modify: `app/lib/screens/editor/editor_widgets.dart`
- Modify: `app/lib/screens/editor/editor_panels.dart`
- Test: `app/test/editor_test.dart`

- [ ] **Step 1: Write failing queue tests**

Use a controllable `Completer` for the first execution. Verify: only newest waiting task runs; a completed interactive result is delivered; a generation reset drops old results but the new generation eventually runs; an error does not strand a newly submitted task.

```dart
final q = EditorPreviewQueue<_Req>();
final first = Completer<void>();
final done = <int>[];
final running = q.submit(_Req(1, 1), (r) async { await first.future; done.add(r.value); });
q.submit(_Req(2, 1), (r) async => done.add(r.value));
q.submit(_Req(3, 1), (r) async => done.add(r.value));
first.complete();
await running;
expect(done, [1, 3]);
```

Also test `reset()` during a blocked render followed by a new-generation submission. Add a minimal injected `EditorPreviewExecutor` interface to `EditorEngine` so tests can block render/analyze/original calls with `Completer`s without decoding `ui.Image`. Integration tests must prove: an interactive result reaches the presentation callback while newer input waits; the final 1600 request uses latest params; switching during a blocked render drops the old result and presents the new photo's final frame; cancel schedules a final frame; continuing to edit during original loading prioritizes the edit.

- [ ] **Step 2: Run the focused test and confirm failure**

Run from `app/`: `flutter test test/editor_test.dart --name "preview queue"`
Expected: failure because `EditorPreviewQueue` does not exist.

- [ ] **Step 3: Implement the minimal queue**

The queue owns one pending snapshot and one active pump. `submit` replaces pending work and returns the shared active pump future. `reset` increments generation and clears pending work. The pump loops until no current-generation pending task remains; on error it continues to current work rather than leaving `_running` stuck.

```dart
class PreviewRequest {
  const PreviewRequest({required this.generation, required this.photoId,
    required this.params, required this.longEdge, required this.interactive});
  final int generation;
  final String photoId;
  final Map<String, dynamic> params;
  final int longEdge;
  final bool interactive;
}
```

- [ ] **Step 4: Integrate interaction and final renders**

`EditorEngine.edited({bool interactive = false})` submits 1024 for interactive input and 1600 otherwise. Add `beginInteraction()`, `endInteraction()`, and `cancelInteraction()`; end/cancel submit one final latest-state render and deferred analysis. Non-drag edits submit final renders directly. Do not add the existing 40ms delay to active drags.

`EditorCtx` gains start/end callbacks and passes them to every `DSlider` and `PalettePad`. `DSlider` and `PalettePad` expose `onInteractionStart`, `onInteractionEnd`, and `onInteractionCancel` without changing their value APIs.

- [ ] **Step 5: Display completed interactive frames and defer analysis**

Present each current-generation completed interactive frame even if newer work is pending. Run analysis/tone tiles only after the final frame. Keep stale-image disposal. The queue pump must always continue after photo switches and errors.

- [ ] **Step 6: Lazy original rendering with lower priority**

Remove `_loadOriginal` from `attach`. Add `ensureOriginal()` called by hold, compare toggle, and side-by-side mode. If interaction work is pending, defer original work until final rendering; new edits take priority. Do not automatically run original analysis during attachment.

- [ ] **Step 7: Run tests and analyze**

Run: `flutter test test/editor_test.dart`
Expected: all editor tests pass.
Run: `flutter analyze`
Expected: `No issues found!`

- [ ] **Step 8: Commit chunk 1**

```bash
git add app/lib/services/editor_preview_queue.dart app/lib/services/editor_engine.dart app/lib/widgets/controls.dart app/lib/screens/editor/editor_widgets.dart app/lib/screens/editor/editor_panels.dart app/test/editor_test.dart
git commit -m "Improve editor preview responsiveness"
```

## Chunk 2: Touch gestures

### Task 2: Relative-drag sliders

**Files:**
- Modify: `app/lib/widgets/controls.dart`
- Test: `app/test/editor_test.dart`

- [ ] **Step 1: Write failing gesture tests**

Test horizontal drag from the label/value area: value at pointer down must not jump; delta adjusts relative to the starting value. Test a vertical drag scrolls the parent instead. Test double-tap on the thumb resets and interaction end/cancel callbacks fire exactly once per sequence.

```dart
await tester.pumpWidget(hostSlider(value: 20));
await tester.drag(find.byKey(const ValueKey('exposure-slider')), const Offset(60, 0));
expect(current, greaterThan(20));
expect(firstValueObserved, 20);
```

- [ ] **Step 2: Run tests and confirm failure**

Run: `flutter test test/editor_test.dart --name "relative slider"`
Expected: old absolute-position behavior fails the no-jump assertions.

- [ ] **Step 3: Implement relative dragging**

Make the full row 56dp high and use horizontal drag recognizers only for horizontal sequences. Store `_dragValue` at start and add `delta.dx / rowWidth * range`, snapping through the existing `_snap`. Keep semantic increase/decrease. Give the thumb a `ValueKey('${keyPrefix}-thumb')` and a double-tap reset without removing the existing reset button. Keep default/end haptics from firing repeatedly at one boundary.

- [ ] **Step 4: Run tests**

Run: `flutter test test/editor_test.dart --name "relative slider"`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add app/lib/widgets/controls.dart app/test/editor_test.dart
git commit -m "Add touch-friendly relative slider dragging"
```

### Task 3: Palette ownership and layout

**Files:**
- Modify: `app/lib/screens/editor/editor_widgets.dart`
- Modify: `app/lib/screens/editor/editor_panels.dart`
- Test: `app/test/editor_test.dart`

- [ ] **Step 1: Write failing palette tests**

Host `PalettePad` inside a vertical `ListView`. A vertical drag beginning inside the pad must change `value.dy` while the list offset remains zero. A drag outside must scroll. A tap on `palette-reset` restores the default callback and must not call the pad's `onChanged`. Verify phone size 208 and large size remains compact.

- [ ] **Step 2: Run and confirm failure**

Run: `flutter test test/editor_test.dart --name "palette gesture"`
Expected: parent scroll competes with the current pan recognizer.

- [ ] **Step 3: Implement eager pointer ownership**

Use an eager recognizer for the pad's pointer sequence and route down/move/up/cancel to normalized coordinates and interaction callbacks. Use a `LayoutBuilder` or explicit `size` consistently for coordinate conversion. Put a 48dp reset hit target at the pad corner with `DI.reset`, semantic label `回到默认`, and a tooltip. Keep keyboard and semantics behavior.

- [ ] **Step 4: Run tests and commit**

Run: `flutter test test/editor_test.dart --name "palette gesture"`
Expected: PASS.

```bash
git add app/lib/screens/editor/editor_widgets.dart app/lib/screens/editor/editor_panels.dart app/test/editor_test.dart
git commit -m "Fix palette gestures and enlarge touch target"
```

### Task 4: Photo zoom and gesture coordination

**Files:**
- Modify: `app/lib/screens/editor/editor_page.dart`
- Test: `app/test/editor_test.dart`

- [ ] **Step 1: Write failing viewer gesture tests**

Verify the stage contains an `InteractiveViewer`, scale clamps to 1–5, double-tap selects 2× then 1×, second pointer cancels hold, double-tap does not toggle focus, and both previous/next navigation and the large-screen filmstrip reset the transformation.

- [ ] **Step 2: Run and confirm failure**

Run: `flutter test test/editor_test.dart --name "photo zoom"`
Expected: `InteractiveViewer` is absent.

- [ ] **Step 3: Implement the viewer**

Wrap only the photo frame in `InteractiveViewer` with a `TransformationController`, `minScale=1`, `maxScale=5`, and `panEnabled` tied to scale >1. Double-tap toggles an animation/reset between 1 and 2. Track active pointers and movement so scale/pan/multitouch cancel hold and suppress the subsequent tap. Create one unified photo-switch method used by `_go()` and the filmstrip; it resets transformation, pointers, hold state/timers and interaction boundaries. Dispose the controller with the page. Keep crop grid aligned with the transformed frame.

- [ ] **Step 4: Run all gesture tests and commit**

Run: `flutter test test/editor_test.dart`
Expected: PASS.

```bash
git add app/lib/screens/editor/editor_page.dart app/test/editor_test.dart
git commit -m "Add standard photo zoom gestures"
```

## Chunk 3: Export and verification

### Task 5: Clear sizes and safe export snapshots

**Files:**
- Modify: `app/pubspec.yaml` and `app/pubspec.lock` (direct `crypto` dependency)
- Modify: `app/lib/models.dart`
- Modify: `app/lib/model/catalog.dart`
- Modify: `app/lib/state/app_state.dart`
- Modify: `app/lib/screens/library/settings_page.dart`
- Modify: `app/lib/screens/publish/publish_page.dart`
- Modify: `app/lib/screens/publish/publish_done_page.dart`
- Test: `app/test/home_test.dart`
- Test: `app/test/publish_test.dart`

- [ ] **Step 1: Write failing export tests**

Cover default 0/95 when preference keys are absent; preserve existing stored values; readable labels; source width/height labels for landscape, portrait, rotation and crop; quality override; same-basename photos do not share cache; 0 and scaled sizes do not share cache; failed temporary files are not cache hits.

- [ ] **Step 2: Run tests and confirm failure**

Run: `flutter test test/home_test.dart test/publish_test.dart`
Expected: old defaults, cycling labels and cache identity assertions fail.

- [ ] **Step 3: Implement settings and labels**

Use `exportLongEdge=0` and `jpegQuality=95` only when preference keys are absent; preserve all existing stored values. Add `exportSizeLabel(int)` and a modal radio-choice panel for 0/3840/2560/2048/1440. Show `原尺寸（推荐）`, `高清 · 长边 3840 px`, etc. Store source `width`/`height` from native info and lazily obtain missing metadata before claiming exact original pixels; otherwise show `保持原始像素`.

- [ ] **Step 4: Implement export cache and quality override**

Add `int? quality` to `AppState.exportJpeg`/single-photo save. Add the lockfile's existing `crypto` version as a direct dependency, then hash a normalized UTF-8 JSON key with SHA-256. Include stable photo ID, original URI/source path plus stable file metadata, full params, output long edge and quality; never use a random resolved temporary-copy path as identity. Export to a unique `.tmp` path, verify native success, then rename atomically; delete temporary files on failure. Do not return an existing temporary file as a valid export.

- [ ] **Step 5: Run export tests and commit**

Run: `flutter test test/home_test.dart test/publish_test.dart`
Expected: PASS.

```bash
git add app/pubspec.yaml app/pubspec.lock app/lib/models.dart app/lib/model/catalog.dart app/lib/state/app_state.dart app/lib/screens/library/settings_page.dart app/lib/screens/publish/publish_page.dart app/lib/screens/publish/publish_done_page.dart app/test/home_test.dart app/test/publish_test.dart
git commit -m "Make gallery export full-quality and understandable"
```

### Task 6: One-tap editor save with shared in-flight tasks

**Files:**
- Modify: `app/lib/state/app_state.dart`
- Modify: `app/lib/screens/editor/editor_page.dart`
- Modify: `app/lib/screens/home/shell.dart`
- Modify: `app/lib/screens/publish/publish_page.dart`
- Modify: `app/lib/widgets/icons.dart` only if no save icon exists
- Test: `app/test/editor_test.dart`
- Test: `app/test/publish_test.dart`

- [ ] **Step 1: Write failing save tests**

Verify editor save invokes single-photo save with `longEdge=0, quality=95`; repeated taps and cross-entry calls share one task; success/failure produce one correct toast; editing, undo/redo, switching away and exiting during save do not mark a newer revision exported; failure leaves `exported=false`. Verify batch callers receive the real success count and publish aborts its success page on failure.

- [ ] **Step 2: Run and confirm failure**

Run: `flutter test test/editor_test.dart --name "one tap save"`
Expected: editor save action and fixed-quality behavior are absent.

- [ ] **Step 3: Implement shared save and editor action**

Add `Map<String, Future<bool>> _saveTasks` and a single-photo `Future<bool>` helper in `AppState`; keep the existing batch `Future<int>` API as an aggregator so home shows the true count. Publish must stop on a failed save. Pages own result toasts; `AppState` does not emit a duplicate failure toast. Capture immutable params and the photo's edit revision at start, pass 0/95 from the editor, and return the existing future for duplicate calls. Set `exported` only if that photo's revision still matches. Remove unconditional `ph.exported=false` from `commitEdit`; instead invalidate it in `applyEdit`, undo and redo using per-photo revisions. Remove only the completed map entry. Add a top-bar icon with `ValueKey('save-gallery')`, semantic label `保存到相册`, progress/disabled state, and one result toast.

- [ ] **Step 4: Run all app tests and analyze**

Run: `flutter test`
Expected: all tests pass with 0 failures.
Run: `flutter analyze`
Expected: `No issues found!`

- [ ] **Step 5: Update requirements and commit**

Update `docs/design/requirements.md` sections 4.4, 4.7, 4.11, 4.13 and 6.8 so they describe relative dragging, 208px palette, zoom, one-tap save, original/95 direct save, and readable sizes. Do not change unrelated open requirements.

```bash
git add app/lib/state/app_state.dart app/lib/screens/editor/editor_page.dart app/lib/widgets/icons.dart app/test/editor_test.dart app/test/publish_test.dart docs/design/requirements.md
git commit -m "Add one-tap full-quality gallery save"
```

### Task 7: Release verification and device install

**Files:**
- Verify only; do not commit build outputs.

- [ ] **Step 1: Build release**

From `app/` with `scripts/env.ps1` loaded:

```powershell
flutter pub get --enforce-lockfile
flutter build apk --release --target-platform android-arm64
```

Expected: `Built build\app\outputs\flutter-apk\app-release.apk`.

- [ ] **Step 2: Verify artifact**

Use Android build-tools `aapt dump badging` and `apksigner verify --verbose`; confirm `com.dapple.dapple`, minSdk 29, arm64-v8a and valid signature. Inspect ZIP entries for `lib/arm64-v8a/libdapple.so`.

- [ ] **Step 3: Install and perform real-device checks**

Run: `adb -s 3B163700HQ200000 install -r app/build/app/outputs/flutter-apk/app-release.apk`
Verify package version with `pm path`/`dumpsys package`. On the connected phone exercise slider/palette dragging, pinch/double-tap/hold, and one-tap original-size gallery export. Record any verification that cannot be performed through available tooling instead of claiming it passed.
