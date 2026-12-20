# Общие пути и функции «Камеры собаки». Подключается остальными скриптами (source).
# RES  — Contents/Resources приложения (бинарники, node_modules, скрипты) — только чтение;
# DATA — ~/Library/Application Support/DogCam (конфиг моста, выбор камеры, логи, pid-файлы).
RES="${DOGCAM_RES:-${0:A:h:h}}"   # при source zsh подставляет в $0 путь к этому файлу
DATA="${DOGCAM_DATA:-$HOME/Library/Application Support/DogCam}"
BIN="$RES/bin"; LOG="$DATA/logs"; RUN="$DATA/run"
export PATH="$BIN:/usr/bin:/bin:/usr/sbin:/sbin"   # только своё и системное — никакого brew
mkdir -p "$LOG" "$RUN"

setting() { /usr/bin/plutil -extract "$1" raw -o - "$DATA/settings.json" 2>/dev/null || echo "$2"; }
RTSP_PORT=$(setting rtspPort 8554)
API_PORT=$(setting apiPort 9997)

# процессы отслеживаются по pid-файлам в $RUN (а не по имени: так не задеваем чужие homebridge/ffmpeg)
pid_of() { cat "$RUN/$1.pid" 2>/dev/null; }
alive() { local p; p=$(pid_of "$1"); [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }
stop_pid() { local p; p=$(pid_of "$1"); [ -n "$p" ] && kill "$p" 2>/dev/null; }
kill9_pid() { local p; p=$(pid_of "$1"); [ -n "$p" ] && kill -9 "$p" 2>/dev/null; }

start_mediamtx() {
  alive mediamtx && return 0
  # уже слушает наш порт (запустил другой скрипт) — подхватываем его pid
  local l; l=$(lsof -nP -t -iTCP:$RTSP_PORT -sTCP:LISTEN 2>/dev/null | head -1)
  if [ -n "$l" ] && ps -p "$l" -o comm= | grep -q mediamtx; then echo "$l" > "$RUN/mediamtx.pid"; return 0; fi
  "$BIN/mediamtx" "$DATA/mediamtx.yml" >> "$LOG/mediamtx.log" 2>&1 &
  echo $! > "$RUN/mediamtx.pid"
  sleep 1
}

trim_log() { [ -f "$1" ] && [ $(stat -f%z "$1") -gt 5000000 ] && tail -c 200000 "$1" > "$1.tmp" && mv "$1.tmp" "$1"; return 0; }
