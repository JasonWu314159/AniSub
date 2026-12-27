#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="AniSub"
APP_BUNDLE="${ROOT_DIR}/${APP_NAME}.app"
STAGING_BUNDLE="/tmp/${APP_NAME}.app"
CONFIG="${1:-release}"

echo "==> Building ${APP_NAME} (${CONFIG})..."
cd "${ROOT_DIR}"

mkdir -p /tmp/anisub-modcache /tmp/anisub-build /tmp/anisub-spmcache /tmp/anisub-spmcfg /tmp/anisub-spmsec

CLANG_MODULE_CACHE_PATH=/tmp/anisub-modcache \
swift build -c "${CONFIG}" \
    --disable-sandbox \
    --scratch-path /tmp/anisub-build \
    --cache-path /tmp/anisub-spmcache \
    --config-path /tmp/anisub-spmcfg \
    --security-path /tmp/anisub-spmsec \
    -Xswiftc -module-cache-path -Xswiftc /tmp/anisub-modcache

BIN_PATH="$(CLANG_MODULE_CACHE_PATH=/tmp/anisub-modcache swift build -c "${CONFIG}" --disable-sandbox --scratch-path /tmp/anisub-build --cache-path /tmp/anisub-spmcache --config-path /tmp/anisub-spmcfg --security-path /tmp/anisub-spmsec --show-bin-path)/${APP_NAME}"
if [[ ! -f "${BIN_PATH}" ]]; then
    echo "Error: Built binary not found at ${BIN_PATH}"
    exit 1
fi

echo "==> Generating AppIcon.icns..."
swift -module-cache-path /tmp/anisub-modcache "${ROOT_DIR}/Scripts/generate_icon.swift" "/tmp/AniSubIcon.icns"

echo "==> Staging & Signing ${APP_NAME}.app..."
rm -rf "${STAGING_BUNDLE}"
mkdir -p "${STAGING_BUNDLE}/Contents/MacOS"
mkdir -p "${STAGING_BUNDLE}/Contents/Resources"

cp -X "${BIN_PATH}" "${STAGING_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp -X "${ROOT_DIR}/Resources/Info.plist" "${STAGING_BUNDLE}/Contents/Info.plist"
cp -X "/tmp/AniSubIcon.icns" "${STAGING_BUNDLE}/Contents/Resources/AppIcon.icns"
chmod +x "${STAGING_BUNDLE}/Contents/MacOS/${APP_NAME}"

xattr -cr "${STAGING_BUNDLE}"
codesign --force --deep --sign - \
    --entitlements "${ROOT_DIR}/Resources/AniSub.entitlements" \
    "${STAGING_BUNDLE}"

echo "==> Verifying code signature..."
codesign --verify --deep --strict --verbose=2 "${STAGING_BUNDLE}"

echo "==> Installing to ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
cp -R -X "${STAGING_BUNDLE}" "${APP_BUNDLE}"
xattr -d com.apple.FinderInfo "${APP_BUNDLE}" 2>/dev/null || true

echo "==> Done! App bundle ready at:"
echo "    ${APP_BUNDLE}"
