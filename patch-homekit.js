// Патч homebridge-camera-ffmpeg 3.1.4 под HomeKit на macOS — по образцу homebridge-unifi-protect
// (homebridge-plugin-utils/dist/ffmpeg/options.js):
//  1. Видео: профиль и уровень H.264 строго те, что запросил iPhone (-profile:v / -level:v), без B-кадров (-bf 0),
//     с ограничением битрейта (-maxrate/-bufsize). Без этого libx264 кодирует High с уровнем на свой выбор,
//     и iPhone может отбросить поток — «бесконечная загрузка».
//  2. Звук: стандартный для HomeKit AAC-ELD, но через системный кодировщик Apple aac_at (-profile:a 38),
//     т.к. в ffmpeg нет libfdk_aac (несвободная лицензия). frame_size = packet_time × sample_rate (обычно 30 мс × 16 кГц = 480).
// Запуск после каждого `npm i`:  node patch-homekit.js
const fs = require('fs');
const f = __dirname + '/node_modules/homebridge-camera-ffmpeg/dist/streamingDelegate.js';
let s = fs.readFileSync(f, 'utf8');
if (s.includes('/* dogcam-patch */')) { console.log('уже пропатчено'); process.exit(0); }

function rep(from, to, name) {
  const n = s.split(from).length - 1;
  if (n !== 1) { console.error(`патч «${name}»: найдено ${n} совпадений вместо 1`); process.exit(1); }
  s = s.replace(from, to);
}

rep(`' -codec:v ' + vcodec +`,
    `' -codec:v ' + vcodec + /* dogcam-patch */
                    (vcodec === 'libx264' ?
                        ' -profile:v ' + (['baseline', 'main', 'high'][request.video.profile] || 'main') +
                        ' -level:v ' + (['3.1', '3.2', '4.0'][request.video.level] || '3.1') +
                        ' -bf 0' : '') +`, 'профиль/уровень видео');

rep(`(videoBitrate > 0 ? ' -b:v ' + videoBitrate + 'k' : '') +`,
    `(videoBitrate > 0 ? ' -b:v ' + videoBitrate + 'k -maxrate ' + videoBitrate + 'k -bufsize ' + (2 * videoBitrate) + 'k' : '') +`,
    'битрейт');

rep(`' -codec:a libfdk_aac' +
                                    ' -profile:a aac_eld') +`,
    `' -codec:a aac_at -aac_at_mode cbr -profile:a 38' +
                                    ' -frame_size ' + ((request.audio.packet_time || 30) * request.audio.sample_rate)) +`,
    'звук AAC-ELD через aac_at');

// 3. Отправка с объявленного адреса и порта. Apple (avconferenced) проверяет, что RTP/RTCP приходят
//    ровно с адреса и порта из ответа SetupEndpoints («IPPort mismatch! expected A:P actual B:Q»
//    → RTP error, videoRxBitrate=0, вечная загрузка). ffmpeg шлёт со случайного порта и не умеет
//    RTP+RTCP с одного порта, поэтому ffmpeg шлёт на локальный приёмник 127.0.0.1, а плагин
//    пересылает пакеты из сокетов, привязанных к (sourceAddress, videoReturnPort/audioReturnPort).
rep(`        const audioSSRC = this.hap.CameraController.generateSynchronisationSource();
        const sessionInfo = {`,
    `        const audioSSRC = this.hap.CameraController.generateSynchronisationSource();
        const relayOpts = { type: 'udp', ip: '127.0.0.1', reserveTimeout: 15 };
        const videoRelayPort = await (0, pick_port_1.default)(relayOpts);
        const audioRelayPort = await (0, pick_port_1.default)(relayOpts);
        const sessionInfo = {
            sourceAddress: (request.sourceAddress || '').replace(/^::ffff:/, ''),
            videoRelayPort: videoRelayPort,
            audioRelayPort: audioRelayPort,`, 'резерв портов ретранслятора');

rep(`' srtp://' + sessionInfo.address + ':' + sessionInfo.videoPort +
                    '?rtcpport=' + sessionInfo.videoPort + '&pkt_size=' + mtu;`,
    `' srtp://127.0.0.1:' + sessionInfo.videoRelayPort +
                    '?rtcpport=' + sessionInfo.videoRelayPort + '&pkt_size=' + mtu;`, 'видео → ретранслятор');

rep(`' srtp://' + sessionInfo.address + ':' + sessionInfo.audioPort +
                            '?rtcpport=' + sessionInfo.audioPort + '&pkt_size=188';`,
    `' srtp://127.0.0.1:' + sessionInfo.audioRelayPort +
                            '?rtcpport=' + sessionInfo.audioRelayPort + '&pkt_size=188';`, 'звук → ретранслятор');

rep(`            activeSession.socket.bind(sessionInfo.videoReturnPort);`,
    `            const srcAddr = sessionInfo.sourceAddress || undefined;
            activeSession.socket.bind(sessionInfo.videoReturnPort, srcAddr);
            activeSession.audioSocket = (0, dgram_1.createSocket)(sessionInfo.ipv6 ? 'udp6' : 'udp4');
            activeSession.audioSocket.on('error', (err) => this.log.error('Audio socket error: ' + err.message, this.cameraName));
            activeSession.audioSocket.bind(sessionInfo.audioReturnPort, srcAddr);
            const relay = (port, out, dstPort, name) => {
                const r = (0, dgram_1.createSocket)('udp4');
                r.on('error', (err) => this.log.error(name + ' relay error: ' + err.message, this.cameraName));
                r.on('message', (msg) => out.send(msg, dstPort, sessionInfo.address));
                r.bind(port, '127.0.0.1');
                return r;
            };
            activeSession.videoRelay = relay(sessionInfo.videoRelayPort, activeSession.socket, sessionInfo.videoPort, 'Video');
            activeSession.audioRelay = relay(sessionInfo.audioRelayPort, activeSession.audioSocket, sessionInfo.audioPort, 'Audio');
            this.log.debug('Relay: ' + (srcAddr || '*') + ':' + sessionInfo.videoReturnPort + '/' + sessionInfo.audioReturnPort +
                ' → ' + sessionInfo.address + ':' + sessionInfo.videoPort + '/' + sessionInfo.audioPort, this.cameraName, this.videoConfig.debug);`,
    'сокеты отправки с объявленного адреса/порта');

rep(`(_a = session.socket) === null || _a === void 0 ? void 0 : _a.close();`,
    `(_a = session.socket) === null || _a === void 0 ? void 0 : _a.close();
                for (const sock of [session.audioSocket, session.videoRelay, session.audioRelay]) {
                    try { sock === null || sock === void 0 ? void 0 : sock.close(); } catch (e) { }
                }`, 'закрытие ретранслятора');

// 4. Звук Opus. aac_at выдаёт AAC-ELD с кадром 512, а HomeKit ждёт 480 (-frame_size игнорируется) → звука нет.
//    Объявляем Opus 24 кГц первым и кодируем как эталон (homebridge-plugin-utils opusEncoder): libopus lowdelay,
//    -frame_duration = packet_time, -ar 48000 (Opus кодирует на 48 кГц). На практике «Дом» для камер просит только AAC-ELD → см. п. 5.
rep(`' -codec:a libopus' +
                                    ' -application lowdelay' :`,
    `' -codec:a libopus' +
                                    ' -application lowdelay -frame_duration ' + (request.audio.packet_time || 20) :`, 'opus frame_duration');
rep(`' -ar ' + request.audio.sample_rate + 'k' +`,
    `' -ar ' + (request.audio.codec === "OPUS" ? '48000' : request.audio.sample_rate + 'k') +`, 'opus 48 кГц');

// 5. Звук AAC-ELD с кадром 480: aac_at в ffmpeg даёт 512, приёмник Apple ждёт 480 («480 frames/packet»).
//    Звук кодирует eld-sender (Swift, AudioToolbox): отдельный ffmpeg отдаёт ему PCM 16 кГц, он шлёт
//    RTP/SRTP на тот же ретранслятор (с объявленного порта уходит дальше).
//    Микрофон MacBook в комнате тихий (−59 дБ) → videoConfig.audioFilter (по умолчанию +20 дБ, highpass, лимитер).
rep(`if (request.audio.codec === "OPUS" || request.audio.codec === "AAC-eld") {`,
    `if (request.audio.codec === "AAC-eld") {
                    sessionInfo.eldAudio = true;
                }
                else if (request.audio.codec === "OPUS") {`, 'AAC-ELD через eld-sender');
rep(`            activeSession.mainProcess = new ffmpeg_1.FfmpegProcess(this.cameraName, request.sessionID, this.videoProcessor, ffmpegArgs, this.log, this.videoConfig.debug, this, callback);`,
    `            activeSession.mainProcess = new ffmpeg_1.FfmpegProcess(this.cameraName, request.sessionID, this.videoProcessor, ffmpegArgs, this.log, this.videoConfig.debug, this, callback);
            if (sessionInfo.eldAudio) {
                const eld = require('path').join(__dirname, '../../../eld-sender/eld-sender');
                // audioTestTone: вместо микрофона тон 1 кГц — для сквозной проверки звука через «Дом»
                const pcmSrc = this.videoConfig.audioTestTone ? '-re -f lavfi -i sine=frequency=1000:sample_rate=16000' : this.videoConfig.source;
                // путь к ffmpeg — в кавычках: внутри приложения в нём пробел («Камера собаки.app»)
                const pcm = JSON.stringify(this.videoProcessor) + ' -hide_banner -loglevel error ' + pcmSrc + ' -vn -sn -dn -ac 1 -ar 16000' +
                    ' -af ' + (this.videoConfig.audioFilter || 'highpass=f=80,volume=20dB,alimiter=limit=0.9:level=disabled') + ' -f s16le -';
                const cmd = pcm + ' | ' + JSON.stringify(eld) + ' 127.0.0.1 ' + sessionInfo.audioRelayPort + ' ' + sessionInfo.audioSSRC + ' ' +
                    request.audio.pt + ' ' + sessionInfo.audioSRTP.toString('base64') + ' ' + (request.audio.packet_time || 30) + ' ' + request.audio.max_bit_rate + ' ' + (this.videoConfig.audioRtpMode || 'au');
                activeSession.audioProcess = (0, child_process_1.spawn)('/bin/sh', ['-c', cmd], { detached: true, env: process.env });
                activeSession.audioProcess.stderr.on('data', (d) => this.log.debug('[eld] ' + String(d).trim(), this.cameraName, this.videoConfig.debug));
                activeSession.audioProcess.on('exit', (code, sig) => {
                    // звук умер при живом видео — видно в логе без debug
                    if (code) this.log.warn('Звук (ffmpeg | eld-sender) завершился с кодом ' + code + ' — переоткрой камеру в «Доме»', this.cameraName);
                    else this.log.debug('[eld] exited ' + (code ?? sig), this.cameraName, this.videoConfig.debug);
                });
            }`, 'запуск eld-sender');
rep(`(_c = session.returnProcess) === null || _c === void 0 ? void 0 : _c.stop();`,
    `(_c = session.returnProcess) === null || _c === void 0 ? void 0 : _c.stop();
                if (session.audioProcess && session.audioProcess.pid) {
                    try { process.kill(-session.audioProcess.pid, 'SIGTERM'); } catch (e) { }
                }`, 'остановка eld-sender');

// 6. Выключение Homebridge: исходный обработчик перебирает Map через for…in — это не перебирает ничего,
//    сессии (ffmpeg, eld-sender) не останавливались. Перебираем ключи.
rep(`            for (const session in this.ongoingSessions) {
                this.stopStream(session);
            }`,
    `            for (const session of Array.from(this.ongoingSessions.keys())) {
                this.stopStream(session);
            }`, 'остановка сессий при выключении');

fs.writeFileSync(f, s);
console.log('пропатчено: H.264 профиль/уровень из запроса, -bf 0, maxrate; звук AAC-ELD 480 через eld-sender; отправка с объявленного адреса/порта');
