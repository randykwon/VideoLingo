#!/usr/bin/env bash
# 서버를 백그라운드에서 항상 켜 둡니다(로그인할 때 자동 시작).
#   ./service.sh start | stop | status
set -euo pipefail
cd "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
dir="$PWD"
label="${VAUTOLANG_STT_LABEL:-com.vvv.VideoLingo.stt-server}"
plist="$HOME/Library/LaunchAgents/$label.plist"
unit="$HOME/.config/systemd/user/$label.service"
mac=0; [[ "$(uname -s)" == "Darwin" ]] && mac=1
has_systemd() { systemctl --user show-environment >/dev/null 2>&1; }
port() { sed -n 's/^STTLMM_PORT=//p' .env 2>/dev/null | tail -1; }
healthy() { curl -fsS -m 3 "http://127.0.0.1:$(port)/health" >/dev/null 2>&1; }

stop() {
  if (( mac )); then
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$plist"
    for _ in $(seq 1 40); do launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 || break; sleep 0.5; done
  elif has_systemd; then
    systemctl --user disable --now "$label" 2>/dev/null || true
    rm -f "$unit"
  fi
  # 서버가 강제로 꺼졌으면 엔진(llama-server)이 메모리를 쥔 채 남을 수 있습니다.
  if (( mac )); then pkill -f "^$dir/(qwen4/engine|gguf-engine)/llama-server " 2>/dev/null || true; fi
  if [[ -f server.pid ]]; then
    pid="$(cat server.pid)"; rm -f server.pid
    if ps -o args= -p "$pid" 2>/dev/null | grep -q sttlmm; then kill "$pid" || true; fi
  fi
}

start() {
  mkdir -p logs
  if (( mac )); then
    mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$dir/start.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>20</integer>
  <key>StandardOutPath</key><string>$dir/logs/server.log</string>
  <key>StandardErrorPath</key><string>$dir/logs/server.log</string>
</dict></plist>
PLIST
    launchctl bootstrap "gui/$(id -u)" "$plist"
  elif has_systemd; then
    mkdir -p "$(dirname "$unit")"
    cat > "$unit" <<UNIT
[Unit]
Description=VAutoLang STT server
[Service]
ExecStart=/bin/bash "$dir/start.sh"
Restart=always
RestartSec=20
[Install]
WantedBy=default.target
UNIT
    systemctl --user daemon-reload
    systemctl --user enable --now "$label"
  else
    nohup /bin/bash "$dir/start.sh" >> logs/server.log 2>&1 < /dev/null &
    echo $! > server.pid
    echo "이 컴퓨터에서는 자동 시작을 등록하지 못했습니다. 다시 켠 뒤에는 ./service.sh start 를 실행하세요."
  fi
  echo "==> 서버가 켜지기를 기다리는 중"
  for _ in $(seq 1 90); do
    if healthy; then echo "✅ 서버 실행 중 (포트 $(port))"; return; fi
    sleep 1
  done
  echo "✗ 서버가 켜지지 않았습니다. 기록: $dir/logs/server.log" >&2
  tail -15 logs/server.log >&2 || true
  return 1
}

case "${1:-status}" in
  start) [[ -f .env ]] || { echo ".env가 없습니다. 먼저 ./start.sh 를 한 번 실행하세요." >&2; exit 1; }; stop; start ;;
  stop) stop; echo "서버를 껐고 자동 시작도 해제했습니다." ;;
  status) if healthy; then echo "실행 중 (포트 $(port))"; else echo "꺼져 있음"; exit 1; fi ;;
  *) echo "사용법: ./service.sh start | stop | status" >&2; exit 2 ;;
esac
