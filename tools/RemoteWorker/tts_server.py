"""번역 서버(STTLMMServer)에 음성 합성(Qwen3-TTS 1.7B)을 붙입니다.

    POST /v1/audio/speech  {"text": "...", "language": "ko", "voice": "woman"}  →  audio/wav (24kHz 모노)

음성 모델은 받아쓰기·번역과 다른 버전의 라이브러리를 쓰므로 tts/env 의 파이썬으로 따로 띄워 맡깁니다.
한 번에 한 줄씩 만들고, 한동안 쓰지 않으면 꺼서 메모리를 비웁니다. 설치는 tts.sh가 합니다.

    python tts_server.py --check     시험 합성(지금 켜진 서버는 건드리지 않음)
    tts/env/bin/python tts_server.py engine     서버가 띄우는 엔진
"""
import atexit
import io
import json
import os
import pathlib
import subprocess
import sys
import threading
import wave

HOME = pathlib.Path(__file__).resolve().parent
ROOT = HOME / "tts"
READY = ROOT / "ready"
MODEL_ID = "qwen3-tts-1.7b"
# VoxCPM2로 만든 가상의 목소리입니다. 실제 사람의 목소리가 아닙니다.
VOICES = ("woman", "man")
VOICE_TEXT = "안녕하세요. 오늘은 날씨가 참 좋네요. 창문을 열어 두고 따뜻한 차를 마시면서 천천히 책을 읽고 있었어요."
LANGUAGES = {"ko": "korean", "en": "english", "ja": "japanese", "zh": "chinese", "de": "german", "fr": "french",
             "ru": "russian", "pt": "portuguese", "es": "spanish", "it": "italian"}
MAX_TEXT = 500
IDLE_SECONDS = float(os.environ.get("VAUTOLANG_TTS_IDLE", "180"))
# 모델을 처음 올리는 시간까지 넉넉히 잡습니다.
ANSWER_SECONDS = 300
MAX_WAITING = 4
FRAMES_PER_SECOND = 12.5


def longest_seconds(text):
    """이 글을 아주 천천히 읽어도 넘지 않을 길이입니다. 모델이 끝맺지 못하고 계속 소리를 낼 때 여기서 끊습니다."""
    return 3 + 0.45 * sum(4 if c.isdigit() else 1 for c in text)


# MARK: 엔진(tts/env에서 돎)

def engine():
    # 라이브러리가 표준 출력에 쓰는 글이 답과 섞이지 않게 합니다.
    answers = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    os.environ["HF_HUB_OFFLINE"] = "1"

    import mlx.core as mx
    import numpy as np
    from mlx_audio.tts.utils import load

    mx.set_cache_limit(1 << 30)
    model = load(str(ROOT / "model"))

    def speak(text, language, voice, seed):
        mx.random.seed(seed)
        limit = longest_seconds(text)
        parts = [part.audio.reshape(-1).astype(mx.float32) for part in model.generate(
            text=text, lang_code=LANGUAGES[language], ref_audio=str(HOME / f"voice_{voice}.wav"), ref_text=VOICE_TEXT,
            max_tokens=int(limit * FRAMES_PER_SECOND))]
        audio = np.array(mx.concatenate(parts)) if parts else np.zeros(0, np.float32)
        if len(audio) / model.sample_rate >= limit - 0.2:
            return None, "끝맺지 못함"
        loud = np.flatnonzero(np.abs(audio) > 0.01)
        if len(loud) < model.sample_rate * 0.05:
            return None, "소리가 없음"
        # 앞뒤의 빈 소리를 잘라야 자막이 뜨는 때와 말이 맞습니다.
        pad = int(model.sample_rate * 0.05)
        return audio[max(0, loud[0] - pad):loud[-1] + pad], None

    for line in sys.stdin:
        try:
            ask = json.loads(line)
            for seed in (7, 8, 9):
                audio, problem = speak(ask["text"], ask["language"], ask["voice"], seed)
                if problem is None:
                    break
            if problem is not None:
                raise RuntimeError(problem)
            with wave.open(ask["out"], "wb") as out:
                out.setnchannels(1)
                out.setsampwidth(2)
                out.setframerate(model.sample_rate)
                out.writeframes((np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes())
            answer = {"ok": True}
        except Exception as error:
            answer = {"ok": False, "error": f"{type(error).__name__}: {error}"}
        mx.clear_cache()
        print(json.dumps(answer), file=answers, flush=True)


# MARK: 서버 쪽

class Busy(RuntimeError):
    pass


class Speaker:
    """엔진을 필요할 때 띄우고, 한 줄씩 차례로 맡기고, 쉬면 끕니다."""

    def __init__(self):
        self.proc = None
        self.turn = threading.Lock()
        self.count = threading.Lock()
        self.waiting = 0
        self.idle = None
        atexit.register(self.close)

    @property
    def loaded(self):
        proc = self.proc
        return proc is not None and proc.poll() is None

    def close(self):
        proc, self.proc = self.proc, None
        if proc is None:
            return
        try:
            proc.stdin.close()  # 입력이 끝나면 엔진이 스스로 끝납니다.
            proc.wait(5)
        except Exception:
            proc.kill()
            proc.wait()

    def close_if_idle(self):
        if self.turn.acquire(blocking=False):
            try:
                self.close()
            finally:
                self.turn.release()

    def speak(self, text, language, voice):
        with self.count:
            if self.waiting >= MAX_WAITING:
                raise Busy("음성 합성이 밀려 있습니다")
            self.waiting += 1
        try:
            with self.turn:
                return self.ask(text, language, voice)
        finally:
            with self.count:
                self.waiting -= 1

    def ask(self, text, language, voice):
        if self.idle is not None:
            self.idle.cancel()
        if not self.loaded:
            self.close()
            self.proc = subprocess.Popen([str(ROOT / "env/bin/python"), str(HOME / "tts_server.py"), "engine"],
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
        proc, out = self.proc, ROOT / f"line-{os.getpid()}.wav"
        # 답이 없으면 끕니다. 다음 줄은 새 엔진이 맡습니다.
        late = threading.Timer(ANSWER_SECONDS, proc.kill)
        late.start()
        try:
            print(json.dumps({"text": text, "language": language, "voice": voice, "out": str(out)}), file=proc.stdin, flush=True)
            line = proc.stdout.readline()
            if not line:
                raise RuntimeError("음성 엔진이 꺼졌습니다")
            answer = json.loads(line)
            if not answer["ok"]:
                raise RuntimeError(answer["error"])
            return out.read_bytes()
        except OSError as error:
            raise RuntimeError(f"음성 엔진이 꺼졌습니다: {error}") from error
        finally:
            late.cancel()
            out.unlink(missing_ok=True)
            self.idle = threading.Timer(IDLE_SECONDS, self.close_if_idle)
            self.idle.daemon = True
            self.idle.start()

    def status(self):
        return {"model": MODEL_ID, "voices": list(VOICES), "languages": list(LANGUAGES), "waiting": self.waiting, "loaded": self.loaded}


def installed():
    return READY.exists() and os.environ.get("VAUTOLANG_TTS") == "1"


def attach():
    """서버의 주소를 만들기 전에 불러야 합니다. 인증은 받아쓰기 주소와 똑같이 거칩니다."""
    from fastapi import Response
    from pydantic import BaseModel, Field
    from sttlmm.api.errors import APIError
    from sttlmm.api.routes import stt
    from sttlmm.runtime.pool import ModelPool

    speaker = Speaker()

    class SpeechRequest(BaseModel):
        text: str = Field(min_length=1, max_length=MAX_TEXT)
        language: str = "ko"
        voice: str = VOICES[0]

    def speech(body: SpeechRequest) -> Response:
        text = " ".join(body.text.split())
        if not text or body.language not in LANGUAGES or body.voice not in VOICES:
            raise APIError("읽을 글, 언어, 목소리를 확인하세요.", status_code=400, code="invalid_speech_request")
        try:
            return Response(speaker.speak(text, body.language, body.voice), media_type="audio/wav")
        except Busy as error:
            raise APIError(str(error), status_code=503, code="speech_busy") from error
        except RuntimeError as error:
            raise APIError(f"음성을 만들지 못했습니다: {error}", status_code=500, code="speech_failed") from error

    # 이 라우터의 주소는 모두 /v1/audio 로 시작합니다.
    stt.router.add_api_route("/speech", speech, methods=["POST"], summary="글 → 음성 (Qwen3-TTS)", response_class=Response)

    plain = ModelPool.status

    def status(pool):
        return {**plain(pool), "tts": speaker.status()}

    ModelPool.status = status


def check():
    speaker = Speaker()
    try:
        for voice in VOICES:
            with wave.open(io.BytesIO(speaker.speak("안녕하세요. 만나서 반갑습니다.", "ko", voice))) as audio:
                seconds = audio.getnframes() / audio.getframerate()
            if not 0.8 < seconds < 8:
                raise RuntimeError(f"시험 음성의 길이가 이상합니다({seconds:.1f}초).")
    finally:
        speaker.close()
        if speaker.idle is not None:
            speaker.idle.cancel()


if __name__ == "__main__":
    if sys.argv[1:] == ["engine"]:
        engine()
    elif sys.argv[1:] == ["--check"]:
        try:
            check()
        except RuntimeError as error:
            sys.exit(f"✗ 이 컴퓨터에서 음성을 만들지 못했습니다: {error}")
