# 대량번역 서버(STTLMMServer) 설치

다른 컴퓨터를 VAutoLang의 받아쓰기·번역 서버로 씁니다. 가장 쉬운 방법은 VAutoLang **배포 센터**의 한 줄 설치 명령입니다.
서버가 자동으로 켜지고 VAutoLang에도 등록됩니다. 아래는 이 폴더로 직접 설치하는 방법입니다.

## 준비물

- Python 3.10~3.13, ffmpeg (Homebrew가 있는 Mac에서는 자동으로 설치합니다)
- Linux: `python3-venv build-essential cmake` / Windows: C++ 빌드 도구
- 처음 받아쓰기·번역할 때 모델을 내려받으므로 여유 공간 10GB 이상을 권장합니다.

## Mac · Linux

```sh
./install.sh
./start.sh            # 이 창에서 실행 (주소와 API 키가 표시됩니다)
./service.sh start    # 항상 켜 두기 (로그인할 때 자동 시작)
./service.sh stop     # 끄고 자동 시작 해제
```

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
