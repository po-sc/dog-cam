#!/bin/zsh
# Камера собаки — ТОЛЬКО камера: захват камеры+микрофона → mediamtx rtsp://127.0.0.1:$RTSP_PORT/dog.
# Ничего не пишется на диск — только стрим. Homebridge работает отдельно (run-homebridge.sh) и камеру не трогает.
# Запускается кнопкой в приложении (разрешение на камеру/микрофон — у приложения). Остановка: SIGTERM.
source "${0:A:h}/common.sh"
alive camera && exit 0
echo $$ > "$RUN/camera.pid"

# что стримить — выбор из приложения (settings.json)
CAMERA="${DOGCAM_CAMERA:-$(setting camera "")}"
MIC="${DOGCAM_MIC:-$(setting mic none)}"
WIDTH="$(setting width 1280)"; HEIGHT="$(setting height 720)"
PIXFMT="$(setting pixfmt nv12)"; FPS="$(setting fps 30)"
# микрофон «none» — только видео, без звука
INPUT="$CAMERA:$MIC"; EXTRA=()
if [ "$MIC" = "none" ]; then
  INPUT="$CAMERA:none"
  EXTRA=(-f lavfi -i anullsrc=r=48000:cl=mono)   # тишина: формат потока тот же, что у заставки
fi

PIDS=()
stop_cam() {
  # только захват (камера и микрофон гаснут). Поток и mediamtx остаются: mediamtx сам переключится
  # на заставку «Камера выключена» (alwaysAvailable). Без Homebridge mediamtx не нужен.
  stop_pid capture
  sleep 2   # кто не завершился по-хорошему — принудительно
  kill9_pid capture
  rm -f "$RUN/capture.pid"
  alive homebridge || stop_pid mediamtx
}
cleanup() {
  trap - INT TERM HUP EXIT
  for p in $PIDS; do pkill -P $p 2>/dev/null; kill $p 2>/dev/null; done
  stop_cam
  rm -f "$RUN/camera.pid"
  exit 0
}
trap cleanup INT TERM HUP EXIT

trim_log "$LOG/capture.log"
echo "$(date '+%F %T') камера включена: $CAMERA (${WIDTH}×${HEIGHT} $PIXFMT ${FPS} к/с), микрофон: $MIC" >> "$LOG/capture.log"

# 1. Не давать Маку засыпать (экран гаснуть может; крышку НЕ закрывать)
caffeinate -ims -w $$ &
PIDS+=($!)

# 2. Локальный RTSP-сервер (без записи): если его уже держит сторож потока — используем его.
#    Пока камера не публикует, mediamtx сам отдаёт заставку (alwaysAvailable); захват её заменит.
start_mediamtx

# 3. Захват камеры и микрофона (перезапуск, если упадёт)
(
  while true; do
    "$BIN/ffmpeg" -hide_banner -loglevel error \
      -f avfoundation -pixel_format "$PIXFMT" -framerate "$FPS" -video_size "${WIDTH}x${HEIGHT}" \
      -i "$INPUT" "${EXTRA[@]}" \
      -fps_mode cfr -r 30 -c:v h264_videotoolbox -realtime 1 -profile:v main -b:v 4000k -g 15 \
      -c:a aac -b:a 96k -ar 48000 -ac 1 \
      -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:$RTSP_PORT/dog \
      < /dev/null >> "$LOG/capture.log" 2>&1 &
    echo $! > "$RUN/capture.pid"
    wait $!
    echo "$(date '+%F %T') ffmpeg завершился, перезапуск через 3 с" >> "$LOG/capture.log"
    sleep 3
  done
) &
PIDS+=($!)

# 4. Сторож: перезапустить захват, если видео встало.
#    Главный признак — ошибки «Invalid buffer size» в логе: другая программа переключила режим камеры,
#    кадры не того размера бракуются, идёт только звук. Запасной — поток почти пуст (< 15 КБ за 5 с).
#    Порог по байтам низкий: статичная картинка (виртуальная камера) весит ~30 КБ/с, это не зависание.
(
  sleep 15
  prev=-1; low=0
  errs_prev=$(grep -c "Invalid buffer size" "$LOG/capture.log" 2>/dev/null || echo 0)
  while true; do
    sleep 5
    b=$(curl -s --max-time 2 http://127.0.0.1:$API_PORT/v3/paths/get/dog | grep -o '"bytesReceived":[0-9]*' | cut -d: -f2)
    [ -z "$b" ] && b=0
    if [ $prev -ge 0 ] && [ $((b - prev)) -lt 15000 ]; then low=$((low + 1)); else low=0; fi
    prev=$b
    errs=$(grep -c "Invalid buffer size" "$LOG/capture.log" 2>/dev/null || echo 0)
    reason=""
    [ $((errs - errs_prev)) -gt 20 ] && reason="кадры не того размера (камеру перехватила другая программа)"
    [ $low -ge 2 ] && reason="поток почти пуст"
    errs_prev=$errs
    if [ -n "$reason" ]; then
      echo "$(date '+%F %T') сторож: $reason — перезапускаю захват" >> "$LOG/capture.log"
      stop_pid capture; sleep 2; kill9_pid capture
      low=0; prev=-1; sleep 10
      errs_prev=$(grep -c "Invalid buffer size" "$LOG/capture.log" 2>/dev/null || echo 0)
    fi
  done
) &
PIDS+=($!)

wait
