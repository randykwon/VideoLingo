# 대량번역 서버(STTLMMServer) 설치

다른 컴퓨터를 VAutoLang의 받아쓰기·번역 서버로 씁니다. 가장 쉬운 방법은 VAutoLang **배포 센터**의 한 줄 설치 명령입니다.
서버가 자동으로 켜지고 VAutoLang에도 등록됩니다. 아래는 이 폴더로 직접 설치하는 방법입니다.

## 준비물

- Python 3.10~3.13, ffmpeg (Homebrew가 있는 Mac에서는 자동으로 설치합니다)
- Linux: `python3-venv build-essential cmake` / Windows: C++ 빌드 도구
- 설치할 때 받아쓰기·번역 모델을 내려받으므로 여유 공간 15GB 이상을 권장합니다.

## Mac · Linux

```sh
./install.sh
./start.sh            # 이 창에서 실행 (주소와 API 키가 표시됩니다)
./service.sh start    # 항상 켜 두기 (로그인할 때 자동 시작)
./service.sh stop     # 끄고 자동 시작 해제
```

### 번역 음성 (선택, Apple Silicon Mac)

`./tts.sh`가 Qwen3-TTS 1.7B(약 3.1GB)를 받아 시험 음성까지 만들어 봅니다. 메모리 16GB 이상이 필요합니다.
`./tts.sh voxcpm2`는 VoxCPM2(약 3.2GB)를 받습니다. 둘 다 설치해도 메모리에는 쓰는 엔진 하나만 올립니다.
VoxCPM2를 설치하면 나이와 음색이 다른 가상의 성인 목소리 10개를 이 컴퓨터에서 만들어 `tts/voices`에 둡니다(몇 분). 두 엔진이 모두 이 목소리로 읽을 수 있습니다. 못 만든 목소리는 `./tts.sh voxcpm2`를 다시 실행하면 남은 것만 만듭니다.
그다음 `.env`에 `VAUTOLANG_TTS=1`(VoxCPM2는 `VAUTOLANG_TTS_VOX=1`)을 넣고 서버를 다시 켜면 `POST /v1/audio/speech`가 열립니다. 배포 센터로 설치한 컴퓨터는 앱의 워커 관리에서 설치합니다.
앱은 받은 줄마다 목소리 높이를 재고, 크게 벗어난 줄은 `take`(0~9)를 바꿔 두 번까지 다시 말하게 합니다. `take`를 모르는 예전 서버에서는 앱이 높이만 맞춥니다.

## Windows PowerShell

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\install.ps1
.\start.ps1
```

## VAutoLang에 등록

1. 방화벽에서 같은 네트워크의 TCP 8848(또는 `.env`의 `STTLMM_PORT`)을 허용합니다.
2. VAutoLang의 `설정 > 서버 > STTLMMServer 추가`에 `http://이-컴퓨터의-IP:8848`과 `.env`의 API 키를 넣고 `연결 후 추가`를 누릅니다.

`.env`의 API 키는 외부에 공개하지 마세요. 모델과 성능 설정은 `http://이-컴퓨터의-IP:8848/admin`에서 봅니다.
