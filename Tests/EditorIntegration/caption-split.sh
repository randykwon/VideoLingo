#!/bin/bash
# 진짜 편집용 모델로 긴 자막 나누기를 확인합니다. 사용법: caption-split.sh 모델.gguf [llama-server 경로] [포트]
# CHECK=PictureDirection을 주면 대사에 맞는 그림 고르기를 확인합니다. 시험용 서버를 따로 켜고 끝나면 끕니다.
set -euo pipefail
cd "$(dirname "$0")"
check="${CHECK:-CaptionSplit}"; model="$1"; server="${2:-/Applications/VAutoLang.app/Contents/Resources/ManagedRuntime/llama-server}"; port="${3:-18999}"
d="${DEBUG_PRODUCTS:-$PWD/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d); pid=""
trap '[[ -n "$pid" ]] && kill "$pid" 2>/dev/null; rm -rf "$scratch"' EXIT
if curl -s "http://127.0.0.1:$port/health" > /dev/null; then echo "포트 $port를 다른 서버가 쓰고 있습니다."; exit 3; fi
"$server" -m "$model" --host 127.0.0.1 --port "$port" -c "${CTX:-16384}" -ngl 99 -t 4 --parallel 1 --reasoning off > "$scratch/server.log" 2>&1 & pid=$!
swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
    -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
    -framework VideoLingoCore "$app/VAutoLang.debug.dylib" "$check.swift" -o "$scratch/$check"
for _ in $(seq 800); do
    curl -s "http://127.0.0.1:$port/health" | grep -q '"ok"' && break
    kill -0 "$pid" 2>/dev/null || { tail -5 "$scratch/server.log"; exit 3; }
    sleep 0.5
done
"$scratch/$check" "http://127.0.0.1:$port/v1" 2>/dev/null
