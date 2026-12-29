#!/usr/bin/env bash
# 编译并安装 Halo 系统设置面板（~/Library/PreferencePanes/Halo.prefPane）。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="$HERE/build/Halo.prefPane"
DEST="$HOME/Library/PreferencePanes/Halo.prefPane"
BIN="$OUT/Contents/MacOS/HaloPrefPane"
MIN_VERSION="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
ARCH="${ARCH:-$(uname -m)}"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    IDENTITY="$CODESIGN_IDENTITY"
elif security find-identity -p codesigning 2>/dev/null | grep -q '"Halo Local Signer"'; then
    IDENTITY="Halo Local Signer"
else
    IDENTITY="-"
fi

rm -rf "$HERE/build"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

echo "→ 编译 HaloPrefPane ($ARCH, macOS $MIN_VERSION+)"
xcrun swiftc \
    -O \
    -parse-as-library \
    -emit-library \
    -Xlinker -bundle \
    -module-name HaloPrefPane \
    -target "$ARCH-apple-macos$MIN_VERSION" \
    -sdk "$SDK" \
    -framework Foundation \
    -framework AppKit \
    -framework PreferencePanes \
    -o "$BIN" \
    "$HERE/Sources/HaloPrefPane.swift"

cp "$HERE/Info.plist" "$OUT/Contents/Info.plist"
if [ -f "$ROOT/src-tauri/icons/icon.icns" ]; then
    cp "$ROOT/src-tauri/icons/icon.icns" "$OUT/Contents/Resources/Halo.icns"
fi

echo "→ 签名 Halo.prefPane ($IDENTITY)"
# 与主包一致开 hardened runtime，否则主进程 Library Validation 会拒载 prefPane 代码；
# --timestamp 需要真实证书 + 联网 TSA，ad-hoc/本地证书时跳过。
SIGN_ARGS=(--force --options runtime --sign "$IDENTITY")
case "$IDENTITY" in
    "Developer ID Application:"*) SIGN_ARGS+=(--timestamp) ;;
esac
codesign "${SIGN_ARGS[@]}" "$OUT"
codesign --verify --deep --strict "$OUT"

if [ "${1:-}" = "--build-only" ]; then
    echo "✓ 产物：$OUT"
    exit 0
fi

mkdir -p "$(dirname "$DEST")"
rm -rf "$DEST"
ditto "$OUT" "$DEST"
xattr -cr "$DEST" 2>/dev/null || true
rm -rf "$HERE/build"

echo "✓ 已安装系统设置面板：$DEST"
