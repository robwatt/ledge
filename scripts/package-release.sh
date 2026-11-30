#!/usr/bin/env bash
set -euo pipefail

# Builds an ad-hoc signed Release bundle of Ledge and packages it into
# dist/Ledge-<version>.zip and dist/Ledge-<version>.dmg for GitHub Releases.
#
# Usage:
#   ./scripts/package-release.sh          # uses MARKETING_VERSION from Ledge.xcodeproj
#   ./scripts/package-release.sh 1.0.0    # overrides version label

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

PROJECT="Ledge.xcodeproj"
SCHEME="Ledge"
CONFIGURATION="Release"
DERIVED_DATA="${REPO_ROOT}/build/release-derived-data"
DIST_DIR="${REPO_ROOT}/dist"

if [[ $# -ge 1 && -n "$1" ]]; then
    VERSION="$1"
else
    VERSION="$(xcodebuild -project "${PROJECT}" -scheme "${SCHEME}" -configuration "${CONFIGURATION}" -showBuildSettings 2>/dev/null \
        | awk -F' = ' '/MARKETING_VERSION = / { print $2; exit }')"
    VERSION="${VERSION:-1.0.0}"
fi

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

APP_PATH="${DERIVED_DATA}/Build/Products/${CONFIGURATION}/Ledge.app"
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
STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ledge-dmg-staging.XXXXXX")"

cleanup() {
    rm -rf "${STAGING_DIR}"
}
trap cleanup EXIT

echo "==> Packaging ${ZIP_PATH}..."
rm -f "${ZIP_PATH}" "${DMG_PATH}" "${SHA_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${APP_PATH}" "${ZIP_PATH}"

echo "==> Packaging ${DMG_PATH}..."
cp -R "${APP_PATH}" "${STAGING_DIR}/"
ln -s /Applications "${STAGING_DIR}/Applications"
hdiutil create \
    -volname "Ledge ${VERSION}" \
    -srcfolder "${STAGING_DIR}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}"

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
