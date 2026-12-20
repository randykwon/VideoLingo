# 영상 분석에서 편집 제안까지

**첫 적용 대상으로 자동컷과 영상 색인의 연결을 권한다.** 현재 앱에서 장면 전환 시각을 이미 추출한다. 이 정보를 편집 도우미가 검색하는 샷 목록에 전달하면 화면이 바뀌기 전후를 분리해 검토할 수 있다. 아래 내용은 조사와 분리 실험 결과이며 새 분석 옵션은 아직 앱에 추가하지 않았다.

## 현재 코드에서 확인한 사항

- [SceneCutDetectionService](../Sources/VideoLingo/SceneCutDetectionService.swift)는 FFmpeg의 장면 점수를 사용하고 실패 시 AVFoundation 히스토그램으로 분석한다. [FootageIndexer](../Sources/VideoLingoCore/FootageIndex.swift)는 장면 경계 입력을 이미 지원한다. [FootageIndexService.build](../Sources/VideoLingo/FootageIndexService.swift)는 클립의 원본 경로와 대사를 넘기지만 장면 경계 인자를 생략한다. 따라서 대사가 없는 20초 이하 구간에서 서로 다른 화면이 같은 카드로 묶일 수 있다.
- 일반 샷은 15%, 50%, 85% 시각에서 프레임을 추출한다. 로컬 분류는 가운데 프레임을 주로 사용한다. 얼굴 수, 화면 밝기, 시각 태그가 있고 선택한 비전 모델로 설명을 보완할 수 있다. [영상 색인 화면](../Sources/VideoLingo/FootageStoryViews.swift)에 목표 길이와 제안 검토가 있다.
- [멀티캠](../Sources/VideoLingoCore/MultiVideoEditModels.swift)의 자동 전환 점수는 각도별 오디오 에너지와 화자 가중치를 사용한다. 모든 카메라가 같은 믹서 음원을 받으면 음량만으로는 누가 말하는지 구분하기 어렵다.
- [편집 에이전트 검색](../Sources/VideoLingoCore/EditAgentCatalog.swift)은 화면 설명·화자·대사를 활용한다. 같은 원본을 여러 번 사용한 경우 첫 사용 위치로만 연결되는 경로가 있어서, 편집 적용 시 원본 시각과 타임라인 클립 ID를 함께 지정해야 한다.

## 이 Mac에서 검증한 내용

| 실험 | 관찰 결과 | 해석 |
|---|---|---|
| 12초 무대사 테스트 영상에 FFmpeg 9.1 scdet 적용 | 임계값 8에서 3초, 6초, 9초 검출 | 세 경계를 색인 함수에 인자로 넘기면 12초 카드 한 장이 3초 카드 네 장으로 나뉨 |
| 움직이는 화면 사이에 검은 정지 화면 삽입 | blackdetect와 freezedetect가 같은 2~4초 구간을 검출 | 경고 한 건에 두 사유를 표시하고 페이드나 의도적 정지일 수 있어 자동 삭제는 보류 |
| 640×360 테스트 패턴 2초에 가우시안 흐림 강도 변경 | blurdetect 평균이 약 4.47에서 12.78로 증가 | 같은 촬영 조건에서 상대 비교에 사용. 모든 영상에 고정 임계값을 적용할 근거는 부족함 |
| Apple Vision 및 Sound Analysis 지원 항목 조회 | 정확도 우선 OCR에서 ko-KR 및 en-US 확인. 내장 소리 분류 303개 중 speech, music, laughter, applause 확인 | 지원 목록 조회만 수행했다. 실제 인터뷰나 공연의 인식 정확도는 측정하지 않았다. |

검출 실험은 로컬 합성 영상으로 진행했다. 실제 장편 영상의 속도, 얼굴별 발화 정확도, 비전 모델의 한국어 이해 성능을 추정하는 자료로 쓰면 안 된다. [FFmpeg 필터 문서](https://www.ffmpeg.org/ffmpeg-filters.html#scdet)에서 장면 검출 옵션을 확인할 수 있다. 기존 select 필터의 점수와 scdet 임계값은 따로 보정해야 한다.

## 권장 구현 순서

### 1. 로컬에서 장면과 품질을 색인

1. 원본마다 자동컷을 한 번 계산하고 초 단위 원본 경계 목록을 저장한다. 이미 잘린 타임라인의 시각을 원본 시각으로 그대로 넘기지 않는다. 속도 변경·역재생·반복 사용 시 기존 클립별 매핑을 검증한다.
2. 화면 경계와 문장 경계를 따로 보관한다. 무대사 구간에는 기존 sceneCuts 입력을 사용하고, 말하는 중 화면이 바뀌면 영상만 전환하고 오디오와 자막은 유지하는 후보를 만든다. 기존 최소 길이 규칙에 묻히는 짧은 컷은 별도 표시한다.
3. [FFmpeg 검은 화면 검출](https://www.ffmpeg.org/ffmpeg-filters.html#blackdetect), [정지 구간 검출](https://www.ffmpeg.org/ffmpeg-filters.html#freezedetect), [흐림 분석](https://www.ffmpeg.org/ffmpeg-filters.html#blurdetect)을 품질 경고로 합친다. 빠른 팬을 컷으로 잘못 잡는다면 [PySceneDetect AdaptiveDetector](https://www.scenedetect.com/docs/api/detectors.html)를 비교 실험한다.
4. [Apple Vision 이미지 유사도](https://developer.apple.com/documentation/vision/analyzing-image-similarity-with-feature-print)로 연속 샷과 비슷한 테이크를 묶는다. 동일 인물의 다른 대사까지 중복으로 삭제하지 않도록 대사와 길이도 비교한다. [미적 점수](https://developer.apple.com/documentation/vision/calculateimageaestheticsscoresrequest)는 후보를 정렬할 때에만 보조 지표로 사용한다.

### 2. 검색한 구간을 바로 편집

- [Apple Vision 문자 인식](https://developer.apple.com/documentation/vision/recognizetextrequest)으로 간판·제품명·발표 슬라이드 문구와 표시 시간을 추출한다. 저해상도 샘플에서 문구가 작으면 후보 프레임만 고해상도로 재검사한다.
- [Apple Sound Analysis](https://developer.apple.com/documentation/soundanalysis)로 웃음·박수·대화·음악 후보를 표시한다. “박수 직전 2초부터 끝난 뒤 1초까지 모아 줘”를 구간 목록으로 변환한다. 관객 웃음소리만으로 특정 출연자가 웃었다고 판정하지 않는다.
- 장면 카드에 썸네일, 원본·시각, 대사, 검출 이유, 품질 경고를 표시한다. 사용자는 카드를 눌러 미리 보고 여러 개를 골라 클립 보관함에 담거나 V1에 이어 붙인다. V2~V4로 보낼 때는 기준 음향 유지 여부를 표시한다. 타임라인을 변경하기 전에 전체 길이와 겹치는 구간을 보여준다.
- 구간 분석 결과는 원본 식별자·크기·수정 시각·분석 엔진 버전·설정별로 저장한다. 자막 변경 시 대사 연결만 갱신한다. 파일 목록 캐시와 대용량 프레임·특징 데이터는 분리한다.

### 3. 멀티캠과 정밀 분석

- “질문 뒤 상대방 표정으로 전환” 요청은 카메라 동기화 → 대사 끝 검출 → 대상 카메라의 얼굴 추적 → 짧은 후보 미리보기 순서로 처리한다. [Light-ASD](https://github.com/Junhua-Liao/Light-ASD)는 얼굴 움직임과 소리의 관계를 이용한 화면 속 발화자 검출 후보이고, [WhisperX](https://github.com/m-bain/whisperX)는 단어 시각 정렬과 화자 분리 후보이다. 서로 다른 기능이므로 화면 밖 발화나 겹친 대화는 불확실성을 표시한다.
- [Apple Vision 광학 흐름](https://developer.apple.com/documentation/vision/vntrackopticalflowrequest)은 움직임이 중요한 후보만 분석한다. 비용이 높으므로 전체 4K 프레임에 상시 실행하지 않는다.
- [Qwen3-VL](https://huggingface.co/Qwen/Qwen3-VL-4B-Instruct)은 추린 장면 묶음의 설명과 맥락 판단에, [SAM 2](https://github.com/facebookresearch/sam2)는 사용자가 지정한 물체의 마스크 추적에 적합한 실험 후보다. 별도 가중치·런타임과 Mac 메모리 사용량, 배포 조건을 확인해야 한다. 이 조사에서 설치하거나 외부로 영상을 보내지 않았다.

## 도입 판단 기준

인터뷰, 빠른 카메라 이동, 발표, 공연, 정지 화면을 의도적으로 사용한 영상으로 각각 검증한다. 장면 경계 전후 0.25초 내 정답률과 누락률, 검색 상위 5개 적중률, 대사 중간을 끊은 횟수, 멀티캠 오전환 수, 재분석 시간, 편집 중 프레임 지연을 기존 동작과 비교한다. 실제 프로젝트에서는 원본·잠금 트랙 보존 및 한 번의 실행 취소로 복구되는지 확인한 뒤 자동 적용 범위를 넓힌다.
