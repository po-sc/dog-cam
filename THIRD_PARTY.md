# Сторонние компоненты «Камеры собаки»

Внутри `Камера собаки.app/Contents/Resources` — чужие программы. Каждая работает **отдельным процессом**
(приложение и скрипты только запускают их), ни с чем не слинкована.

| Компонент | Версия | Лицензия | Откуда |
|---|---|---|---|
| ffmpeg (`bin/ffmpeg`) | 8.0.4, статическая сборка с libx264, VideoToolbox, AudioToolbox | **GPL-2.0-or-later** (из-за libx264, `--enable-gpl`) | https://ffmpeg.org/releases/ffmpeg-8.0.4.tar.xz |
| x264 (внутри ffmpeg) | ветка `stable`, коммит b35605a | GPL-2.0-or-later | https://code.videolan.org/videolan/x264 |
| Node.js (`bin/node`) | 24.24.0, официальные бинарники arm64 + x64 | MIT (+ лицензии зависимостей в `LICENSE.node`) | https://nodejs.org/dist/v24.24.0/ |
| mediamtx (`bin/mediamtx`) | 1.22.1, официальные бинарники | MIT | https://github.com/bluenviron/mediamtx/releases/tag/v1.22.1 |
| Homebridge | 2.5.1 | Apache-2.0 | npm `homebridge` |
| @homebridge/hap-nodejs | 2.3.1 | Apache-2.0 | npm |
| homebridge-camera-ffmpeg | 3.1.4, **изменён** `patch-homekit.js` (см. файл) | ISC | npm |
| прочие npm-зависимости | см. `package-lock.json` | MIT / ISC / Apache-2.0 / BSD (их LICENSE — в `node_modules/*/`) | npm |

## GPL: что это значит для раздачи

ffmpeg собран с libx264, поэтому бинарник `ffmpeg` распространяется на условиях GNU GPL v2 (или новее).
Чтобы раздавать его можно было любому, вместе с бинарником отдаются **полные исходники**:

- в `.dmg` — папка «Лицензии и исходники»: `sources/ffmpeg-8.0.4.tar.xz`, `sources/x264-b35605a.tar.gz`
  и `sources/vendor.sh` — точный скрипт, которым собран бинарник (флаги `configure`, версии);
- тексты лицензий — `LICENSE.ffmpeg` (GPLv2), `LICENSE.x264`, `LICENSE.node`, `LICENSE.mediamtx`;
- `VERSIONS.txt` — версии и полная строка `configure` ffmpeg.

Если `.dmg` выкладывается в релиз на GitHub или иной сайт, исходники должны лежать там же (они уже внутри `.dmg`).
Остальной код приложения (Swift, скрипты, интерфейс) запускает ffmpeg как отдельную программу — это не «производная
работа» в смысле GPL, и его лицензия от GPL не зависит.

Не входит в сборку: `libfdk_aac` (несвободная лицензия) — AAC-ELD кодируется системным AudioToolbox
(`eld-sender`, `aac_at`).
