#!/usr/bin/env bash
# Qwen 4(35B-A3B)를 이 폴더의 qwen4/ 에 받고, 이 컴퓨터에서 쓸 만한지 시험 번역까지 합니다.
# 지금 켜져 있는 번역 서버는 건드리지 않습니다. 실패하면 하던 대로 계속 쓸 수 있습니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "✗ $1" >&2; exit 1; }

engine=b13681
engine_url="${QWEN4_ENGINE_URL:-https://github.com/ggml-org/llama.cpp/releases/download/$engine/llama-$engine-bin-macos-arm64.tar.gz}"
engine_sum="${QWEN4_ENGINE_SHA256:-7394369cf68fb72757fe7308c6a0546b1f764e6f152010f68e0888e8ee02f1fd}"
model_url="${QWEN4_MODEL_URL:-https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/3260a77d6f04ad2a5b227b1915b6a1d148140fad/UD-IQ3_XXS}"
# 이름 · 바이트 · SHA-256
files="${QWEN4_FILES:-Qwen4-35B-A3B-UD-IQ3_XXS-00001-of-00002.gguf 17214963808 baf836c679dd4613b4a91948a70e9aa7ca7ce4f5195083f9e46b60b6c0cd9f30
Qwen4-35B-A3B-UD-IQ3_XXS-00002-of-00002.gguf 11520258240 419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4}"

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail "Qwen 4는 Apple Silicon Mac에만 설치할 수 있습니다."
ram=$(( $(sysctl -n hw.memsize) / 1073741824 ))
(( ram >= ${QWEN4_MIN_RAM_GB:-32} )) || fail "Qwen 4에는 메모리 32GB 이상이 필요합니다. 이 Mac은 ${ram}GB입니다."
[[ -x .venv/bin/python ]] || fail "이 컴퓨터에 번역 서버를 먼저 설치한 뒤 Qwen 4를 설치하세요."
mkdir -p qwen4/model
total=0; have=0
while read -r name size sum; do
  total=$((total + size))
  for f in "qwen4/model/$name" "qwen4/model/$name.part"; do [[ ! -f "$f" ]] || have=$((have + $(stat -f %z "$f"))); done
done <<< "$files"
free=$(( $(df -k qwen4 | awk 'END {print $4}') * 1024 ))
(( free > total - have + 5000000000 )) || fail "디스크 여유 공간이 부족합니다. $(( (total - have + 5000000000) / 1000000000 ))GB가 필요합니다."
matches() { [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]]; }
gb() { awk -v a="$1" 'BEGIN {printf "%.1f", a / 1e9}'; }

if [[ "$(cat qwen4/engine/version 2>/dev/null)" != "$engine" ]]; then
  echo "==> Qwen 4 엔진 내려받는 중"
  rm -rf qwen4/engine.new; mkdir qwen4/engine.new
  curl -fsSL --retry 3 "$engine_url" -o qwen4/engine.tar.gz || fail "Qwen 4 엔진을 받지 못했습니다. 인터넷 연결을 확인하세요."
  matches qwen4/engine.tar.gz "$engine_sum" || fail "받은 Qwen 4 엔진이 손상되었습니다. 다시 시도하세요."
  tar -xzf qwen4/engine.tar.gz -C qwen4/engine.new --strip-components 1; rm -f qwen4/engine.tar.gz
  qwen4/engine.new/llama-server --version >/dev/null 2>&1 || fail "이 Mac의 macOS에서 Qwen 4 엔진이 실행되지 않습니다. macOS를 업데이트하세요."
  echo "$engine" > qwen4/engine.new/version
  rm -rf qwen4/engine; mv qwen4/engine.new qwen4/engine
fi

done_bytes=0
while read -r name size sum <&3; do
  target="qwen4/model/$name"
  if [[ ! -f "$target" ]]; then
    tries=0
    until [[ -f "$target.part" && "$(stat -f %z "$target.part")" -ge "$size" ]]; do
      (( tries++ < 20 )) || fail "Qwen 4 모델을 다 받지 못했습니다. 다시 시도하면 이어서 받습니다."
      # 끊기면 받은 곳부터 이어서 받습니다.
      curl -fsSL -C - --speed-limit 1000 --speed-time 60 "$model_url/$name" -o "$target.part" & pid=$!
      trap 'kill $pid 2>/dev/null || true' EXIT
      while kill -0 $pid 2>/dev/null; do
        echo "==> Qwen 4 모델 내려받는 중 $(gb $((done_bytes + $(stat -f %z "$target.part" 2>/dev/null || echo 0))))/$(gb $total)GB"
        sleep 3
      done
      wait $pid || sleep 3
      trap - EXIT
    done
    echo "==> Qwen 4 모델 확인하는 중"
    if ! matches "$target.part" "$sum"; then rm -f "$target.part"; fail "받은 Qwen 4 모델이 손상되었습니다. 다시 시도하세요."; fi
    mv "$target.part" "$target"
  fi
  done_bytes=$((done_bytes + size))
done 3<<< "$files"

# 이미 Qwen 4로 도는 서버가 있으면 메모리에 두 번 올리지 않습니다.
if grep -q '^VAUTOLANG_LLM=qwen4' .env 2>/dev/null; then exit 0; fi
echo "==> Qwen 4 시험 번역 중"
.venv/bin/python qwen4_server.py --check
