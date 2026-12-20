#!/bin/zsh
# Сторож потока rtsp://127.0.0.1:8554/dog. Запускается из run-homebridge.sh и живёт, пока работает Homebridge.
# - держит mediamtx;
# - пока камера выключена, mediamtx сам отдаёт в поток заставку placeholder/placeholder.mp4
#   (alwaysAvailable в mediamtx.yml) — «Дом» показывает её, зрители не отключаются;
# - когда камера включается, поток бесшовно переходит на её захват.
DIR="${0:A:h}"
cd "$DIR" || exit 1
export PATH="/opt/homebrew/bin:/usr/bin:/bin"

# только один сторож
for p in $(pgrep -f "^/bin/zsh .*dog-cam/stream-keeper.sh"); do
  [ "$p" != "$$" ] && exit 0
done

start_mediamtx() {
  pgrep -f "^mediamtx $DIR/mediamtx.yml" >/dev/null || { mediamtx "$DIR/mediamtx.yml" >> "$DIR/mediamtx.log" 2>&1 & ; sleep 1; }
}
cleanup() {
  trap - INT TERM HUP EXIT
  # mediamtx гасим, только если камера тоже выключена (иначе он нужен её захвату)
  pgrep -f "^ffmpeg .*avfoundation" >/dev/null || pkill -f "^mediamtx $DIR/mediamtx.yml" 2>/dev/null
  echo "$(date '+%F %T') сторож потока: остановлен" >> "$DIR/keeper.log"
  exit 0
}
trap cleanup INT TERM HUP EXIT

echo "$(date '+%F %T') сторож потока: запущен" >> "$DIR/keeper.log"
start_mediamtx
nobridge=0
started=$(date +%s)
while true; do
  # Homebridge выключили — сторож тоже уходит (через ~10 с). Первые 30 с не проверяем:
  # node ещё стартует и не успел назваться «homebridge». -a: Homebridge — наш предок (run-homebridge.sh делает exec),
  # а pgrep по умолчанию предков не видит.
  if pgrep -a -x homebridge >/dev/null || [ $(( $(date +%s) - started )) -lt 30 ]; then nobridge=0; else nobridge=$((nobridge + 1)); fi
  [ $nobridge -ge 5 ] && break
  start_mediamtx
  sleep 2
done
cleanup
