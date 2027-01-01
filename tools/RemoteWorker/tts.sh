#!/usr/bin/env bash
# 음성 합성 엔진을 이 폴더의 tts/ 에 받고, 이 Mac에서 되는지 시험 합성까지 합니다.
#   ./tts.sh              Qwen3-TTS 1.7B
#   ./tts.sh voxcpm2      VoxCPM2
# 지금 켜져 있는 번역 서버는 건드리지 않습니다. 실패하면 하던 대로 계속 쓸 수 있습니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"
fail() { echo "✗ $1" >&2; exit 1; }

engine="${1:-qwen3-tts-1.7b}"
# 받을 파일: 이름 · 바이트 · SHA-256(40자리면 Git blob ID)
case "$engine" in
qwen3-tts-1.7b)
model=tts/model ready=tts/ready
revision=e7dd0585652209fa0d7783659aad4e8a324de11c
model_url="${TTS_MODEL_URL:-https://huggingface.co/mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit/resolve/$revision}"
files="model.safetensors 2417320525 b965c581ccf6aa852a4124feeb7a8a111542ee7b213139368b4cc7ba7fd4728b
speech_tokenizer/model.safetensors 682293092 836b7b357f5ea43e889936a3709af68dfe3751881acefe4ecf0dbd30ba571258
tokenizer_config.json 7344 dc3c31c3bdaedd5016382bb3cbe07323026775ad51f5a4fb564505992ae4a670
config.json 5522 b14fba6bfd391968876248b843b095696b0188187a3d774a3bddc32544d15627
generation_config.json 245 f1b90b4513f3b34c62851049e2492d7b4c5940daf1276f89c82b8ef04127f3aa
merges.txt 1671839 599bab54075088774b1733fde865d5bd747cbcc7a547c5bc12610e874e26f5e3
vocab.json 2776833 ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910
model.safetensors.index.json 78070 9592a7c0ac3261a6211978416ef1796d3841225ac0ff0f9d6bfb5d1a6b49e5e9
preprocessor_config.json 127 efdde1022ea9d76928bf7a9cd53139138f5ba2e466e837f08f6105ab1af1c119
speech_tokenizer/config.json 2336 ee65bb901c876664ab8707c487157aa1a6ee57c65969b28fb5ec9dc211e68167
speech_tokenizer/configuration.json 76 6bc26d64eb5024b4d1dab5a52371958b429256d6c9d59787f1f5294a54e0cebd
speech_tokenizer/preprocessor_config.json 234 fcb3805e597e786d4067706e602f6688524640f8d3396790e2e09b5942fcbdfb" ;;
voxcpm2)
model=tts/voxcpm2 ready=tts/ready-voxcpm2
revision=d52725898a0675703f7f9ddc5a4d1a3cdbb99032
model_url="${TTS_VOX_MODEL_URL:-https://huggingface.co/mlx-community/VoxCPM2-8bit/resolve/$revision}"
files="model.safetensors 3221772935 c07c59aca742fe8f53384a3da4d8a3b3fd98ddc77066dd4bd35b51e08c34a72f
tokenizer.json 3676772 41a5c2a8dba4058dd1ad73fb898abf5e4f64f0f9
config.json 5332 2597aa6bb87468353e1acfa88c9e3d26e792ba07
tokenizer_config.json 4952 213f667d43be76ffdf226393fe58375f913747fc
special_tokens_map.json 1632 8619dda6f3eb6d60d0a1bb274820054e46f41699" ;;
*) fail "모르는 음성 엔진입니다: $engine" ;;
esac

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail "음성 합성은 Apple Silicon Mac에만 설치할 수 있습니다."
ram=$(( $(sysctl -n hw.memsize) / 1073741824 ))
(( ram >= ${TTS_MIN_RAM_GB:-16} )) || fail "음성 합성에는 메모리 16GB 이상이 필요합니다. 이 Mac은 ${ram}GB입니다."
wanted="$revision $(cat tts_requirements.txt tts_server.py voice_*.wav | shasum -a 256 | cut -d' ' -f1)"
# 더빙 목소리는 VoxCPM2로 만듭니다. 몇 개를 못 만들어도 나머지 목소리로 더빙할 수 있으므로 설치를 멈추지 않습니다.
make_voices() {
  [[ "$engine" == voxcpm2 ]] || return 0
  tts/env/bin/python tts_server.py --voices || echo "⚠️ 일부 더빙 목소리를 만들지 못했습니다. 다시 설치하면 남은 것만 만듭니다." >&2
}
# 설치를 마친 그대로면 다시 받거나 시험하지 않습니다.
[[ "$(cat "$ready" 2>/dev/null)" != "$wanted" ]] || { make_voices; exit 0; }

mkdir -p "$model"
size_of() { stat -f %z "$1" 2>/dev/null || echo 0; }
total=0; have=0
while read -r name size sum; do
  total=$((total + size)); have=$((have + $(size_of "$model/$name") + $(size_of "$model/$name.part")))
done <<< "$files"
free=$(( $(df -k tts | awk 'END {print $4}') * 1024 ))
(( free > total - have + 3000000000 )) || fail "디스크 여유 공간이 부족합니다. $(( (total - have + 3000000000) / 1000000000 ))GB가 필요합니다."
matches() {
  if (( ${#2} == 40 )); then [[ "$({ printf 'blob %s\0' "$(size_of "$1")"; cat "$1"; } | shasum | cut -d' ' -f1)" == "$2" ]]
  else [[ "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$2" ]]; fi
}
gb() { awk -v a="$1" 'BEGIN {printf "%.1f", a / 1e9}'; }

requirements="$(shasum -a 256 tts_requirements.txt | cut -d' ' -f1)"
if [[ "$(cat tts/env/requirements 2>/dev/null)" != "$requirements" ]]; then
  echo "==> 음성 합성 엔진 준비"
  python=""
  for c in "$PWD/.venv/bin/python" python3.12 python3.13 python3.11; do
    if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(not (3,11) <= sys.version_info[:2] <= (3,13))' 2>/dev/null; then python="$c"; break; fi
  done
  rm -rf tts/env
  if [[ -n "$python" ]]; then "$python" -m venv tts/env
  elif command -v uv >/dev/null; then uv venv --quiet --seed --python 3.12 tts/env
  elif command -v brew >/dev/null; then brew install python@3.12; "$(brew --prefix)/bin/python3.12" -m venv tts/env
  else fail "음성 합성에는 Python 3.11~3.13이 필요합니다."; fi
  if ! tts/env/bin/python -m pip install --quiet --disable-pip-version-check -r tts_requirements.txt > tts/pip.log 2>&1; then
    # 짐작 대신 실제 이유를 보여 줍니다.
    reason="$(grep '^ERROR' tts/pip.log | tail -1 | cut -c1-200 || true)"
    fail "음성 합성 엔진을 받지 못했습니다. ${reason:-인터넷 연결을 확인하세요.}"
  fi
  echo "$requirements" > tts/env/requirements
fi

done_bytes=0
while read -r name size sum <&3; do
  target="$model/$name"
  mkdir -p "$(dirname "$target")"
  if [[ ! -f "$target" ]] || (( $(size_of "$target") != size )); then
    rm -f "$target"
    tries=0
    until (( $(size_of "$target.part") >= size )); do
      (( tries++ < 20 )) || fail "음성 모델을 다 받지 못했습니다. 다시 시도하면 이어서 받습니다."
      # 끊기면 받은 곳부터 이어서 받습니다.
      curl -fsSL -C - --speed-limit 1000 --speed-time 60 "$model_url/$name" -o "$target.part" & pid=$!
      trap 'kill $pid 2>/dev/null || true' EXIT
      shown=0
      while kill -0 $pid 2>/dev/null; do
        if (( size > 100000000 && shown++ % 15 == 0 )); then
          echo "==> 음성 모델 내려받는 중 $(gb $((done_bytes + $(size_of "$target.part"))))/$(gb $total)GB"
        fi
        sleep 0.2
      done
      wait $pid || sleep 3
      trap - EXIT
    done
    if ! matches "$target.part" "$sum"; then rm -f "$target.part"; fail "받은 음성 모델이 손상되었습니다. 다시 시도하세요."; fi
    mv "$target.part" "$target"
  fi
  done_bytes=$((done_bytes + size))
done 3<<< "$files"

echo "==> 시험 음성 만드는 중"
tts/env/bin/python tts_server.py --check "$engine"
make_voices
echo "$wanted" > "$ready"
