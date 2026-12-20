#!/bin/zsh
# Homebridge «Камера собаки». Запускается ТОЛЬКО кнопкой в приложении (без автозапуска и автоперезапуска).
# Камеру не трогает — только читает RTSP. Пока работает — Мак не засыпает (caffeinate).
DIR="${0:A:h}"
cd "$DIR" || exit 1
export PATH="/opt/homebrew/opt/node@24/bin:/opt/homebrew/bin:/usr/bin:/bin"
export DEBUG="HAP-NodeJS:EventedHTTPServer"   # IP подключений «Дома» в логе (для отладки)
# Проверка доступа к локальной сети (macOS «Локальная сеть»): без него видео на iPhone не уйдёт
# («No route to host»), хотя «Дом» и снимок работают. Приложение читает последнюю строку LOCALNET.
GW=$(/sbin/route -n get default 2>/dev/null | awk '/gateway/{print $2}')
for i in 1 2 3 4 5 6; do
  [ -z "$GW" ] && { R="DENIED нет-шлюза"; break; }
  R=$(node -e "const d=require('dgram').createSocket('udp4');d.send('x',9,'$GW',e=>{console.log(e?'DENIED '+e.code:'OK');d.close()})" 2>&1)
  [ "$R" = "OK" ] && break
  sleep 5   # пока пользователь отвечает на запрос macOS
done
echo "$(date '+%F %T') LOCALNET $R (шлюз $GW)" >> "$DIR/homebridge.log"
# сторож потока: mediamtx + заставка «Камера выключена», когда камера выключена
nohup /bin/zsh "$DIR/stream-keeper.sh" >/dev/null 2>&1 &
exec /usr/bin/caffeinate -ims node "$DIR/node_modules/homebridge/bin/homebridge" -U "$DIR/hb" -P "$DIR/node_modules" -T >> "$DIR/homebridge.log" 2>&1
