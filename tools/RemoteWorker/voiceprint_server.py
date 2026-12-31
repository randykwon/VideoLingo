"""번역 서버(STTLMMServer)에 목소리를 구별하는 성문 모델(ReDimNet2-B6)을 붙입니다.

    POST /v1/audio/voiceprints  {"clips": ["16kHz 모노 16비트 PCM의 base64", ...]}  →  {"model": "...", "prints": [[...192개], ...]}

소리가 없는 조각의 성문은 빈 배열입니다. 소리는 계산하는 동안만 메모리에 있고 디스크에 남기지 않습니다.
Core ML 라이브러리는 받아쓰기·번역과 섞이지 않게 voiceprint/env 의 파이썬으로 따로 띄워 맡깁니다. 설치는 voiceprint.sh가 합니다.

    voiceprint/env/bin/python voiceprint_server.py --check     시험(지금 켜진 서버는 건드리지 않음)
    voiceprint/env/bin/python voiceprint_server.py engine      서버가 띄우는 엔진
"""
import atexit
import base64
import binascii
import json
import os
import pathlib
import subprocess
import sys
import threading

HOME = pathlib.Path(__file__).resolve().parent
ROOT = HOME / "voiceprint"
MODEL_ID = "redimnet2-b6"
RATE = 16_000
SAMPLES = 96_000  # 모델이 한 번에 듣는 6초
MAX_CLIPS = 32
MAX_CLIP_BYTES = 12 * RATE * 2
IDLE_SECONDS = float(os.environ.get("VAUTOLANG_VOICEPRINT_IDLE", "120"))
ANSWER_SECONDS = 120
MAX_WAITING = 4


# MARK: 엔진(voiceprint/env에서 돎)

def listener():
    import coremltools as ct
    import numpy as np

    model = ct.models.CompiledMLModel(str(ROOT / "ReDimNet2B6.mlmodelc"))

    def listen(pcm):
        """긴 소리는 가운데 6초만 듣고, 짧은 소리는 되풀이해 채웁니다."""
        sound = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
        if len(sound) < RATE * 0.1 or np.abs(sound).max() <= 0.003:
            return []
        if len(sound) > SAMPLES:
            start = (len(sound) - SAMPLES) // 2
            sound = sound[start:start + SAMPLES]
        sound = np.resize(sound, SAMPLES)
        out = np.asarray(model.predict({"audio": sound[None]})["embedding"], np.float32).reshape(-1)
        size = float(np.linalg.norm(out))
        return [round(float(v), 6) for v in out / size] if np.isfinite(size) and size > 0 else []

    return listen


def engine():
    # 라이브러리가 표준 출력에 쓰는 글이 답과 섞이지 않게 합니다.
    answers = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    listen = listener()
    for line in sys.stdin:
        try:
            answer = {"prints": [listen(base64.b64decode(clip)) for clip in json.loads(line)]}
        except Exception as error:
            answer = {"error": f"{type(error).__name__}: {error}"}
        print(json.dumps(answer), file=answers, flush=True)


def check():
    """같은 사람의 앞뒤 소리가 다른 사람의 소리보다 분명히 더 닮아야 합니다."""
    import wave
    import numpy as np

    listen, prints = listener(), []
    for voice in ("man", "woman"):
        with wave.open(str(HOME / f"voice_{voice}.wav")) as file:
            rate, channels = file.getframerate(), file.getnchannels()
            sound = np.frombuffer(file.readframes(file.getnframes()), "<i2").reshape(-1, channels).mean(axis=1)
        step = rate // RATE  # 두 목소리는 48kHz라 세 값의 평균으로 줄입니다.
        sound = sound[:len(sound) // step * step].reshape(-1, step).mean(axis=1).astype("<i2")
        half = len(sound) // 2
        prints.append([np.array(listen(part.tobytes())) for part in (sound[:half], sound[half:])])
    if any(len(p) != 192 for pair in prints for p in pair):
        raise RuntimeError("성문이 나오지 않습니다.")
    same = min(float(a @ b) for a, b in prints)
    different = max(float(a @ b) for a in prints[0] for b in prints[1])
    if same < different + 0.2:
        raise RuntimeError(f"목소리를 구별하지 못합니다(같은 사람 {same:.2f}, 다른 사람 {different:.2f}).")


# MARK: 서버 쪽

class Busy(RuntimeError):
    pass


class Listener:
    """엔진을 필요할 때 띄우고, 한 묶음씩 차례로 맡기고, 쉬면 끕니다."""

    def __init__(self, command=None):
        self.command = command or [str(ROOT / "env/bin/python"), str(HOME / "voiceprint_server.py"), "engine"]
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

    def listen(self, clips):
        with self.count:
            if self.waiting >= MAX_WAITING:
                raise Busy("성문 계산이 밀려 있습니다")
            self.waiting += 1
        try:
            with self.turn:
                return self.ask(clips)
        finally:
            with self.count:
                self.waiting -= 1

    def ask(self, clips):
        if self.idle is not None:
            self.idle.cancel()
        if not self.loaded:
            self.close()
            self.proc = subprocess.Popen(self.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
        proc = self.proc
        # 답이 없으면 끕니다. 다음 묶음은 새 엔진이 맡습니다.
        late = threading.Timer(ANSWER_SECONDS, proc.kill)
        late.start()
        try:
            print(json.dumps(clips), file=proc.stdin, flush=True)
            line = proc.stdout.readline()
            if not line:
                raise RuntimeError("성문 엔진이 꺼졌습니다")
            answer = json.loads(line)
            if "error" in answer:
                raise RuntimeError(answer["error"])
            return answer["prints"]
        except OSError as error:
            raise RuntimeError(f"성문 엔진이 꺼졌습니다: {error}") from error
        finally:
            late.cancel()
            self.idle = threading.Timer(IDLE_SECONDS, self.close_if_idle)
            self.idle.daemon = True
            self.idle.start()

    def status(self):
        return {"models": [MODEL_ID], "loaded": self.loaded, "waiting": self.waiting}


def installed():
    return (ROOT / "ready").exists() and os.environ.get("VAUTOLANG_VOICEPRINT") == "1"


def cleaned(body):
    clips = body.get("clips")
    if not isinstance(clips, list) or not 1 <= len(clips) <= MAX_CLIPS:
        raise ValueError(f"소리는 한 번에 1~{MAX_CLIPS}개를 보내야 합니다.")
    for clip in clips:
        if not isinstance(clip, str) or len(clip) > MAX_CLIP_BYTES * 4 // 3 + 4:
            raise ValueError("소리 하나는 12초까지 보낼 수 있습니다.")
        try:
            size = len(base64.b64decode(clip, validate=True))
        except (binascii.Error, ValueError) as error:
            raise ValueError("소리는 base64로 보내야 합니다.") from error
        if size % 2:
            raise ValueError("소리는 16비트 PCM이어야 합니다.")
    return clips


def attach():
    """서버의 주소를 만들기 전에 불러야 합니다. 인증은 받아쓰기 주소와 똑같이 거칩니다."""
    from fastapi import Body
    from sttlmm.api.errors import APIError
    from sttlmm.api.routes import stt
    from sttlmm.runtime.pool import ModelPool

    listener = Listener()

    def voiceprints(body: dict = Body(...)) -> dict:
        try:
            return {"model": MODEL_ID, "prints": listener.listen(cleaned(body))}
        except ValueError as error:
            raise APIError(str(error), status_code=400, code="invalid_voiceprint_request") from error
        except Busy as error:
            raise APIError(str(error), status_code=503, code="voiceprint_busy") from error
        except RuntimeError as error:
            raise APIError(f"성문을 만들지 못했습니다: {error}", status_code=500, code="voiceprint_failed") from error

    # 이 라우터의 주소는 모두 /v1/audio 로 시작합니다.
    stt.router.add_api_route("/voiceprints", voiceprints, methods=["POST"], summary="목소리 구별 (ReDimNet2)")

    plain = ModelPool.status

    def status(pool):
        return {**plain(pool), "voiceprint": listener.status()}

    ModelPool.status = status


if __name__ == "__main__":
    if sys.argv[1:] == ["engine"]:
        engine()
    elif sys.argv[1:] == ["--check"]:
        try:
            check()
        except Exception as error:
            sys.exit(f"✗ 이 컴퓨터에서 목소리를 구별하지 못했습니다: {error}")
    else:
        sys.exit("사용법: python voiceprint_server.py --check")
