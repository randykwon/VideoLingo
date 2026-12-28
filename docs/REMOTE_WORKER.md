# VideoLingo와 STTLMMServer 연결

VideoLingo의 원격 STT·LLM 처리는 [randykwon/STTLMMServer](https://github.com/randykwon/STTLMMServer) API를 기준으로 한다.

- 상태: `GET /health`
- 성능 및 슬롯: `GET /v1/system`
- STT: `POST /v1/audio/transcriptions`
- 번역: `POST /v1/translate`
- 기본 포트: `8848`
- 인증: `Authorization: Bearer <API key>`

대량 번역에서는 영상을 STT API로 한 번만 업로드한다. 반환된 타임스탬프 세그먼트를 최대 200개씩 묶어 각 대상 언어의 번역 API로 보낸다. 여러 STTLMMServer를 등록하면 서버가 보고한 STT/LLM 동시성에 따라 작업을 분산하며, 원격 요청이 실패하면 내장 서버로 전환한다.

## 대량번역 화면에서 켜기

배포 센터에 이미 연결된 Mac·Linux는 대량번역의 서버 메뉴나 시작 확인 창에서 `번역 서버 켜기`를 누르면 된다. 그 컴퓨터의 관리 프로그램이 필요하면 먼저 업데이트하고, 서버와 모델을 설치한 뒤 서버 목록에 등록한다. 설치하는 동안 배포 웹서비스를 켜 둔다. `서버 끄기`는 그 컴퓨터의 서버를 끄고 자동 시작을 해제한다. Windows는 아래 방법으로 한 번 설치한다.

관리 프로그램 API(포트 8891, 연결 토큰 필요): `POST /v1/translation/setup` `{"url": 설치 스크립트 주소}`, `POST /v1/translation/stop`. 진행 상황은 `GET /health`의 `translation`에 나온다.

## 배포 센터에서 설치하기

1. `STT·번역 > 분산 워커 · 배포 센터…`(⌥⇧⌘W)를 열고 `배포 웹서비스 시작`을 누른다. 처음에는 서버 파일을 이 Mac의 GitHub 로그인으로 자동으로 받는다(저장소가 비공개라 다른 컴퓨터는 직접 받을 수 없다).
2. 다른 컴퓨터에서 화면의 주소나 QR을 열어 안내를 따르거나, `대량번역 나누기`의 명령을 복사해 실행한다.
3. 설치가 끝나면 서버가 자동 시작으로 등록되고 VAutoLang의 서버 목록에도 추가된다. 8848을 다른 프로그램이 쓰고 있으면 다음 빈 포트를 쓴다.

재부팅해도 그 Mac에 로그인하면 관리 프로그램과 서버가 자동으로 켜진다. 공유기가 다른 IP를 줘도, 배포 센터에 연결된 컴퓨터라면 신호가 오는 즉시 VAutoLang이 새 주소로 바꾸고 다시 연결한다. 배포 웹서비스가 켜져 있어야 하므로 `앱 열 때 자동 시작`을 켜 둔다. VAutoLang이 있는 Mac의 IP가 바뀌면 다른 컴퓨터가 신호를 보내지 못하니, 공유기에서 이 Mac의 IP를 고정해 둔다.

인터넷 주소를 열 수 없으면 `설치 파일 저장…`으로 ZIP을 만들어 옮기고 안의 `README.md`를 따른다. 이때는 주소와 `.env`의 API 키를 `설정 > 서버`에 직접 등록한다.

- Apple Silicon: `.[mlx,audio]`
- Windows/Linux CPU 또는 NVIDIA: `.[cpu,llamacpp,audio]`

끄고 자동 시작을 해제하려면 설치한 컴퓨터에서 `~/.vautolang-stt-server/service.sh stop`을 실행한다. MP4 처리를 위해 ffmpeg가 필요하다.

## 워커 관리

`분산 워커 · 배포 센터…`(⌥⇧⌘W)의 `워커 관리`에서 컴퓨터를 고른다.

- **모델**: `모델 추가…`로 그 컴퓨터가 돌릴 수 있는 모델을 받고, `사용`으로 기본 모델을 바꾸고, `…` 메뉴에서 메모리에서 내리거나 지운다. 쓰고 있는 모델은 지울 수 없다. STTLMMServer의 관리 API(`/v1/models/*`, `/v1/admin/defaults`)를 쓰므로 Windows도 된다.
- **이 Mac의 모델 보내기**: `모델 추가… > 이 Mac의 모델`에서 이 Mac에 받아 둔 번역 모델을 골라 보낸다. 그 컴퓨터는 인터넷에서 다시 받지 않는다.
  - 보낼 수 있는 것은 파일 하나짜리 GGUF와 MLX 번역 모델이다. MLX는 Apple Silicon Mac에서만 돈다. 받아쓰기 모델(WhisperKit, Cohere)과 Qwen 4는 보내지 않는다.
  - 연결이 끊기면 서버가 받은 곳부터 잇는다. 앱을 껐어도 6시간 안에 같은 모델을 다시 보내면 이어진다. 그 서버가 다시 켜졌으면 처음부터 보낸다. 취소하면 받다 만 파일도 지운다.
  - 기본으로 쓰게 고르면 시험 번역이 될 때만 바꾸고, 안 되면 쓰던 모델을 그대로 둔다.
  - Mac에서 GGUF는 `gguf_engine.sh`가 준비한 `llama-server`로 돈다. 예전에 설치한 Mac은 처음 보낼 때 서버 파일을 한 번 새로 깐다(엔진 18MB만 인터넷에서 받는다). 엔진 기록은 `logs/gguf.log`에 남는다.
- **다시 시작**: 번역 서버를 껐다 켠다. 작업 중이면 새 작업을 그만 맡기고 끝난 뒤 다시 시작할 수 있다. 관리 프로그램만 다시 시작할 수도 있다. 관리 프로그램이 있는 Mac·Linux만 된다.
- **버전**: 배포 중인 버전으로 업데이트하거나 `받을 버전`에서 한 버전에 고정한다. 예전 버전에 고정하면 되돌리기가 되고, 다시 켜도 지킨다. 고정한 배포본은 지울 수 없다.
- **살펴보기**: CPU·메모리·디스크, 처리 중인 작업, 최근 오류, 서버 기록을 본다. 앱이 켜져 있는 동안 1분마다(화면을 열면 5초마다) 확인하고, 끊김과 바꾼 내용은 `기록`에 300건까지 남는다.

관리 프로그램 API(연결 토큰 필요): `GET /v1/admin/machine`, `GET /v1/admin/logs/{server|qwen4|gguf|agent}`, `POST /v1/admin/restart`, `POST /v1/translation/restart`, `POST /v1/translation/remove-qwen4`. 예전 버전에는 없으므로 새 앱을 배포하고 그 컴퓨터를 한 번 업데이트해야 한다.

## Qwen 4 쓰기

메모리 32GB 이상인 Apple Silicon Mac에 설치할 수 있다. 대량번역 `처리 설정`의 서버 목록에서 `모델 > Qwen 4 설치…`를 누른다. 그 컴퓨터가 배포 센터에 연결돼 있어야 한다. 연결하지 않았으면 그 Mac의 터미널에서 설치 명령의 주소 끝에 `&model=qwen4`를 붙여 실행한다.

- 모델 파일은 28.7GB(UD-IQ3_XXS)이고, 이 가운데 11.5GB는 찾아보기 표라서 메모리에 올리지 않고 디스크에서 읽는다.
- 다 받은 뒤 시험 번역이 되고 충분히 빠를 때만 바꾼다. 실패하면 쓰던 서버와 모델을 그대로 둔다. 끊기면 다음에 이어서 받는다.
- 주소와 API는 그대로다. 번역 엔진만 llama.cpp의 `llama-server`로 바뀌며, `/v1/chat/completions`에서 `response_format`(JSON 스키마)도 지킨다.
- 편집에도 쓰려면 편집용 LLM 설정에서 `원격 서버의 Qwen 4`를 고른다. 연결되지 않으면 이 Mac의 자체 모델로 편집한다. 장면 이미지는 이 Mac의 모델이 본다.
- `기본 모델로 되돌리기`를 해도 받은 파일은 `~/.vautolang-stt-server/qwen4`에 남는다.

## 직접 설치

STTLMMServer 저장소의 README대로 설치한 다음 외부 PC에서 접근할 수 있도록 실행한다.

```sh
sttlmm serve --host 0.0.0.0 --port 8848 --profile balanced
```

API 키를 설정했다면 VideoLingo에도 동일한 키를 입력한다. 연결 확인은 공개 `/health`뿐 아니라 인증이 필요한 `/v1/system`까지 검사하므로 키가 틀리면 연결 실패로 표시된다.

인터넷이나 신뢰할 수 없는 네트워크를 통과할 때는 VPN 또는 HTTPS 리버스 프록시를 사용한다.
