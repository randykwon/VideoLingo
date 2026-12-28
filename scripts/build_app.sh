#!/bin/zsh
# 인자는 xcodebuild에 그대로 넘깁니다. 예: scripts/build_app.sh ARCHS=arm64
set -euo pipefail

cd "${0:A:h}/.."
xcodegen generate
xcodebuild \
  -project VideoLingo.xcodeproj \
  -scheme VideoLingo \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath .build/DerivedData \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  CODE_SIGN_STYLE=Manual \
  "$@" build

echo "Built: $PWD/.build/DerivedData/Build/Products/Release/VAutoLang.app"

