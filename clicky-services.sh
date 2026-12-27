#!/bin/bash
# clicky-services.sh — start/stop/status for all clicky local services
#   STT    (whisper large-v3-turbo) :8788   com.clicky.stt
#   TTS    (piper)                  :8789   com.clicky.tts
#   worker (API + /stt /tts proxy)  :8787   com.clicky.worker
# These run at Mac login via LaunchAgents. Restart Mac = auto on.

DOMAIN="gui/$(id -u)"
PLISTS=(com.clicky.stt com.clicky.tts com.clicky.worker)

start_one() {
  local label="$1"
  if launchctl print "$DOMAIN/$label" >/dev/null 2>&1; then
    echo "$label: already running (launchd)"
  else
    launchctl bootstrap "$DOMAIN" "$HOME/Library/LaunchAgents/$label.plist" 2>&1 \
      && echo "$label: started" || echo "$label: FAILED to start"
  fi
}

stop_one() {
  local label="$1"
  if launchctl print "$DOMAIN/$label" >/dev/null 2>&1; then
    launchctl bootout "$DOMAIN/$label" 2>&1 && echo "$label: stopped" || echo "$label: FAILED to stop"
  else
    echo "$label: not loaded"
  fi
}

check() {
  local name="$1" url="$2"
  if curl -s -m 2 -o /dev/null -w "%{http_code}" "$url" | grep -qE "200|405"; then
    echo "  $name  UP   ($url)"
  else
    echo "  $name  DOWN ($url)"
  fi
}

status() {
  echo "clicky services:"
  check "STT    :8788" "http://127.0.0.1:8788/health"
  check "TTS    :8789" "http://127.0.0.1:8789/health"
  check "worker :8787" "http://127.0.0.1:8787/"
  echo
  echo "launchd:"
  for l in "${PLISTS[@]}"; do
    if launchctl print "$DOMAIN/$l" >/dev/null 2>&1; then
      echo "  $l  loaded"
    else
      echo "  $l  not loaded"
    fi
  done
}

case "$1" in
  start)
    mkdir -p "$HOME/clicky/logs"
    for l in "${PLISTS[@]}"; do start_one "$l"; done
    ;;
  stop)
    for l in "${PLISTS[@]}"; do stop_one "$l"; done
    ;;
  restart)
    "$0" stop; sleep 1; "$0" start
    ;;
  status)
    status
    ;;
  *)
    echo "Usage: $0 {start|stop|restart|status}"
    echo "  start   - enable all services (auto-starts at login too)"
    echo "  stop    - disable all services"
    echo "  restart - stop then start"
    echo "  status  - check health of STT/TTS/worker + launchd state"
    ;;
esac
