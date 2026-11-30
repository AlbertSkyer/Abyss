#!/bin/sh
# Builds the browser native messaging host (host.c) into the app's Contents/MacOS and
# signs it as the app is: run by Xcode, a build phase of Runner's.
set -e
src="$PROJECT_DIR/BrowserBridge/host.c"
host_name="${APP_BROWSER_HOST:-baocode-browser-host}"
socket_name="${APP_BROWSER_SOCKET:-baocode-browser.sock}"
out="$TARGET_BUILD_DIR/$EXECUTABLE_FOLDER_PATH/$host_name"
arch_flags=""
for arch in $ARCHS; do arch_flags="$arch_flags -arch $arch"; done
xcrun clang -O2 -Wall -Wextra $arch_flags \
  -DBROWSER_SOCKET_NAME="\"$socket_name\"" \
  -mmacosx-version-min="$MACOSX_DEPLOYMENT_TARGET" -o "$out" "$src" -lproc
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
options=""
if [ "$ENABLE_HARDENED_RUNTIME" = "YES" ]; then options="--options runtime"; fi
codesign --force --sign "$identity" $options --timestamp=none "$out"
