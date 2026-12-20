#!/bin/zsh
# Сброс сопряжения моста «Камера собаки» (аналог «Reset Homebridge Accessory» в Homebridge UI):
# новый идентификатор моста (username), чистые данные сопряжения и кэш аксессуаров, новый QR-код.
# После этого «Дом» видит мост как новое устройство. Homebridge перезапускается.
# Вывод: последняя строка «OK X-HM://…» или «ERROR …».
DIR="${0:A:h}"
cd "$DIR" || exit 1
export PATH="/opt/homebrew/opt/node@24/bin:/opt/homebrew/bin:/usr/bin:/bin"

# 1. остановить Homebridge
pkill -U "$(id -u)" -x homebridge 2>/dev/null
for i in {1..10}; do pgrep -x homebridge >/dev/null || break; sleep 0.5; done
pkill -9 -U "$(id -u)" -x homebridge 2>/dev/null
sleep 1

# 2. бэкап и новый идентификатор моста
STAMP=$(date +%Y%m%d-%H%M%S)
mkdir -p "$DIR/hb/reset-backups/$STAMP"
cp -R "$DIR/hb/config.json" "$DIR/hb/persist" "$DIR/hb/accessories" "$DIR/hb/reset-backups/$STAMP/" 2>/dev/null
python3 - "$DIR/hb/config.json" <<'EOF' || { echo "ERROR не удалось изменить config.json"; exit 1; }
import json, random, sys
p = sys.argv[1]
c = json.load(open(p))
c["bridge"]["username"] = ":".join("%02X" % random.randint(0, 255) for _ in range(6))
json.dump(c, open(p, "w"), ensure_ascii=False, indent=2)
print("новый username:", c["bridge"]["username"])
EOF

# 3. стереть данные сопряжения и кэш
rm -rf "$DIR/hb/persist" "$DIR/hb/accessories"

# 4. запустить Homebridge и дождаться нового кода
MARK=$(wc -l < "$DIR/homebridge.log" 2>/dev/null || echo 0)
nohup /bin/zsh "$DIR/run-homebridge.sh" >/dev/null 2>&1 &
URI=""
for i in {1..40}; do
  URI=$(tail -n +$((MARK + 1)) "$DIR/homebridge.log" 2>/dev/null | grep -o 'X-HM://[0-9A-Z]*' | tail -1)
  [ -n "$URI" ] && break
  sleep 0.5
done
[ -z "$URI" ] && { echo "ERROR Homebridge не выдал код за 20 с — смотри homebridge.log"; exit 1; }

# 5. новый QR
qrencode -s 12 -m 2 -o "$DIR/QR для Дома.png" "$URI" || { echo "ERROR qrencode"; exit 1; }
echo "OK $URI"
