#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
umask 077
mode=${1:---public}
case "$mode" in
  --public)
    output=dist/public
    ;;
  *) printf 'Usage: bash build.sh [--public]\n' >&2; exit 2 ;;
esac
mkdir -p "$output" dist/clang-module-cache
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
LIBRARY="$output/DouyinReplyProbe.dylib"
xcrun clang -isysroot "$SDK" -target arm64-apple-ios14.0 \
  -dynamiclib -fobjc-arc -fmodules -fmodules-cache-path=dist/clang-module-cache -Wall -Wextra -Werror \
  -O2 -framework UIKit -framework Foundation -framework AVFoundation \
  -install_name "@rpath/${LIBRARY##*/}" \
  Sources/DouyinReplyProbe.m -o "$LIBRARY"
/usr/bin/codesign --force --sign - --timestamp=none "$LIBRARY"
/usr/bin/codesign --verify --strict "$LIBRARY"
/usr/bin/otool -L "$LIBRARY"
(cd "$output" && /usr/bin/shasum -a 256 DouyinReplyProbe.dylib > SHA256.txt)
