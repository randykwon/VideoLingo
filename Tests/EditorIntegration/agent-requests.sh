#!/bin/bash
# 실제 모델로 편집 요청을 채점합니다. 사용법: agent-requests.sh 모델.gguf [llama-server 경로] [포트]
# SET=base,practice,fresh,complex로 문장 묶음을, ONLY="자막|흑백"으로 문장을 고릅니다. fresh는 고치는 동안 보지 않는 문장입니다.
# 시험용 서버를 따로 켜고 끝나면 끕니다. 틀림이 MAX_WRONG(기본 2)보다 많으면 실패합니다. 메모리가 모자라 서버 오류가 나면 CTX=20480처럼 줄이세요.
set -euo pipefail
cd "$(dirname "$0")"
model="$1"; server="${2:-/Applications/VAutoLang.app/Contents/Resources/ManagedRuntime/llama-server}"; port="${3:-18999}"
d="${DEBUG_PRODUCTS:-$PWD/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d); pid=""
trap '[[ -n "$pid" ]] && kill "$pid" 2>/dev/null; rm -rf "$scratch"' EXIT
if curl -s "http://127.0.0.1:$port/health" > /dev/null; then echo "포트 $port를 다른 서버가 쓰고 있습니다."; exit 3; fi
"$server" -m "$model" --host 127.0.0.1 --port "$port" -c "${CTX:-32768}" -ngl 99 -t 4 --parallel 2 --reasoning off > "$scratch/server.log" 2>&1 & pid=$!
ffmpeg -v error -f lavfi -i testsrc2=duration=60:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=60 -c:v libx264 -preset ultrafast -c:a aac "$scratch/trip.mp4"
swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
    -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
    -framework VideoLingoCore "$app/VAutoLang.debug.dylib" AgentRequests.swift AgentPhrases.swift -o "$scratch/AgentRequests"
# 느린 외장 드라이브의 큰 모델은 처음 읽는 데 몇 분 걸립니다.
for _ in $(seq 800); do
    curl -s "http://127.0.0.1:$port/health" | grep -q '"ok"' && break
    kill -0 "$pid" 2>/dev/null || { tail -5 "$scratch/server.log"; exit 3; }
    sleep 0.5
done
curl -s "http://127.0.0.1:$port/health" | grep -q '"ok"' || { echo "모델 서버가 준비되지 않았습니다."; exit 3; }
for part in 0 1; do
    "$scratch/AgentRequests" "$scratch/trip.mp4" "http://127.0.0.1:$port/v1" $part 2 -editor.backgroundSheets YES -editChat.speakReplies NO \
        > "$scratch/$part.txt" 2>/dev/null & jobs[$part]=$!
done
wait "${jobs[0]}" "${jobs[1]}" || true
cat "$scratch/0.txt" "$scratch/1.txt" | grep -v '^SCORE'
cat "$scratch/0.txt" "$scratch/1.txt" | awk -v max="${MAX_WRONG:-2}" '/^SCORE/ {a+=$2; b+=$3; c+=$4; n++} END {printf "맞음 %d · 멈춤 %d · 틀림 %d\n", a, b, c; exit (n != 2 || c > max)}'
