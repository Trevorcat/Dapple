#!/usr/bin/env bash
# Import a native arm64 engine build into the Flutter runner, as for the iOS xcframework.
# Run in the same shell as flutter build macos. Extra arguments are passed to CMake.
set -euo pipefail
src="$(cd "$(dirname "$0")/../.." && pwd)"
build="${DAPPLE_NATIVE_BUILD_DIR:-$src/build/macos-engine}"
cmake -S "$src" -B "$build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_PROJECT_INCLUDE="$src/cmake/apple_framework.cmake" \
  -DDAPPLE_GPU=ON -DDAPPLE_AI=OFF -DDAPPLE_WITH_OPENCV=OFF "$@"
cmake --build "$build" --target dapple
dest="$src/app/macos/Flutter/ephemeral/Dapple"
mkdir -p "$dest"
cp "$build/bin/libdapple.dylib" "$dest/"
install_name_tool -id @rpath/libdapple.dylib "$dest/libdapple.dylib"
