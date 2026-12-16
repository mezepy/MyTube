#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
rm -rf build MyTube.ipa
xcodebuild -project MyTube.xcodeproj -scheme MyTube -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
mkdir -p build/Payload
cp -R build/Build/Products/Release-iphoneos/MyTube.app build/Payload/
(cd build && zip -qry ../MyTube.ipa Payload)
echo "Готово: $(pwd)/MyTube.ipa"
