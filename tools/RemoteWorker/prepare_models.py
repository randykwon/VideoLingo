"""첫 요청이 모델 내려받기를 기다리다 실패하지 않도록, 서버가 쓸 모델을 미리 받습니다."""
import os
import sys
import time

from sttlmm.cli import _manager

for stream in (sys.stdout, sys.stderr):
    stream.reconfigure(encoding="utf-8", errors="replace")

manager, settings = _manager(None)
models = [("받아쓰기", settings.default_stt_model)]
if os.environ.get("VAUTOLANG_LLM") != "qwen4":  # Qwen 4는 qwen4.sh가 미리 받습니다.
    models.append(("번역", settings.default_llm_model))
for label, model in models:
    job = manager.start_download(manager.resolve_spec(model))
    shown = None
    while job.state.value in ("pending", "downloading"):
        info = job.to_dict()
        text = f"{info['downloaded_gb']:.1f}"
        if info["total_gb"]:
            text += f"/{info['total_gb']:.1f}"
        if text != shown:
            print(f"==> {label} 모델 내려받는 중 {text}GB", flush=True)
            shown = text
        time.sleep(3)
    if job.state.value != "completed":
        sys.exit(f"✗ {label} 모델({model})을 받지 못했습니다: {job.to_dict()['error']}")
