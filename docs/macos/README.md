# Dapple on macOS

The desktop runner targets Apple silicon and macOS 14 or later. It loads the shared C++ engine as a signed dylib. Preview uses the same Flutter texture bridge and Metal presenter as iOS. CMake builds the embedded shaders with `macos-metal2.3`.

## Build

Use Xcode with the Metal command-line tools, Flutter, CMake, Ninja, and glslc. On the project Mac, source the existing toolchain environment first. From the repository root run

```sh
bash scripts/macos/build-engine.sh
cd app
flutter build macos --release
open build/macos/Build/Products/Release/Dapple.app
```

The engine build stages `libdapple.dylib` in the runner's ignored Flutter directory. Repeat that step after changing native code or running `flutter clean`. Set `DAPPLE_NATIVE_BUILD_DIR` to reuse an existing CMake build. Additional arguments to the script go to CMake, including offline dependency paths and an optional static LibRaw OpenMP library. Xcode signs the embedded library with the runner's signing identity. The development build uses local ad-hoc signing.

## Open, edit, export

Use **文件 → 打开照片** (⌘O), **打开文件夹** (⇧⌘O), or drop files and folders onto the window. Folder imports include supported photos in subfolders. Dapple copies originals into its sandbox and keeps edits in its own library. Reopening an unchanged file selects the existing item.

In the editor, drag the pads, scroll or pinch over the photo to zoom, and use the left and right arrows to change photos. ⌘Z and ⇧⌘Z undo and redo. Backslash toggles the original. The folder thumbnails can be hidden from the toolbar and collapse on smaller windows.

**导出 JPEG** (⌘E) renders the original using its saved edit. The first export asks for a folder. Dapple stores an app-scoped security bookmark and gives additional exports unique names. Change the destination under **文件 → 选择导出文件夹**. Set `DAPPLE_ENGINE_LOG=1` when launching to record the Metal probe, frame executor, and the timing and edit parameters of a newly rendered JPEG.

AI segmentation is unavailable in this build. Manual local masks work. Camera ingest, FTP, AI runtimes, and OpenCV merge tools are outside this desktop phase.

## Tests

Run `flutter analyze` and `flutter test` in `app` with `DAPPLE_LIB` unset. The widget suite includes fallback tests that require an absent native engine. For CPU and Metal integration tests, build all targets in the engine build directory, then run `ctest --test-dir <engine-build> -j2 --output-on-failure`. Fixture-dependent cases skip when the specified images are absent.
