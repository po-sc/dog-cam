// «Камера собаки» — две независимые кнопки с понятными индикаторами:
//   1) Homebridge — scripts/run-homebridge.sh фоновым процессом (только по кнопке, без автозапуска; держит Мак бодрым);
//   2) Камера — scripts/camera.sh (захват + mediamtx), запускается самим приложением
//      (разрешение на камеру/микрофон — у приложения). Ничего не пишется на диск — только стрим.
//      Выключение камеры Homebridge не трогает.
// Всё нужное — внутри приложения (Contents/Resources: node, ffmpeg, mediamtx, eld-sender, node_modules, скрипты).
// Данные пользователя — ~/Library/Application Support/DogCam (конфиг моста, выбор камеры, логи, pid-файлы).
// Интерфейс — ui.html в WKWebView; Swift собирает состояние и шлёт его в update(state).
import Cocoa
import WebKit
import AVFoundation
import CoreImage

// ---- Пути
let res = Bundle.main.resourcePath!
let bin = res + "/bin"
let scripts = res + "/scripts"
let data = NSHomeDirectory() + "/Library/Application Support/DogCam"
let logs = data + "/logs", runDir = data + "/run", hbDir = data + "/hb"
let configPath = hbDir + "/config.json"
let settingsPath = data + "/settings.json"
let placeholderMP4 = data + "/placeholder.mp4"
let fm = FileManager.default

@discardableResult
func sh(_ cmd: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-c", cmd]
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = bin + ":/usr/bin:/bin:/usr/sbin:/sbin"
    p.environment = env
    let out = Pipe(); p.standardOutput = out; p.standardError = out
    guard (try? p.run()) != nil else { return "" }
    let d = out.fileHandleForReading.readDataToEndOfFile()   // сначала читаем, потом ждём (иначе >64 КБ — блокировка)
    p.waitUntilExit()
    return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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

// ---- Процессы: по pid-файлам в run/ (не по имени — чтобы не задеть чужие homebridge/ffmpeg)
// В файле «pid время-старта» (пишет write_pid в scripts/common.sh): pid после перезагрузки или падения
// может достаться чужому процессу — тогда время старта не совпадёт, и файл считается устаревшим.
func procStart(_ pid: Int32) -> String {
    sh("ps -o lstart= -p \(pid) | tr -s ' ' | sed 's/^ //;s/ $//'")
}
/// pid живого процесса из pid-файла (nil — нет файла, процесс завершился или pid уже чужой)
func pidOf(_ name: String) -> Int32? {
    guard let line = (try? String(contentsOfFile: runDir + "/\(name).pid", encoding: .utf8))?
            .split(separator: "\n").first.map(String.init),
          let sp = line.firstIndex(of: " "), let p = Int32(line[..<sp]), p > 0, kill(p, 0) == 0,
          procStart(p) == String(line[line.index(after: sp)...]).trimmingCharacters(in: .whitespaces) else { return nil }
    return p
}
func alive(_ name: String) -> Bool { pidOf(name) != nil }
func signal(_ name: String, _ sig: Int32 = SIGTERM) { if let p = pidOf(name) { kill(p, sig) } }
/// Подождать (до 10 с), пока процесс завершится — перед повторным запуском того же скрипта
func waitExit(_ name: String) { for _ in 0..<40 where alive(name) { usleep(250_000) } }

// ---- JSON
func readJSON(_ path: String) -> [String: Any]? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}
func writeJSON(_ obj: [String: Any], _ path: String) {
    if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

// ---- Сеть
/// Порт TCP свободен (на всех адресах)
func portFree(_ port: Int) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { return false }
    defer { close(fd) }
    var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(UInt16(port).bigEndian)
    a.sin_addr.s_addr = INADDR_ANY
    return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
}
func randomFreePort(_ range: ClosedRange<Int>, except: Set<Int> = []) -> Int {
    for _ in 0..<200 { let p = Int.random(in: range); if !except.contains(p) && portFree(p) { return p } }
    return range.lowerBound
}
/// Интерфейсы с IPv4 (не link-local), которые подняты
func ipv4Interfaces() -> [String] {
    var out: [String] = []
    var ifa: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifa) == 0 else { return [] }
    defer { freeifaddrs(ifa) }
    var p = ifa
    while let i = p?.pointee {
        defer { p = i.ifa_next }
        guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (Int32(i.ifa_flags) & IFF_UP) != 0 else { continue }
        let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        if addr >> 16 == 0xA9FE || addr >> 24 == 127 { continue }   // 169.254.x.x, 127.x
        let name = String(cString: i.ifa_name)
        if !out.contains(name) { out.append(name) }
    }
    return out
}
/// Интерфейс домашней сети для моста: тот, через который идёт маршрут по умолчанию.
/// Если по умолчанию — VPN (utun, ZeroTier feth/zt…), берём первый Wi-Fi/Ethernet (en*) с адресом.
/// nil — слушать все интерфейсы.
func homeInterface() -> String? {
    let def = sh("/sbin/route -n get default 2>/dev/null | awk '/interface:/{print $2}'")
    let up = ipv4Interfaces()
    if def.hasPrefix("en") || def.hasPrefix("bridge") { return def }
    return up.first(where: { $0.hasPrefix("en") }) ?? (def.isEmpty ? nil : def)
}

// ---- Что стримить: выбор камеры и микрофона + порты локального потока (settings.json; его читают скрипты)
struct Settings: Codable, Equatable {
    var camera: String; var mic: String; var width: Int; var height: Int; var pixfmt: String; var fps: Int
    var rtspPort: Int; var apiPort: Int
    var placeholder: String?      // для какого размера сделана заставка «Камера выключена»
}
func loadSettings() -> Settings? {
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)) else { return nil }
    return try? JSONDecoder().decode(Settings.self, from: d)
}
func saveSettings(_ s: Settings) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try? e.encode(s).write(to: URL(fileURLWithPath: settingsPath), options: .atomic)
}

func videoDevices() -> [AVCaptureDevice] {
    // «Обзор стола» (deskViewCamera) ffmpeg avfoundation не видит — не предлагаем
    var t: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
    if #available(macOS 14.0, *) { t += [.external, .continuityCamera] } else { t.append(.externalUnknown) }
    return AVCaptureDevice.DiscoverySession(deviceTypes: t, mediaType: .video, position: .unspecified).devices
}
func audioDevices() -> [AVCaptureDevice] {
    var t: [AVCaptureDevice.DeviceType]
    if #available(macOS 14.0, *) { t = [.microphone, .external] } else { t = [.builtInMicrophone, .externalUnknown] }
    return AVCaptureDevice.DiscoverySession(deviceTypes: t, mediaType: .audio, position: .unspecified).devices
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

/// Первый запуск: камера и микрофон по умолчанию, свободные порты для локального потока
func ensureSettings() -> Settings {
    if let s = loadSettings() { return s }
    // встроенная камера Мака, если есть (системная «по умолчанию» бывает виртуальной — OBS, OBSBOT…)
    let cam = videoDevices().first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? AVCaptureDevice.default(for: .video) ?? videoDevices().first
    let builtInMic: AVCaptureDevice? = {
        if #available(macOS 14.0, *) { return audioDevices().first(where: { $0.deviceType == .microphone && $0.transportType == kAudioDeviceTransportTypeBuiltIn }) }
        return audioDevices().first(where: { $0.deviceType == .builtInMicrophone })
    }()
    let mic = builtInMic ?? AVCaptureDevice.default(for: .audio) ?? audioDevices().first
    let f = cam.map(bestFormat) ?? (1280, 720, "nv12", 30)
    let rtsp = randomFreePort(18554...18999)
    let s = Settings(camera: cam?.localizedName ?? "", mic: mic?.localizedName ?? "none", width: f.0, height: f.1, pixfmt: f.2, fps: f.3,
                     rtspPort: rtsp, apiPort: randomFreePort(19997...19999, except: [rtsp]), placeholder: nil)
    saveSettings(s)
    return s
}

/// mediamtx.yml — каждый запуск (порты из settings.json, путь к заставке)
func writeMediamtxConfig(_ s: Settings) {
    let y = """
    # Сгенерировано приложением «Камера собаки». Локальный RTSP-сервер: камера → rtsp://127.0.0.1:\(s.rtspPort)/dog. Только стрим, без записи.
    logLevel: warn
    api: true
    apiAddress: 127.0.0.1:\(s.apiPort)
    metrics: false
    pprof: false
    playback: false
    rtsp: true
    rtspTransports: [tcp]
    rtspAddress: 127.0.0.1:\(s.rtspPort)
    rtmp: false
    hls: false
    webrtc: false
    srt: false
    moq: false
    paths:
      dog:
        source: publisher
        record: false
        # камера выключена → mediamtx сам крутит заставку «Камера выключена», зрители не отключаются
        alwaysAvailable: true
        alwaysAvailableFile: "\(placeholderMP4)"

    """
    try? y.write(toFile: data + "/mediamtx.yml", atomically: true, encoding: .utf8)
}

/// Заставка «Камера выключена» того же размера, что и камера (для бесшовного переключения в mediamtx)
func buildPlaceholder(_ w: Int, _ h: Int) -> Bool {
    let png = res + "/placeholder/placeholder.png", tmp = data + "/placeholder.tmp.mp4"
    sh("""
    \(q(bin + "/ffmpeg")) -hide_banner -loglevel error -loop 1 -framerate 30 -i \(q(png)) -f lavfi -i anullsrc=r=48000:cl=mono -t 2 \
      -vf "scale=\(w):\(h):force_original_aspect_ratio=decrease,pad=\(w):\(h):(ow-iw)/2:(oh-ih)/2:color=0x1c1d22,format=yuv420p" \
      -c:v libx264 -profile:v main -preset veryfast -tune stillimage -r 30 -g 15 -bf 0 -b:v 400k \
      -c:a aac -b:a 32k -ar 48000 -ac 1 -shortest -movflags +faststart -f mp4 -y \(q(tmp)) \
    && mv \(q(tmp)) \(q(placeholderMP4))
    """)
    return fm.fileExists(atPath: placeholderMP4)
}
/// Заставка есть и подходит к текущей камере; иначе — сделать (и перезапустить mediamtx: он держит файл в памяти)
func ensurePlaceholder() {
    // размер — как у потока камеры (camera.sh всегда отдаёт 1920×1080): одна заставка на любую камеру
    guard var s = loadSettings() else { return }
    let key = "1920x1080"
    if s.placeholder == key && fm.fileExists(atPath: placeholderMP4) { return }
    guard buildPlaceholder(1920, 1080) else { return }
    // пока собиралась заставка, пользователь мог сменить камеру — перечитываем и меняем только это поле
    s = loadSettings() ?? s
    s.placeholder = key; saveSettings(s)
    if alive("mediamtx") {
        signal("mediamtx"); sleep(2)
        // сторож потока сам поднимет mediamtx; если сторожа нет, а камера работает — поднимаем сами
        if !alive("keeper") && alive("camera") { startMediamtx() }
    }
}
func startMediamtx() {
    sh("source \(q(scripts + "/common.sh")) && start_mediamtx")
}

// ---- Мост Homebridge: конфиг создаётся при первом запуске (случайные идентификатор, PIN, порт)
func randomPin() -> String {
    let bad: Set<String> = ["00000000", "11111111", "22222222", "33333333", "44444444", "55555555", "66666666",
                            "77777777", "88888888", "99999999", "12345678", "87654321"]
    var d = ""
    repeat { d = (0..<8).map { _ in String(Int.random(in: 0...9)) }.joined() } while bad.contains(d)
    let c = Array(d)
    return String(c[0..<3]) + "-" + String(c[3..<5]) + "-" + String(c[5..<8])
}
func randomUsername() -> String {
    // локально администрируемый unicast MAC (как делает Homebridge UI)
    var b = (0..<6).map { _ in UInt8.random(in: 0...255) }
    b[0] = (b[0] & 0xFC) | 0x02
    return b.map { String(format: "%02X", $0) }.joined(separator: ":")
}
func ensureConfig(_ s: Settings) {
    if fm.fileExists(atPath: configPath) { return }
    let cfg: [String: Any] = [
        "bridge": ["name": "Камера собаки", "username": randomUsername(), "port": randomFreePort(51000...58999),
                   "pin": randomPin(), "advertiser": "ciao"],
        "accessories": [],
        "platforms": [[
            "platform": "Camera-ffmpeg",
            "videoProcessor": bin + "/ffmpeg",
            "cameras": [[
                "name": "Собака", "manufacturer": "DogCam", "model": "Mac", "unbridge": false,
                "videoConfig": [
                    "source": "",
                    "stillImageSource": "",
                    "maxStreams": 3, "maxWidth": 1920, "maxHeight": 1080, "maxFPS": 30,
                    "audio": true,
                    "vcodec": "libx264",
                    // 1 слайс на кадр (sliced-threads=0): иначе приёмник Apple «Too many slices»
                    "encoderOptions": "-preset veryfast -tune zerolatency -x264-params sliced-threads=0 -threads 2 -g 60",
                    "debug": false,
                    "packetSize": 1200,
                    "videoFilter": "pad=trunc(ih*16/9/2)*2:ih:(ow-iw)/2:0",
                    // встроенный микрофон в комнате тихий: +20 дБ, срез гула, лимитер
                    "audioFilter": "highpass=f=80,volume=20dB,alimiter=limit=0.9:level=disabled",
                    "audioTestTone": false,
                    "audioRtpMode": "au",
                ] as [String: Any],
            ]],
        ] as [String: Any]],
    ]
    try? fm.createDirectory(atPath: hbDir, withIntermediateDirectories: true)
    writeJSON(cfg, configPath)
}
/// Перед каждым запуском моста: путь к ffmpeg в приложении (приложение могли переместить),
/// порт локального потока, интерфейс домашней сети.
func prepareBridgeConfig() {
    guard let s = loadSettings(), var c = readJSON(configPath) else { return }
    var b = c["bridge"] as? [String: Any] ?? [:]
    if let i = homeInterface() { b["bind"] = [i] } else { b.removeValue(forKey: "bind") }
    c["bridge"] = b
    if var plats = c["platforms"] as? [[String: Any]] {
        for pi in plats.indices where (plats[pi]["platform"] as? String) == "Camera-ffmpeg" {
            plats[pi]["videoProcessor"] = bin + "/ffmpeg"
            if var cams = plats[pi]["cameras"] as? [[String: Any]] {
                for ci in cams.indices {
                    var v = cams[ci]["videoConfig"] as? [String: Any] ?? [:]
                    let url = "rtsp://127.0.0.1:\(s.rtspPort)/dog"
                    v["source"] = "-rtsp_transport tcp -fflags nobuffer -flags low_delay -probesize 1000000 -analyzeduration 1000000 -i \(url)"
                    v["stillImageSource"] = "-rtsp_transport tcp -i \(url)"
                    cams[ci]["videoConfig"] = v
                }
                plats[pi]["cameras"] = cams
            }
        }
        c["platforms"] = plats
    }
    writeJSON(c, configPath)
}
func bridgeConfig() -> [String: Any] { readJSON(configPath)?["bridge"] as? [String: Any] ?? [:] }
func pin() -> String { bridgeConfig()["pin"] as? String ?? "?" }
func bridgePort() -> Int { bridgeConfig()["port"] as? Int ?? 0 }

/// Код настройки X-HM://… (как HAP-NodeJS setupURI): PIN + категория + флаг IP + setupID из persist моста
func computeSetupURI() -> String? {
    guard let user = bridgeConfig()["username"] as? String else { return nil }
    let id = user.replacingOccurrences(of: ":", with: "").uppercased()
    guard let info = readJSON(hbDir + "/persist/AccessoryInfo.\(id).json"),
          let setupID = info["setupID"] as? String, let pincode = info["pincode"] as? String,
          let digits = UInt64(pincode.replacingOccurrences(of: "-", with: "")) else { return nil }
    let category = UInt64(info["category"] as? Int ?? 2)
    var low = digits | (1 << 28)              // поддерживает IP
    if category & 1 == 1 { low |= 1 << 31 }
    let value = ((category >> 1) << 32) | low
    var enc = String(value, radix: 36).uppercased()
    while enc.count < 9 { enc = "0" + enc }
    return "X-HM://" + enc + setupID
}
/// QR-код в PNG (CoreImage, без внешних утилит): чёрное на белом, поле 2 модуля
func qrPNG(_ text: String) -> Data? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let code = f.outputImage else { return nil }
    let scale: CGFloat = 12
    let img = code.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    let rect = img.extent.insetBy(dx: -2 * scale, dy: -2 * scale)
    let full = img.composited(over: CIImage(color: .white).cropped(to: rect))
    guard let cg = CIContext().createCGImage(full, from: rect) else { return nil }
    return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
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
    var setupURI: String? = nil

    static func read() -> Snap {
        var s = Snap()
        let port = bridgePort()
        s.bridgePID = alive("homebridge")
        if s.bridgePID && port > 0 {
            s.bridgeListening = !sh("lsof -nP -t -iTCP:\(port) -sTCP:LISTEN").isEmpty
            s.homeConnections = count(sh("lsof -nP -iTCP:\(port) -sTCP:ESTABLISHED | tail -n +2"))
            if let p = pidOf("homebridge") { s.streams = count(sh("pgrep -P \(p) -f 'srtp://'")) }
        }
        s.camScript = alive("camera")
        s.capture = alive("capture")
        // камера выключена, а mediamtx работает → в потоке заставка (alwaysAvailable)
        s.placeholder = !s.capture && alive("mediamtx")
        if s.capture, let api = loadSettings()?.apiPort,
           let d = sh("curl -s --max-time 1 http://127.0.0.1:\(api)/v3/paths/get/dog").data(using: .utf8),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            // online — публикует именно камера (ready/available истинны и на заставке)
            s.streamReady = (j["online"] as? Bool) ?? false
            s.streamBytes = (j["bytesReceived"] as? Int) ?? 0
        }
        let capLog = tail(logs + "/capture.log")
        if let last = capLog.split(separator: "\n").last(where: { $0.contains("ffmpeg завершился") }) {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            if let d = f.date(from: String(last.prefix(19))) { s.captureCrashRecent = Date().timeIntervalSince(d) < 30 }
        }
        do {
            let log = tail(logs + "/homebridge.log", 262144)
            let last40 = log.split(separator: "\n").suffix(40).joined(separator: "\n")
            s.bridgePortBusy = last40.contains("EADDRINUSE")
            if let ln = log.split(separator: "\n").last(where: { $0.contains(" LOCALNET ") }) {
                s.localNetDenied = ln.contains("DENIED")
            }
        }
        s.setupURI = computeSetupURI()
        return s
    }
}

/// Прозрачная полоса сверху окна: за неё окно перетаскивается (WebView сам этого не даёт)
final class DragStrip: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }
}

/// Все запуски/остановки — по очереди, в фоне (подготовка конфига, заставка, скрипты)
let work = DispatchQueue(label: "dogcam.work")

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
        // данные пользователя: при первом запуске — свой мост (случайные идентификатор/PIN/порт) и выбор камеры
        for d in [data, logs, runDir, hbDir] { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        // Скачанное приложение: пользователь уже разрешил его запуск («Всё равно открыть»), снимаем карантин
        // с вложенных программ (node, ffmpeg, mediamtx, eld-sender) — их запускают скрипты, не Finder.
        sh("/usr/bin/xattr -dr com.apple.quarantine \(q(bin)) \(q(res + "/eld-sender")) 2>/dev/null")
        let st = ensureSettings()
        ensureConfig(st)
        writeMediamtxConfig(st)
        work.async { ensurePlaceholder() }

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

        // Запуск прямо из .dmg или «Загрузок» (macOS подменяет путь — App Translocation): мост, работающий
        // в фоне, потеряет свои файлы, когда окно закроют. Просим перенести в «Программы».
        let bp = Bundle.main.bundlePath
        if bp.contains("/AppTranslocation/") || bp.hasPrefix("/Volumes/") {
            let a = NSAlert()
            a.messageText = "Перенеси «Камеру собаки» в «Программы»"
            a.informativeText = "Сейчас приложение запущено прямо из образа диска или из «Загрузок». Перетащи его в папку «Программы» и открой оттуда — иначе мост перестанет работать, когда окно закроют."
            a.addButton(withTitle: "Понятно")
            a.runModal()
        }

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
        let port = bridgePort()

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
        } else if bridgeWanted && sinceBridge < 40 {
            b["mode"] = "starting"; b["title"] = "Запускается…"
            b["detail"] = sinceBridge < 8 ? "Homebridge запускается, обычно 3–5 секунд." : "Если macOS спрашивает про локальную сеть — нажми «Разрешить»."
            b["on"] = true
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
                   : ["tag": "Готово", "level": "warn", "text": "Отсканируй QR в «Доме» (+ → Добавить аксессуар). Вне дома смотреть можно только с HomePod / Apple TV в этой сети."])
        } else if bridgeOK { hint = s.placeholder ? ["tag": "Пауза", "level": "off", "text": "Камера выключена — в «Доме» идёт заставка «Камера выключена»."]
                                                 : ["tag": "Внимание", "level": "warn", "text": "Камера выключена — заставка запускается…"] }
        else if camOK { hint = ["tag": "Внимание", "level": "warn", "text": "Камера работает, но Homebridge выключен — в «Доме» не посмотреть."] }
        else { hint = ["tag": "Пауза", "level": "off", "text": "Включи Homebridge и камеру, затем добавь мост в «Дом» по QR-коду."] }

        var state: [String: Any] = ["bridge": b, "cam": c, "streams": s.streams, "conns": s.homeConnections,
                                    "net": !s.bridgePID ? "—" : (s.localNetDenied ? "НЕТ ДОСТУПА" : "ДОСТУП ЕСТЬ"),
                                    "pin": pin(), "hint": hint]
        // QR рисуем сами (CoreImage) из кода настройки моста; он появляется после первого запуска Homebridge
        if let uri = s.setupURI, uri != qrSentFor, let png = qrPNG(uri) {
            state["qr"] = "data:image/png;base64," + png.base64EncodedString(); qrSentFor = uri
        }
        // список камер и микрофонов — только когда что-то поменялось (подключили веб-камеру и т. п.)
        let cams = videoDevices().map { $0.localizedName }, mics = audioDevices().map { $0.localizedName }
        let cur = loadSettings()
        let curCam = cur?.camera ?? "", curMic = cur?.mic ?? "none"
        let curFmt = cur.map { "\($0.width)×\($0.height)" } ?? "—"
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
        case "bridgeLog": openLog("homebridge.log")
        case "camLog": openLog("capture.log")
        case "openHome": sh("open -b com.apple.Home")
        default: break
        }
    }

    func openLog(_ name: String) {
        let p = logs + "/" + name
        if !fm.fileExists(atPath: p) { fm.createFile(atPath: p, contents: nil) }
        sh("open -a Console \(q(p))")
    }

    /// Выбрали другую камеру или микрофон: подобрать режим, сохранить, перезапустить камеру (поток и заставка не меняются)
    func setSource(camera: String, mic: String) {
        guard let dev = videoDevices().first(where: { $0.localizedName == camera }), var cur = loadSettings() else {
            devicesSentKey = ""; apply(snap); return     // камеру отключили — вернуть в окне актуальный выбор
        }
        let f = bestFormat(dev)
        let old = cur
        cur.camera = camera; cur.mic = mic; cur.width = f.w; cur.height = f.h; cur.pixfmt = f.pix; cur.fps = f.fps
        guard cur != old else { return }
        saveSettings(cur)
        devicesSentKey = ""
        camClickedAt = Date()
        work.async {
            if alive("camera") {
                // дождаться, пока старый захват действительно завершится, и только потом запускать новый
                signal("camera")
                waitExit("camera")
                self.launch("camera.sh", env: self.micEnv)
            }
            DispatchQueue.main.async { self.apply(self.snap); self.poll() }
        }
    }

    func launch(_ script: String, env: String = "") {
        // DOGCAM_APP_PID — скрипты следят за приложением и сами всё гасят, если оно упало или его сняли
        sh("DOGCAM_APP_PID=\(getpid()) \(env) nohup /bin/zsh \(q(scripts + "/" + script)) >/dev/null 2>&1 &")
    }

    func startBridge() {
        waitExit("homebridge")   // быстро нажали «выкл» → «вкл»: старый мост ещё закрывается
        ensurePlaceholder()
        prepareBridgeConfig()
        launch("run-homebridge.sh")
    }
    func stopBridgeSync() {
        guard let hb = pidOf("homebridge") else { try? fm.removeItem(atPath: runDir + "/homebridge.pid"); return }
        // дети моста — ffmpeg стримов и группы «ffmpeg | eld-sender» (detached): запоминаем до остановки
        let kids = sh("pgrep -P \(hb)").split(separator: "\n").compactMap { Int32($0) }
        kill(hb, SIGTERM)
        // Homebridge сам закрывает сессии; через 5 с он завершается принудительно — ждём до 8 с
        for _ in 0..<32 where kill(hb, 0) == 0 { usleep(250_000) }
        if kill(hb, 0) == 0 { kill(hb, SIGKILL); usleep(300_000) }
        for k in kids where kill(k, 0) == 0 {
            let g = getpgid(k)
            if g == k { kill(-g, SIGTERM) }   // своя группа: sh + ffmpeg + eld-sender
            kill(k, SIGTERM)
        }
        try? fm.removeItem(atPath: runDir + "/homebridge.pid")
    }

    func toggleBridge() {
        bridgeClickedAt = Date()
        // клик во время «Выключается…» — включить обратно (старый мост дождёмся в startBridge)
        if snap.bridgePID && bridgeWanted {
            bridgeWanted = false
            work.async { self.stopBridgeSync() }
        } else {
            bridgeWanted = true
            // фоновый процесс; закрыли приложение — выключается (applicationShouldTerminate)
            work.async { self.startBridge() }
        }
        apply(snap); poll()
    }

    /// Доступ к камере и микрофону спрашивает само приложение (окно macOS от имени «Камеры собаки»);
    /// ffmpeg захвата — дочерний процесс, разрешение действует и на него.
    /// Микрофон запрещён в настройках macOS — камера работает без звука (иначе захват падал бы по кругу)
    var micEnv: String { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? "" : "DOGCAM_MIC=none" }

    func withCaptureAccess(_ done: @escaping (Bool) -> Void) {
        let needMic = (loadSettings()?.mic ?? "none") != "none"
        AVCaptureDevice.requestAccess(for: .video) { v in
            guard needMic else { DispatchQueue.main.async { done(v) }; return }
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { done(v) } }
        }
    }

    func toggleCam() {
        camClickedAt = Date()
        // клик во время «Выключается…» — включить обратно (старый захват дождёмся перед запуском)
        if snap.camScript && camWanted {
            camWanted = false
            work.async { signal("camera") }
        } else {
            // нет ни одной камеры (Mac mini, Mac Studio без веб-камеры) или выбранную отключили
            let names = videoDevices().map { $0.localizedName }
            guard let cur = loadSettings(), names.contains(cur.camera) else {
                let a = NSAlert()
                a.messageText = names.isEmpty ? "Камера не найдена" : "Выбранной камеры нет"
                a.informativeText = names.isEmpty ? "Подключи веб-камеру (или iPhone как камеру Continuity) и нажми ещё раз."
                                                  : "Выбери камеру в блоке «Что стримить»."
                a.runModal(); devicesSentKey = ""; apply(snap); return
            }
            camWanted = true
            withCaptureAccess { ok in
                guard ok else {
                    self.camWanted = false
                    let a = NSAlert()
                    a.messageText = "Нет доступа к камере"
                    a.informativeText = "Разреши «Камере собаки» доступ: Системные настройки → Конфиденциальность и безопасность → Камера (и Микрофон)."
                    a.addButton(withTitle: "Открыть настройки"); a.addButton(withTitle: "Отмена")
                    if a.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                    }
                    self.apply(self.snap); return
                }
                self.camClickedAt = Date()
                // запускаем сами, без Терминала: фоновый процесс, разрешение на камеру — у приложения
                let env = self.micEnv
                work.async { waitExit("camera"); ensurePlaceholder(); self.launch("camera.sh", env: env) }
            }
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
        work.async {
            self.stopBridgeSync()
            let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
            let bak = hbDir + "/reset-backups/" + stamp
            try? fm.createDirectory(atPath: bak, withIntermediateDirectories: true)
            for n in ["config.json", "persist", "accessories"] { try? fm.copyItem(atPath: hbDir + "/" + n, toPath: bak + "/" + n) }
            var err = ""
            if var c = readJSON(configPath), var b = c["bridge"] as? [String: Any] {
                b["username"] = randomUsername(); c["bridge"] = b; writeJSON(c, configPath)
            } else { err = "не удалось прочитать config.json" }
            try? fm.removeItem(atPath: hbDir + "/persist"); try? fm.removeItem(atPath: hbDir + "/accessories")
            var uri: String? = nil
            if err.isEmpty {
                self.startBridge()
                for _ in 0..<60 { uri = computeSetupURI(); if uri != nil { break }; usleep(500_000) }
                if uri == nil { err = "Homebridge не выдал код за 30 с — открой «Лог Homebridge»." }
            }
            DispatchQueue.main.async {
                self.resetting = false; self.qrSentFor = ""
                self.bridgeClickedAt = Date()
                self.apply(self.snap); self.poll()
                let r = NSAlert()
                if err.isEmpty {
                    r.messageText = "Готово — мост сброшен"
                    r.informativeText = "Новый QR уже в окне. «Дом» → + → Добавить аксессуар. Код: \(pin())"
                } else { r.alertStyle = .warning; r.messageText = "Сброс не удался"; r.informativeText = err }
                r.runModal()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    /// Закрыли окно или ⌘Q — выключить камеру и мост, потом выйти (мост закрывается до ~8 с).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard alive("camera") || alive("homebridge") || alive("capture") else { return .terminateNow }
        timer?.invalidate()
        camWanted = false; bridgeWanted = false
        work.async {
            signal("camera")
            self.stopBridgeSync()
            waitExit("camera")
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
