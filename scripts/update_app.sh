#!/bin/zsh
# 기능을 고친 뒤 하는 일을 한 번에 합니다:
#   핵심 테스트 → Release 빌드 → 작업 중인지 확인 → 지금 앱 백업 → 종료 → 교체 → 다시 켜기 → 확인
#
# 사용법:
#   scripts/update_app.sh                       # 위의 전부
#   scripts/update_app.sh test [검사이름 ...]    # 테스트만. 이름을 주면 Tests/EditorIntegration 검사도 돌림
#   scripts/update_app.sh build                 # 테스트와 빌드만(앱은 그대로)
#   scripts/update_app.sh install               # 이미 빌드한 앱으로 교체만
#   scripts/update_app.sh restart               # 교체 없이 앱만 껐다 켜기(스트리밍 서버는 그대로)
#   scripts/update_app.sh check                 # 앱이 작업 중인지 보기만
#   scripts/update_app.sh rollback              # 직전 앱으로 되돌리기
#   scripts/update_app.sh clean                 # 빌드 캐시 지우기(내려받은 라이브러리는 남김)
#   --force                                     # 앱이 작업 중이어도 교체
#
# 종료 코드: 0 성공, 1 실패, 3 앱이 작업 중이라 교체하지 않음
# 환경 변수(시험용): INSTALL_DIR, AGENT_LABEL(install_app.sh와 같음), BACKUP_DIR
set -euo pipefail
cd "${0:A:h}/.."

export INSTALL_DIR="${INSTALL_DIR:-/Applications}"
BACKUP_DIR="${BACKUP_DIR:-$HOME/Library/Application Support/VideoLingo/AppBackup}"
DATABASE="$HOME/Library/Application Support/VideoLingo/videolingo.sqlite"
DERIVED="$PWD/.build/DerivedData"
LOGS="$PWD/.build/logs"
BUILT="$DERIVED/Build/Products/Release/VAutoLang.app"
DEST="${INSTALL_DIR:A}/VAutoLang.app"
BACKUP="$BACKUP_DIR/VAutoLang-previous.zip"
export INSTALL_DIR="${INSTALL_DIR:A}"

FORCE=0
args=()
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) args+=("$arg") ;;
  esac
done
COMMAND="${args[1]:-all}"
CHECK_NAMES="${args[2,-1]:-}"

say() { print -- "▸ $*"; }
fail() { print -u2 -- "✗ $*"; exit 1; }

# 오래 걸리는 명령은 기록에 남기고, 실패했을 때만 오류를 보여 줍니다.
logged() {
  local name="$1" began=$SECONDS; shift
  mkdir -p "$LOGS"
  say "$name…"
  if ! "$@" > "$LOGS/$name.log" 2>&1; then
    grep -E "error:|✘|FAIL|Expectation failed" "$LOGS/$name.log" | sort -u | head -20 >&2 || true
    fail "$name 실패. 전체 기록: $LOGS/$name.log"
  fi
  say "$name 완료 ($((SECONDS - began))초)"
}

# 스트리밍 데몬을 뺀, 설치 위치에서 실행 중인 앱입니다.
app_pid() { pgrep -f "^$DEST/Contents/MacOS/VAutoLang" | while read -r pid; do
  ps -o command= -p "$pid" | grep -q -- --streaming-daemon || print -- "$pid"; done | head -1; }
service_pids() { pgrep -f "^$DEST/Contents/" || true; }

# 앱이 하는 일을 한 줄씩 냅니다. 아무것도 없으면 쉬는 중입니다.
# 오래전에 멈춘 작업도 DB에는 '진행 중'으로 남으므로 상태가 아니라 최근 갱신 시각을 봅니다.
busy_reasons() {
  local pids=($(service_pids)) recent=0 cpu=0 viewers=0
  (( ${#pids} )) || return 0
  if [[ -f "$DATABASE" ]]; then
    recent=$(sqlite3 -readonly "$DATABASE" "select count(*) from jobs where status not in ('completed','failed','cancelled') and updated_at > strftime('%s','now') - 600") \
      || print -- "작업 목록을 읽지 못해 쉬는 중인지 알 수 없음"
  fi
  (( ${recent:-0} == 0 )) || print -- "번역 작업 ${recent}건 진행 중"
  # 더빙은 번역 작업 상태를 바꾸지 않고, 다른 컴퓨터가 음성을 만들면 CPU도 거의 쓰지 않습니다.
  [[ -z "$(find "${DATABASE:h}"/{Jobs,EditorDubbing}/*(N) -maxdepth 2 \( -path '*/TranslatedSpeech/line-*' -o -path '*/EditorDubbing/*/line-*' -o -name 'dubbed-*.mp4' \) -mmin -2 2>/dev/null | head -1)" ]] \
    || print -- "더빙 진행 중"
  sleep 2
  cpu=$(ps -o %cpu= -p "${(j:,:)pids}" | awk '{s += $1} END {print int(s)}')
  (( cpu <= 20 )) || print -- "앱이 CPU ${cpu}%를 쓰는 중(재생·분석·내보내기 등)"
  local daemon=$(pgrep -f "^$DEST/Contents/MacOS/VAutoLang --streaming-daemon" | head -1 || true)
  if [[ -n "$daemon" ]]; then
    viewers=$(lsof -nP -a -p "$daemon" -iTCP -sTCP:ESTABLISHED 2>/dev/null | tail -n +2 | wc -l | tr -d ' ' || true)
    (( viewers == 0 )) || print -- "스트리밍 연결 ${viewers}개"
  fi
}

require_idle() {
  local reasons="$(busy_reasons)"
  [[ -n "$reasons" ]] || { say "앱이 쉬는 중"; return 0; }
  print -- "$reasons" | sed 's/^/  · /'
  (( FORCE )) && { say "--force: 작업 중이어도 진행"; return 0; }
  print -u2 -- "✗ 앱이 작업 중이라 교체하지 않았습니다. 끝난 뒤 'scripts/update_app.sh install'을 실행하거나 --force를 붙이세요."
  exit 3
}

run_tests() {
  logged xcodegen xcodegen generate
  local common=(-project VideoLingo.xcodeproj -configuration Debug -destination "platform=macOS,arch=$(uname -m)"
    -derivedDataPath "$DERIVED" CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual)
  logged core-tests xcodebuild "${common[@]}" -scheme VideoLingoCore test
  grep -E "Test run with" "$LOGS/core-tests.log" | tail -1
  if [[ -n "$CHECK_NAMES" ]]; then
    logged debug-build xcodebuild "${common[@]}" -scheme VideoLingo build
    DEBUG_PRODUCTS="$DERIVED/Build/Products/Debug" CHECKS="$CHECK_NAMES" logged app-checks bash Tests/EditorIntegration/run.sh
  fi
}

run_build() {
  local stamp="$PWD/.build/build-started"
  mkdir -p .build && touch "$stamp"
  # 이 Mac에서만 쓸 앱이라 이 Mac의 칩용으로만 만듭니다. 배포용은 build_dmg.sh를 쓰세요.
  logged release-build scripts/build_app.sh "ARCHS=$(uname -m)"
  local changed="$(find Sources project.yml -type f -newer "$stamp" ! -name .DS_Store)"
  [[ -z "$changed" ]] || fail "빌드하는 동안 소스가 바뀌었습니다. 다시 실행하세요:"$'\n'"$changed"
  codesign --verify --deep --strict "$BUILT" || fail "빌드한 앱의 서명이 올바르지 않습니다."
}

# 강제로 끄지 않습니다. 저장 확인 창 등으로 남아 있으면 멈추고 알립니다.
quit_app() {
  local pid="$(app_pid)"
  [[ -n "$pid" ]] || return 0
  say "앱 종료 (pid $pid)"
  osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" >/dev/null
  for _ in {1..60}; do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.5; done
  fail "앱이 종료되지 않았습니다. 앱에 확인 창이 떠 있는지 보세요. 앱은 바꾸지 않았습니다."
}

open_app() {
  # 시험용 위치의 앱은 진짜 앱과 번들 ID가 같아 켜지 않습니다.
  [[ "$INSTALL_DIR" == /Applications ]] || { say "시험용 위치라 앱은 켜지 않음"; return 0; }
  open "$DEST"
  for _ in {1..30}; do [[ -n "$(app_pid)" ]] && break; sleep 0.5; done
  sleep 8
  [[ -n "$(app_pid)" ]] || fail "새 앱이 켜지지 않았거나 바로 꺼졌습니다. 되돌리기: scripts/update_app.sh rollback"
  say "앱 실행 중 (pid $(app_pid))"
}

replace_app() {
  local source="$1" was_open="$(app_pid)"
  quit_app
  if ! scripts/install_app.sh "$source"; then
    [[ -z "$was_open" ]] || open_app
    fail "교체하지 못했습니다."
  fi
  cmp -s "$source/Contents/MacOS/VAutoLang" "$DEST/Contents/MacOS/VAutoLang" || fail "설치된 앱이 빌드한 앱과 다릅니다."
  # 꺼져 있던 앱은 꺼진 채로 둡니다.
  if [[ -n "$was_open" ]]; then open_app; else say "앱이 꺼져 있어 켜지 않음"; fi
}

run_install() {
  [[ -d "$BUILT" ]] || fail "빌드한 앱이 없습니다. 먼저 'scripts/update_app.sh build'를 실행하세요."
  if [[ -d "$DEST" ]] && cmp -s "$BUILT/Contents/MacOS/VAutoLang" "$DEST/Contents/MacOS/VAutoLang" \
    && diff -rq "$BUILT" "$DEST" >/dev/null 2>&1; then
    say "이미 같은 버전이 설치되어 있음"
    return 0
  fi
  codesign --verify --deep --strict "$BUILT" || fail "빌드한 앱의 서명이 올바르지 않습니다."
  require_idle
  if [[ -d "$DEST" ]]; then
    # 앱이 둘로 보이지 않게 압축해 둡니다. 직전 것 하나만 남깁니다.
    mkdir -p "$BACKUP_DIR"
    ditto -c -k --keepParent "$DEST" "$BACKUP.part" && mv "$BACKUP.part" "$BACKUP"
    say "지금 앱 백업: $BACKUP"
  fi
  replace_app "$BUILT"
}

run_rollback() {
  [[ -f "$BACKUP" ]] || fail "되돌릴 백업이 없습니다: $BACKUP"
  require_idle
  TEMP=$(mktemp -d)
  ditto -x -k "$BACKUP" "$TEMP"
  replace_app "$TEMP/VAutoLang.app"
}

run_restart() {
  [[ -d "$DEST" ]] || fail "설치된 앱이 없습니다: $DEST"
  require_idle
  quit_app
  open_app
}

run_clean() {
  [[ -d "$DERIVED" ]] || { say "지울 빌드 캐시 없음"; return 0; }
  say "빌드 캐시 $(du -sh "$DERIVED" | cut -f1) 중 라이브러리를 뺀 나머지를 지움"
  find "$DERIVED" -mindepth 1 -maxdepth 1 ! -name SourcePackages -exec rm -rf {} +
}

# 여러 세션이 동시에 빌드하거나 교체하지 않게 합니다.
TEMP=""
LOCK="$PWD/.build/update.lock"
finish() { [[ -z "$TEMP" ]] || rm -rf "$TEMP"; rm -rf "$LOCK"; }
if [[ "$COMMAND" != check ]]; then
  mkdir -p .build
  if ! mkdir "$LOCK" 2>/dev/null; then
    owner=$(cat "$LOCK/pid" 2>/dev/null || true)
    if [[ -z "$owner" ]] || kill -0 "$owner" 2>/dev/null; then fail "다른 곳에서 update_app.sh가 실행 중입니다(pid ${owner:-알 수 없음}). 아니라면 $LOCK 폴더를 지우세요."; fi
    say "중단된 이전 실행의 잠금을 정리함"
  fi
  print -- $$ > "$LOCK/pid"
  trap finish EXIT
  trap 'exit 130' INT TERM
fi

case "$COMMAND" in
  all) run_tests; run_build; run_install ;;
  test) run_tests ;;
  build) run_tests; run_build ;;
  install) run_install ;;
  check) reasons="$(busy_reasons)"; if [[ -n "$reasons" ]]; then print -- "$reasons"; exit 3; fi; say "앱이 쉬는 중이거나 꺼져 있음" ;;
  restart) run_restart ;;
  rollback) run_rollback ;;
  clean) run_clean ;;
  *) fail "모르는 명령: $COMMAND  (--help로 사용법 보기)" ;;
esac
[[ "$COMMAND" == check ]] || say "끝 ($((SECONDS))초)"
