#!/bin/zsh
# Homebridge «Камера собаки». Запускается ТОЛЬКО кнопкой в приложении (без автозапуска и автоперезапуска).
# Камеру не трогает — только читает RTSP. Пока работает — Мак не засыпает (caffeinate).
source "${0:A:h}/common.sh"
alive homebridge && exit 0
write_pid homebridge $$       # exec ниже сохраняет pid и время старта: это и есть процесс homebridge
trim_log "$LOG/homebridge.log"
cd "$DATA" || exit 1
# Проверка доступа к локальной сети (macOS «Локальная сеть»): без него видео на iPhone не уйдёт
# («No route to host»), хотя «Дом» и снимок работают. Приложение читает последнюю строку LOCALNET.
GW=$(/sbin/route -n get default 2>/dev/null | awk '/gateway/{print $2}')
for i in 1 2 3 4 5 6; do
  [ -z "$GW" ] && { R="UNKNOWN нет шлюза"; break; }   # нет шлюза (офлайн, VPN) — не значит «нет разрешения»
  R=$("$BIN/node" -e "const d=require('dgram').createSocket('udp4');d.send('x',9,'$GW',e=>{console.log(e?'DENIED '+e.code:'OK');d.close()})" 2>&1)
  [ "$R" = "OK" ] && break
  sleep 5   # пока пользователь отвечает на запрос macOS
done
echo "$(date '+%F %T') LOCALNET $R (шлюз $GW)" >> "$LOG/homebridge.log"
# сторож потока: mediamtx + заставка «Камера выключена», когда камера выключена
nohup /bin/zsh "$RES/scripts/stream-keeper.sh" $$ >/dev/null 2>&1 &   # $$ — будущий pid homebridge (exec ниже)
/usr/bin/caffeinate -ims -w $$ &
exec "$BIN/node" "$RES/node_modules/homebridge/bin/homebridge" -U "$DATA/hb" -P "$RES/node_modules" --strict-plugin-resolution -T \
  >> "$LOG/homebridge.log" 2>&1
