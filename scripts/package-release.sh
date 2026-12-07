#!/usr/bin/env bash
set -euo pipefail

# Builds an ad-hoc signed Release bundle of Ledge and packages it into
# dist/Ledge-<version>.zip and a styled HiDPI dist/Ledge-<version>.dmg
# for GitHub Releases.
#
# Usage:
#   ./scripts/package-release.sh                 # full Release build using MARKETING_VERSION
#   ./scripts/package-release.sh 1.0.4           # full Release build with explicit version label
#   ./scripts/package-release.sh --repackage     # repackage existing Release/Ledge.app into zip + dmg

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

PROJECT="Ledge.xcodeproj"
SCHEME="Ledge"
CONFIGURATION="Release"
DERIVED_DATA="${REPO_ROOT}/build/release-derived-data"
DIST_DIR="${REPO_ROOT}/dist"

REPACKAGE_ONLY=false
VERSION=""

for arg in "$@"; do
    case "${arg}" in
        --repackage)
            REPACKAGE_ONLY=true
            ;;
        *)
            if [[ -z "${VERSION}" ]]; then
                VERSION="${arg}"
            fi
            ;;
    esac
done

if [[ -z "${VERSION}" ]]; then
    VERSION="$(xcodebuild -project "${PROJECT}" -scheme "${SCHEME}" -configuration "${CONFIGURATION}" -showBuildSettings 2>/dev/null \
        | awk -F' = ' '/MARKETING_VERSION = / { print $2; exit }')"
    VERSION="${VERSION:-1.0.0}"
fi

APP_PATH="${DERIVED_DATA}/Build/Products/${CONFIGURATION}/Ledge.app"

if [[ "${REPACKAGE_ONLY}" == false ]]; then
    echo "==> Building ${SCHEME} (${CONFIGURATION}) v${VERSION}..."
    rm -rf "${DERIVED_DATA}"
    xcodebuild \
        -project "${PROJECT}" \
        -scheme "${SCHEME}" \
        -configuration "${CONFIGURATION}" \
        -derivedDataPath "${DERIVED_DATA}" \
        CODE_SIGN_IDENTITY="-" \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_STYLE=Manual \
        build
fi

if [[ ! -d "${APP_PATH}" ]]; then
    echo "Error: Expected app bundle not found at ${APP_PATH}" >&2
    exit 1
fi

echo "==> Ad-hoc signing ${APP_PATH}..."
codesign --force --deep --sign - "${APP_PATH}"
codesign --verify --deep --strict "${APP_PATH}"

mkdir -p "${DIST_DIR}"
ZIP_PATH="${DIST_DIR}/Ledge-${VERSION}.zip"
DMG_PATH="${DIST_DIR}/Ledge-${VERSION}.dmg"
SHA_PATH="${DIST_DIR}/Ledge-${VERSION}.sha256"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ledge-dmg-work.XXXXXX")"
STAGING_DIR="${WORK_DIR}/staging"
RW_DMG_PATH="${WORK_DIR}/Ledge-${VERSION}-rw.dmg"
MOUNT_DIR=""
DEVICE=""

cleanup() {
    if [[ -n "${DEVICE}" ]]; then
        hdiutil detach "${DEVICE}" -quiet >/dev/null 2>&1 || hdiutil detach "${DEVICE}" -force -quiet >/dev/null 2>&1 || true
    fi
    rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

echo "==> Packaging ${ZIP_PATH}..."
rm -f "${ZIP_PATH}" "${DMG_PATH}" "${SHA_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "${ZIP_PATH}"

echo "==> Preparing styled DMG staging directory..."
mkdir -p "${STAGING_DIR}/.background"
cp -R "${APP_PATH}" "${STAGING_DIR}/"
ln -s /Applications "${STAGING_DIR}/Applications"

echo "==> Rendering HiDPI DMG background artwork..."
swift "${SCRIPT_DIR}/render-dmg-background.swift" "${STAGING_DIR}/.background/dmg-background.tiff" "${VERSION}"

echo "==> Creating temporary read-write DMG..."
hdiutil create \
    -volname "Ledge ${VERSION}" \
    -srcfolder "${STAGING_DIR}" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -ov \
    "${RW_DMG_PATH}" >/dev/null

echo "==> Mounting read-write DMG to configure Finder installer layout..."
ATTACH_OUTPUT="$(hdiutil attach -readwrite -noverify -noautoopen "${RW_DMG_PATH}")"
DEVICE="$(echo "${ATTACH_OUTPUT}" | awk '/^\/dev\// { print $1; exit }')"
MOUNT_DIR="$(echo "${ATTACH_OUTPUT}" | awk -F'\t' '/\/Volumes\// { print $NF; exit }')"

if [[ -z "${DEVICE}" || -z "${MOUNT_DIR}" ]]; then
    echo "Error: Failed to mount ${RW_DMG_PATH}" >&2
    exit 1
fi

SETFILE_BIN="$(xcrun -f SetFile 2>/dev/null || true)"
chflags hidden "${MOUNT_DIR}/.background" || true
if [[ -n "${SETFILE_BIN}" ]]; then
    "${SETFILE_BIN}" -a V "${MOUNT_DIR}/.background" || true
fi

APP_ICON_ICNS="${APP_PATH}/Contents/Resources/AppIcon.icns"
if [[ -f "${APP_ICON_ICNS}" ]]; then
    cp "${APP_ICON_ICNS}" "${MOUNT_DIR}/.VolumeIcon.icns"
    chflags hidden "${MOUNT_DIR}/.VolumeIcon.icns" || true
    if [[ -n "${SETFILE_BIN}" ]]; then
        "${SETFILE_BIN}" -a V "${MOUNT_DIR}/.VolumeIcon.icns" || true
    fi
fi

MOUNT_NAME="$(basename "${MOUNT_DIR}")"

# Configure Finder window size, hidden chrome, Retina background, and centered left-to-right icons.
# Also tuck hidden metadata items well below the 640x400 viewport so they never overlap the
# installer artwork even when Finder's "Show Hidden Files" (Cmd+Shift+.) is enabled.
osascript <<APPLESCRIPT
tell application "Finder"
    set targetDisk to disk "${MOUNT_NAME}"
    tell targetDisk
        open
        delay 0.6
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {160, 120, 800, 548}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 112
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:dmg-background.tiff"
        set position of item "Ledge.app" of container window to {173, 186}
        set position of item "Applications" of container window to {467, 186}
        try
            set position of item ".background" of container window to {200, 700}
        end try
        try
            set position of item ".VolumeIcon.icns" of container window to {360, 700}
        end try
        close
        open
        delay 0.6
        set the bounds of container window to {160, 120, 800, 548}
        try
            set position of item ".background" of container window to {200, 700}
        end try
        try
            set position of item ".VolumeIcon.icns" of container window to {360, 700}
        end try
        update without registering applications
        delay 1.0
        close
    end tell
end tell
APPLESCRIPT

# Ensure .VolumeIcon.icns is present, hidden, and enabled as the custom volume icon after Finder closes
# (Finder can strip .VolumeIcon.icns during layout while preserving its .DS_Store Iloc position).
if [[ -f "${APP_ICON_ICNS}" ]]; then
    cp "${APP_ICON_ICNS}" "${MOUNT_DIR}/.VolumeIcon.icns"
    chflags hidden "${MOUNT_DIR}/.VolumeIcon.icns" || true
    if [[ -n "${SETFILE_BIN}" ]]; then
        "${SETFILE_BIN}" -a V "${MOUNT_DIR}/.VolumeIcon.icns" || true
        "${SETFILE_BIN}" -a C "${MOUNT_DIR}" || true
    fi
fi

# Clean up any Finder/Spotlight temp files and flush .DS_Store to disk before detaching.
rm -rf "${MOUNT_DIR}/.fseventsd" "${MOUNT_DIR}/.Trashes" 2>/dev/null || true
sync
sleep 1

echo "==> Detaching temporary DMG..."
if ! hdiutil detach "${DEVICE}" -quiet; then
    sleep 2
    hdiutil detach "${DEVICE}" -force -quiet
fi
DEVICE=""

echo "==> Compressing final DMG ${DMG_PATH}..."
hdiutil convert "${RW_DMG_PATH}" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "${DMG_PATH}" >/dev/null

echo "==> Writing SHA-256 checksums to ${SHA_PATH}..."
(cd "${DIST_DIR}" && shasum -a 256 "Ledge-${VERSION}.dmg" "Ledge-${VERSION}.zip" > "${SHA_PATH}")

echo ""
echo "Release packages ready:"
echo "  ${DMG_PATH}"
echo "  ${ZIP_PATH}"
echo "  ${SHA_PATH}"
echo ""
echo "Next steps to publish on GitHub:"
echo "  git tag -a v${VERSION} -m \"Ledge v${VERSION}\""
echo "  git push origin v${VERSION}"
echo "  gh release create v${VERSION} \"${DMG_PATH}\" \"${ZIP_PATH}\" \"${SHA_PATH}\" --title \"Ledge v${VERSION}\" --generate-notes"
