#!/bin/zsh

set -euo pipefail

PROJECT_ROOT="${0:A:h:h}"
DERIVED_DATA="${PROJECT_ROOT}/.build"
APP_BUNDLE="${PROJECT_ROOT}/dist/Argus.app"
SIGN_IDENTITY="${CODE_SIGN_IDENTITY:--}"

build_options=(
    -project "${PROJECT_ROOT}/Metrics.xcodeproj"
    -scheme Metrics
    -configuration Release
    -destination "generic/platform=macOS"
    -derivedDataPath "${DERIVED_DATA}"
    CODE_SIGNING_ALLOWED=YES
    CODE_SIGN_IDENTITY="${SIGN_IDENTITY}"
)

if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    xcodebuild "${build_options[@]}" ENABLE_HARDENED_RUNTIME=NO build
    BUILT_APP="${DERIVED_DATA}/Build/Products/Release/Argus.app"
else
    : "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM to the Apple Developer team ID}"
    EXPORT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/argus-export.XXXXXX")"
    trap 'rm -rf "${EXPORT_ROOT}"' EXIT

    # Developer ID export re-signs the embedded Sparkle helpers as well as Argus.
    xcodebuild "${build_options[@]}" \
        -archivePath "${EXPORT_ROOT}/Argus.xcarchive" \
        CODE_SIGN_STYLE=Manual \
        DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" \
        ENABLE_HARDENED_RUNTIME=YES \
        OTHER_CODE_SIGN_FLAGS=--timestamp \
        archive

    EXPORT_OPTIONS="${EXPORT_ROOT}/ExportOptions.plist"
    plutil -create xml1 "${EXPORT_OPTIONS}"
    plutil -insert method -string developer-id "${EXPORT_OPTIONS}"
    plutil -insert signingStyle -string manual "${EXPORT_OPTIONS}"
    plutil -insert signingCertificate -string "${SIGN_IDENTITY}" "${EXPORT_OPTIONS}"
    plutil -insert teamID -string "${DEVELOPMENT_TEAM}" "${EXPORT_OPTIONS}"
    xcodebuild -exportArchive \
        -archivePath "${EXPORT_ROOT}/Argus.xcarchive" \
        -exportPath "${EXPORT_ROOT}/Exported" \
        -exportOptionsPlist "${EXPORT_OPTIONS}"
    BUILT_APP="${EXPORT_ROOT}/Exported/Argus.app"
fi

rm -rf "${APP_BUNDLE}" "${PROJECT_ROOT}/dist/Metrics.app"
mkdir -p "${PROJECT_ROOT}/dist"
ditto "${BUILT_APP}" "${APP_BUNDLE}"

codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"
echo "Built ${APP_BUNDLE}"
