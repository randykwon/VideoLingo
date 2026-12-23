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
exec .venv/bin/python -m sttlmm serve --host 0.0.0.0 --port "${STTLMM_PORT:-8848}" --profile "${STTLMM_PROFILE:-balanced}"
