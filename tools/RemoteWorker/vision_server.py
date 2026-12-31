"""번역 서버(STTLMMServer)에 그림을 읽는 모델(Gemma 3 4B, Qwen3-VL 4B)을 붙입니다.

    POST /v1/vision/chat/completions  OpenAI 형식(글과 image_url의 data:image/... 그림)  →  OpenAI 형식의 답

`model`에는 vision.sh로 설치한 이름을 씁니다. 메모리가 모자라지 않게 한 번에 하나만 올리고, 한동안 쓰지 않으면 내립니다.
그림은 답을 만드는 동안만 메모리에 있고 디스크에 남기지 않습니다.

    python vision_server.py --check 이름     시험(지금 켜진 서버는 건드리지 않음)
"""
import base64
import json
import os
import pathlib
import struct
import sys
import threading
import zlib

HOME = pathlib.Path(__file__).resolve().parent
ROOT = HOME / "vision"
# 이름 · 켜는 설정(.env)
MODELS = {"gemma3-4b": "VAUTOLANG_VISION_GEMMA", "qwen3-vl-4b": "VAUTOLANG_VISION_QWEN"}
ARGS = ["-ngl", "all", "-c", "8192", "-np", "1", "--reasoning", "off", "--cache-ram", "0"]
IDLE_SECONDS = float(os.environ.get("VAUTOLANG_VISION_IDLE", "180"))
MAX_WAITING = 4
MAX_IMAGES = 8
MAX_IMAGE_TEXT = 2_000_000
ANSWER_SECONDS = 180


class Busy(RuntimeError):
    pass


class BadRequest(ValueError):
    pass


def installed():
    """설치를 마치고 켜 둔 모델들입니다."""
    return [name for name, setting in MODELS.items() if (ROOT / name / "ready").exists() and os.environ.get(setting) == "1"]


def cleaned(body):
    """엔진에 넘길 것만 고릅니다. 그림은 함께 보낸 것만 받고, 주소를 대신 열어 주지 않습니다."""
    messages = body.get("messages")
    if not isinstance(messages, list) or not 1 <= len(messages) <= 8:
        raise BadRequest("messages를 확인하세요.")
    images = 0
    for message in messages:
        if not isinstance(message, dict) or message.get("role") not in ("system", "user", "assistant"):
            raise BadRequest("messages를 확인하세요.")
        content = message.get("content")
        if isinstance(content, str):
            continue
        if not isinstance(content, list):
            raise BadRequest("messages를 확인하세요.")
        for part in content:
            if not isinstance(part, dict):
                raise BadRequest("messages를 확인하세요.")
            if part.get("type") == "text" and isinstance(part.get("text"), str):
                continue
            image = part.get("image_url")
            url = image.get("url") if isinstance(image, dict) else None
            if part.get("type") != "image_url" or not isinstance(url, str) or len(url) > MAX_IMAGE_TEXT \
                    or not url.startswith(("data:image/jpeg;base64,", "data:image/png;base64,")):
                raise BadRequest("그림은 2MB보다 작은 JPEG나 PNG를 함께 보내야 합니다.")
            images += 1
    if images > MAX_IMAGES:
        raise BadRequest(f"그림은 한 번에 {MAX_IMAGES}장까지 보낼 수 있습니다.")
    try:
        out = {"messages": messages, "stream": False, "max_tokens": min(2048, max(1, int(body.get("max_tokens") or 512))),
               "temperature": min(2.0, max(0.0, float(body.get("temperature") or 0)))}
    except (TypeError, ValueError) as error:
        raise BadRequest("max_tokens와 temperature를 확인하세요.") from error
    if isinstance(body.get("response_format"), dict):
        out["response_format"] = body["response_format"]
    return out


class Viewer:
    """모델을 필요할 때 올리고, 하나씩 차례로 맡기고, 쉬면 내립니다."""

    def __init__(self):
        self.engine = None
        self.model = None
        self.turn = threading.Lock()
        self.count = threading.Lock()
        self.waiting = 0
        self.idle = None

    @property
    def loaded(self):
        engine = self.engine
        return engine is not None and engine.proc.poll() is None

    def close(self):
        engine, self.engine = self.engine, None
        if engine is not None:
            engine.close()

    def close_if_idle(self):
        if self.turn.acquire(blocking=False):
            try:
                self.close()
            finally:
                self.turn.release()

    def ask(self, model, body):
        from qwen4_server import Engine
        with self.count:
            if self.waiting >= MAX_WAITING:
                raise Busy("그림 읽기가 밀려 있습니다")
            self.waiting += 1
        try:
            with self.turn:
                if self.idle is not None:
                    self.idle.cancel()
                try:
                    if not self.loaded or self.model != model:
                        self.close()  # 다른 모델이 올라와 있으면 먼저 내립니다.
                        folder = ROOT / model
                        self.model = model
                        self.engine = Engine(gguf=str(folder / "model.gguf"), args=[*ARGS, "--mmproj", str(folder / "mmproj.gguf")], log="vision.log")
                    try:
                        with self.engine.post("/v1/chat/completions", body, timeout=ANSWER_SECONDS) as response:
                            return json.load(response)
                    except OSError as error:
                        self.close()
                        raise RuntimeError(f"엔진이 답하지 않습니다: {error}") from error
                finally:
                    self.idle = threading.Timer(IDLE_SECONDS, self.close_if_idle)
                    self.idle.daemon = True
                    self.idle.start()
        finally:
            with self.count:
                self.waiting -= 1

    def status(self):
        loaded = self.loaded
        return {"models": installed(), "loaded_model": self.model if loaded else None, "waiting": self.waiting}


def attach():
    """서버의 주소를 만들기 전에 불러야 합니다. 인증은 번역 주소와 똑같이 거칩니다."""
    from fastapi import Body
    from sttlmm.api.errors import APIError
    from sttlmm.api.routes import openai_chat
    from sttlmm.runtime.pool import ModelPool

    viewer = Viewer()

    def look(body: dict = Body(...)) -> dict:
        if body.get("model") not in installed():
            raise APIError("이 컴퓨터에 설치하지 않은 그림 읽는 모델입니다.", status_code=400, code="vision_model_missing")
        try:
            return viewer.ask(body["model"], cleaned(body))
        except BadRequest as error:
            raise APIError(str(error), status_code=400, code="invalid_vision_request") from error
        except Busy as error:
            raise APIError(str(error), status_code=503, code="vision_busy") from error
        except RuntimeError as error:
            raise APIError(f"그림을 읽지 못했습니다: {error}", status_code=500, code="vision_failed") from error

    # 이 라우터의 주소는 모두 /v1 로 시작합니다.
    openai_chat.router.add_api_route("/vision/chat/completions", look, methods=["POST"], summary="그림 읽기 (Gemma 3, Qwen3-VL)")

    plain = ModelPool.status

    def status(pool):
        return {**plain(pool), "vision": viewer.status()}

    ModelPool.status = status


# MARK: 시험

def picture(color, side=224):
    """한 가지 색으로 칠한 PNG입니다."""
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    rows = (b"\0" + bytes(color) * side) * side
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    return "data:image/png;base64," + base64.b64encode(png).decode()


def trial(name):
    viewer = Viewer()
    try:
        for word, color in (("red", (220, 20, 20)), ("blue", (20, 40, 220))):
            answer = viewer.ask(name, cleaned({"max_tokens": 20, "messages": [{"role": "user", "content": [
                {"type": "text", "text": "What color is this image? Answer with one English word."},
                {"type": "image_url", "image_url": {"url": picture(color)}}]}]}))
            text = (answer["choices"][0]["message"].get("content") or "").strip()
            if word not in text.lower():
                return f"{word} 그림을 보고 ‘{text[:40]}’라고 답함"
        return None
    finally:
        if viewer.idle is not None:
            viewer.idle.cancel()
        viewer.close()


def check(name):
    """색을 맞히는지 봅니다. 틀리면 칩 전용 가속을 끄고 한 번 더 해 봅니다."""
    from qwen4_server import SAFE_MODE
    problem = trial(name)
    if problem and not SAFE_MODE.exists():
        SAFE_MODE.parent.mkdir(exist_ok=True)
        SAFE_MODE.touch()
        problem = trial(name)
        if problem:
            SAFE_MODE.unlink(missing_ok=True)
    if problem:
        raise RuntimeError(problem)


if __name__ == "__main__":
    task, name = (sys.argv[1:] + ["", ""])[:2]
    if task != "--check" or name not in MODELS:
        sys.exit("사용법: python vision_server.py --check " + "|".join(MODELS))
    try:
        check(name)
    except RuntimeError as error:
        sys.exit(f"✗ 이 컴퓨터에서 그림을 읽지 못했습니다: {error}")
