#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

OUT_DIR="$ROOT_DIR/build/trollstore"
DERIVED_DATA="$ROOT_DIR/build/DerivedData_TrollStore"
ENTITLEMENTS="$ROOT_DIR/Reloc/TrollStore.entitlements"
TIPA_PATH="$ROOT_DIR/build/Reloc_TrollStore_iOS15.tipa"

command -v xcodegen >/dev/null || { echo "Error: xcodegen not found (brew install xcodegen)" >&2; exit 1; }
command -v ldid >/dev/null || { echo "Error: ldid not found (brew install ldid)" >&2; exit 1; }

echo "==> Generating Xcode project (iOS 15.0+ deployment target)..."
xcodegen generate

echo "==> Building Release iphoneos binary..."
xcodebuild build \
  -project Reloc.xcodeproj \
  -scheme Reloc \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  AD_HOC_CODE_SIGNING_ALLOWED=YES

APP_SRC="$DERIVED_DATA/Build/Products/Release-iphoneos/Reloc.app"
if [ ! -d "$APP_SRC" ]; then
  echo "Error: Built app not found at $APP_SRC" >&2
  exit 1
fi

echo "==> Staging Payload..."
rm -rf "$OUT_DIR" "$TIPA_PATH"
mkdir -p "$OUT_DIR/Payload"
ditto "$APP_SRC" "$OUT_DIR/Payload/Reloc.app"
rm -rf "$OUT_DIR/Payload/Reloc.app/_CodeSignature"

BIN_PATH="$OUT_DIR/Payload/Reloc.app/Reloc"

echo "==> Verifying iOS 15.8 dyld linkage (AppIntents must not be hard-linked)..."
if otool -L "$BIN_PATH" | grep -q "AppIntents.framework" && ! otool -l "$BIN_PATH" | awk '
  /cmd LC_LOAD_WEAK_DYLIB/ { weak=1 }
  /cmd LC_LOAD_DYLIB/ { weak=0 }
  /AppIntents\.framework/ { if (!weak) exit 1 }
'; then
  echo "Error: AppIntents.framework is hard-linked; it would crash on iOS 15.8!" >&2
  exit 1
fi

echo "==> Signing with ldid + TrollStore entitlements..."
ldid "-S$ENTITLEMENTS" "$BIN_PATH"

echo "==> Verifying embedded entitlements:"
ldid -e "$BIN_PATH"

echo "==> Packaging $TIPA_PATH ..."
(cd "$OUT_DIR" && zip -qr "$TIPA_PATH" Payload)

echo "==> Done! Output: $TIPA_PATH"
ls -lh "$TIPA_PATH"
