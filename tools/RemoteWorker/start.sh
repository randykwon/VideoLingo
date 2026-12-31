#!/usr/bin/env bash
# 서버를 이 창에서 실행합니다. 끄려면 Control-C를 누르세요.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
if [[ ! -f .env ]]; then
  key="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  (umask 077; sed "s/replace-with-a-long-random-token/$key/" .env.example > .env)
fi
set -a
source ./.env
set +a
: "${STTLMM_API_KEY:?STTLMM_API_KEY가 필요합니다.}"
export STTLMM_SERVER__API_KEYS="[\"${STTLMM_API_KEY}\"]" STTLMM_SERVER__REQUIRE_AUTH=true
if [[ -t 1 ]]; then
  echo "VAutoLang에 등록할 주소: http://이-컴퓨터의-IP:${STTLMM_PORT:-8848}"
  echo "API 키: $STTLMM_API_KEY"
fi
program=(-m sttlmm)
# 이 엔진이 있으면 중앙 Mac이 보낸 GGUF 모델도 돌립니다.
if [[ -x gguf-engine/llama-server ]]; then program=(qwen4_server.py); fi
# 음성 합성(tts.sh)을 설치했으면 함께 켭니다.
if [[ "${VAUTOLANG_TTS:-}" == 1 && -f tts/ready ]] || [[ "${VAUTOLANG_TTS_VOX:-}" == 1 && -f tts/ready-voxcpm2 ]]; then program=(qwen4_server.py); fi
# 목소리를 구별하는 성문 모델(voiceprint.sh)도 마찬가지입니다.
if [[ "${VAUTOLANG_VOICEPRINT:-}" == 1 && -f voiceprint/ready ]]; then program=(qwen4_server.py); fi
# 그림 읽는 모델(vision.sh)은 GGUF 엔진으로 돌므로 위에서 이미 이 프로그램을 씁니다.
if [[ "${VAUTOLANG_LLM:-}" == qwen4 ]]; then
  program=(qwen4_server.py)
  export STTLMM_MODELS__DEFAULT_LLM_MODEL=qwen4-35b-a3b
  # 받아쓰기 모델과 번갈아 내렸다 올리지 않도록 둘 다 들어갈 만큼 잡습니다.
  export STTLMM_PERFORMANCE__MODEL_MEMORY_BUDGET_GB="${STTLMM_PERFORMANCE__MODEL_MEMORY_BUDGET_GB:-24}"
fi
exec .venv/bin/python "${program[@]}" serve --host 0.0.0.0 --port "${STTLMM_PORT:-8848}" --profile "${STTLMM_PROFILE:-balanced}"
