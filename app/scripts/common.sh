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

# Процессы отслеживаются по pid-файлам в $RUN (а не по имени: так не задеваем чужие homebridge/ffmpeg).
# В файле — pid и время старта процесса: после перезагрузки или падения pid может достаться чужому
# процессу, и тогда время старта не совпадёт — файл считается устаревшим.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //;s/ $//'; }
write_pid() { echo "$2 $(proc_start $2)" > "$RUN/$1.pid"; }          # write_pid <имя> <pid>
pid_of() { local l; l=$(head -1 "$RUN/$1.pid" 2>/dev/null) || return 1; echo "${l%% *}"; }
alive() {
  local l p; l=$(head -1 "$RUN/$1.pid" 2>/dev/null) || return 1
  p="${l%% *}"; [ -n "$p" ] && kill -0 "$p" 2>/dev/null && [ "$(proc_start $p)" = "${l#* }" ]
}
stop_pid() { alive "$1" && kill "$(pid_of $1)" 2>/dev/null; return 0; }
kill9_pid() { alive "$1" && kill -9 "$(pid_of $1)" 2>/dev/null; return 0; }
clear_pid() { [ "$(pid_of $1)" = "$2" ] && rm -f "$RUN/$1.pid"; return 0; }  # удалить, только если файл наш

start_mediamtx() {
  alive mediamtx && return 0
  # уже слушает наш порт (запустил другой скрипт) — подхватываем его pid
  local l; l=$(lsof -nP -t -iTCP:$RTSP_PORT -sTCP:LISTEN 2>/dev/null | head -1)
  if [ -n "$l" ] && ps -p "$l" -o comm= | grep -q mediamtx; then write_pid mediamtx "$l"; return 0; fi
  "$BIN/mediamtx" "$DATA/mediamtx.yml" >> "$LOG/mediamtx.log" 2>&1 &
  write_pid mediamtx $!
  sleep 1
}

trim_log() { [ -f "$1" ] && [ $(stat -f%z "$1") -gt 5000000 ] && tail -c 200000 "$1" > "$1.tmp" && mv "$1.tmp" "$1"; return 0; }
