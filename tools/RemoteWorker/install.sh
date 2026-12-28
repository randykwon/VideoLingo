#!/usr/bin/env bash
# STTLMMServer를 이 폴더에 설치합니다. 같은 폴더에 server.tar.gz가 있으면 그것을 쓰고, 없으면 GitHub에서 받습니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"
mac=0; [[ "$(uname -s)" == "Darwin" ]] && mac=1

find_python() {
  local c
  for c in python3.12 python3.13 python3.11 python3.10 python3; do
    if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(not (3,10) <= sys.version_info[:2] <= (3,13))' 2>/dev/null; then
      echo "$c"; return
    fi
  done
}
need() {
  echo "✗ $1이(가) 필요합니다. 설치한 뒤 다시 실행하세요." >&2
  if (( mac )); then echo "    Homebrew(https://brew.sh)를 설치하면 다음부터 자동으로 준비합니다." >&2
  else echo "    예(Ubuntu): sudo apt install python3 python3-venv ffmpeg build-essential cmake" >&2; fi
  exit 1
}

if ! command -v ffmpeg >/dev/null; then
  if (( mac )) && command -v brew >/dev/null; then echo "==> ffmpeg 설치"; brew install ffmpeg; else need ffmpeg; fi
fi
python="$(find_python)"
if [[ -z "$python" ]] && ! command -v uv >/dev/null; then
  if (( mac )) && command -v brew >/dev/null; then
    echo "==> Python 3.12 설치"; brew install python@3.12
    python="$(find_python)"
  fi
  [[ -n "$python" ]] || need "Python 3.10~3.13"
fi

if [[ -f server.tar.gz ]]; then
  rm -rf STTLMMServer.new; mkdir STTLMMServer.new
  tar -xzf server.tar.gz -C STTLMMServer.new
  if [[ -d STTLMMServer/.git ]]; then mv STTLMMServer "STTLMMServer.git-$(date +%Y%m%d%H%M%S)"; else rm -rf STTLMMServer; fi
  mv STTLMMServer.new STTLMMServer
elif [[ -d STTLMMServer/.git ]]; then
  git -C STTLMMServer pull --ff-only
else
  command -v git >/dev/null || need git
  git clone https://github.com/randykwon/STTLMMServer.git STTLMMServer
fi

echo "==> 필요한 구성 요소 설치 (처음에는 몇 분 걸립니다)"
if [[ ! -x .venv/bin/python ]] || ! .venv/bin/python -c 'import sys; sys.exit(not (3,10) <= sys.version_info[:2] <= (3,13))'; then
  rm -rf .venv
  if [[ -n "$python" ]]; then "$python" -m venv .venv; else uv venv --seed --python 3.12 .venv; fi
fi
.venv/bin/python -m pip install --quiet --upgrade pip
extras="cpu,llamacpp,audio"
if (( mac )) && [[ "$(uname -m)" == "arm64" ]]; then extras="mlx,audio"; fi
.venv/bin/python -m pip install --quiet -e "./STTLMMServer[$extras]"
# 없어도 서버는 돕니다. 이 Mac이 GGUF 모델만 받지 못합니다.
if (( mac )) && [[ "$(uname -m)" == "arm64" ]]; then ./gguf_engine.sh || echo "    GGUF 엔진 없이 계속합니다."; fi
echo "==> 모델 준비"
if [[ -f .env ]]; then set -a; source ./.env; set +a; fi
# Qwen 4를 쓰는 동안 저장된 설정에는 Qwen 4가 기본으로 남아 있어, 되돌릴 때 함께 지웁니다.
if [[ "${VAUTOLANG_LLM:-}" != qwen4 ]] && grep -q 'default_llm_model: qwen4-35b-a3b' config/server.yaml 2>/dev/null; then
  sed -e '/default_llm_model: qwen4-35b-a3b/d' -e '/model_memory_budget_gb:/d' config/server.yaml > config/server.yaml.new
  mv config/server.yaml.new config/server.yaml
fi
export STTLMM_PERFORMANCE__PROFILE="${STTLMM_PROFILE:-balanced}"
.venv/bin/python prepare_models.py
echo "✅ 설치 완료. ./start.sh 로 실행하거나, ./service.sh start 로 항상 켜 두세요."
