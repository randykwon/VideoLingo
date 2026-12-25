#!/bin/bash
# 실제 모델로 편집 요청을 채점합니다. 사용법: agent-requests.sh 모델.gguf [llama-server 경로] [포트]
# SET=base,practice,fresh,complex,compound,mixed로 문장 묶음을, ONLY="자막|흑백"으로 문장을 고릅니다. fresh와 compound와 mixed는 고치는 동안 보지 않는 문장입니다.
# PARTS=1이면 한 번에 하나씩 보내 실제 앱과 같은 시간을 잽니다(기본 2는 둘씩 보내 빨리 끝나지만 문장당 시간은 길게 나옵니다).
# CREW=YES면 총괄·담당 구조(EditAgentOrchestrator)로 채점합니다. 기본은 지금 구조입니다.
# 시험용 서버를 따로 켜고 끝나면 끕니다. 틀림이 MAX_WRONG(기본 2)보다 많으면 실패합니다. 메모리가 모자라 서버 오류가 나면 CTX=20480처럼 줄이세요.
set -euo pipefail
cd "$(dirname "$0")"
parts="${PARTS:-2}"; model="$1"; server="${2:-/Applications/VAutoLang.app/Contents/Resources/ManagedRuntime/llama-server}"; port="${3:-18999}"
d="${DEBUG_PRODUCTS:-$PWD/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d); pid=""
trap '[[ -n "$pid" ]] && kill "$pid" 2>/dev/null; rm -rf "$scratch"' EXIT
if curl -s "http://127.0.0.1:$port/health" > /dev/null; then echo "포트 $port를 다른 서버가 쓰고 있습니다."; exit 3; fi
"$server" -m "$model" --host 127.0.0.1 --port "$port" -c "${CTX:-32768}" -ngl 99 -t 4 --parallel "$parts" --reasoning off > "$scratch/server.log" 2>&1 & pid=$!
ffmpeg -v error -f lavfi -i testsrc2=duration=60:size=320x180:rate=24 -f lavfi -i sine=frequency=440:duration=60 -c:v libx264 -preset ultrafast -c:a aac "$scratch/trip.mp4"
swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
    -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
    -framework VideoLingoCore "$app/VAutoLang.debug.dylib" AgentRequests.swift AgentPhrases.swift AgentCompound.swift AgentMixed.swift -o "$scratch/AgentRequests"
# 느린 외장 드라이브의 큰 모델은 처음 읽는 데 몇 분 걸립니다.
for _ in $(seq 800); do
    curl -s "http://127.0.0.1:$port/health" | grep -q '"ok"' && break
    kill -0 "$pid" 2>/dev/null || { tail -5 "$scratch/server.log"; exit 3; }
    sleep 0.5
done
curl -s "http://127.0.0.1:$port/health" | grep -q '"ok"' || { echo "모델 서버가 준비되지 않았습니다."; exit 3; }
for ((part = 0; part < parts; part++)); do
    "$scratch/AgentRequests" "$scratch/trip.mp4" "http://127.0.0.1:$port/v1" $part $parts -editor.backgroundSheets YES -editChat.speakReplies NO -editChat.orchestrator "${CREW:-NO}" \
        > "$scratch/$part.txt" 2>/dev/null & jobs[$part]=$!
done
wait "${jobs[@]}" || true
cat "$scratch"/[0-9].txt | grep -v '^SCORE'
cat "$scratch"/[0-9].txt | awk -v max="${MAX_WRONG:-2}" -v parts="$parts" '/^SCORE/ {a+=$2; b+=$3; c+=$4; s+=$5; m+=$6; n++} END {t=a+b+c; printf "맞음 %d · 멈춤 %d · 틀림 %d · 문장당 %.1f초 · 모델 %.1f번\n", a, b, c, t ? s/t : 0, t ? m/t : 0; exit (n != parts || c > max)}'
