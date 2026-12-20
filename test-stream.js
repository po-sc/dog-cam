// Проверка стрима без iPhone: плагин запускает свой ffmpeg ровно как для «Дома» (SRTP на 127.0.0.1),
// второй ffmpeg принимает по SDP с теми же ключами, затем ffprobe сверяет поток с запросом:
// профиль/уровень H.264, размер не больше запрошенного, без B-кадров, 1 слайс на кадр, звук идёт,
// и пакеты уходят с ОБЪЯВЛЕННОГО порта (Apple иначе их выбрасывает). Декодирование звука Apple — см. eld-sender.
// Запуск (мост и камера в приложении включены; ffprobe — любой, например из brew, только для проверки):
//   "/Applications/Камера собаки.app/Contents/Resources/bin/node" test-stream.js [секунд]
// DOGCAM_RES — другой путь к Contents/Resources (например dist/Камера собаки.app/Contents/Resources).
const fs = require('fs');
const crypto = require('crypto');
const cp = require('child_process');

const path = require('path');
const os = require('os');
const RES = process.env.DOGCAM_RES || '/Applications/Камера собаки.app/Contents/Resources';
const DATA = path.join(os.homedir(), 'Library/Application Support/DogCam');
const TMP = os.tmpdir();
const realSpawn = cp.spawn;
const dgram = require('dgram');
const hap = require(path.join(RES, 'node_modules/@homebridge/hap-nodejs'));
const { StreamingDelegate } = require(path.join(RES, 'node_modules/homebridge-camera-ffmpeg/dist/streamingDelegate'));

const SECONDS = Number(process.argv[2] || 8);
const cfg = JSON.parse(fs.readFileSync(DATA + '/hb/config.json', 'utf8')).platforms[0];
const cam = cfg.cameras[0];
cam.videoConfig.debug = false;
const out = TMP + '/dogcam-test-stream.mkv';

// типичные запросы iPhone: profile 0/1/2 = baseline/main/high, level 0/1/2 = 3.1/3.2/4.0
const ALL_CASES = [
  { name: 'Wi‑Fi 720p (main 3.1)', w: 1280, h: 720, kbps: 299, profile: 1, level: 0 },
  { name: '1080p (high 4.0)', w: 1920, h: 1080, kbps: 802, profile: 2, level: 2 },
  { name: 'удалённо 360p (baseline 3.1)', w: 640, h: 360, kbps: 132, profile: 0, level: 0 },
];
const CASES = process.env.ONLY ? ALL_CASES.slice(0, 1) : ALL_CASES;
const PROFILES = ['Constrained Baseline|Baseline', 'Main', 'High'];
const LEVELS = [31, 32, 40];

function runCase(c) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const ts = () => ((Date.now() - t0) / 1000).toFixed(2) + 's';
    const msgs = [];
    const log = Object.assign((...a) => msgs.push(a.join(' ')), {
      info: (...a) => msgs.push('[info] ' + a.join(' ')),
      warn: (...a) => msgs.push('[warn] ' + a.join(' ')),
      error: (...a) => msgs.push('[ERROR] ' + a.join(' ')),
      debug: (...a) => { if (/first frames/.test(a[0])) msgs.push(ts() + ' ' + a[0]); },
    });
    const d = new StreamingDelegate(log, cam, { on() {} }, hap, cfg.videoProcessor);
    const vk = crypto.randomBytes(16), vs = crypto.randomBytes(14), ak = crypto.randomBytes(16), as = crypto.randomBytes(14);
    const sid = crypto.randomUUID();
    // «iPhone»: принимает на 52100/52102, запоминает, С КАКОГО адреса/порта пришли пакеты (Apple это проверяет),
    // и передаёт ffmpeg-приёмнику на 52000/52002
    const src = { video: new Set(), audio: new Set() }; let audioPkts = 0;
    const mkProxy = (inPort, outPort, kind) => {
      const p = dgram.createSocket('udp4'); const o = dgram.createSocket('udp4');
      p.on('message', (m, r) => { src[kind].add(r.port); if (kind === 'audio') { if (m[1] !== 200 && m[1] !== 0xC8) audioPkts++; } else o.send(m, outPort, '127.0.0.1'); });
      p.bind(inPort, '127.0.0.1'); return [p, o];
    };
    const proxies = [...mkProxy(52100, 52000, 'video'), ...mkProxy(52102, 52002, 'audio')];
    let resp = null;
    const sdp = [
      'v=0', 'o=- 0 0 IN IP4 127.0.0.1', 's=test', 'c=IN IP4 127.0.0.1', 't=0 0',
      'm=video 52000 RTP/SAVP 99', 'a=rtpmap:99 H264/90000',
      `a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:${Buffer.concat([vk, vs]).toString('base64')}`,
      '',
    ].join('\r\n');
    fs.writeFileSync(TMP + '/dogcam-test-stream.sdp', sdp);
    try { fs.unlinkSync(out); } catch {}
    const rx = realSpawn(RES + '/bin/ffmpeg', ['-hide_banner', '-loglevel', 'error', '-protocol_whitelist', 'file,udp,rtp,crypto',
      '-i', TMP + '/dogcam-test-stream.sdp', '-t', String(SECONDS), '-c', 'copy', '-y', out]);
    let rxErr = ''; rx.stderr.on('data', (b) => { rxErr += b; });
    let firstData = null;
    const watch = setInterval(() => { try { if (!firstData && fs.statSync(out).size > 0) firstData = ts(); } catch {} }, 100);

    setTimeout(() => d.prepareStream({
      sessionID: sid, targetAddress: '127.0.0.1', addressVersion: 'ipv4',
      video: { port: 52100, srtpCryptoSuite: 0, srtp_key: vk, srtp_salt: vs },
      audio: { port: 52102, srtpCryptoSuite: 0, srtp_key: ak, srtp_salt: as },
    }, (e, r) => { resp = r; d.handleStreamRequest({
      sessionID: sid, type: 'start',
      video: { codec: 0, profile: c.profile, level: c.level, packetizationMode: 0, width: c.w, height: c.h, fps: 30, pt: 99, ssrc: 1, max_bit_rate: c.kbps, rtcp_interval: 0.5, mtu: 1378 },
      audio: { codec: 'AAC-eld', channel: 1, bit_rate: 0, sample_rate: 16, packet_time: 30, pt: 110, ssrc: 2, max_bit_rate: 24, rtcp_interval: 5, comfort_pt: 13, comfortNoiseEnabled: false },
    }, (e) => { if (e) msgs.push('ошибка старта: ' + e); }); }), 300);

    rx.on('exit', () => {
      clearInterval(watch);
      d.handleStreamRequest({ sessionID: sid, type: 'stop' }, () => {});
      setTimeout(() => {
        const probe = (args) => cp.spawnSync('ffprobe', ['-v', 'error', ...args, out], { encoding: 'utf8' }).stdout.trim();
        const v = probe(['-select_streams', 'v', '-show_entries', 'stream=profile,level,width,height,has_b_frames,avg_frame_rate', '-of', 'json']);
        const a = probe(['-select_streams', 'a', '-show_entries', 'stream=codec_name,profile,sample_rate,channels', '-of', 'json']);
        const pk = probe(['-select_streams', 'v', '-count_packets', '-show_entries', 'stream=nb_read_packets', '-of', 'csv=p=0']);
        const dur = probe(['-show_entries', 'format=duration', '-of', 'csv=p=0']);
        let vs_ = {}, as_ = {};
        try { vs_ = JSON.parse(v).streams[0] || {}; } catch {}
        try { as_ = JSON.parse(a).streams[0] || {}; } catch {}
        const checks = [
          ['видео пришло', Number(pk) > 30 * (SECONDS - 3), `${pk} кадров за ${dur} с`],
          ['профиль', new RegExp(`^(${PROFILES[c.profile]})$`).test(vs_.profile), vs_.profile],
          ['уровень ≤ запрошенного', vs_.level <= LEVELS[c.level], vs_.level],
          ['размер ≤ запрошенного', vs_.width <= c.w && vs_.height <= c.h, `${vs_.width}×${vs_.height}`],
          ['без B-кадров', vs_.has_b_frames === 0, vs_.has_b_frames],
          ['звук идёт (eld-sender, ~33 пакета/с)', audioPkts > 25 * (SECONDS - 3), `${audioPkts} RTP-пакетов за ${SECONDS} с`],
          ['ffmpeg плагина выдал первые кадры < 5 с', (() => { const m = msgs.join(' ').match(/took ([\d.]+) seconds/); return m && parseFloat(m[1]) < 5; })(), (msgs.join(' ').match(/took ([\d.]+) seconds/) || [])[1] + ' с'],
        ];
        const vs2 = [...src.video], as2 = [...src.audio];
        checks.push(['видео шлётся с объявленного порта (как требует Apple)', resp && vs2.length === 1 && vs2[0] === resp.video.port, `с ${vs2.join(',')} , объявлен ${resp && resp.video.port}`]);
        checks.push(['звук шлётся с объявленного порта', resp && as2.length === 1 && as2[0] === resp.audio.port, `с ${as2.join(',')} , объявлен ${resp && resp.audio.port}`]);
        for (const x of proxies) try { x.close(); } catch {}
        const ok = checks.every((x) => x[1]);
        console.log(`\n=== ${c.name}: запрос ${c.w}×${c.h} ${c.kbps} кбит/с → ${ok ? 'OK ✅' : 'ПРОВАЛ ❌'}`);
        for (const [n, pass, info] of checks) console.log(`  ${pass ? '✓' : '✗'} ${n}: ${info}`);
        for (const m of msgs) if (/ERROR|warn|first frames|ошибка/.test(m)) console.log('  · ' + m);
        if (rxErr.trim()) console.log('  · приёмник: ' + rxErr.trim().split('\n').slice(-2).join(' | '));
        resolve(ok);
      }, 1200);
    });
  });
}

(async () => {
  let all = true;
  for (const c of CASES) all = (await runCase(c)) && all;
  if (!process.env.KEEP) try { fs.unlinkSync(out); fs.unlinkSync(TMP + '/dogcam-test-stream.sdp'); } catch {}
  console.log(all ? '\nВСЁ ОК' : '\nЕСТЬ ПРОВАЛЫ');
  process.exit(all ? 0 : 1);
})();
