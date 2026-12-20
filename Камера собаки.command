#!/bin/zsh
# Камера собаки — ТОЛЬКО камера: захват камеры+микрофона MacBook -> mediamtx rtsp://127.0.0.1:8554/dog.
# Ничего не пишется на диск — только стрим. Homebridge работает отдельно (run-homebridge.sh) и камеру не трогает.
# Запускается кнопкой в приложении «Камера собаки» (разрешение на камеру/микрофон — у приложения). Остановка: SIGTERM.

DIR="${0:A:h}"
cd "$DIR" || exit 1
export PATH="/opt/homebrew/bin:$PATH"

CAMERA="${DOGCAM_CAMERA:-HD-камера FaceTime}"
MIC="${DOGCAM_MIC:-Микрофон MacBook Pro}"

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
echo "   камера: $CAMERA, микрофон: $MIC"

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
      -f avfoundation -pixel_format nv12 -framerate 30 -video_size 1760x1328 \
      -i "$CAMERA:$MIC" \
      -fps_mode cfr -r 30 -c:v h264_videotoolbox -realtime 1 -profile:v main -b:v 4000k -g 15 \
      -c:a aac -b:a 96k -ar 48000 -ac 1 \
      -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/dog \
      < /dev/null >> "$DIR/capture.log" 2>&1
    echo "$(date '+%F %T') ffmpeg завершился, перезапуск через 3 с" >> "$DIR/capture.log"
    sleep 3
  done
) &
PIDS+=($!)

# 4. Сторож: если видео встало (например, другая программа переключила режим камеры —
#    тогда кадры не того размера бракуются и идёт только звук ~12 КБ/с), перезапустить захват.
#    Норма при 4 Мбит/с — ~500 КБ/с; порог — меньше 100 КБ за 10 с.
(
  sleep 15
  prev=-1; low=0
  while true; do
    sleep 5
    b=$(curl -s --max-time 2 http://127.0.0.1:9997/v3/paths/get/dog | grep -o '"bytesReceived":[0-9]*' | cut -d: -f2)
    [ -z "$b" ] && b=0
    if [ $prev -ge 0 ] && [ $((b - prev)) -lt 50000 ]; then low=$((low + 1)); else low=0; fi
    prev=$b
    if [ $low -ge 2 ]; then
      echo "$(date '+%F %T') сторож: видео не идёт (<100 КБ за 10 с) — перезапускаю захват" >> "$DIR/capture.log"
      pkill -f "^ffmpeg .*avfoundation"; sleep 2; pkill -9 -f "^ffmpeg .*avfoundation"
      low=0; prev=-1; sleep 10
    fi
  done
) &
PIDS+=($!)

wait
