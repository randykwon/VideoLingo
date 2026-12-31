#!/usr/bin/env bash
# 그림을 읽는 모델을 이 폴더의 vision/ 에 받고, 이 Mac에서 되는지 시험까지 합니다. 얼굴이 같은 사람인지 견줄 때 씁니다.
#   ./vision.sh gemma3-4b       Gemma 3 4B
#   ./vision.sh qwen3-vl-4b     Qwen3-VL 4B
# 지금 켜져 있는 번역 서버는 건드리지 않습니다. 실패하면 하던 대로 계속 쓸 수 있습니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "✗ $1" >&2; exit 1; }

name="${1:-}"
# 받을 파일: 저장할 이름 · 저장소의 이름 · 바이트 · SHA-256
case "$name" in
gemma3-4b)
url="${VISION_MODEL_URL:-https://huggingface.co/unsloth/gemma-3-4b-it-GGUF/resolve/5a3566e716d80f709ed7b79817eaf7733d2a1fce}"
files="model.gguf gemma-3-4b-it-Q4_K_M.gguf 2489894016 04a43a22e8d2003deda5acc262f68ec1005fa76c735a9962a8c77042a74a7d19
mmproj.gguf mmproj-F16.gguf 851251328 731199e016ec5f227b8293fef839899472e0ee4c51adf5f9e5cb66f6558fa142" ;;
qwen3-vl-4b)
url="${VISION_MODEL_URL:-https://huggingface.co/Qwen/Qwen3-VL-4B-Instruct-GGUF/resolve/1cd86afb9a95c410a6038ab3b40d8b578c892266}"
files="model.gguf Qwen3VL-4B-Instruct-Q4_K_M.gguf 2497281664 66358cb18bb6b3b1b6675aa412c7a88ef01d228f481184d13668e5201c730a0a
mmproj.gguf mmproj-Qwen3VL-4B-Instruct-Q8_0.gguf 453974304 30ba2c7dd3127a4561b6cba9d13d0f711c91bdb38742e2f56d73c8cb596bd06d" ;;
*) fail "모르는 모델입니다: $name" ;;
esac
files="${VISION_FILES:-$files}"
wanted="$(printf '%s' "$files" | shasum -a 256 | cut -d' ' -f1)"
folder="vision/$name"
[[ "$(cat "$folder/ready" 2>/dev/null)" != "$wanted" || ! -x gguf-engine/llama-server ]] || exit 0

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail "그림 읽는 모델은 Apple Silicon Mac에만 설치할 수 있습니다."
ram=$(( $(sysctl -n hw.memsize) / 1073741824 ))
(( ram >= ${VISION_MIN_RAM_GB:-16} )) || fail "그림 읽는 모델에는 메모리 16GB 이상이 필요합니다. 이 Mac은 ${ram}GB입니다."
[[ -x .venv/bin/python ]] || fail "이 컴퓨터에 번역 서버를 먼저 설치한 뒤 설치하세요."
./gguf_engine.sh

mkdir -p "$folder"
size_of() { stat -f %z "$1" 2>/dev/null || echo 0; }
total=0; have=0
while read -r file _ size _; do
  total=$((total + size)); have=$((have + $(size_of "$folder/$file") + $(size_of "$folder/$file.part")))
done <<< "$files"
free=$(( $(df -k vision | awk 'END {print $4}') * 1024 ))
(( free > total - have + 3000000000 )) || fail "디스크 여유 공간이 부족합니다. $(( (total - have + 3000000000) / 1000000000 ))GB가 필요합니다."
gb() { awk -v a="$1" 'BEGIN {printf "%.1f", a / 1e9}'; }

done_bytes=0
while read -r file remote size sum <&3; do
  target="$folder/$file"
  if [[ ! -f "$target" ]] || (( $(size_of "$target") != size )); then
    rm -f "$target"
    tries=0
    until (( $(size_of "$target.part") >= size )); do
      (( tries++ < 20 )) || fail "모델을 다 받지 못했습니다. 다시 시도하면 이어서 받습니다."
      # 끊기면 받은 곳부터 이어서 받습니다.
      curl -fsSL -C - --speed-limit 1000 --speed-time 60 "$url/$remote" -o "$target.part" & pid=$!
      trap 'kill $pid 2>/dev/null || true' EXIT
      while kill -0 $pid 2>/dev/null; do
        echo "==> 그림 읽는 모델 내려받는 중 $(gb $((done_bytes + $(size_of "$target.part"))))/$(gb $total)GB"
        for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 $pid 2>/dev/null || break; sleep 0.3; done
      done
      wait $pid || sleep 3
      trap - EXIT
    done
    if [[ "$(shasum -a 256 "$target.part" | cut -d' ' -f1)" != "$sum" ]]; then rm -f "$target.part"; fail "받은 모델이 손상되었습니다. 다시 시도하세요."; fi
    mv "$target.part" "$target"
  fi
  done_bytes=$((done_bytes + size))
done 3<<< "$files"

echo "==> 그림을 읽는지 시험하는 중"
.venv/bin/python vision_server.py --check "$name"
echo "$wanted" > "$folder/ready"
