#!/bin/bash
# 얼굴로 영상 찾기 정확도 채점. testability가 켜진 Debug 빌드가 필요합니다.
#   run.sh <영상 세트 폴더> [SFace.mlmodelc]     영상 세트는 make_videos.py로 만듭니다.
# 진짜 앱 설정과 모델을 건드리지 않도록 임시 홈에서 돌립니다. 모델을 주지 않으면 앱 기본 방식으로 잽니다.
# SPLITS="dev test", DUMP=<폴더>(특징값 저장)로 바꿀 수 있습니다.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
d="${DEBUG_PRODUCTS:-$here/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d); trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/home/Library/Application Support/VideoLingo/FaceModels"
[[ -n "${2:-}" ]] && cp -R "$2" "$scratch/home/Library/Application Support/VideoLingo/FaceModels/"
swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
    -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
    -framework VideoLingoCore "$app/VAutoLang.debug.dylib" "$here/Score.swift" -o "$scratch/score"
pids=()
for split in ${SPLITS:-test}; do
    CFFIXED_USER_HOME="$scratch/home" "$scratch/score" "$1/$split" ${DUMP:+"$DUMP"} > "$scratch/$split.txt" 2>&1 & pids+=($!)
done
code=0; for p in "${pids[@]}"; do wait "$p" || code=1; done
for split in ${SPLITS:-test}; do cat "$scratch/$split.txt"; done
exit $code
