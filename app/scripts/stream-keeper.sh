#!/bin/zsh
# Сторож потока rtsp://127.0.0.1:$RTSP_PORT/dog. Запускается из run-homebridge.sh и живёт, пока работает Homebridge.
# - держит mediamtx;
# - пока камера выключена, mediamtx сам отдаёт в поток заставку placeholder.mp4
#   (alwaysAvailable в mediamtx.yml) — «Дом» показывает её, зрители не отключаются;
# - когда камера включается, поток бесшовно переходит на её захват.
source "${0:A:h}/common.sh"
alive keeper && exit 0   # только один сторож
echo $$ > "$RUN/keeper.pid"

cleanup() {
  trap - INT TERM HUP EXIT
  # mediamtx гасим, только если камера тоже выключена (иначе он нужен её захвату)
  alive capture || stop_pid mediamtx
  rm -f "$RUN/keeper.pid"
  echo "$(date '+%F %T') сторож потока: остановлен" >> "$LOG/keeper.log"
  exit 0
}
trap cleanup INT TERM HUP EXIT

echo "$(date '+%F %T') сторож потока: запущен" >> "$LOG/keeper.log"
start_mediamtx
nobridge=0
started=$(date +%s)
while true; do
  # Homebridge выключили — сторож тоже уходит (через ~10 с). Первые 30 с не проверяем: мост ещё стартует.
  if alive homebridge || [ $(( $(date +%s) - started )) -lt 30 ]; then nobridge=0; else nobridge=$((nobridge + 1)); fi
  [ $nobridge -ge 5 ] && break
  start_mediamtx
  sleep 2
done
cleanup
