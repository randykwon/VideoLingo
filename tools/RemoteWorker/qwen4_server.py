"""번역 서버(STTLMMServer)에 llama-server 엔진을 붙여 실행합니다.

Mac에 까는 서버에는 GGUF를 돌릴 엔진이 없습니다. Qwen 4와 중앙 Mac이 보낸 GGUF 모델은 llama-server를 띄워 맡깁니다.
주소·인증·API는 그대로라 VAutoLang에서는 다른 서버와 똑같이 보입니다.

    python qwen4_server.py serve ...   서버 실행(sttlmm과 같은 인자)
    python qwen4_server.py --check     시험 번역(지금 켜진 서버는 건드리지 않음)
"""
import atexit
import concurrent.futures
import json
import os
import pathlib
import secrets
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

HOME = pathlib.Path(__file__).resolve().parent
ROOT = HOME / "qwen4"
GGUF_ENGINE = HOME / "gguf-engine/llama-server"
MODEL_ID = "qwen4-35b-a3b"
SLOTS = 3
CONTEXT = 16384
RESIDENT_GB = 19.0
# 모델 파일 28.7GB 중 11.5GB는 찾아보기 표라서 메모리에 올리지 않고 디스크에서 필요한 줄만 읽습니다.
ARGS = ["-ngl", "all", "-c", str(SLOTS * CONTEXT), "-np", str(SLOTS), "--lazy-mode", "on",
        "--reasoning", "off", "--cache-ram", "0", "--ctx-checkpoints", "2"]
# 대량 번역은 여러 건을 함께 보내고, 한 건은 8천 토큰이면 넉넉합니다.
GGUF_CONTEXT = 8192
GGUF_ARGS = ["-ngl", "all", "-c", str(SLOTS * GGUF_CONTEXT), "-np", str(SLOTS), "--reasoning", "off", "--cache-ram", "0"]
# 답하기 전의 ‘생각’을 끌 수 없는 모델 구조입니다. 끄는 대신 바로 끝내게 해야 짧은 번역에서 빈 답이 나오지 않습니다.
# 앱의 같은 목록은 GGUFHeader.alwaysThinks입니다.
ALWAYS_THINKS = {"muse-glimmer"}
# 최신 칩의 전용 가속에서 엉뚱한 답이 나오면 이 파일을 만들어 가속을 끄고 씁니다.
SAFE_MODE = ROOT / "safe-mode"


class WrongAnswer(RuntimeError):
    pass


def architecture(path):
    """GGUF 머리말에 적힌 모델 구조 이름입니다. 찾지 못하면 빈 문자열입니다."""
    with open(path, "rb") as f:
        head = f.read(65536)
    name = b"general.architecture"
    at = head.find(name)
    if not head.startswith(b"GGUF") or at < 0:
        return ""
    at += len(name)
    if int.from_bytes(head[at:at + 4], "little") != 8:  # 8은 문자열입니다.
        return ""
    size = int.from_bytes(head[at + 4:at + 12], "little")
    return head[at + 12:at + 12 + size].decode("utf-8", "replace") if size <= 64 else ""


def gguf_args(path):
    if architecture(path) not in ALWAYS_THINKS:
        return GGUF_ARGS
    at = GGUF_ARGS.index("--reasoning")
    return [*GGUF_ARGS[:at], "--reasoning-effort", "low", "--reasoning-budget", "0", *GGUF_ARGS[at + 2:]]


class Engine:
    """이 컴퓨터 안에서만 접속할 수 있는 llama-server 하나."""

    def __init__(self, load_timeout=600, gguf=None, args=None, log=None):
        """`gguf`는 중앙 Mac이 보낸 모델 파일입니다. 없으면 Qwen 4를 띄웁니다."""
        name, binary, args = ("모델", GGUF_ENGINE, args or gguf_args(gguf)) if gguf else ("Qwen 4", ROOT / "engine/llama-server", ARGS)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        self.base = f"http://127.0.0.1:{port}"
        self.key = secrets.token_hex(16)
        logs = HOME / "logs"
        logs.mkdir(exist_ok=True)
        self.log = logs / (log or ("gguf.log" if gguf else "qwen4.log"))
        model = gguf or sorted((ROOT / "model").glob("*.gguf"))[0]
        env = {**os.environ, "LLAMA_API_KEY": self.key}
        if SAFE_MODE.exists():
            env["GGML_METAL_TENSOR_DISABLE"] = "1"
        with open(self.log, "wb") as out:
            self.proc = subprocess.Popen(
                [str(binary), "-m", str(model), "--host", "127.0.0.1", "--port", str(port), *args],
                stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env)
        atexit.register(self.close)
        deadline = time.monotonic() + load_timeout
        while True:
            if self.proc.poll() is not None:
                raise RuntimeError(f"{name}을(를) 메모리에 올리지 못했습니다. {self.reason()}기록: {self.log}")
            try:
                with urllib.request.urlopen(self.base + "/health", timeout=5):
                    return
            except (urllib.error.URLError, OSError):
                pass
            if time.monotonic() > deadline:
                self.close()
                raise RuntimeError(f"{name}을(를) 여는 데 너무 오래 걸려 멈췄습니다.")
            time.sleep(0.5)

    def reason(self):
        """엔진이 남긴 마지막 오류 한 줄입니다."""
        lines = [line for line in self.log.read_text("utf-8", "replace").splitlines() if "error" in line.lower()]
        return f"({lines[-1].strip()[:200]}) " if lines else ""

    def post(self, path, body, timeout=1800):
        request = urllib.request.Request(self.base + path, json.dumps(body).encode(), {
            "Content-Type": "application/json", "Authorization": f"Bearer {self.key}"})
        try:
            return urllib.request.urlopen(request, timeout=timeout)
        except urllib.error.HTTPError as error:
            raise RuntimeError(f"엔진 오류 (HTTP {error.code}): {error.read()[:300].decode('utf-8', 'replace')}") from error

    def close(self):
        atexit.unregister(self.close)
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()


def check():
    """시험 번역을 합니다. 답이 엉뚱하면 칩 전용 가속을 끄고 한 번 더 해 봅니다."""
    SAFE_MODE.unlink(missing_ok=True)
    try:
        trial()
    except WrongAnswer as error:
        print(f"    {error}")
        print("==> Qwen 4 가속을 끄고 다시 시험하는 중", flush=True)
        SAFE_MODE.touch()
        try:
            trial()
        except RuntimeError:
            SAFE_MODE.unlink(missing_ok=True)
            raise


def trial():
    """영화 대사 여섯 줄을 번역해 보고, 되지 않거나 너무 느리면 이유를 알리고 실패합니다."""
    lines = ["おはようございます。今日はどこへ行きますか？", "駅の前で待っているから、早く来てね。", "え、本当に？信じられない。",
             "昨日の会議のことなんだけど、少し話せる？", "雨が降りそうだから、傘を持って行ったほうがいいよ。", "ありがとう。君のおかげで助かった。"]
    engine = Engine()
    try:
        def one(line):
            with engine.post("/v1/chat/completions", {"temperature": 0.2, "max_tokens": 200, "messages": [
                    {"role": "system", "content": "Translate the user's text into Korean. Output ONLY the translation."},
                    {"role": "user", "content": line}]}, timeout=300) as response:
                return json.load(response)
        one(lines[0])
        started = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor(SLOTS) as pool:
            answers = list(pool.map(one, lines))
        speed = sum(a["usage"]["completion_tokens"] for a in answers) / (time.monotonic() - started)
    finally:
        engine.close()
    texts = [(a["choices"][0]["message"].get("content") or "").strip() for a in answers]
    for line, text in zip(lines, texts):
        print(f"    {line} → {text}")
    wrong = [text for text in texts if not any("가" <= c <= "힣" for c in text)]
    if wrong:
        shown = " ".join(wrong[0].split())[:40] or "빈 답"
        raise WrongAnswer(f"Qwen 4의 시험 번역 {len(texts)}개 중 {len(wrong)}개가 올바르지 않아 지금 모델을 계속 씁니다. (받은 답: {shown})")
    slowest = float(os.environ.get("QWEN4_MIN_SPEED", "8"))
    if speed < slowest:
        raise RuntimeError(f"Qwen 4가 이 Mac에서는 너무 느려(초당 {speed:.1f}토큰) 지금 모델을 계속 씁니다. 다른 작업이 없을 때 다시 시도해 보세요.")
    print(f"==> Qwen 4 준비됨 (초당 {speed:.0f}토큰)", flush=True)


def speaks_korean(engine):
    """짧은 번역 하나로 엔진이 제대로 답하는지 봅니다."""
    with engine.post("/v1/chat/completions", {"temperature": 0, "max_tokens": 60, "messages": [
            {"role": "system", "content": "Translate the user's text into Korean. Output ONLY the translation."},
            {"role": "user", "content": "Good morning. Where are you going today?"}]}, timeout=300) as response:
        text = json.load(response)["choices"][0]["message"].get("content") or ""
    return any("가" <= c <= "힣" for c in text)


def serve():
    import dataclasses

    from sttlmm.api import schemas

    class ChatRequest(schemas.ChatCompletionRequest):
        # VAutoLang의 편집 모델은 정해진 형식(JSON 스키마)으로만 답을 받습니다.
        response_format: dict | None = None

    # 주소를 만들기 전에 바꿔야 서버가 이 형식을 받습니다.
    schemas.ChatCompletionRequest = ChatRequest
    from sttlmm.api.routes import openai_chat
    from sttlmm.cli import _manager, main
    from sttlmm.llm.base import GenerationOptions, GenerationResult, GenerationUsage, LLMBackend, StreamChunk
    from sttlmm.llm.llama_cpp_backend import find_gguf
    from sttlmm.models.manager import ModelManager
    from sttlmm.models.registry import ModelKind, ModelSpec, Tier
    from sttlmm.models.store import ModelStore
    from sttlmm.runtime import pool

    class Options(GenerationOptions):
        response_format = None

    def build_options(body, settings, build=openai_chat._build_options):
        plain = build(body, settings)
        options = Options(**{name: getattr(plain, name) for name in GenerationOptions.__dataclass_fields__})
        options.response_format = body.response_format
        return options

    openai_chat._build_options = build_options

    class Qwen4Backend(LLMBackend):
        name = "llama_server"

        def __init__(self):
            super().__init__(MODEL_ID, str(ROOT / "model"))
            self.engine = self.open()

        def open(self):
            return Engine()

        supports_batching = True
        context_length = CONTEXT
        memory_estimate_gb = RESIDENT_GB

        def body(self, messages, options, stream):
            body = {"messages": [m.to_dict() for m in messages], "stream": stream, "max_tokens": options.max_tokens,
                    "temperature": options.temperature, "top_p": options.top_p if options.temperature > 0 else 1.0,
                    "top_k": options.top_k or 40, "repeat_penalty": options.repetition_penalty or 1.0, "cache_prompt": True}
            if options.stop:
                body["stop"] = options.stop
            if options.seed is not None:
                body["seed"] = options.seed
            if getattr(options, "response_format", None):
                body["response_format"] = options.response_format
            return body

        def revive(self):
            # 메모리가 모자라 꺼졌으면 다시 띄웁니다.
            if self.engine is None or self.engine.proc.poll() is not None:
                self.engine = self.open()

        def ask(self, messages, options):
            started = time.perf_counter()
            with self.engine.post("/v1/chat/completions", self.body(messages, options, False)) as response:
                answer = json.load(response)
            choice, usage, elapsed = answer["choices"][0], answer.get("usage") or {}, time.perf_counter() - started
            made = int(usage.get("completion_tokens") or 0)
            return GenerationResult(
                text=(choice["message"].get("content") or "").strip(),
                usage=GenerationUsage(prompt_tokens=int(usage.get("prompt_tokens") or 0), completion_tokens=made,
                                      generation_tps=round(made / elapsed, 2) if elapsed > 0 else None),
                finish_reason=choice.get("finish_reason") or "stop", model_id=self.model_id, backend=self.name, processing_seconds=elapsed)

        def chat(self, messages, options):
            self.revive()
            return self.ask(messages, options)

        def chat_batch(self, batch, options):
            self.revive()
            with concurrent.futures.ThreadPoolExecutor(SLOTS) as threads:
                return list(threads.map(self.ask, batch, options))

        def chat_stream(self, messages, options):
            self.revive()
            started, made, finish = time.perf_counter(), 0, "length"
            with self.engine.post("/v1/chat/completions", self.body(messages, options, True)) as response:
                for raw in response:
                    line = raw.decode("utf-8", "replace").strip()
                    if not line.startswith("data: ") or line == "data: [DONE]":
                        continue
                    choice = (json.loads(line[6:]).get("choices") or [{}])[0]
                    delta = (choice.get("delta") or {}).get("content") or ""
                    if delta:
                        made += 1
                        yield StreamChunk(delta=delta)
                    finish = choice.get("finish_reason") or finish
            elapsed = time.perf_counter() - started
            yield StreamChunk(delta="", finish_reason=finish, usage=GenerationUsage(
                completion_tokens=made, generation_tps=round(made / elapsed, 2) if elapsed > 0 else None))

        def count_tokens(self, text):
            try:
                self.revive()
                with self.engine.post("/tokenize", {"content": text}, timeout=30) as response:
                    return len(json.load(response)["tokens"])
            except Exception:
                return max(1, len(text))

        def unload(self):
            if self.engine is not None:
                self.engine.close()
            self.engine = None

    class GGUFBackend(Qwen4Backend):
        """중앙 Mac이 보냈거나 목록에서 받은 GGUF 모델입니다."""
        context_length = GGUF_CONTEXT

        def __init__(self, spec, path):
            LLMBackend.__init__(self, spec.id, path)
            self.file = find_gguf(path)
            self.memory_estimate_gb = spec.min_ram_gb
            self.engine = self.open()
            # 최신 칩의 가속에서 엉뚱한 답이 나오면 가속을 끄고 견줘 봅니다. 끄고도 같으면 모델 탓이므로 그대로 둡니다.
            if not SAFE_MODE.exists() and not speaks_korean(self.engine):
                self.engine.close()
                SAFE_MODE.parent.mkdir(exist_ok=True)
                SAFE_MODE.touch()
                self.engine = self.open()
                if not speaks_korean(self.engine):
                    SAFE_MODE.unlink(missing_ok=True)

        def open(self):
            return Engine(gguf=self.file)

    ready = pool.create_llm_backend

    def create(spec, path, *args, **kwargs):
        if spec.id == MODEL_ID:
            return Qwen4Backend()
        if spec.backend == "llama_cpp" and GGUF_ENGINE.exists():
            return GGUFBackend(spec, path)
        return ready(spec, path, *args, **kwargs)

    pool.create_llm_backend = create

    if GGUF_ENGINE.exists():
        available = ModelManager._backend_available
        ModelManager._backend_available = staticmethod(lambda backend: backend == "llama_cpp" or available(backend))

    # 받은 모델은 크기를 모르는 채로 등록됩니다. 크기를 채워야 메모리가 모자랄 때 다른 모델을 먼저 내립니다.
    find = ModelStore.spec_for

    def spec_for(store, model_id):
        spec = find(store, model_id)
        if spec is None or spec.size_gb or not spec.repo.startswith("upload:"):
            return spec
        record = store.read_meta(model_id)
        size = record.size_bytes / 1024**3 if record else 0.0
        return dataclasses.replace(spec, display_name=model_id, size_gb=round(size, 2), min_ram_gb=round(size * 1.15 + 1, 1))

    ModelStore.spec_for = spec_for

    import tts_server
    if tts_server.installed():
        tts_server.attach()
    import vision_server
    if vision_server.installed():
        vision_server.attach()
    import voiceprint_server
    if voiceprint_server.installed():
        voiceprint_server.attach()

    if os.environ.get("VAUTOLANG_LLM") != "qwen4":
        return main()
    # 받아 둔 파일을 서버의 모델 목록에 연결합니다. 서버에서 지워도 원본은 남습니다.
    manager, _ = _manager(None)
    manager.store.write_meta(ModelSpec(
        id=MODEL_ID, kind=ModelKind.LLM, backend="llama_cpp", repo="unsloth/Qwen4-35B-A3B-GGUF", display_name="Qwen 4 35B-A3B (UD-IQ3_XXS)",
        size_gb=28.7, min_ram_gb=RESIDENT_GB, tier=Tier.MOST_ACCURATE, quantization="UD-IQ3_XXS", context_length=CONTEXT),
        custom=True, linked_path=ROOT / "model")
    main()


if __name__ == "__main__":
    if sys.argv[1:] == ["--check"]:
        try:
            check()
        except RuntimeError as error:
            sys.exit(f"✗ {error}")
    else:
        serve()
