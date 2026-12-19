#!/bin/zsh
# VAutoLang.app을 /Applications에 안전하게 설치(교체)합니다.
#
# 스트리밍 데몬(launchd, KeepAlive)이 도는 중에 앱을 그냥 덮어쓰면, 파일이 바뀌는 사이에
# launchd가 데몬을 다시 띄우다 서명 검사(Launch Constraint Violation)에 걸려 죽습니다.
# 이 스크립트는 데몬을 먼저 멈추고 → 앱을 통째로 바꾼 뒤 → 데몬을 다시 등록합니다.
#
# 사용법:
#   scripts/install_app.sh                 # scripts/build_app.sh 결과(Release)를 설치
#   scripts/install_app.sh path/to/VAutoLang.app
#   scripts/install_app.sh --dry-run       # 무엇을 할지 보여 주기만 함
#
# 환경 변수(테스트용): INSTALL_DIR(기본 /Applications), AGENT_LABEL(기본 com.vvv.VideoLingo.streaming)
set -euo pipefail

cd "${0:A:h}/.."

APP_NAME="VAutoLang.app"
BUNDLE_ID="com.vvv.VideoLingo"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
AGENT_LABEL="${AGENT_LABEL:-com.vvv.VideoLingo.streaming}"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
DOMAIN="gui/$(id -u)"
SERVICE="$DOMAIN/$AGENT_LABEL"

DRY_RUN=0
SRC=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) SRC="$arg" ;;
  esac
done
SRC="${SRC:-$PWD/.build/DerivedData/Build/Products/Release/$APP_NAME}"
SRC="${SRC:A}"
DEST="$INSTALL_DIR/$APP_NAME"
EXE_REL="Contents/MacOS/VAutoLang"

say() { print -- "▸ $*"; }
fail() { print -u2 -- "✗ $*"; exit 1; }
run() {
  if (( DRY_RUN )); then print -- "  (dry-run) $*"; else "$@"; fi
}

# 지금 돌고 있는 데몬 pid(설치 위치의 실행 파일 + --streaming-daemon).
daemon_pids() { pgrep -f "^$DEST/$EXE_REL --streaming-daemon" || true; }
# 설치 위치에서 실행 중인 일반 앱(데몬 제외).
app_pids() {
  local pid
  for pid in $(pgrep -f "^$DEST/$EXE_REL" || true); do
    ps -o command= -p "$pid" | grep -q -- "--streaming-daemon" || print -- "$pid"
  done
}

# 1) 새 앱 확인
[[ -d "$SRC" ]] || fail "설치할 앱이 없습니다: $SRC  (먼저 scripts/build_app.sh 로 빌드하세요)"
[[ "${SRC:t}" == "$APP_NAME" ]] || fail "$APP_NAME 이 아닙니다: $SRC"
[[ "$SRC" != "${DEST:A}" ]] || fail "설치 위치의 앱을 자기 자신으로 덮어쓸 수 없습니다."
src_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$SRC/Contents/Info.plist" 2>/dev/null || true)
[[ "$src_id" == "$BUNDLE_ID" ]] || fail "번들 ID가 $BUNDLE_ID 가 아닙니다($src_id): $SRC"
codesign --verify --deep --strict "$SRC" 2>/dev/null || fail "새 앱의 서명이 올바르지 않습니다: $SRC"
src_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$SRC/Contents/Info.plist" 2>/dev/null || echo "?")
say "설치할 앱: $SRC (버전 $src_ver)"
say "설치 위치: $DEST"

# 2) 일반 앱이 열려 있으면 멈춤(작업 중인 내용을 잃지 않도록 직접 종료하게 함)
running=($(app_pids))
if (( ${#running} )); then
  fail "설치 위치의 VAutoLang이 실행 중입니다(pid ${running[*]}). 저장 후 종료하고 다시 실행하세요."
fi

# 3) 스트리밍 데몬 멈추기
agent_loaded=0
if launchctl print "$SERVICE" >/dev/null 2>&1; then
  agent_loaded=1
  say "스트리밍 데몬 멈춤: $AGENT_LABEL"
  run launchctl bootout "$SERVICE" || true
  if (( ! DRY_RUN )); then
    for _ in {1..50}; do
      [[ -z "$(daemon_pids)" ]] && break
      sleep 0.2
    done
    [[ -z "$(daemon_pids)" ]] || fail "데몬이 멈추지 않았습니다(pid $(daemon_pids | tr '\n' ' ')). 앱은 바꾸지 않았습니다."
  fi
else
  say "등록된 스트리밍 데몬 없음 — 건너뜀"
fi

# 실패하면 데몬을 원래대로 되돌립니다.
restart_agent() {
  if (( agent_loaded )) && [[ -f "$AGENT_PLIST" ]]; then
    launchctl bootstrap "$DOMAIN" "$AGENT_PLIST" 2>/dev/null || launchctl kickstart -k "$SERVICE" 2>/dev/null || true
  fi
}

# 4) 앱 교체: 옆에 복사·검사 → 기존 앱을 옆으로 치우고 새 앱을 제자리로(실패 시 되돌림)
STAGE="$INSTALL_DIR/.${APP_NAME}.installing-$$"
OLD="$INSTALL_DIR/.${APP_NAME}.previous-$$"
cleanup_on_error() {
  local code=$?
  if (( code != 0 )) && (( ! DRY_RUN )); then
    [[ -d "$STAGE" ]] && rm -rf "$STAGE"
    if [[ -d "$OLD" && ! -d "$DEST" ]]; then
      mv "$OLD" "$DEST" && print -u2 -- "↺ 기존 앱으로 되돌렸습니다."
    fi
    restart_agent
  fi
}
trap cleanup_on_error EXIT

say "새 앱 복사"
run ditto "$SRC" "$STAGE"
if (( ! DRY_RUN )); then
  codesign --verify --deep --strict "$STAGE" 2>/dev/null || fail "복사한 앱의 서명 검사에 실패했습니다."
fi
if [[ -d "$DEST" ]]; then
  run mv "$DEST" "$OLD"
fi
run mv "$STAGE" "$DEST"
[[ -d "$OLD" ]] && run rm -rf "$OLD"
say "앱 교체 완료"

# 5) 데몬 다시 등록하고 살아 있는지 확인
if (( agent_loaded )); then
  say "스트리밍 데몬 다시 시작"
  run launchctl bootstrap "$DOMAIN" "$AGENT_PLIST"
  if (( ! DRY_RUN )); then
    pid=""
    for _ in {1..50}; do
      pid=$(daemon_pids | head -1)
      [[ -n "$pid" ]] && break
      sleep 0.2
    done
    [[ -n "$pid" ]] || fail "데몬이 시작되지 않았습니다. 로그: ~/Library/Logs/VAutoLang-Streaming.log"
    sleep 4
    if kill -0 "$pid" 2>/dev/null; then
      say "스트리밍 데몬 정상 실행 중 (pid $pid)"
    else
      fail "데몬(pid $pid)이 시작 직후 종료됐습니다. 로그: ~/Library/Logs/VAutoLang-Streaming.log"
    fi
  fi
fi

trap - EXIT
(( DRY_RUN )) && say "dry-run: 아무것도 바꾸지 않았습니다." || say "설치 끝: $DEST"
