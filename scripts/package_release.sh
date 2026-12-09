#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
DERIVED_ROOT="${HOME}/Library/Caches/HolyDividerReleaseDerived"

mkdir -p "${DIST_DIR}" "${DERIVED_ROOT}/macOS" "${DERIVED_ROOT}/iOS"
rm -rf "${DIST_DIR}/Payload" \
       "${DIST_DIR}/dmg_stage" \
       "${DIST_DIR}/HolyDivider-macOS-arm64.dmg" \
       "${DIST_DIR}/HolyDivider-macOS-arm64.zip" \
       "${DIST_DIR}/HolyDivider-iOS-unsigned.ipa"

echo "==> [1/4] Building HolyDivider for macOS (Release, arm64)..."
xcodebuild \
  -workspace "${ROOT_DIR}/HolyDivider.xcworkspace" \
  -scheme HolyDividerMac \
  -configuration Release \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "${DERIVED_ROOT}/macOS" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build | tail -n 15

MAC_APP="${DERIVED_ROOT}/macOS/Build/Products/Release/HolyDivider.app"
# 清理上游 onnxruntime.framework 中的冗余循环软链，避免用户在执行 xattr -cr 或严格验签时报错
rm -f "${MAC_APP}/Contents/Frameworks/onnxruntime.framework/Versions/A/A" \
      "${MAC_APP}/Contents/Frameworks/onnxruntime.framework/Versions/A/Resources/Resources"
codesign --force --deep --sign - "${MAC_APP}"

echo "==> [2/4] Packaging macOS .zip and .dmg..."
ditto -c -k --sequesterRsrc --keepParent "${MAC_APP}" "${DIST_DIR}/HolyDivider-macOS-arm64.zip"

mkdir -p "${DIST_DIR}/dmg_stage"
cp -R "${MAC_APP}" "${DIST_DIR}/dmg_stage/HolyDivider.app"
ln -s /Applications "${DIST_DIR}/dmg_stage/Applications"
hdiutil create \
  -volname "HolyDivider" \
  -srcfolder "${DIST_DIR}/dmg_stage" \
  -ov \
  -format UDZO \
  "${DIST_DIR}/HolyDivider-macOS-arm64.dmg"
rm -rf "${DIST_DIR}/dmg_stage"

echo "==> [3/4] Building HolyDivider for iOS (Release, arm64, unsigned for AltStore / Sideloadly)..."
xcodebuild \
  -workspace "${ROOT_DIR}/HolyDivider.xcworkspace" \
  -scheme HolyDivideriOS \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -derivedDataPath "${DERIVED_ROOT}/iOS" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  build | tail -n 15

IOS_APP="${DERIVED_ROOT}/iOS/Build/Products/Release-iphoneos/HolyDivider.app"

echo "==> [4/4] Packaging iOS unsigned .ipa..."
mkdir -p "${DIST_DIR}/Payload"
cp -R "${IOS_APP}" "${DIST_DIR}/Payload/HolyDivider.app"
(
  cd "${DIST_DIR}"
  zip -qry "${DIST_DIR}/HolyDivider-iOS-unsigned.ipa" Payload
)
rm -rf "${DIST_DIR}/Payload"

echo "==> Release packages ready in ${DIST_DIR}:"
ls -lh "${DIST_DIR}"
