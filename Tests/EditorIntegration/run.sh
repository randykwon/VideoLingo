#!/bin/bash
# Requires a Debug build with testability enabled and a graphical macOS session.
set -euo pipefail
cd "$(dirname "$0")"
d="${DEBUG_PRODUCTS:-$PWD/../../.build/DerivedData/Build/Products/Debug}"
app="$d/VAutoLang.app/Contents/MacOS"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
ffmpeg -v error -f lavfi -i testsrc2=duration=12:size=320x180:rate=24 "$scratch/example.mp4"
ffmpeg -v error -f lavfi -i color=black:s=320x180:r=12:d=3 \
    -f lavfi -i color=white:s=320x180:r=12:d=3 \
    -f lavfi -i color=black:s=320x180:r=12:d=3 \
    -f lavfi -i color=white:s=320x180:r=12:d=3 \
    -f lavfi -i anullsrc=r=16000:cl=mono:d=12 \
    -filter_complex '[0:v][1:v][2:v][3:v]concat=n=4:v=1:a=0[v]' \
    -map '[v]' -map 4:a "$scratch/SceneCheck.mp4"
ffmpeg -v error -f lavfi -i testsrc2=duration=4:size=1920x1080:rate=60 \
    -f lavfi -i sine=frequency=440:duration=4 -c:v libx264 -preset ultrafast -crf 24 -c:a aac "$scratch/PreviewPlayback.mp4"
ffmpeg -v error -i "$scratch/PreviewPlayback.mp4" -c copy "$scratch/MPVPlayback.mkv"
# SAMPLE=.build/samples/1 이면 재생 검사가 make-samples.sh로 만든 진짜 영상을 씁니다.
[[ -z "${SAMPLE:-}" ]] || SAMPLE="$(cd ../.. && cd "$(dirname "$SAMPLE")" && pwd)/$(basename "$SAMPLE")"
ffmpeg -v error -f lavfi -i color=black:s=64x36:r=5:d=2 "$scratch/blank-clip.mp4"
ffmpeg -v error -f lavfi -i color=black:s=320x180 -frames:v 1 "$scratch/blank.png"
# CHECKS="ChatTools EditProjects" 처럼 일부만 골라 여러 개를 동시에 돌릴 수 있습니다.
for check in ${CHECKS:-PhotoChat FaceFinder FaceBank PeopleWiki PersonScanLoad PreviewPlayback MPVPlayback LibraryChanges LibraryBrowsing EditorFiles DeleteWhilePlaying UnplayableVideos SlowDisk MultiViewFit FullScreenList SoloPreview RulerScroll ModeSwitch VideoLaneDrag EditHistoryRestart EditProjects SceneCheck RandomCut PersonIndexChat ChatHistory ChatTools AgentReview ModelFolder WorkerSelect AnalysisWorker ReleaseVersions InstallCenter TranslationWorker WorkerManage BatchLocalServer BatchQueue BatchRestore BatchIdle BatchStop PartialWork Retranslate RemoteWork ChatWebDub WorkPlace WebDownload EditShare EnginePreference SpeakerEdit SpeakerCards SpeakerPeople Dubbing EditorDub VoiceCompare ScreenCaption PictureDirection SafeOutputs KeyframeExport}; do
    fixture="$scratch/example.mp4"
    if [[ -f "$scratch/$check.mp4" ]]; then fixture="$scratch/$check.mp4"; fi
    if [[ "$check" == MPVPlayback ]]; then fixture="$scratch/MPVPlayback.mkv"; fi
    if [[ -n "${SAMPLE:-}" && "$check" == PreviewPlayback ]]; then fixture="$SAMPLE.mp4"; fi
    if [[ -n "${SAMPLE:-}" && "$check" == MPVPlayback ]]; then fixture="$SAMPLE.mkv"; fi
    swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macos26.0" -I "$d" -F "$d" \
        -Xlinker -rpath -Xlinker "$d" -Xlinker -rpath -Xlinker "$app" \
        -framework VideoLingoCore "$app/VAutoLang.debug.dylib" "$check.swift" ReviewStub.swift -o "$scratch/$check"
    if [[ "$check" == EditorDub ]]; then
        mkdir -p "$scratch/dub-home"
        ffmpeg -v error -f lavfi -i testsrc2=duration=30:size=320x180:rate=24 \
            -f lavfi -i sine=frequency=440:duration=30 -c:v libx264 -preset ultrafast -c:a aac "$scratch/EditorDub.mp4"
        CFFIXED_USER_HOME="$scratch/dub-home" "$scratch/$check" "$scratch/EditorDub.mp4"
        continue
    fi
    if [[ "$check" == WorkerSelect ]]; then
        # 진짜 페어링 목록과 설정을 건드리지 않도록 임시 홈에서 돌립니다.
        mkdir -p "$scratch/home"
        CFFIXED_USER_HOME="$scratch/home" "$scratch/$check"
        continue
    fi
    if [[ "$check" == EditShare ]]; then
        mkdir -p "$scratch/share-home"
        CFFIXED_USER_HOME="$scratch/share-home" "$scratch/$check"
        continue
    fi
    if [[ "$check" == LibraryBrowsing ]]; then
        mkdir -p "$scratch/library-home"
        CFFIXED_USER_HOME="$scratch/library-home" "$scratch/$check" "$scratch/blank-clip.mp4" "$scratch/PreviewPlayback.mp4"
        continue
    fi
    if [[ "$check" == EditorFiles ]]; then
        mkdir -p "$scratch/files-home"
        CFFIXED_USER_HOME="$scratch/files-home" "$scratch/$check" ${SAMPLE:+"$SAMPLE.mp4"} "$scratch/example.mp4" "$scratch/PreviewPlayback.mp4"
        continue
    fi
    if [[ "$check" == KeyframeExport ]]; then
        mkdir -p "$scratch/keyframe-home"
        ffmpeg -v error -f lavfi -i "color=black:s=640x360:r=30:d=60,drawbox=x=280:y=140:w=80:h=80:color=white:t=fill" \
            -f lavfi -i sine=frequency=440:duration=60 -c:v libx264 -preset ultrafast -c:a aac "$scratch/KeyframeExport.mp4"
        CFFIXED_USER_HOME="$scratch/keyframe-home" "$scratch/$check" "$scratch/KeyframeExport.mp4"
        continue
    fi
    if [[ "$check" == MultiViewFit ]]; then
        mkdir -p "$scratch/multi-home"
        CFFIXED_USER_HOME="$scratch/multi-home" "$scratch/$check" "$scratch/example.mp4" "$scratch/PreviewPlayback.mp4"
        continue
    fi
    if [[ "$check" == VoiceCompare ]]; then
        # 높이가 다른 두 목소리가 번갈아 말하는 영상입니다.
        mkdir -p "$scratch/voice-home" "$scratch/RemoteWorker"
        cp "$d"/VAutoLang.app/Contents/Resources/RemoteWorker/voice_*.wav "$scratch/RemoteWorker/"
        say -v Samantha -o "$scratch/high.aiff" "Good morning everyone, it is a lovely day for a walk outside."
        say -v Daniel -o "$scratch/low.aiff" "Thank you very much, I would like to join you after lunch today."
        ffmpeg -v error -f lavfi -i testsrc2=duration=20:size=640x360:rate=24 -i "$scratch/high.aiff" -i "$scratch/low.aiff" \
            -filter_complex '[1:a]apad,atrim=0:8[a];[2:a]apad,atrim=0:12[b];[a][b]concat=n=2:v=0:a=1[v]' \
            -map 0:v -map '[v]' -c:v libx264 -preset ultrafast -c:a libopus "$scratch/VoiceCompare.mkv"
        CFFIXED_USER_HOME="$scratch/voice-home" "$scratch/$check" "$scratch/VoiceCompare.mkv"
        continue
    fi
    if [[ "$check" == UnplayableVideos ]]; then
        mkdir -p "$scratch/unplayable-home"
        CFFIXED_USER_HOME="$scratch/unplayable-home" "$scratch/$check" "$scratch/UnplayableFiles"
        continue
    fi
    if [[ "$check" == DeleteWhilePlaying ]]; then
        mkdir -p "$scratch/delete-home"
        ffmpeg -v error -f lavfi -i testsrc2=duration=60:size=1920x1080:rate=30 \
            -f lavfi -i sine=frequency=440:duration=60 -c:v libx264 -preset ultrafast -crf 28 -c:a aac "$scratch/DeletePlay.mp4"
        CFFIXED_USER_HOME="$scratch/delete-home" "$scratch/$check" "${SAMPLE:-$scratch/DeletePlay}.mp4"
        continue
    fi
    if [[ "$check" == SlowDisk ]]; then
        mkdir -p "$scratch/slow-home"
        clang -dynamiclib -o "$scratch/SlowDisk.dylib" SlowDisk.c
        CFFIXED_USER_HOME="$scratch/slow-home" DYLD_INSERT_LIBRARIES="$scratch/SlowDisk.dylib" "$scratch/$check" "$scratch/example.mp4"
        continue
    fi
    if [[ "$check" == ModeSwitch ]]; then
        mkdir -p "$scratch/mode-home"
        ffmpeg -v error -f lavfi -i testsrc2=duration=60:size=1920x1080:rate=30 \
            -f lavfi -i sine=frequency=440:duration=60 -c:v libx264 -preset ultrafast -crf 24 -c:a aac "$scratch/ModeSwitch.mp4"
        ffmpeg -v error -i "$scratch/ModeSwitch.mp4" -c copy "$scratch/ModeSwitch.mkv"
        CFFIXED_USER_HOME="$scratch/mode-home" "$scratch/$check" "${SAMPLE:-$scratch/ModeSwitch}.mp4" "${SAMPLE:-$scratch/ModeSwitch}.mkv"
        continue
    fi
    if [[ "$check" == SpeakerEdit || "$check" == SpeakerCards || "$check" == SpeakerPeople || "$check" == Dubbing || "$check" == WorkPlace || "$check" == ScreenCaption ]]; then
        mkdir -p "$scratch/$check-home"
        CFFIXED_USER_HOME="$scratch/$check-home" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == FullScreenList ]]; then
        mkdir -p "$scratch/full-home"
        CFFIXED_USER_HOME="$scratch/full-home" "$scratch/$check" "$scratch/blank-clip.mp4"
        continue
    fi
    if [[ "$check" == AnalysisWorker ]]; then
        mkdir -p "$scratch/analysis-home"
        CFFIXED_USER_HOME="$scratch/analysis-home" WORKER_APP="$d/VAutoLang.app" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == ReleaseVersions ]]; then
        mkdir -p "$scratch/release-home"
        CFFIXED_USER_HOME="$scratch/release-home" WORKER_APP="$d/VAutoLang.app" "$scratch/$check"
        continue
    fi
    if [[ "$check" == WorkerManage ]]; then
        mkdir -p "$scratch/manage-home"
        CFFIXED_USER_HOME="$scratch/manage-home" WORKER_APP="$d/VAutoLang.app" "$scratch/$check"
        continue
    fi
    if [[ "$check" == InstallCenter ]]; then
        mkdir -p "$scratch/install-home"
        CFFIXED_USER_HOME="$scratch/install-home" WORKER_SCRIPTS="$PWD/../../tools/RemoteWorker" "$scratch/$check"
        continue
    fi
    if [[ "$check" == WebDownload ]]; then
        mkdir -p "$scratch/web-home"
        CFFIXED_USER_HOME="$scratch/web-home" "$scratch/$check" "$scratch/PreviewPlayback.mp4"
        continue
    fi
    if [[ "$check" == BatchQueue ]]; then
        mkdir -p "$scratch/queue-home"
        CFFIXED_USER_HOME="$scratch/queue-home" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == BatchIdle ]]; then
        mkdir -p "$scratch/idle-home"
        CFFIXED_USER_HOME="$scratch/idle-home" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == BatchStop ]]; then
        mkdir -p "$scratch/stop-home"
        ffmpeg -v error -f lavfi -i anullsrc=r=16000:cl=mono -t 7200 -c:a aac -b:a 16k "$scratch/hours.m4a"
        CFFIXED_USER_HOME="$scratch/stop-home" "$scratch/$check" "$scratch/SceneCheck.mp4" "$scratch/hours.m4a"
        continue
    fi
    if [[ "$check" == PartialWork || "$check" == RemoteWork || "$check" == Retranslate || "$check" == ChatWebDub ]]; then
        # XPC 서비스는 앱 묶음 안에서만 찾을 수 있어 시험용 묶음을 만듭니다.
        bundle="$scratch/$check.app/Contents"
        mkdir -p "$bundle/MacOS" "$bundle/XPCServices" "$bundle/Frameworks"
        cp "$scratch/$check" "$bundle/MacOS/"
        cp -R "$app/../XPCServices/VideoLingoAIService.xpc" "$bundle/XPCServices/"
        cp -R "$d/VideoLingoCore.framework" "$bundle/Frameworks/"
        plutil -create xml1 "$bundle/Info.plist"
        for pair in CFBundleIdentifier=local.vautolang.$check CFBundleExecutable=$check CFBundlePackageType=APPL; do
            plutil -insert "${pair%%=*}" -string "${pair#*=}" "$bundle/Info.plist"
        done
        codesign -f -s - "$scratch/$check.app" 2>/dev/null
        ffmpeg -y -v error -f lavfi -i testsrc=s=160x90:r=5 -f lavfi -i sine=f=300:r=16000 -t "$([[ "$check" == Retranslate ]] && echo 600 || echo 290)" -c:v h264_videotoolbox -c:a aac "$scratch/part.mp4"
        ffmpeg -y -v error -f lavfi -i sine=f=500:r=24000 -t 1 "$scratch/part.wav"
        if [[ "$check" == ChatWebDub ]]; then
            mkdir -p "$scratch/web-home"
            CFFIXED_USER_HOME="$scratch/web-home" "$bundle/MacOS/$check" "$scratch/part.mp4" "$scratch/part.wav"
            continue
        fi
        "$bundle/MacOS/$check" "$scratch/part.mp4" "$scratch/part.wav"
        continue
    fi
    if [[ "$check" == BatchRestore ]]; then
        mkdir -p "$scratch/restore-home"
        CFFIXED_USER_HOME="$scratch/restore-home" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == BatchLocalServer || "$check" == GlimmerLocal ]]; then
        # 모델은 설정된 폴더의 것을 읽기만 합니다. MODELS로 바꿀 수 있습니다.
        mkdir -p "$scratch/batch-home"
        models="${MODELS:-$(defaults read com.vvv.VideoLingo VideoLingo.managedModelsFolder 2>/dev/null || echo "$HOME/Library/Application Support/VideoLingo/ManagedModels")}"
        CFFIXED_USER_HOME="$scratch/batch-home" MODELS="$models" "$scratch/$check" "$scratch/SceneCheck.mp4"
        continue
    fi
    if [[ "$check" == TranslationWorker ]]; then
        mkdir -p "$scratch/translation-home"
        if [[ "${REAL_INSTALL:-}" == 1 ]]; then
            say -v Samantha -o "$scratch/speech.aiff" "The weather is beautiful today. Let us go for a walk in the park and have lunch by the river."
            ffmpeg -v error -f lavfi -i color=black:s=320x180:r=12 -i "$scratch/speech.aiff" -shortest "$scratch/speech.mp4"
            fixture="$scratch/speech.mp4"
        fi
        CFFIXED_USER_HOME="$scratch/translation-home" WORKER_APP="$d/VAutoLang.app" WORKER_SCRIPTS="$PWD/../../tools/RemoteWorker" "$scratch/$check" "$fixture"
        continue
    fi
    if [[ "$check" == FaceFinder ]]; then
        mkdir -p "$scratch/face-home"
        CFFIXED_USER_HOME="$scratch/face-home" "$scratch/$check"
        continue
    fi
    if [[ "$check" == FaceBank ]]; then
        # 진짜 얼굴 뱅크를 건드리지 않도록 임시 홈에서 돌립니다. SFACE와 PHOTOS가 없으면 건너뜁니다.
        mkdir -p "$scratch/bank-home"
        CFFIXED_USER_HOME="$scratch/bank-home" "$scratch/$check"
        continue
    fi
    if [[ "$check" == PeopleWiki ]]; then
        mkdir -p "$scratch/wiki-home"
        ffmpeg -v error -f lavfi -i testsrc2=duration=12:size=640x360:rate=24 -f lavfi -i sine=frequency=300:duration=12 -c:v libx264 -preset ultrafast -c:a aac "$scratch/PeopleWikiClip.mp4"
        CFFIXED_USER_HOME="$scratch/wiki-home" "$scratch/$check" "$scratch/PeopleWikiClip.mp4"
        continue
    fi
    if [[ "$check" == PersonScanLoad ]]; then
        mkdir -p "$scratch/scan-home"
        CFFIXED_USER_HOME="$scratch/scan-home" "$scratch/$check"
        continue
    fi
    if [[ "$check" == PhotoChat ]]; then
        "$scratch/$check" "$fixture" "$scratch/blank.png" -editChat.speakReplies NO
        continue
    fi
    "$scratch/$check" "$fixture" -editor.backgroundSheets YES -editChat.speakReplies NO -desk.v1Height 56 -desk.quality 720
done
