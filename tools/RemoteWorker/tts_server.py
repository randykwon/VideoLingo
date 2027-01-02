"""번역 서버(STTLMMServer)에 음성 합성(Qwen3-TTS 1.7B, VoxCPM2)을 붙입니다.

    POST /v1/audio/speech  {"text": "...", "language": "ko", "voice": "woman", "model": "voxcpm2", "take": 0}  →  audio/wav (모노)

    GET  /v1/audio/voices/{이름}  →  그 목소리의 견본(audio/wav)

`model`을 빼면 설치한 엔진 가운데 첫 번째를 씁니다. `take`를 바꾸면 같은 글을 다르게 다시 말합니다. 메모리가 모자라지 않게 엔진은 한 번에 하나만 올립니다.

음성 모델은 받아쓰기·번역과 다른 버전의 라이브러리를 쓰므로 tts/env 의 파이썬으로 따로 띄워 맡깁니다.
한 번에 한 줄씩 만들고, 한동안 쓰지 않으면 꺼서 메모리를 비웁니다. 설치는 tts.sh가 합니다.

    python tts_server.py --check [엔진]     시험 합성(지금 켜진 서버는 건드리지 않음)
    python tts_server.py --voices     만든 목소리의 크기를 맞추고, 아직 없는 목소리를 VoxCPM2로 만듦
    tts/env/bin/python tts_server.py engine [엔진]     서버가 띄우는 엔진
"""
import array
import atexit
import hashlib
import io
import json
import math
import os
import pathlib
import statistics
import subprocess
import sys
import threading
import wave
from operator import mul

HOME = pathlib.Path(__file__).resolve().parent
ROOT = HOME / "tts"
QWEN, VOX = "qwen3-tts-1.7b", "voxcpm2"
# 엔진 · 모델 폴더 · 설치를 마쳤다는 표시 · 켜는 설정(.env) · 1초에 만드는 조각 수
ENGINES = {
    QWEN: (ROOT / "model", ROOT / "ready", "VAUTOLANG_TTS", 12.5),
    VOX: (ROOT / "voxcpm2", ROOT / "ready-voxcpm2", "VAUTOLANG_TTS_VOX", 6.25),
}
# VoxCPM2로 만든 가상의 목소리입니다. 실제 사람의 목소리가 아닙니다.
VOICES = ("woman", "man")
# 이 컴퓨터에서 VoxCPM2가 설명만 읽고 만드는 가상의 성인 목소리입니다. 이름 · 설명 · 바라는 높이(Hz).
# 이름과 높이는 앱의 SpeechVoice와 같아야 합니다. 설명이나 높이를 바꾸면 새로 만듭니다.
MADE = {
    "womanYoung": ("A Korean woman in her mid twenties, light lively cheerful natural conversational voice", 255),
    "womanClear": ("A Korean woman in her late thirties, clear crisp confident news announcer voice", 215),
    "womanHusky": ("A Korean woman in her thirties, husky breathy slightly raspy low natural conversational voice", 190),
    "womanMature": ("A Korean woman in her fifties, mellow rich composed mature natural conversational voice", 200),
    "womanElder": ("An elderly Korean woman in her seventies, aged slightly shaky slow warm voice", 180),
    "manYoung": ("A Korean man in his mid twenties, light energetic bright natural conversational voice", 140),
    "manSoft": ("A Korean man in his thirties, soft gentle tender quiet natural conversational voice", 120),
    "manClear": ("A Korean man in his forties, clear crisp confident news announcer voice", 110),
    "manDeep": ("A Korean man in his fifties, very deep thick resonant husky voice", 85),
    "manElder": ("An elderly Korean man in his seventies, aged gravelly slow warm voice", 125),
}
# 위의 설명으로 바라는 높이가 나오지 않을 때 이어서 써 보는 설명입니다. 바꿔도 이미 만든 목소리는 그대로입니다.
OTHER_WORDS = {
    "manClear": ("A middle-aged Korean man, low-pitched calm firm voice, clear articulate professional narrator",
                 "An adult male news anchor in his forties with a deep steady baritone voice, clear diction"),
    "manDeep": ("A middle-aged man with a very low-pitched bass voice, slow, calm and resonant",
                "An adult male in his fifties, extremely deep bass baritone voice, low pitch, heavy chesty tone"),
}
MADE_FOLDER = ROOT / "voices"
# 높이가 이만큼(반음의 1/100) 안이면 바로 고르고, 씨앗을 다 써도 FAR를 넘으면 그 목소리는 만들지 않습니다.
NEAR_CENTS, FAR_CENTS, VOICE_SEEDS = 100, 300, 10
# FAR를 조금 넘은 목소리는 이만큼까지 높이를 옮겨 FAR 안에 넣습니다. 더 옮기면 말이 눈에 띄게 느려지거나 빨라집니다.
SHIFT_CENTS = 300
# 견본마다 말소리 크기가 달라 더빙의 크기도 달라지지 않도록 이 크기(말하는 동안의 RMS)에 맞춥니다.
VOICE_LEVEL, PEAK = 0.08, 0.95
VOICE_TEXT = "안녕하세요. 오늘은 날씨가 참 좋네요. 창문을 열어 두고 따뜻한 차를 마시면서 천천히 책을 읽고 있었어요."
LANGUAGES = {"ko": "korean", "en": "english", "ja": "japanese", "zh": "chinese", "de": "german", "fr": "french",
             "ru": "russian", "pt": "portuguese", "es": "spanish", "it": "italian"}
MAX_TEXT = 500
IDLE_SECONDS = float(os.environ.get("VAUTOLANG_TTS_IDLE", "180"))
# 모델을 처음 올리는 시간까지 넉넉히 잡습니다.
ANSWER_SECONDS = 300
MAX_WAITING = 4


def longest_seconds(text):
    """이 글을 아주 천천히 읽어도 넘지 않을 길이입니다. 모델이 끝맺지 못하고 계속 소리를 낼 때 여기서 끊습니다."""
    return 3 + 0.45 * sum(4 if c.isdigit() else 1 for c in text)


def design_id(voice):
    return hashlib.sha256(f"{MADE[voice]}|{VOICE_TEXT}".encode()).hexdigest()[:12]


def voice_file(voice):
    """목소리의 견본 파일입니다. 모르는 이름이거나 아직 만들지 않았으면 None입니다."""
    if voice in VOICES:
        return HOME / f"voice_{voice}.wav"
    if voice not in MADE:
        return None
    file = MADE_FOLDER / f"{voice}-{design_id(voice)}.wav"
    return file if file.exists() else None


# MARK: 엔진(tts/env에서 돎)

def pitch_of(audio, rate):
    """말소리의 가운데 높이(Hz)입니다. 앱의 VoiceMatch.pitch와 같은 방법입니다."""
    step = max(1, rate // 16000)
    audio, rate = [sum(audio[i:i + step]) / step for i in range(0, len(audio) - step + 1, step)], rate / step
    window, hop, shortest, longest = int(rate * 0.04), int(rate * 0.04), int(rate / 400), int(rate / 70)
    if len(audio) <= window + longest:
        return None
    loudest, found = max(map(abs, audio)), []
    for start in range(0, len(audio) - window - longest, hop):
        base = audio[start:start + window]
        energy = sum(map(mul, base, base))
        if math.sqrt(energy / window) <= loudest * 0.06:
            continue
        scores, shifted = [0.0] * (longest + 1), sum(map(mul, *[audio[start + shortest:start + shortest + window]] * 2))
        for lag in range(shortest, longest + 1):
            at = start + lag
            scores[lag] = sum(map(mul, base, audio[at:at + window])) / max(1e-9, math.sqrt(max(0, energy * shifted)))
            shifted += audio[at + window] ** 2 - audio[at] ** 2
        best = max(scores)
        if best <= 0.6:
            continue
        # 두 배, 세 배 긴 주기도 잘 맞으므로 가장 짧은 봉우리를 고릅니다.
        for lag in range(shortest + 1, longest):
            if scores[lag] >= best * 0.92 and scores[lag] >= scores[lag - 1] and scores[lag] >= scores[lag + 1]:
                found.append(rate / lag)
                break
    return statistics.median(found) if len(found) >= 8 else None


def speech_level(audio, rate):
    """말하는 동안의 크기(RMS)입니다. 말 사이의 빈 곳은 빼고 잽니다."""
    window = int(rate * 0.04)
    powers = [sum(map(mul, part, part)) / window for part in (audio[i:i + window] for i in range(0, len(audio) - window + 1, window))]
    spoken = [power for power in powers if power > max(powers) * 0.01]
    return math.sqrt(sum(spoken) / len(spoken)) if spoken else 0


def leveled(audio, rate):
    """말소리 크기를 VOICE_LEVEL에 맞춥니다. 소리가 찌그러질 만큼 키우지는 않습니다."""
    level, peak = speech_level(audio, rate), max(map(abs, audio), default=0)
    if level == 0:
        return audio
    gain = min(VOICE_LEVEL / level, PEAK / peak)
    return audio if abs(20 * math.log10(gain)) < 0.5 else [value * gain for value in audio]


def shifted(audio, cents):
    """높이를 옮깁니다. 낮추면 그만큼 느려지고 울림도 굵어집니다."""
    step = 2 ** (cents / 1200)
    places = (i * step for i in range(int((len(audio) - 1) / step)))
    return [audio[int(at)] + (audio[int(at) + 1] - audio[int(at)]) * (at - int(at)) for at in places]


def write_voice(file, audio, rate):
    part = file.with_suffix(".part")
    with wave.open(str(part), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(rate)
        out.writeframes(array.array("h", (int(max(-1, min(1, value)) * 32767) for value in audio)).tobytes())
    part.rename(file)


def level_voices():
    """크기를 맞추지 않던 때 만든 목소리의 크기를 맞춥니다. 이미 맞으면 그대로 둡니다."""
    for file in filter(None, map(voice_file, MADE)):
        with wave.open(str(file)) as sound:
            rate, audio = sound.getframerate(), [value / 32767 for value in array.array("h", sound.readframes(sound.getnframes()))]
        if (new := leveled(audio, rate)) is not audio:
            write_voice(file, new, rate)


def make_voices():
    """아직 없는 목소리를 만듭니다. 못 만든 목소리가 있으면 그 이름들을 돌려줍니다."""
    import mlx.core as mx
    import numpy as np
    from mlx_audio.tts.utils import load

    model, failed = load(str(ENGINES[VOX][0])), []
    MADE_FOLDER.mkdir(parents=True, exist_ok=True)
    for number, (voice, (words, wanted)) in enumerate(MADE.items(), 1):
        if voice_file(voice):
            continue
        print(f"==> 더빙 목소리 만드는 중 {number}/{len(MADE)}", flush=True)
        best = None
        for words, seed in ((words, seed) for words in (words, *OTHER_WORDS.get(voice, ())) for seed in range(7, 7 + VOICE_SEEDS)):
            mx.random.seed(seed)
            limit = longest_seconds(VOICE_TEXT)
            parts = [part.audio.reshape(-1).astype(mx.float32) for part in model.generate(
                text=VOICE_TEXT, instruct=words, max_tokens=int(limit * ENGINES[VOX][3]))]
            audio = np.array(mx.concatenate(parts)).tolist() if parts else []
            mx.clear_cache()
            seconds = len(audio) / model.sample_rate
            # 글을 빠뜨리거나 끝맺지 못한 것은 버립니다.
            if not 5 < seconds < limit - 0.2 or seconds > 18:
                continue
            pitch = pitch_of(audio, model.sample_rate)
            if pitch is None:
                continue
            cents = 1200 * math.log2(wanted / pitch)
            if best is None or abs(cents) < abs(best[0]):
                best = (cents, audio, pitch)
            if abs(cents) <= NEAR_CENTS:
                break
        if best is None or abs(best[0]) > FAR_CENTS + SHIFT_CENTS:
            failed.append(f"{voice}(가장 가까운 높이 {best[2]:.0f}Hz)" if best else voice)
            continue
        cents, audio, _ = best
        if abs(cents) > FAR_CENTS:
            audio = shifted(audio, math.copysign(abs(cents) - FAR_CENTS, cents))
        file = MADE_FOLDER / f"{voice}-{design_id(voice)}.wav"
        for old in MADE_FOLDER.glob(f"{voice}-*.wav"):
            old.unlink()
        write_voice(file, leveled(audio, model.sample_rate), model.sample_rate)
    return failed


def engine(name):
    # 라이브러리가 표준 출력에 쓰는 글이 답과 섞이지 않게 합니다.
    answers = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    os.environ["HF_HUB_OFFLINE"] = "1"

    import mlx.core as mx
    import numpy as np
    from mlx_audio.tts.utils import load

    mx.set_cache_limit(1 << 30)
    folder, _, _, frames_per_second = ENGINES[name]
    model = load(str(folder))

    def speak(text, language, voice, seed):
        mx.random.seed(seed)
        limit = longest_seconds(text)
        options = {"text": text, "ref_audio": str(voice_file(voice)), "max_tokens": int(limit * frames_per_second)}
        if name == QWEN:  # VoxCPM2는 글을 보고 언어를 스스로 압니다.
            options |= {"lang_code": LANGUAGES[language], "ref_text": VOICE_TEXT}
        parts = [part.audio.reshape(-1).astype(mx.float32) for part in model.generate(**options)]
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
            for seed in range(7 + ask["take"] * 3, 10 + ask["take"] * 3):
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
        self.model = None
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

    def speak(self, text, language, voice, model, take=0):
        with self.count:
            if self.waiting >= MAX_WAITING:
                raise Busy("음성 합성이 밀려 있습니다")
            self.waiting += 1
        try:
            with self.turn:
                return self.ask(text, language, voice, model, take)
        finally:
            with self.count:
                self.waiting -= 1

    def ask(self, text, language, voice, model, take):
        if self.idle is not None:
            self.idle.cancel()
        if not self.loaded or self.model != model:
            self.close()  # 다른 엔진이 올라와 있으면 먼저 내립니다.
            self.model = model
            self.proc = subprocess.Popen([str(ROOT / "env/bin/python"), str(HOME / "tts_server.py"), "engine", model],
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
        proc, out = self.proc, ROOT / f"line-{os.getpid()}.wav"
        # 답이 없으면 끕니다. 다음 줄은 새 엔진이 맡습니다.
        late = threading.Timer(ANSWER_SECONDS, proc.kill)
        late.start()
        try:
            print(json.dumps({"text": text, "language": language, "voice": voice, "take": take, "out": str(out)}), file=proc.stdin, flush=True)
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
        models, loaded = installed(), self.loaded
        return {"model": models[0] if models else None, "models": models, "loaded_model": self.model if loaded else None, "voices": [*VOICES, *(voice for voice in MADE if voice_file(voice))], "made_voices": {voice: sample_id(voice) for voice in MADE if voice_file(voice)}, "languages": list(LANGUAGES), "waiting": self.waiting, "loaded": loaded}


SAMPLE_IDS = {}


def sample_id(voice):
    """견본 내용의 지문입니다. 컴퓨터마다 따로 만든 목소리는 조금 다를 수 있어 앱이 같은 것끼리만 섞어 쓰게 합니다."""
    file = voice_file(voice)
    key = (str(file), file.stat().st_mtime_ns)
    if key not in SAMPLE_IDS:
        SAMPLE_IDS[key] = hashlib.sha256(file.read_bytes()).hexdigest()[:16]
    return SAMPLE_IDS[key]


def installed():
    """설치를 마치고 켜 둔 엔진들입니다."""
    return [name for name, (_, ready, setting, _) in ENGINES.items() if ready.exists() and os.environ.get(setting) == "1"]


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
        model: str | None = None
        take: int = Field(0, ge=0, le=9)

    def speech(body: SpeechRequest) -> Response:
        text = " ".join(body.text.split())
        if not text or body.language not in LANGUAGES or voice_file(body.voice) is None:
            raise APIError("읽을 글, 언어, 목소리를 확인하세요.", status_code=400, code="invalid_speech_request")
        models = installed()
        model = body.model or next(iter(models), None)
        if model not in models:
            raise APIError("이 컴퓨터에 설치하지 않은 음성 엔진입니다.", status_code=400, code="speech_model_missing")
        try:
            return Response(speaker.speak(text, body.language, body.voice, model, body.take), media_type="audio/wav")
        except Busy as error:
            raise APIError(str(error), status_code=503, code="speech_busy") from error
        except RuntimeError as error:
            raise APIError(f"음성을 만들지 못했습니다: {error}", status_code=500, code="speech_failed") from error

    def sample(voice: str) -> Response:
        file = voice_file(voice)
        if file is None:
            raise APIError("이 컴퓨터에 없는 목소리입니다.", status_code=404, code="voice_missing")
        return Response(file.read_bytes(), media_type="audio/wav")

    # 이 라우터의 주소는 모두 /v1/audio 로 시작합니다.
    stt.router.add_api_route("/speech", speech, methods=["POST"], summary="글 → 음성 (Qwen3-TTS, VoxCPM2)", response_class=Response)
    stt.router.add_api_route("/voices/{voice}", sample, methods=["GET"], summary="더빙 목소리 견본", response_class=Response)

    plain = ModelPool.status

    def status(pool):
        return {**plain(pool), "tts": speaker.status()}

    ModelPool.status = status


def check(model):
    speaker = Speaker()
    try:
        for voice in VOICES:
            with wave.open(io.BytesIO(speaker.speak("안녕하세요. 만나서 반갑습니다.", "ko", voice, model))) as audio:
                seconds = audio.getnframes() / audio.getframerate()
            if not 0.8 < seconds < 8:
                raise RuntimeError(f"시험 음성의 길이가 이상합니다({seconds:.1f}초).")
    finally:
        speaker.close()
        if speaker.idle is not None:
            speaker.idle.cancel()


if __name__ == "__main__":
    task, name = (sys.argv[1:] + ["", ""])[:2]
    # 새 파일을 풀어 놓은 뒤에도 켜져 있던 예전 서버는 엔진 이름 없이 부릅니다.
    name = name or QWEN
    if name not in ENGINES:
        sys.exit(f"✗ 모르는 음성 엔진입니다: {name}")
    if task == "engine":
        engine(name)
    elif task == "--voices":
        level_voices()
        if any(voice_file(voice) is None for voice in MADE):
            os.environ["HF_HUB_OFFLINE"] = "1"
            if failed := make_voices():
                sys.exit(f"✗ 만들지 못한 목소리: {', '.join(failed)}")
    elif task == "--check":
        try:
            check(name)
        except RuntimeError as error:
            sys.exit(f"✗ 이 컴퓨터에서 음성을 만들지 못했습니다: {error}")
