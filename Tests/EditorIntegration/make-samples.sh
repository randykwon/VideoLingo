#!/bin/bash
# 지금 앱에서 재생하는 영상으로 검사용 샘플을 만듭니다. 원본은 읽기만 합니다.
#   Tests/EditorIntegration/make-samples.sh [영상 파일]
#   SAMPLE=.build/samples/1 CHECKS="PreviewPlayback ModeSwitch" bash Tests/EditorIntegration/run.sh
# 앞·중간·뒤에서 60초씩: N.mkv는 원본 코덱 그대로, N.mp4는 1080p H.264입니다. git에 올라가지 않는 .build에만 둡니다.
set -euo pipefail
cd "$(dirname "$0")/../.."
out=.build/samples length=60
video="${1:-}"
[[ -n "$video" ]] || video=$(python3 -I - <<'P'
import json, os, plistlib, subprocess, sys
app = "/Applications/VAutoLang.app/Contents/MacOS/VAutoLang"
rows = [r.split(None, 1) for r in subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines()]
pids = [r[0] for r in rows if len(r) == 2 and r[1].strip() == app]
if not pids: sys.exit("앱이 켜져 있지 않습니다. 영상 파일을 직접 지정하세요.")
prefs = plistlib.loads(subprocess.run(["defaults", "export", "com.vvv.VideoLingo", "-"], capture_output=True).stdout)
last = prefs.get("lastMediaPath", "")
names = [l[1:] for l in subprocess.run(["lsof", "-Fn", "-p", ",".join(pids)], capture_output=True).stdout.decode("unicode_escape").encode("latin1").decode("utf-8", "replace").splitlines() if l.startswith("n/")]
cache = os.path.expanduser("~/Library/Caches/com.vvv.VideoLingo/MediaReadCache")
try: index = {e["sourcePath"]: os.path.join(cache, e["fileName"]) for e in json.load(open(cache + "/index.json"))["entries"].values()}
except OSError: index = {}
copy = index.get(last)
# 앱이 연 파일이 마지막으로 연 영상과 맞을 때만 고릅니다. 캐시 복사본이 온전하면 느린 외장 디스크 대신 그것을 읽습니다.
if copy in names and os.path.getsize(copy) == os.path.getsize(last): print(copy)
elif os.path.basename(last) and any(os.path.basename(n) == os.path.basename(last) for n in names): print(last)
else: sys.exit("지금 재생하는 영상을 찾지 못했습니다. 영상 파일을 직접 지정하세요.")
P
)
seconds=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$video" | cut -d. -f1)
rm -rf "$out.new"; mkdir -p "$out.new"
n=0
for percent in 10 50 85; do
    n=$((n + 1)); start=$((seconds * percent / 100))
    if ((start + length > seconds)); then start=$((seconds > length ? seconds - length : 0)); fi
    ffmpeg -nostdin -v error -ss "$start" -i "$video" -t $length -map 0:v:0 -map '0:a:0?' -c copy "$out.new/$n.mkv"
    nice ffmpeg -nostdin -v error -i "$out.new/$n.mkv" -t $length -vf 'scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1' \
        -c:v libx264 -preset ultrafast -crf 24 -pix_fmt yuv420p -c:a aac -movflags +faststart "$out.new/$n.mp4"
    echo "샘플 $n: ${start}초부터"
done
rm -rf "$out"; mv "$out.new" "$out"
