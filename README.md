# DOG·CAM — камера MacBook в Apple Home

Камера и микрофон MacBook как HomeKit-камера: смотреть за собакой из приложения «Дом». Только живой стрим, ничего не пишется на диск.

## Как устроено

```
[Камера]      Камера собаки.command → ffmpeg avfoundation (1760×1328, h264_videotoolbox) → mediamtx rtsp://127.0.0.1:8554/dog
[Homebridge]  run-homebridge.sh → Homebridge 2.5 + homebridge-camera-ffmpeg 3.1.4 (+ patch-homekit.js) → «Дом»
              звук: ffmpeg PCM → eld-sender (Swift, AAC-ELD 480, RFC 3640) → SRTP
```

- `app/` — приложение «Камера собаки» (AppKit + WKWebView, интерфейс `ui.html` в стилистике приложения «Дом»): плитки Homebridge / Камера с лампочками статуса, выбор «Что стримить» (камера и микрофон из подключённых; режим камеры подбирается сам — самый широкий кадр до 1920×1440, частота из поддерживаемых), QR (увеличивается по нажатию), сброс сопряжения. Выбор хранится в `settings.json`, его читает `Камера собаки.command`. Сборка: `app/build.sh` → `~/Applications/Камера собаки.app`.
- `patch-homekit.js` — патч плагина (запускать после каждого `npm i`): профиль/уровень H.264 из запроса iPhone, `-bf 0`, ретранслятор (RTP уходит с объявленного адреса/порта — иначе Apple его выбрасывает), звук через `eld-sender`.
- `eld-sender/` — AAC-ELD с кадром 480 (ffmpeg `aac_at` даёт 512), упаковка RFC 3640 (без AU-заголовка «Дом» звук не играет). Сборка: `cd eld-sender && swiftc -O main.swift -o eld-sender`.
- `reset-pairing.sh` — новый идентификатор моста и новый QR («You may need to reset the accessory»).
- `stream-keeper.sh` — запускается вместе с Homebridge и держит mediamtx. Когда камера выключена, mediamtx сам крутит заставку `placeholder/placeholder.mp4` («Камера выключена», `alwaysAvailable`), и «Дом» показывает её без обрыва; при включении камеры поток бесшовно переходит обратно. Заставка рисуется `placeholder/make.swift`.
- `test-stream.js` — проверка стрима без iPhone (3 типичных запроса, порт источника, звук).

## Установка

```bash
brew install node@24 mediamtx ffmpeg qrencode
npm i && node patch-homekit.js
(cd eld-sender && swiftc -O main.swift -o eld-sender)
app/build.sh
```

В `hb/config.json`: `bridge.bind: ["en0"]` (не слушать VPN-интерфейсы вроде ZeroTier), `encoderOptions` с `sliced-threads=0` (1 слайс на кадр), `audioFilter` (+20 дБ — микрофон MacBook тихий).

Отладка приёмника Apple: `/usr/bin/log show --last 1m --predicate 'process == "avconferenced"'` (`videoRxFrameRate`, `IPPort mismatch`, `Too many slices`).
