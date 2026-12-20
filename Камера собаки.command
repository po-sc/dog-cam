#!/bin/zsh
# Камера собаки — ТОЛЬКО камера: захват камеры+микрофона MacBook -> mediamtx rtsp://127.0.0.1:8554/dog.
# Ничего не пишется на диск — только стрим. Homebridge работает отдельно (run-homebridge.sh) и камеру не трогает.
# Запускается кнопкой в приложении «Камера собаки» (разрешение на камеру/микрофон — у приложения). Остановка: SIGTERM.

DIR="${0:A:h}"
cd "$DIR" || exit 1
export PATH="/opt/homebrew/bin:$PATH"

# что стримить — выбор из приложения (settings.json); по умолчанию встроенная камера и микрофон MacBook
setting() { /usr/bin/plutil -extract "$1" raw -o - "$DIR/settings.json" 2>/dev/null || echo "$2"; }
CAMERA="${DOGCAM_CAMERA:-$(setting camera "HD-камера FaceTime")}"
MIC="${DOGCAM_MIC:-$(setting mic "Микрофон MacBook Pro")}"
WIDTH="$(setting width 1760)"; HEIGHT="$(setting height 1328)"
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
  pkill -f "^ffmpeg .*avfoundation" 2>/dev/null
  sleep 2   # кто не завершился по-хорошему — принудительно
  pkill -9 -f "^ffmpeg .*avfoundation" 2>/dev/null
  pgrep -x homebridge >/dev/null || pkill -f "^mediamtx $DIR/mediamtx.yml" 2>/dev/null
}
cleanup() {
  trap - INT TERM HUP EXIT
  echo "\n⏹  Камера выключается…"
  for p in $PIDS; do pkill -P $p 2>/dev/null; kill $p 2>/dev/null; done
  stop_cam
  exit 0
}
trap cleanup INT TERM HUP EXIT
stop_cam

# лог захвата не даём разрастись (ошибки кадров могут сыпаться 30 раз в секунду)
[ -f "$DIR/capture.log" ] && [ $(stat -f%z "$DIR/capture.log") -gt 5000000 ] && tail -c 200000 "$DIR/capture.log" > "$DIR/capture.log.tmp" && mv "$DIR/capture.log.tmp" "$DIR/capture.log"

echo "🐶 Камера собаки — камера включена"
echo "   камера: $CAMERA (${WIDTH}×${HEIGHT} $PIXFMT ${FPS} к/с), микрофон: $MIC"

# 1. Не давать Маку засыпать (экран гаснуть может; крышку НЕ закрывать)
caffeinate -ims -w $$ &
PIDS+=($!)

# 2. Локальный RTSP-сервер (без записи): если его уже держит сторож потока — используем его
if ! pgrep -f "^mediamtx $DIR/mediamtx.yml" >/dev/null; then
  mediamtx "$DIR/mediamtx.yml" >> "$DIR/mediamtx.log" 2>&1 &
  sleep 1
fi
# пока камера не публикует, mediamtx сам отдаёт заставку (alwaysAvailable); захват её заменит

# 3. Захват камеры и микрофона (перезапуск, если упадёт)
(
  while true; do
    ffmpeg -hide_banner -loglevel error \
      -f avfoundation -pixel_format "$PIXFMT" -framerate "$FPS" -video_size "${WIDTH}x${HEIGHT}" \
      -i "$INPUT" "${EXTRA[@]}" \
      -fps_mode cfr -r 30 -c:v h264_videotoolbox -realtime 1 -profile:v main -b:v 4000k -g 15 \
      -c:a aac -b:a 96k -ar 48000 -ac 1 \
      -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/dog \
      < /dev/null >> "$DIR/capture.log" 2>&1
    echo "$(date '+%F %T') ffmpeg завершился, перезапуск через 3 с" >> "$DIR/capture.log"
    sleep 3
  done
) &
PIDS+=($!)

# 4. Сторож: перезапустить захват, если видео встало.
#    Главный признак — ошибки «Invalid buffer size» в логе: другая программа переключила режим камеры,
#    кадры не того размера бракуются, идёт только звук. Запасной — поток почти пуст (< 30 КБ за 10 с).
#    Порог по байтам низкий: статичная картинка (виртуальная камера) весит ~30 КБ/с, это не зависание.
(
  sleep 15
  prev=-1; low=0
  errs_prev=$(grep -c "Invalid buffer size" "$DIR/capture.log" 2>/dev/null || echo 0)
  while true; do
    sleep 5
    b=$(curl -s --max-time 2 http://127.0.0.1:9997/v3/paths/get/dog | grep -o '"bytesReceived":[0-9]*' | cut -d: -f2)
    [ -z "$b" ] && b=0
    if [ $prev -ge 0 ] && [ $((b - prev)) -lt 15000 ]; then low=$((low + 1)); else low=0; fi
    prev=$b
    errs=$(grep -c "Invalid buffer size" "$DIR/capture.log" 2>/dev/null || echo 0)
    reason=""
    [ $((errs - errs_prev)) -gt 20 ] && reason="кадры не того размера (камеру перехватила другая программа)"
    [ $low -ge 2 ] && reason="поток почти пуст"
    errs_prev=$errs
    if [ -n "$reason" ]; then
      echo "$(date '+%F %T') сторож: $reason — перезапускаю захват" >> "$DIR/capture.log"
      pkill -f "^ffmpeg .*avfoundation"; sleep 2; pkill -9 -f "^ffmpeg .*avfoundation"
      low=0; prev=-1; sleep 10
      errs_prev=$(grep -c "Invalid buffer size" "$DIR/capture.log" 2>/dev/null || echo 0)
    fi
  done
) &
PIDS+=($!)

wait
