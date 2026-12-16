# VideoLingo

[한국어](README.md) | [English](README.en.md)

MP4를 재생하면서 별도 XPC 프로세스에서 로컬 STT, 다국어 번역, 번역 음성 생성을 수행하는 Swift macOS 앱입니다. 결과는 청크마다 SQLite에 저장되어 앱을 종료하거나 작업이 실패해도 이어서 처리할 수 있습니다.

## 구현된 기능

- `AVPlayer` 기반 MP4 재생
- XPC 서비스 기반 비동기 AI 처리
- 30초 오디오 청크 추출
- WhisperKit/Core ML 기반 Whisper Large v3 로컬 STT 및 모델 자동 다운로드
- macOS Foundation Models 기반 온디바이스 번역
- TTSKit/Qwen3-TTS 기반 번역 음성 및 모델 자동 다운로드
- 원음 볼륨을 낮추고 번역 음성을 합성한 `dubbed-<language>.mp4` 생성
- SQLite WAL과 청크 단위 트랜잭션
- SQLite busy timeout·잠금 재시도·연결 재사용 및 동일 작업 중복 실행 차단
- 완료된 STT를 재사용하여 새 언어 번역이나 TTS만 추가
- 플레이어 번역 자막 오버레이
- 마우스로 이동할 수 있고 색상을 저장하는 플레이어 자막
- 전체화면에서 영상만 표시하는 영화관 보기
- SRT 내보내기

## macOS 멀티 트랙 편집

타임라인의 **트랙 추가** 메뉴에서 영상·오디오·자막을 추가합니다. Finder, 미디어 빈, 영상·BGM 보관함에서도 파일을 끌어올 수 있습니다.

| 놓는 곳 | 동작 |
| --- | --- |
| V1 · A1 | 영상을 가장 가까운 클립 경계에 삽입합니다. 기존 클립을 끌면 순서가 바뀝니다. |
| 미리보기 또는 영상 오버레이 행 | 영상·이미지를 새 PiP 트랙으로 추가합니다. 미리보기에서는 재생 헤드 위치를 사용합니다. |
| 오디오 또는 BGM 행 | 파일마다 독립된 오디오 트랙을 추가합니다. 영상 파일을 놓으면 소리만 사용합니다. |
| 눈금자 또는 자막 행 | SRT·VTT 파일을 원래 시간에 맞춰 새 자막 트랙으로 추가합니다. |

영상 레이어를 좌우로 끌면 시작 시간이, 위아래로 끌면 합성 순서가 바뀝니다. 미리보기에서 PiP를 끌어 네 모서리 중 하나에 놓을 수 있습니다. 추가 오디오를 좌우로 끌어 시작 시간을 맞추고, 행 왼쪽에서 음소거·음량·반복을 조절합니다. 편집은 ⌘Z로 취소할 수 있습니다.

V1이 전체 길이를 결정합니다. 추가 영상·오디오는 파일 한 개당 한 행이며, 내보내면 영상 하나와 믹싱된 오디오 하나로 합쳐집니다. 다중 영상 합성에는 FFmpeg가 필요합니다. MP4 출력은 H.264, HEVC, AV1, VP9를 지원합니다. AV1과 VP9는 각각 FFmpeg의 `libsvtav1`과 `libvpx-vp9` 인코더가 필요합니다.

### 편집용 LLM 선택

**AI 자동 편집 → 톱니바퀴 → 자체 모델 · 서버 관리 → 편집용 LLM**에서 GGUF 모델을 다운로드하거나 로컬 파일을 추가한 뒤 **편집에 적용**을 누르세요. 번역용 서버(18883)와 편집용 서버(18884)는 모델 선택과 실행 상태를 별도로 관리합니다. 모델 파일은 공유하므로 삭제하면 양쪽에서 사용할 수 없게 됩니다.

**오픈웨이트 모델 추가…**를 누르면 Hugging Face의 공개 GGUF 모델을 다운로드순 또는 최근 수정순으로 검색할 수 있습니다. 모델명, `작성자/저장소` 또는 저장소 주소를 입력하세요. 검색어를 비우면 선택한 정렬 순서로 최대 40개를 표시합니다.

1. 저장소를 선택하고 모델 설명과 라이선스를 확인합니다. 편집용으로는 채팅을 지원하는 Instruct 모델을 권장합니다.
2. 원하는 양자화 파일을 선택하고 용량이 표시된 다운로드 버튼을 누릅니다. 편집용 LLM 탭에서 진행률을 확인하거나 취소할 수 있습니다.
3. 파일 크기, GGUF 헤더와 SHA-256 검증이 끝나면 **편집에 적용**을 누릅니다. 다운로드를 취소한 항목은 목록에서 다시 받거나 제거할 수 있습니다.

앱 내 검색 설치는 SHA-256 정보가 있는 공개 단일 GGUF 파일을 지원합니다. 접근 승인이 필요한 모델은 사용 권한을 받은 뒤 **로컬 GGUF 추가…**로 가져오세요. 모델 구조와 사용 가능한 메모리에 따라 내장 llama.cpp에서 실행되지 않을 수 있습니다.

편집 전용 서버의 기본 컨텍스트는 8,192토큰입니다. 긴 대본에는 모델과 메모리가 허용하는 범위에서 16,384 또는 32,768토큰을 선택할 수 있습니다. 실행 중인 편집 서버는 설정 변경 시 자동으로 재시작됩니다. 입력 한도를 넘는 대본은 시간 순서와 편집 지시를 유지하며 일부 문장을 골라 전송합니다.

**AI 자동 편집 → 톱니바퀴**에서 설치된 로컬 모델, 앱 설정 공유, 외부 서버 중 하나를 선택합니다. **외부 · 직접 지정 LLM**에서 OpenRouter, OpenAI 또는 호환 서버를 선택하고 필요한 API 키를 입력합니다. **웹 모델 목록 새로고침**을 누르면 서버에서 모델 목록을 가져옵니다. 등록일 정보가 있는 모델은 최신순으로 표시합니다. 검색 후 채팅을 지원하는 모델을 선택하거나 모델 ID를 직접 입력하세요.

목록 조회는 모델 파일을 다운로드하지 않습니다. 외부 모델로 편집을 실행하면 자막과 지시문 등이 해당 서버로 전송됩니다. 편집 전용 키는 서버 주소별로 macOS 키체인에 저장합니다.

## 요구사항

- Apple Silicon Mac
- macOS 26 이상
- Xcode 26 이상
- XcodeGen
- 번역에는 Apple Intelligence가 활성화되어 있고 시스템 언어 모델이 사용 가능해야 합니다.

WhisperKit과 TTSKit 모델은 기능을 처음 실행할 때 내려받습니다. 정확도 중심의 `large-v3-v20240930_626MB` STT 모델을 기본값으로 사용하며, 저사양 환경에서는 `small`, `base`, `tiny`로 바꿀 수 있습니다. TTS를 선택하면 약 1GB의 기본 모델을 추가로 내려받습니다. 모델 다운로드 이후에는 오프라인으로 실행할 수 있습니다.

Whisper는 일반적인 텍스트 LLM은 아니지만, 음성을 입력받아 텍스트 토큰을 생성하는 encoder-decoder Transformer 모델입니다. 영상 STT에서는 오디오를 텍스트 LLM에 직접 넣는 방식보다 타임스탬프와 다국어 인식에 적합합니다.

## 빌드

```bash
./scripts/build_app.sh
open .build/DerivedData/Build/Products/Release/VideoLingo.app
```

또는 `VideoLingo.xcodeproj`를 Xcode에서 열고 `VideoLingo` scheme을 실행합니다. `project.yml`을 변경했다면 먼저 `xcodegen generate`를 실행합니다.

### iPhone 및 iPad

Xcode에서 `VideoLingoMobile` scheme과 iPhone/iPad 시뮬레이터 또는 연결된 기기를 선택해 실행합니다. 모바일 앱은 파일 앱에서 영상을 가져와 기기에 보관하고 재생하며, 화면 크기와 회전에 맞춰 iPhone 세로형 및 iPad 분할형 레이아웃으로 전환됩니다.

Mac 앱에서 영상을 처리한 뒤 `iPhone·iPad로 공유`를 선택하면 MP4, 원문 STT, 생성된 모든 언어의 번역 자막이 하나의 `.videolingo` 패키지로 저장됩니다. 이 파일을 AirDrop, iCloud Drive 또는 파일 앱으로 모바일 기기에 전달한 뒤 열면 영상과 자막 트랙을 함께 사용할 수 있습니다.

STT·번역·음성 합성·모자이크 연산 자체는 macOS XPC 서비스에서 실행됩니다. 모바일 앱은 Mac에서 생성된 결과 패키지의 수신·보관·재생과 자막 전환을 담당합니다.

### DMG 만들기

```bash
./scripts/build_dmg.sh
```

완성된 DMG는 `dist/VAutoLang-<version>.dmg`에 생성됩니다. 버전은 `project.yml`의 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`에서 단일 관리하며 `./scripts/bump_version.sh <version>`으로 갱신할 수 있습니다. 현재 스크립트는 로컬 실행용 ad-hoc 서명을 사용합니다. 외부 배포 시에는 Developer ID Application 인증서로 서명한 뒤 Apple 공증을 추가해야 합니다.

## 사용 순서

1. `MP4 영상 열기…`로 영상을 선택합니다.
2. STT 모델과 대상 언어를 선택합니다.
3. 실제 번역 음성 영상이 필요하면 `번역 음성 MP4 생성`을 켭니다.
4. `STT·번역 시작/재개`를 누릅니다.
5. 처리 중에도 영상을 계속 재생할 수 있습니다.
6. 재생 자막은 마우스로 끌어 옮기고 `설정 → 일반 → 화면 자막`에서 색상을 바꿀 수 있습니다.
7. 자막은 `SRT 내보내기`, 번역 영상은 `작업 결과 폴더 열기`에서 확인합니다.

## 저장 위치

```text
~/Library/Application Support/VideoLingo/
├── videolingo.sqlite
└── Jobs/<job-id>/
    ├── AudioChunks/
    ├── TranslatedSpeech/
    └── dubbed-<language>.mp4
```

영상 경로, STT 모델, 원본 언어가 같은 작업은 동일한 체크포인트를 사용합니다. 대상 번역 언어를 바꾸면 저장된 STT를 재사용합니다.

## 테스트

```bash
xcodebuild -project VideoLingo.xcodeproj \
  -scheme VideoLingo \
  -destination 'platform=macOS' \
  -derivedDataPath .build/TestDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  test
```

현재 자동 테스트는 SRT 타임코드/번역 선택과 SQLite 청크 원자 저장·재개 인덱스를 검증합니다.

## 주요 구조

- `Sources/VideoLingo`: SwiftUI 앱, 플레이어, 작업 UI
- `Sources/VideoLingoMobile`: iPhone/iPad 적응형 플레이어와 파일 가져오기
- `Sources/VideoLingoAIService`: XPC 서비스, 미디어/STT/번역/TTS 파이프라인
- `Sources/VideoLingoCore`: 공유 모델, SQLite 저장소, XPC 프로토콜, 자막 출력
- `Tests/VideoLingoCoreTests`: 체크포인트 및 자막 테스트

번역 모델이 사용 불가능한 Mac에서는 작업이 실패 상태로 기록되며, 이미 저장된 STT 청크는 그대로 보존됩니다. Apple Intelligence를 활성화한 뒤 같은 작업을 다시 시작하면 STT를 재사용해 번역부터 계속합니다.
