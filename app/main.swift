// «Камера собаки» — две независимые кнопки с понятными индикаторами:
//   1) Homebridge — run-homebridge.sh фоновым процессом (только по кнопке, без автозапуска; держит Мак бодрым);
//   2) Камера — скрипт «Камера собаки.command» (захват + mediamtx), запускается самим приложением
//      (разрешение на камеру/микрофон — у приложения). Ничего не пишется на диск — только стрим.
//      Выключение камеры Homebridge не трогает.
// Интерфейс — ui.html (стиль «Монолит», как VX-5) в WKWebView; Swift собирает состояние и шлёт его в update(state).
import Cocoa
import WebKit
import AVFoundation

let dir = NSString(string: "~/dog-cam").expandingTildeInPath
let script = dir + "/Камера собаки.command"
let bridgeScript = dir + "/run-homebridge.sh"
let port = 51862

@discardableResult
func sh(_ cmd: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-c", cmd]
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    try? p.run(); p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}
func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func count(_ s: String) -> Int { s.split(separator: "\n").count }
/// Последние ~64 КБ файла (логи растут — целиком не читаем)
func tail(_ path: String, _ bytes: UInt64 = 65536) -> String {
    guard let h = FileHandle(forReadingAtPath: path) else { return "" }
    defer { try? h.close() }
    let size = (try? h.seekToEnd()) ?? 0
    try? h.seek(toOffset: size > bytes ? size - bytes : 0)
    return String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
}

func pin() -> String {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: dir + "/hb/config.json")),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let b = j["bridge"] as? [String: Any], let p = b["pin"] as? String else { return "?" }
    return p
}

/// Снимок состояния (собирается в фоне, чтобы окно не подвисало)
struct Snap {
    var bridgePID = false        // процесс homebridge есть
    var bridgeListening = false  // порт моста открыт — «Дом» может подключиться
    var homeConnections = 0      // подключения из «Дома» (iPhone с открытым «Домом», HomePod/Apple TV)
    var streams = 0              // активные стримы в «Дом»
    var camScript = false        // скрипт камеры запущен
    var capture = false          // ffmpeg захвата жив
    var streamReady = false            // mediamtx: поток с камеры опубликован
    var streamBytes: Int = 0           // mediamtx: сколько байт получено с камеры (должно расти)
    var captureCrashRecent = false     // захват падал за последние 30 с
    var bridgePortBusy = false         // последний старт Homebridge упал: порт занят
    var localNetDenied = false         // macOS «Локальная сеть» запрещена — видео на iPhone не уйдёт
    var placeholder = false            // в потоке заставка «Камера выключена» (mediamtx alwaysAvailable)

    static func read() -> Snap {
        var s = Snap()
        s.bridgePID = !sh("pgrep -x homebridge").isEmpty
        s.bridgeListening = !sh("lsof -nP -t -iTCP:\(port) -sTCP:LISTEN").isEmpty
        s.homeConnections = count(sh("lsof -nP -iTCP:\(port) -sTCP:ESTABLISHED | tail -n +2"))
        s.streams = count(sh("pgrep -f '^/opt/homebrew/bin/ffmpeg .*srtp://'"))
        s.camScript = !sh("pgrep -f '^/bin/zsh .*dog-cam/Камера собаки.command'").isEmpty
        s.capture = !sh("pgrep -f '^ffmpeg .*avfoundation'").isEmpty
        // камера выключена, а mediamtx работает → в потоке заставка (alwaysAvailable)
        s.placeholder = !s.capture && !sh("pgrep -f '^mediamtx .*dog-cam/mediamtx.yml'").isEmpty
        if s.capture, let d = sh("curl -s --max-time 1 http://127.0.0.1:9997/v3/paths/get/dog").data(using: .utf8),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            s.streamReady = (j["ready"] as? Bool) ?? false
            s.streamBytes = (j["bytesReceived"] as? Int) ?? 0
        }
        let capLog = tail(dir + "/capture.log")
        if let last = capLog.split(separator: "\n").last(where: { $0.contains("ffmpeg завершился") }) {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            if let d = f.date(from: String(last.prefix(19))) { s.captureCrashRecent = Date().timeIntervalSince(d) < 30 }
        }
        do {
            let log = tail(dir + "/homebridge.log", 262144)
            let last40 = log.split(separator: "\n").suffix(40).joined(separator: "\n")
            s.bridgePortBusy = last40.contains("EADDRINUSE")
            if let ln = log.split(separator: "\n").last(where: { $0.contains(" LOCALNET ") }) {
                s.localNetDenied = ln.contains("DENIED")
            }
        }
        return s
    }
}


// ---- Что стримить: выбор камеры и микрофона (settings.json читает «Камера собаки.command»)
let settingsPath = dir + "/settings.json"
struct Source: Codable, Equatable { var camera: String; var mic: String; var width: Int; var height: Int; var pixfmt: String; var fps: Int }

func videoDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
                                     mediaType: .video, position: .unspecified).devices
}
func audioDevices() -> [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
}
/// Самый широкий кадр (не больше 1920×1440, горизонтальный), ~30 к/с, и формат пикселей, понятный ffmpeg avfoundation
func bestFormat(_ d: AVCaptureDevice) -> (w: Int, h: Int, pix: String, fps: Int) {
    var best: (w: Int, h: Int, pix: String, fps: Int)? = nil
    for f in d.formats {
        let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let w = Int(dim.width), h = Int(dim.height)
        guard w >= h, w <= 1920, h <= 1440 else { continue }
        // частота захвата должна быть из поддерживаемых: 30, если входит в диапазон, иначе ближайшая
        // (выход скрипт всё равно приводит к 30 к/с). Пример: OBSBOT Virtual Camera умеет только 60–60.
        let ranges = f.videoSupportedFrameRateRanges
        guard let topRate = ranges.map({ $0.maxFrameRate }).max(), topRate >= 15 else { continue }
        let fps: Int
        if ranges.contains(where: { $0.minFrameRate <= 30 && 30 <= $0.maxFrameRate }) { fps = 30 }
        else {
            let candidates = ranges.flatMap { [$0.minFrameRate, $0.maxFrameRate] }.filter { $0 >= 15 }
            fps = Int((candidates.min(by: { abs($0 - 30) < abs($1 - 30) }) ?? topRate).rounded())
        }
        let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        let pix: String
        switch sub {
        case kCVPixelFormatType_422YpCbCr8: pix = "uyvy422"            // '2vuy'
        case kCVPixelFormatType_422YpCbCr8_yuvs: pix = "yuyv422"       // 'yuvs'
        case kCVPixelFormatType_32BGRA: pix = "bgr0"
        default: pix = "nv12"                                            // '420v' / '420f'
        }
        if best == nil || w * h > best!.w * best!.h || (w * h == best!.w * best!.h && abs(fps - 30) < abs(best!.fps - 30)) {
            best = (w, h, pix, fps)
        }
    }
    return best ?? (1280, 720, "nv12", 30)
}
func loadSource() -> Source? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)) else { return nil }
    return try? JSONDecoder().decode(Source.self, from: d)
}
func saveSource(_ s: Source) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try? e.encode(s).write(to: URL(fileURLWithPath: settingsPath))
}
/// Заставка «Камера выключена» того же размера, что и камера (для бесшовного переключения в mediamtx)
func rebuildPlaceholder(_ w: Int, _ h: Int) {
    let ph = dir + "/placeholder"
    sh("""
    /opt/homebrew/bin/ffmpeg -hide_banner -loglevel error -loop 1 -framerate 30 -i \(q(ph + "/placeholder.png")) -f lavfi -i anullsrc=r=48000:cl=mono -t 2 \
      -vf "scale=\(w):\(h):force_original_aspect_ratio=decrease,pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2:color=0x1c1d22,format=yuv420p" \
      -c:v libx264 -profile:v main -preset veryfast -tune stillimage -r 30 -g 15 -bf 0 -b:v 400k \
      -c:a aac -b:a 32k -ar 48000 -ac 1 -shortest -movflags +faststart -f mp4 -y \(q(ph + "/placeholder.tmp.mp4")) \
    && mv \(q(ph + "/placeholder.tmp.mp4")) \(q(ph + "/placeholder.mp4"))
    """)
    // mediamtx держит заставку в памяти: подменённый файл он читает со старыми параметрами (битая картинка).
    // Перезапускаем его; если сторож потока жив, он сам поднимет mediamtx, иначе поднимаем сами.
    sh("""
    pkill -f '^mediamtx .*dog-cam/mediamtx.yml'; sleep 3
    pgrep -f '^mediamtx .*dog-cam/mediamtx.yml' >/dev/null || (cd \(q(dir)) && nohup mediamtx mediamtx.yml >> mediamtx.log 2>&1 &)
    """)
}

/// Прозрачная полоса сверху окна: за неё окно перетаскивается (WebView сам этого не даёт)
final class DragStrip: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }
}

final class App: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var window: NSWindow!
    var web: WKWebView!
    var timer: Timer?
    var snap = Snap()
    var reading = false
    var loaded = false
    // чего хочет пользователь: чтобы отличать «запускается» от «не запустился»
    var bridgeWanted = false, camWanted = false
    var bridgeClickedAt = Date.distantPast, camClickedAt = Date.distantPast
    var lastBytes = 0, lastBytesAt = Date(), kbps = 0, bytesGrowing = false
    var resetting = false
    var qrSentFor = ""
    var devicesSentKey = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 476),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Камера собаки"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(calibratedRed: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        window.appearance = NSAppearance(named: .darkAqua)
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "app")
        web = WKWebView(frame: window.contentView!.bounds, configuration: cfg)
        web.autoresizingMask = [.width, .height]
        web.setValue(false, forKey: "drawsBackground")
        web.navigationDelegate = self
        let root = NSView(frame: window.contentView!.bounds)
        root.autoresizingMask = [.width, .height]
        root.addSubview(web)
        // полоса над заголовком (правее кнопок окна — там только надпись)
        let strip = DragStrip(frame: NSRect(x: 80, y: root.bounds.height - 40, width: root.bounds.width - 80, height: 40))
        strip.autoresizingMask = [.width, .minYMargin]
        root.addSubview(strip)
        window.contentView = root
        if let url = Bundle.main.url(forResource: "ui", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        let s = Snap.read()
        bridgeWanted = s.bridgePID; camWanted = s.camScript
        snap = s
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.poll() }
    }

    func webView(_ w: WKWebView, didFinish nav: WKNavigation!) { loaded = true; qrSentFor = ""; apply(snap) }

    func poll() {
        if reading { return }
        reading = true
        DispatchQueue.global().async {
            let s = Snap.read()
            DispatchQueue.main.async { self.reading = false; self.apply(s) }
        }
    }

    func qrDataURL() -> String? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: dir + "/QR для Дома.png")) else { return nil }
        return "data:image/png;base64," + d.base64EncodedString()
    }

    func apply(_ s: Snap) {
        // скорость потока с камеры (видео 4 Мбит/с ≈ 500 КБ/с; один звук ≈ 12 КБ/с)
        let now = Date(), dt = now.timeIntervalSince(lastBytesAt)
        if s.streamReady, lastBytes > 0, s.streamBytes >= lastBytes, dt > 0.3 {
            kbps = Int(Double(s.streamBytes - lastBytes) / dt / 1024)
        } else if !s.streamReady { kbps = 0 }
        bytesGrowing = kbps > 14   // статичная картинка ~30 КБ/с — тоже «идёт»; настоящее зависание ловит сторож захвата
        lastBytes = s.streamBytes; lastBytesAt = now
        snap = s
        guard loaded else { return }

        let sinceBridge = Date().timeIntervalSince(bridgeClickedAt), sinceCam = Date().timeIntervalSince(camClickedAt)
        var b: [String: Any] = ["on": s.bridgePID]
        if resetting {
            b["mode"] = "starting"; b["title"] = "Сброс сопряжения"; b["detail"] = "Новый идентификатор моста и новый QR, 5–10 секунд."
        } else if s.bridgePID && !bridgeWanted {
            b["mode"] = "stopping"; b["title"] = "Выключается…"; b["detail"] = ""
        } else if s.bridgePID && s.bridgeListening && s.localNetDenied {
            b["mode"] = "error"; b["title"] = "Нет доступа к сети"
            b["detail"] = "Системные настройки → Конфиденциальность → Локальная сеть → «Камера собаки», затем перезапустить."
        } else if s.bridgePID && s.bridgeListening {
            b["mode"] = "on"; b["title"] = "Вкл."
            b["detail"] = s.homeConnections > 0 ? "«Дом» подключён — камера видна в приложении «Дом»." : "Мост поднят, ждёт подключения из «Дома»."
        } else if bridgeWanted && sinceBridge < 20 {
            b["mode"] = "starting"; b["title"] = "Запускается…"; b["detail"] = "Homebridge запускается, обычно 3–5 секунд."; b["on"] = true
        } else if bridgeWanted {
            b["mode"] = "error"; b["title"] = s.bridgePID ? "Завис" : "Не запустился"
            b["detail"] = s.bridgePortBusy ? "Порт \(port) занят другой программой. Закрой её и нажми ещё раз." : "Открой «Лог Homebridge» — там причина."
        } else if s.bridgePID {
            b["mode"] = "stopping"; b["title"] = "Выключается"; b["detail"] = ""
        } else {
            b["mode"] = "off"; b["title"] = "Выкл."; b["detail"] = "Homebridge выключен — в «Доме» камера «Нет ответа». Нажми плитку, чтобы включить."
        }

        let streaming = s.streamReady && bytesGrowing
        var c: [String: Any] = ["on": s.camScript, "kbps": s.camScript ? kbps : 0]
        if s.camScript && !camWanted {
            c["mode"] = "stopping"; c["title"] = "Выключается…"; c["detail"] = ""
        } else if s.camScript && s.capture && streaming && !s.captureCrashRecent {
            c["mode"] = "on"; c["title"] = "Вкл."; c["detail"] = "Огонёк камеры горит. На диск ничего не пишется — только стрим."
        } else if s.camScript && sinceCam < 15 {
            c["mode"] = "starting"; c["title"] = "Запускается…"; c["detail"] = s.capture ? "Камера включается, жду первые кадры." : "Включаю камеру и микрофон."
        } else if s.camScript && s.capture && !s.captureCrashRecent {
            c["mode"] = "error"; c["title"] = s.streamReady ? "Видео встало — перезапускаю" : "Нет картинки"
            c["detail"] = s.streamReady ? "Сторож сам перезапустит захват." : "Проверь доступ: Конфиденциальность → Камера и Микрофон → «Камера собаки»."
        } else if s.camScript {
            c["mode"] = "error"; c["title"] = "Ошибка захвата"; c["detail"] = "Камера занята другой программой. Открой «Лог камеры»."
        } else if camWanted && sinceCam <= 10 {
            c["mode"] = "starting"; c["title"] = "Запускается…"; c["detail"] = "Включаю камеру и микрофон."; c["on"] = true
        } else if camWanted {
            c["mode"] = "error"; c["title"] = "Остановилась"; c["detail"] = "Открой «Лог камеры». Можно нажать ещё раз."
        } else if s.capture {
            c["mode"] = "stopping"; c["title"] = "Выключается"; c["detail"] = ""
        } else {
            c["mode"] = "off"; c["title"] = s.placeholder ? "Выкл. · заставка" : "Выкл."
            c["detail"] = s.placeholder ? "В «Доме» показывается заставка «Камера выключена». Огонёк и микрофон выключены." : "Камера выключена. Нажми плитку, чтобы включить."
        }

        let bridgeOK = (b["mode"] as? String) == "on", camOK = (c["mode"] as? String) == "on"
        var hint: [String: String]
        if bridgeOK && camOK {
            hint = s.streams > 0 ? ["tag": "Эфир", "level": "ok", "text": "Сейчас смотрят: \(s.streams)."]
                : (s.homeConnections > 0 ? ["tag": "Готово", "level": "ok", "text": "Готово. В «Доме» звук включается ползунком справа вверху — потяни его."]
                   : ["tag": "Готово", "level": "warn", "text": "Подключений нет — вне дома смотреть не получится без HomePod / Apple TV в этой сети."])
        } else if bridgeOK { hint = s.placeholder ? ["tag": "Пауза", "level": "off", "text": "Камера выключена — в «Доме» идёт заставка «Камера выключена»."]
                                                 : ["tag": "Внимание", "level": "warn", "text": "Камера выключена — заставка запускается…"] }
        else if camOK { hint = ["tag": "Внимание", "level": "warn", "text": "Камера работает, но Homebridge выключен — в «Доме» не посмотреть."] }
        else { hint = ["tag": "Пауза", "level": "off", "text": "Всё выключено."] }

        var state: [String: Any] = ["bridge": b, "cam": c, "streams": s.streams, "conns": s.homeConnections,
                                    "net": !s.bridgePID ? "—" : (s.localNetDenied ? "НЕТ ДОСТУПА" : "ДОСТУП ЕСТЬ"),
                                    "pin": pin(), "hint": hint]
        let qrKey = (try? FileManager.default.attributesOfItem(atPath: dir + "/QR для Дома.png")[.modificationDate] as? Date)?.description ?? ""
        if qrKey != qrSentFor, let q = qrDataURL() { state["qr"] = q; qrSentFor = qrKey }
        // список камер и микрофонов — только когда что-то поменялось (подключили веб-камеру и т. п.)
        let cams = videoDevices().map { $0.localizedName }, mics = audioDevices().map { $0.localizedName }
        let cur = loadSource()
        let curCam = cur?.camera ?? "HD-камера FaceTime", curMic = cur?.mic ?? "Микрофон MacBook Pro"
        let curFmt = cur.map { "\($0.width)×\($0.height)" } ?? "1760×1328"
        let key = cams.joined(separator: "|") + "#" + mics.joined(separator: "|") + "#" + curCam + "#" + curMic + "#" + curFmt
        if key != devicesSentKey {
            state["devices"] = ["cams": cams, "mics": mics, "cam": curCam, "mic": curMic, "fmt": curFmt]
            devicesSentKey = key
        }
        if let d = try? JSONSerialization.data(withJSONObject: state), let js = String(data: d, encoding: .utf8) {
            web.evaluateJavaScript("update(\(js))", completionHandler: nil)
        }
    }

    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        if let d = m.body as? [String: Any], (d["cmd"] as? String) == "setSource",
           let cam = d["camera"] as? String, let mic = d["mic"] as? String {
            setSource(camera: cam, mic: mic); return
        }
        switch m.body as? String ?? "" {
        case "toggleBridge": toggleBridge()
        case "toggleCam": toggleCam()
        case "reset": resetPairing()
        case "bridgeLog": sh("open -a Console \(q(dir + "/homebridge.log"))")
        case "camLog": sh("open -a Console \(q(dir + "/capture.log"))")
        case "openHome": sh("open -b com.apple.Home")
        default: break
        }
    }

    /// Выбрали другую камеру или микрофон: подобрать режим, сохранить, подогнать заставку, перезапустить камеру
    func setSource(camera: String, mic: String) {
        guard let dev = videoDevices().first(where: { $0.localizedName == camera }) else { return }
        let f = bestFormat(dev)
        let new = Source(camera: camera, mic: mic, width: f.w, height: f.h, pixfmt: f.pix, fps: f.fps)
        let old = loadSource()
        guard new != old else { return }
        saveSource(new)
        devicesSentKey = ""
        let sizeChanged = old.map { $0.width != f.w || $0.height != f.h } ?? (f.w != 1760 || f.h != 1328)
        let wasRunning = snap.camScript
        camClickedAt = Date()
        DispatchQueue.global().async {
            if sizeChanged { rebuildPlaceholder(f.w, f.h) }
            if wasRunning {
                sh("kill -TERM $(pgrep -f '^/bin/zsh .*dog-cam/Камера собаки.command' | head -1); sleep 3")
                sh("nohup /bin/zsh \(q(script)) >/dev/null 2>&1 &")
            }
            DispatchQueue.main.async { self.apply(self.snap); self.poll() }
        }
    }

    func toggleBridge() {
        bridgeClickedAt = Date()
        if snap.bridgePID {
            bridgeWanted = false
            DispatchQueue.global().async { sh("pkill -x homebridge; sleep 3; pkill -9 -x homebridge") }
        } else {
            bridgeWanted = true
            // отдельный фоновый процесс: переживает закрытие приложения
            DispatchQueue.global().async { sh("nohup /bin/zsh \(q(bridgeScript)) >/dev/null 2>&1 &") }
        }
        apply(snap); poll()
    }

    func toggleCam() {
        camClickedAt = Date()
        if snap.camScript {
            camWanted = false
            DispatchQueue.global().async { sh("kill -TERM $(pgrep -f '^/bin/zsh .*dog-cam/Камера собаки.command' | head -1)") }
        } else {
            camWanted = true
            // запускаем сами, без Терминала: фоновый процесс, разрешение на камеру — у приложения
            DispatchQueue.global().async { sh("nohup /bin/zsh \(q(script)) >/dev/null 2>&1 &") }
        }
        apply(snap); poll()
    }

    /// «You may need to reset the accessory…» — новый идентификатор моста, чистые данные сопряжения, новый QR.
    func resetPairing() {
        let a = NSAlert()
        a.messageText = "Сбросить сопряжение моста?"
        a.informativeText = "Мост станет для «Дома» новым устройством с новым QR-кодом. Старую «Собаку» в «Доме» удали. Камера продолжит работать."
        a.addButton(withTitle: "Сбросить"); a.addButton(withTitle: "Отмена")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        resetting = true; bridgeWanted = true; bridgeClickedAt = Date().addingTimeInterval(15)
        apply(snap)
        DispatchQueue.global().async {
            let out = sh("/bin/zsh \(q(dir + "/reset-pairing.sh"))")
            let last = out.split(separator: "\n").last.map(String.init) ?? ""
            DispatchQueue.main.async {
                self.resetting = false; self.qrSentFor = ""
                self.apply(self.snap); self.poll()
                let r = NSAlert()
                if last.hasPrefix("OK") {
                    r.messageText = "Готово — мост сброшен"
                    r.informativeText = "Новый QR уже в окне. «Дом» → + → Добавить аксессуар. Код: \(pin())"
                } else { r.alertStyle = .warning; r.messageText = "Сброс не удался"; r.informativeText = last.isEmpty ? out : last }
                r.runModal()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
