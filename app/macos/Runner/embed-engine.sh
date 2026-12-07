#!/bin/bash
set -eu
src="$PROJECT_DIR/Flutter/ephemeral/Dapple/libdapple.dylib"
dest="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH/libdapple.dylib"
cp "$src" "$dest"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$dest"
