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

In the library, filter by filename, sort by capture date or name, and adjust thumbnail size with the slider. Double-click a thumbnail or select it and press Return to edit it.

The editor fits the photo to the dark central canvas. The left inspector shows the histogram, available exposure metadata and editing pads. The toolbar contains crop, automatic correction, undo, redo, compare and export. Drag the pads, scroll or pinch over the photo to zoom, and use the left and right arrows to change photos. ⌘Z and ⇧⌘Z undo and redo. Backslash toggles the original. The folder thumbnails move below the photo on narrow windows. The toolbar toggle or ⌘⌥R shows or hides them.

**导出 JPEG** (⌘E) renders the original using its saved edit. The first export asks for a folder. Dapple stores an app-scoped security bookmark and gives additional exports unique names. Change the destination under **文件 → 选择导出文件夹**. Set `DAPPLE_ENGINE_LOG=1` when launching to record the Metal probe, frame executor, and the timing and edit parameters of a newly rendered JPEG.

AI segmentation is unavailable in this build. Manual local masks work.

## Receive a camera over Wi-Fi

In **设置 → 相机无线接收**, choose the original and JPEG folders, select the film look or current default, enable **收到即导出**, and start the receiver. Allow incoming connections in the macOS firewall prompt. Keep the app open. The receiver uses passive, unencrypted FTP on your local IPv4 network. Originals default to the app container's `Pictures/Dapple Inbox`. Finished JPEGs use the size and quality under **发布**. For JPEG-only shooting, turn off **只导出 RAW**. The library's **直出队列** shows each export and lets you retry a failed job.

On a Sony α7R V, join the Mac's Wi-Fi network. Under **Network → FTP Transfer → FTP Transfer Func.**, enable **FTP Function**, register the Mac's displayed address, port, username and password under **Server Setting**, and turn secure protocol off. The camera uses passive FTP. Enable **Auto FTP Transfer**, select still images as the target, and include RAW under **RAW+J/H Transfer Target**. [Sony server settings](https://helpguide.sony.net/di/ftp_2230/v1/en/contents/FTP_server_registration.html), [automatic transfer](https://helpguide.sony.net/di/ftp_2230/v1/en/contents/auto_transfer.html), [RAW transfer target](https://helpguide.sony.net/di/ftp_2230/v1/en/contents/target_file_setting.html)

## Tests

Run `flutter analyze` and `flutter test` in `app` with `DAPPLE_LIB` unset. The widget suite includes fallback tests that require an absent native engine. For CPU and Metal integration tests, build all targets in the engine build directory, then run `ctest --test-dir <engine-build> -j2 --output-on-failure`. Fixture-dependent cases skip when the specified images are absent.

### Capture a release run over SSH

Create a test directory containing a `photos` subfolder, an empty `exported` subfolder and an `automation.json` file. The scripted launch keeps its test library in that directory. For example, this script selects a RAW by filename and applies Portra 400.

```json
[
  {"openFolder":"photos"}, {"capture":"library.png"},
  {"select":"sample.ARW"}, {"film":"kodak_portra_400"}, {"capture":"editor.png"},
  {"resize":[800,600]}, {"capture":"narrow.png"}, {"export":"exported"}, {"quit":true}
]
```

From that directory, launch the release with the test directory as a Finder open event.

```sh
open -n --env DAPPLE_AUTOMATION_DIR="$PWD" --env DAPPLE_ENGINE_LOG=1 \
  --stderr "$PWD/app.log" -a /absolute/path/to/Dapple.app "$PWD"
```

The runner enables the test channel only on this launch. The Finder event grants sandbox access. The script supplies the folder selection and a temporary security-scoped export bookmark and uses the normal importer, editor and JPEG exporter. The saved export-folder preference stays available for future interactive launches. PNG captures use the app's window ID. If WindowServer denies capture or supplies a blank image, Flutter captures its content at the display scale and composites the presenter's completed Metal texture in place. The log identifies the capture method. This works without giving the SSH session screen recording or accessibility permissions.
