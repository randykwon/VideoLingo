#!/bin/zsh
# 인자는 xcodebuild에 그대로 넘깁니다. 예: scripts/build_app.sh ARCHS=arm64
set -euo pipefail

cd "${0:A:h}/.."

# 서명이 빌드마다 달라지면 macOS가 새 버전을 다른 앱으로 보고 폴더 허용을 다시 묻습니다.
# 늘 같은 인증서로 서명하려면: git config vautolang.signIdentity "<인증서 이름>"
SIGN_IDENTITY="${SIGN_IDENTITY:-$(git config --get vautolang.signIdentity || true)}"
if [[ -n "$SIGN_IDENTITY" && "$SIGN_IDENTITY" != "-" ]]; then
  security find-identity -v -p codesigning | grep -qF "\"$SIGN_IDENTITY\"" \
    || { print -u2 -- "error: 서명 인증서를 찾을 수 없습니다: $SIGN_IDENTITY"; exit 1; }
else
  SIGN_IDENTITY="-"
  print -- "warning: 임시 서명이라 설치할 때마다 폴더 허용을 다시 묻습니다."
fi

xcodegen generate
xcodebuild \
  -project VideoLingo.xcodeproj \
  -scheme VideoLingo \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath .build/DerivedData \
  "CODE_SIGN_IDENTITY=$SIGN_IDENTITY" \
  DEVELOPMENT_TEAM= \
  CODE_SIGN_STYLE=Manual \
  "$@" build

echo "Built: $PWD/.build/DerivedData/Build/Products/Release/VAutoLang.app"

