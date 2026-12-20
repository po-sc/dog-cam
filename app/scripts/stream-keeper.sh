#!/bin/zsh
# Сторож потока rtsp://127.0.0.1:$RTSP_PORT/dog. Запускается из run-homebridge.sh и живёт, пока работает Homebridge.
# - держит mediamtx;
# - пока камера выключена, mediamtx сам отдаёт в поток заставку placeholder.mp4
#   (alwaysAvailable в mediamtx.yml) — «Дом» показывает её, зрители не отключаются;
# - когда камера включается, поток бесшовно переходит на её захват.
source "${0:A:h}/common.sh"
# Сторож своего моста: run-homebridge.sh передаёт свой pid ($1) — после exec это и есть процесс homebridge.
HB=$1
# Только один сторож: старый (от прежнего запуска моста, например при сбросе сопряжения) уступает новому.
if alive keeper; then
  old=$(pid_of keeper); kill $old 2>/dev/null
  for i in {1..20}; do kill -0 $old 2>/dev/null || break; sleep 0.25; done
fi
write_pid keeper $$

cleanup() {
  # zsh: `exit` внутри cleanup снова вызывает глобальную ловушку EXIT — второй раз не выполняем
  [ -n "$CLEANED" ] && return; CLEANED=1
  trap - INT TERM HUP EXIT
  # mediamtx гасим, только если камера тоже выключена (иначе он нужен её захвату)
  alive capture || stop_pid mediamtx
  clear_pid keeper $$
  echo "$(date '+%F %T') сторож потока: остановлен" >> "$LOG/keeper.log"
  exit 0
}
trap cleanup INT TERM HUP EXIT

echo "$(date '+%F %T') сторож потока: запущен" >> "$LOG/keeper.log"
start_mediamtx
# Мост выключили — сторож уходит (проверка раз в 2 с), поднимая mediamtx, если тот упал.
# Приложение упало или его сняли (DOGCAM_APP_PID) — гасим мост: без приложения ничего не работает.
APP=${DOGCAM_APP_PID:-}
while kill -0 "$HB" 2>/dev/null; do
  if [ -n "$APP" ] && ! kill -0 "$APP" 2>/dev/null; then
    echo "$(date '+%F %T') приложение закрыто — выключаю мост" >> "$LOG/keeper.log"
    kill "$HB" 2>/dev/null; for i in {1..32}; do kill -0 "$HB" 2>/dev/null || break; sleep 0.25; done
    kill -9 "$HB" 2>/dev/null
    break
  fi
  start_mediamtx
  sleep 2
done
cleanup
