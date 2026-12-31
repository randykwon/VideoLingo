#!/usr/bin/env bash
# 목소리를 구별하는 성문 모델(ReDimNet2-B6, MIT)을 이 폴더의 voiceprint/ 에 받고, 이 Mac에서 되는지 시험까지 합니다.
# 지금 켜져 있는 번역 서버는 건드리지 않습니다. 실패하면 하던 대로 계속 쓸 수 있습니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"
fail() { echo "✗ $1" >&2; exit 1; }

url="${VOICEPRINT_MODEL_URL:-https://huggingface.co/aufklarer/ReDimNet2-B6-CoreML/resolve/112dd8f4f836abdf8a420e66a5e2885cf8ec64ab/ReDimNet2B6.mlmodelc}"
# 받을 파일: 이름 · 바이트 · SHA-256
files="${VOICEPRINT_FILES:-analytics/coremldata.bin 243 05fe3e096940a0a13f1a4f2382108872e4a5c448cc552cefcfdebee93f096322
coremldata.bin 518 8b23b5a85f79b16a5798121193254e18b43096264c63afdbed90911a64ba1294
model.mil 504071 8b138359651f98bcd876eab2377ed9a5ddaf5f726745775ce1670ac5103fc79d
weights/weight.bin 29519872 780eb60151995b33d6a967deac32b9fe22ebd119e8288417f6d51ac7b856bcfc}"

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || fail "성문 모델은 Apple Silicon Mac에만 설치할 수 있습니다."
(( $(sw_vers -productVersion | cut -d. -f1) >= 15 )) || fail "성문 모델에는 macOS 15 이상이 필요합니다."
wanted="$({ printf '%s' "$files"; cat voiceprint_requirements.txt voiceprint_server.py voice_*.wav; } | shasum -a 256 | cut -d' ' -f1)"
# 설치를 마친 그대로면 다시 받거나 시험하지 않습니다.
[[ "$(cat voiceprint/ready 2>/dev/null)" != "$wanted" ]] || exit 0

model=voiceprint/ReDimNet2B6.mlmodelc
mkdir -p "$model"
free=$(( $(df -k voiceprint | awk 'END {print $4}') * 1024 ))
(( free > 1500000000 )) || fail "디스크 여유 공간이 부족합니다. 2GB가 필요합니다."

requirements="$(shasum -a 256 voiceprint_requirements.txt | cut -d' ' -f1)"
if [[ "$(cat voiceprint/env/requirements 2>/dev/null)" != "$requirements" ]]; then
  echo "==> 성문 엔진 준비"
  python=""
  for c in "$PWD/.venv/bin/python" python3.12 python3.13 python3.11; do
    if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(not (3,10) <= sys.version_info[:2] <= (3,13))' 2>/dev/null; then python="$c"; break; fi
  done
  rm -rf voiceprint/env
  if [[ -n "$python" ]]; then "$python" -m venv voiceprint/env
  elif command -v uv >/dev/null; then uv venv --quiet --seed --python 3.12 voiceprint/env
  else fail "성문 모델에는 Python 3.10~3.13이 필요합니다."; fi
  if ! voiceprint/env/bin/python -m pip install --quiet --disable-pip-version-check --only-binary :all: -r voiceprint_requirements.txt > voiceprint/pip.log 2>&1; then
    reason="$(grep '^ERROR' voiceprint/pip.log | tail -1 | cut -c1-200 || true)"
    fail "성문 엔진을 받지 못했습니다. ${reason:-인터넷 연결을 확인하세요.}"
  fi
  echo "$requirements" > voiceprint/env/requirements
fi

echo "==> 성문 모델 내려받는 중"
while read -r name size sum <&3; do
  target="$model/$name"
  matches() { [[ -f "$1" && "$(shasum -a 256 "$1" | cut -d' ' -f1)" == "$sum" ]]; }
  if matches "$target"; then continue; fi
  mkdir -p "$(dirname "$target")"
  curl -fsSL --retry 5 --retry-all-errors --max-filesize "$size" --speed-limit 1000 --speed-time 60 "$url/$name" -o "$target.part" \
    || { rm -f "$target.part"; fail "성문 모델을 받지 못했습니다. 인터넷 연결을 확인하고 다시 시도하세요."; }
  matches "$target.part" || { rm -f "$target.part"; fail "받은 성문 모델이 손상되었습니다. 다시 시도하세요."; }
  mv "$target.part" "$target"
done 3<<< "$files"

echo "==> 목소리를 구별하는지 시험하는 중"
voiceprint/env/bin/python voiceprint_server.py --check
echo "$wanted" > voiceprint/ready
