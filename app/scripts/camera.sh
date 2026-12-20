#!/bin/zsh
# Камера собаки — ТОЛЬКО камера: захват камеры+микрофона → mediamtx rtsp://127.0.0.1:$RTSP_PORT/dog.
# Ничего не пишется на диск — только стрим. Homebridge работает отдельно (run-homebridge.sh) и камеру не трогает.
# Запускается кнопкой в приложении (разрешение на камеру/микрофон — у приложения). Остановка: SIGTERM.
source "${0:A:h}/common.sh"
alive camera && exit 0
write_pid camera $$

# что стримить — выбор из приложения (settings.json)
CAMERA="${DOGCAM_CAMERA:-$(setting camera "")}"
MIC="${DOGCAM_MIC:-$(setting mic none)}"
WIDTH="$(setting width 1280)"; HEIGHT="$(setting height 720)"
PIXFMT="$(setting pixfmt nv12)"; FPS="$(setting fps 30)"
# Номер устройства в ffmpeg avfoundation по точному имени. По имени передавать нельзя: «4K USB Camera»
# ffmpeg прочтёт как устройство №4, плюс имена сравниваются по началу и режутся по «:».
DEVICES=$("$BIN/ffmpeg" -hide_banner -f avfoundation -list_devices true -i "" 2>&1)
dev_index() {   # dev_index video|audio "имя"
  print -r -- "$DEVICES" | awk -v want="$1" -v name="$2" '
    /AVFoundation video devices/ { sec = "video"; next }
    /AVFoundation audio devices/ { sec = "audio"; next }
    sec == want && match($0, /\] \[[0-9]+\] /) {
      n = substr($0, RSTART + RLENGTH); i = substr($0, RSTART + 3); sub(/\].*/, "", i)
      if (n == name) { print i; exit }
    }'
}
VIDX=$(dev_index video "$CAMERA")
if [ -z "$VIDX" ]; then
  echo "$(date '+%F %T') камера «$CAMERA» не найдена — выбери другую в приложении" >> "$LOG/capture.log"
  rm -f "$RUN/camera.pid"; exit 1
fi
AIDX=none
[ "$MIC" != "none" ] && AIDX=$(dev_index audio "$MIC")
if [ -z "$AIDX" ]; then
  echo "$(date '+%F %T') микрофон «$MIC» не найден — стрим без звука" >> "$LOG/capture.log"
  AIDX=none
fi
# без микрофона — только видео, а звук — тишина: формат потока тот же, что у заставки
INPUT="$VIDX:$AIDX"; EXTRA=()
[ "$AIDX" = "none" ] && EXTRA=(-f lavfi -i anullsrc=r=48000:cl=mono)

PIDS=()
# Поток всегда 1920×1080 (камера вписывается с полями): заставка одна на все камеры, и при смене камеры
# mediamtx не перезапускается — у тех, кто смотрит, поток не рвётся. До iPhone всё равно доходит ≤ 1080p.
OUT_W=1920; OUT_H=1080
cleanup() {
  # zsh: `exit` внутри cleanup снова вызывает глобальную ловушку EXIT — второй раз не выполняем
  [ -n "$CLEANED" ] && return; CLEANED=1
  trap - INT TERM HUP EXIT
  # подоболочки (захват, сторож) гасят своих детей сами — у них свои ловушки
  for p in $PIDS; do kill $p 2>/dev/null; done
  wait 2>/dev/null
  # mediamtx без Homebridge не нужен; с Homebridge — остаётся и крутит заставку (alwaysAvailable)
  alive homebridge || stop_pid mediamtx
  clear_pid camera $$   # только свой pid-файл (новый запуск мог уже записать свой)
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
capture_loop() {
  # своя ловушка: иначе zsh-подоболочка унаследует cleanup родителя
  trap - EXIT
  trap 'kill $cap 2>/dev/null; for i in 1 2 3 4; do kill -0 $cap 2>/dev/null || break; sleep 0.5; done
        kill -9 $cap 2>/dev/null; clear_pid capture $cap; exit 0' INT TERM HUP
  while true; do
    "$BIN/ffmpeg" -hide_banner -loglevel error \
      -f avfoundation -pixel_format "$PIXFMT" -framerate "$FPS" -video_size "${WIDTH}x${HEIGHT}" \
      -i "$INPUT" "${EXTRA[@]}" \
      -vf "scale=$OUT_W:$OUT_H:force_original_aspect_ratio=decrease:flags=fast_bilinear,pad=$OUT_W:$OUT_H:(ow-iw)/2:(oh-ih)/2,format=nv12" \
      -fps_mode cfr -r 30 -c:v h264_videotoolbox -realtime 1 -profile:v main -b:v 4000k -g 15 \
      -c:a aac -b:a 96k -ar 48000 -ac 1 \
      -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:$RTSP_PORT/dog \
      < /dev/null >> "$LOG/capture.log" 2>&1 &
    cap=$!
    write_pid capture $cap
    wait $cap
    echo "$(date '+%F %T') ffmpeg завершился, перезапуск через 3 с" >> "$LOG/capture.log"
    sleep 3
  done
}
capture_loop &
PIDS+=($!)

# 4. Сторож: перезапустить захват, если видео встало.
#    Главный признак — ошибки «Invalid buffer size» в логе: другая программа переключила режим камеры,
#    кадры не того размера бракуются, идёт только звук. Запасной — камера не в эфире (online:false в mediamtx)
#    или поток почти пуст (< 15 КБ за 5 с) — 2 проверки подряд.
#    Порог по байтам низкий: статичная картинка (виртуальная камера) весит ~30 КБ/с, это не зависание.
# число «Invalid buffer size» в логе. Не `grep -c … || echo 0`: при 0 совпадений grep печатает 0 и выходит с 1,
# получается «0\n0», арифметика падает, и сторож молча умирает.
bad_frames() { local n; n=$(grep -c "Invalid buffer size" "$LOG/capture.log" 2>/dev/null); echo "${n:-0}"; }
watchdog() {
  trap - EXIT
  trap 'exit 0' INT TERM HUP
  sleep 15
  prev=-1; low=0
  errs_prev=$(bad_frames)
  while true; do
    sleep 5
    j=$(curl -s --max-time 2 http://127.0.0.1:$API_PORT/v3/paths/get/dog)
    b=$(print -r -- "$j" | grep -o '"bytesReceived":[0-9]*' | cut -d: -f2); [ -z "$b" ] && b=0
    # online:false — камера не публикует (зависший захват mediamtx отключает сам и крутит заставку,
    # а bytesReceived при этом растёт уже на заставке — поэтому байты одни ничего не доказывают)
    if ! print -r -- "$j" | grep -q '"online":true'; then low=$((low + 1))
    elif [ $prev -ge 0 ] && [ $((b - prev)) -lt 15000 ]; then low=$((low + 1)); else low=0; fi
    prev=$b
    errs=$(bad_frames)
    reason=""
    [ $((errs - errs_prev)) -gt 20 ] && reason="кадры не того размера (камеру перехватила другая программа)"
    [ $low -ge 2 ] && reason="камера не публикует поток или он почти пуст"
    errs_prev=$errs
    if [ -n "$reason" ]; then
      echo "$(date '+%F %T') сторож: $reason — перезапускаю захват" >> "$LOG/capture.log"
      stop_pid capture; sleep 2; kill9_pid capture
      low=0; prev=-1; sleep 10
      errs_prev=$(bad_frames)
    fi
  done
}
watchdog &
PIDS+=($!)

# 5. Приложение упало или его сняли — камера выключается сама (обычное закрытие выключает её из приложения)
if [ -n "${DOGCAM_APP_PID:-}" ]; then
  app_guard() {
    trap - EXIT; trap 'exit 0' INT TERM HUP
    while kill -0 "$DOGCAM_APP_PID" 2>/dev/null; do sleep 2; done
    echo "$(date '+%F %T') приложение закрыто — выключаю камеру" >> "$LOG/capture.log"
    kill -TERM $MAIN 2>/dev/null
  }
  MAIN=$$
  app_guard &
  PIDS+=($!)
fi

wait
