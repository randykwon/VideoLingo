#!/usr/bin/env bash
# 중앙 Mac이 보낸 GGUF 모델을 돌릴 엔진(llama-server)을 이 폴더의 gguf-engine/ 에 준비합니다. Apple Silicon Mac에만 필요합니다.
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "✗ $1" >&2; exit 1; }
# qwen4.sh와 같은 엔진입니다.
engine=b13681
url="${GGUF_ENGINE_URL:-https://github.com/ggml-org/llama.cpp/releases/download/$engine/llama-$engine-bin-macos-arm64.tar.gz}"
sum="${GGUF_ENGINE_SHA256:-7394369cf68fb72757fe7308c6a0546b1f764e6f152010f68e0888e8ee02f1fd}"

[[ "$(cat gguf-engine/version 2>/dev/null)" != "$engine" ]] || exit 0
echo "==> GGUF 엔진 준비"
rm -rf gguf-engine.new; mkdir gguf-engine.new
if [[ "$(cat qwen4/engine/version 2>/dev/null)" == "$engine" ]]; then
  cp -R qwen4/engine/. gguf-engine.new/
else
  curl -fsSL --retry 3 "$url" -o gguf-engine.tar.gz || fail "GGUF 엔진을 받지 못했습니다. 인터넷 연결을 확인하세요."
  [[ "$(shasum -a 256 gguf-engine.tar.gz | cut -d' ' -f1)" == "$sum" ]] || fail "받은 GGUF 엔진이 손상되었습니다. 다시 시도하세요."
  tar -xzf gguf-engine.tar.gz -C gguf-engine.new --strip-components 1; rm -f gguf-engine.tar.gz
fi
gguf-engine.new/llama-server --version >/dev/null 2>&1 || fail "이 Mac의 macOS에서 GGUF 엔진이 실행되지 않습니다. macOS를 업데이트하세요."
echo "$engine" > gguf-engine.new/version
rm -rf gguf-engine; mv gguf-engine.new gguf-engine
