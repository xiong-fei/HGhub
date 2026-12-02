#!/usr/bin/env bash
# 在 macOS 上构建未签名 iOS IPA。
# 用法：bash scripts/build-ios-unsigned.sh <version>
#
# Tauri CLI 2.10.1 没有 `ios build --no-sign`。这里让
# `tauri ios build --open` 常驻（它提供 Xcode "Build Rust Code" 阶段需要的
# options server），再用 xcodebuild 以 CODE_SIGNING_ALLOWED=NO 编译，
# 最后 ad-hoc 签名并打成 Payload/*.ipa，交给 BariStore / Sideloadly 重签安装。
set -euo pipefail

VERSION="${1:?Usage: build-ios-unsigned.sh VERSION}"
ROOT="$(pwd)"
LOG="$ROOT/ios-build-session.log"
ADDR_FILE="$(node -p "require('os').tmpdir() + '/' + require('./src-tauri/tauri.conf.json').identifier + '-server-addr'")"
mkdir -p artifacts
rm -f "$ADDR_FILE"

pnpm tauri ios build --open --ci >"$LOG" 2>&1 &
SESSION_PID=$!
cleanup() {
  kill "$SESSION_PID" 2>/dev/null || true
  cat "$LOG"
}
trap cleanup EXIT

for ((attempt = 0; attempt < 240; attempt++)); do
  if ! kill -0 "$SESSION_PID" 2>/dev/null; then
    echo "Tauri build session exited before becoming ready" >&2
    exit 1
  fi
  if [[ -s "$ADDR_FILE" ]]; then
    break
  fi
  sleep 1
done
if [[ ! -s "$ADDR_FILE" ]]; then
  echo "Timed out waiting for the Tauri build options server" >&2
  exit 1
fi

PROJECT="$(cd src-tauri/gen/apple && ls -d *.xcodeproj | head -1)"
SCHEME="$(cd src-tauri/gen/apple && xcodebuild -list -project "$PROJECT" 2>/dev/null | awk '/Schemes:/{f=1;next} f&&NF{print $1;exit}')"
if [[ -z "$PROJECT" || -z "$SCHEME" ]]; then
  echo "Cannot resolve xcodeproj / scheme: '$PROJECT' / '$SCHEME'" >&2
  ls -la src-tauri/gen/apple >&2 || true
  exit 1
fi
echo "project=$PROJECT scheme=$SCHEME"

XCODE_TOOLCHAIN="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
test -d "$XCODE_TOOLCHAIN/usr/lib/swift/iphoneos"

xcodebuild build \
  -toolchain com.apple.dt.toolchain.XcodeDefault \
  -project "src-tauri/gen/apple/$PROJECT" \
  -scheme "$SCHEME" \
  -configuration release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$ROOT/build_output" \
  TOOLCHAIN_DIR="$XCODE_TOOLCHAIN" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""

APP_DIR="$ROOT/build_output/Build/Products/release-iphoneos"
APP="$(ls -d "$APP_DIR"/*.app 2>/dev/null | head -1)"
if [[ -z "$APP" ]]; then
  echo "No .app produced under $APP_DIR" >&2
  exit 1
fi
EXECUTABLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")
test -s "$APP/$EXECUTABLE"
file "$APP/$EXECUTABLE" | grep "Mach-O.*arm64"

# 清扩展属性并 ad-hoc 签名，保证 IPA 内有合法的 LC_CODE_SIGNATURE。
xattr -cr "$APP"
codesign --force --deep --sign - --timestamp=none "$APP"
codesign --verify --deep --strict "$APP"
otool -l "$APP/$EXECUTABLE" | grep -q "LC_CODE_SIGNATURE"

PACKAGE_DIR=$(mktemp -d)
mkdir -p "$PACKAGE_DIR/Payload"
cp -R "$APP" "$PACKAGE_DIR/Payload/"
xattr -cr "$PACKAGE_DIR/Payload"
IPA="$ROOT/artifacts/HGhub_${VERSION}_ios.ipa"
rm -f "$IPA"
(cd "$PACKAGE_DIR" && zip -qrX "$IPA" Payload)
unzip -tq "$IPA"
ls -lh "$IPA"
