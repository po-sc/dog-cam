// eld-sender — звук для HomeKit: PCM s16le 16 кГц моно из stdin → AAC-ELD (кадр 480, AudioToolbox)
// → RTP → SRTP (AES_CM_128_HMAC_SHA1_80) → UDP. Плюс RTCP SR раз в 5 с.
// Нужен потому, что ffmpeg aac_at выдаёт AAC-ELD с кадром 512, а «Дом» ждёт 480 (иначе звука нет).
// SRTP/RTP — по RFC 3550 / RFC 3711, своя реализация.
// Аргументы: <ip> <port> <ssrc> <payloadType> <srtpKeySaltBase64> <packetTimeMs> <kbps> [au|raw]
// au  — RTP по RFC 3640 (mpeg4-generic, AAC-hbr): 2 байта AU-headers-length=16 + AU-header (13 бит размер, 3 бита индекс)
//       — так HomeKit описывает AAC-ELD в своём SDP (sizelength=13;indexlength=3). По умолчанию.
// raw — голый кадр без заголовка.
import Foundation
import AVFoundation
import Darwin
import CommonCrypto
import CryptoKit

func elog(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
extension Data {
    static func be<T: FixedWidthInteger>(_ v: T) -> Data { var x = v.bigEndian; return Swift.withUnsafeBytes(of: &x) { Data($0) } }
}

/// SRTP/SRTCP с набором AES_CM_128_HMAC_SHA1_80 (RFC 3711), только отправка (шифрование).
final class SRTPContext {
    private let rtpKey: Data, rtpSalt: Data, rtpAuth: Data
    private let rtcpKey: Data, rtcpSalt: Data, rtcpAuth: Data
    private var roc: UInt32 = 0
    private var lastSeq: UInt16?
    private var srtcpIndex: UInt32 = 0

    init(masterKey: Data, masterSalt: Data) {
        func derive(_ label: UInt8, _ len: Int) -> Data {
            // x = master_salt XOR (label << 48); IV = x || 0x0000
            var x = Data(masterSalt.prefix(14))
            if x.count < 14 { x.append(Data(count: 14 - x.count)) }
            x[7] ^= label
            var iv = x; iv.append(contentsOf: [0, 0])
            return SRTPContext.aesCTR(key: masterKey, iv: iv, data: Data(count: len))
        }
        rtpKey = derive(0, 16); rtpAuth = derive(1, 20); rtpSalt = derive(2, 14)
        rtcpKey = derive(3, 16); rtcpAuth = derive(4, 20); rtcpSalt = derive(5, 14)
    }

    static func aesCTR(key: Data, iv: Data, data: Data) -> Data {
        var out = Data(count: data.count)
        var ref: CCCryptorRef?
        key.withUnsafeBytes { k in
            iv.withUnsafeBytes { v in
                _ = CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                            CCPadding(ccNoPadding), v.baseAddress, k.baseAddress, key.count,
                                            nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &ref)
            }
        }
        guard let ref else { return data }
        var moved = 0
        let n = out.count
        data.withUnsafeBytes { i in
            out.withUnsafeMutableBytes { o in
                _ = CCCryptorUpdate(ref, i.baseAddress, data.count, o.baseAddress, n, &moved)
            }
        }
        CCCryptorRelease(ref)
        return out
    }

    private static func iv(salt: Data, ssrc: UInt32, index: UInt64) -> Data {
        // IV = (salt * 2^16) XOR (SSRC * 2^64) XOR (index * 2^16), 16 байт
        var iv = Data(salt.prefix(14)); iv.append(contentsOf: [0, 0])
        let s = Data.be(ssrc)
        for k in 0..<4 { iv[4 + k] ^= s[k] }
        let ix = Data.be(index)          // 8 байт, используем младшие 6
        for k in 0..<6 { iv[8 + k] ^= ix[2 + k] }
        return iv
    }

    private static func hmac(_ key: Data, _ msg: Data) -> Data {
        Data(HMAC<Insecure.SHA1>.authenticationCode(for: msg, using: SymmetricKey(data: key))).prefix(10)
    }

    /// Шифрует готовый RTP-пакет (12-байтовый заголовок без CSRC/расширений).
    func protectRTP(_ pkt: Data) -> Data {
        let seq = UInt16(pkt[2]) << 8 | UInt16(pkt[3])
        if let last = lastSeq, seq < last, last - seq > 0x8000 { roc &+= 1 }
        lastSeq = seq
        let ssrc = UInt32(pkt[8]) << 24 | UInt32(pkt[9]) << 16 | UInt32(pkt[10]) << 8 | UInt32(pkt[11])
        let index = UInt64(roc) << 16 | UInt64(seq)
        let header = pkt.prefix(12)
        let payload = pkt.dropFirst(12)
        var out = Data(header)
        out.append(SRTPContext.aesCTR(key: rtpKey, iv: SRTPContext.iv(salt: rtpSalt, ssrc: ssrc, index: index), data: Data(payload)))
        out.append(SRTPContext.hmac(rtpAuth, out + Data.be(roc)))
        return out
    }

    /// Шифрует RTCP-пакет: первые 8 байт открыты, дальше AES-CM, затем E|index и тег.
    func protectRTCP(_ pkt: Data) -> Data {
        let ssrc = UInt32(pkt[4]) << 24 | UInt32(pkt[5]) << 16 | UInt32(pkt[6]) << 8 | UInt32(pkt[7])
        let idx = srtcpIndex
        srtcpIndex = (srtcpIndex + 1) & 0x7FFF_FFFF
        var out = Data(pkt.prefix(8))
        out.append(SRTPContext.aesCTR(key: rtcpKey, iv: SRTPContext.iv(salt: rtcpSalt, ssrc: ssrc, index: UInt64(idx)),
                                      data: Data(pkt.dropFirst(8))))
        out.append(Data.be(UInt32(0x8000_0000) | idx))
        out.append(SRTPContext.hmac(rtcpAuth, out))
        return out
    }
}

// ---- UDP (упрощённо: только отправка на ip:port)
final class UDPOut {
    let fd: Int32; var dest = sockaddr_in()
    init?(ip: String, port: UInt16) {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP); guard fd >= 0 else { return nil }
        dest.sin_family = sa_family_t(AF_INET); dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); dest.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &dest.sin_addr) == 1 else { return nil }
    }
    @discardableResult func send(_ d: Data) -> Int32 {
        let r = d.withUnsafeBytes { b in withUnsafePointer(to: &dest) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(fd, b.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        return r == d.count ? 0 : errno
    }
}

// ---- RTP-отправитель (из StreamSession.swift)
final class RTPSender {
    let socket: UDPOut; let srtp: SRTPContext; let ssrc: UInt32; var payloadType: UInt8; let clock: Double
    private var seq = UInt16.random(in: 0...UInt16.max)
    private let tsBase = UInt32.random(in: 0...UInt32.max)
    private(set) var packets: UInt32 = 0; private(set) var octets: UInt32 = 0
    private(set) var lastTS: UInt32 = 0; private var lastWall = Date()
    init(socket: UDPOut, srtp: SRTPContext, ssrc: UInt32, pt: UInt8, clock: Double) {
        self.socket = socket; self.srtp = srtp; self.ssrc = ssrc; self.payloadType = pt; self.clock = clock
    }
    func send(payload: Data, ts: UInt32, marker: Bool) {
        var h = Data(count: 12)
        h[0] = 0x80; h[1] = (marker ? 0x80 : 0) | (payloadType & 0x7F)
        h[2] = UInt8(seq >> 8); h[3] = UInt8(seq & 0xFF)
        let t = tsBase &+ ts
        h[4] = UInt8(t >> 24); h[5] = UInt8((t >> 16) & 0xFF); h[6] = UInt8((t >> 8) & 0xFF); h[7] = UInt8(t & 0xFF)
        h[8] = UInt8(ssrc >> 24); h[9] = UInt8((ssrc >> 16) & 0xFF); h[10] = UInt8((ssrc >> 8) & 0xFF); h[11] = UInt8(ssrc & 0xFF)
        h.append(payload); seq &+= 1; packets &+= 1; octets &+= UInt32(payload.count); lastTS = t; lastWall = Date()
        socket.send(srtp.protectRTP(h))
    }
    func sendSR() {
        guard packets > 0 else { return }
        let now = Date()
        let ntpSec = UInt32(truncatingIfNeeded: Int64(now.timeIntervalSince1970) + 2_208_988_800)
        let frac = UInt32(truncatingIfNeeded: Int64((now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 4_294_967_296.0))
        let rtpNow = lastTS &+ UInt32(truncatingIfNeeded: Int64(now.timeIntervalSince(lastWall) * clock))
        var p = Data([0x80, 200, 0, 6])
        p.append(Data.be(ssrc)); p.append(Data.be(ntpSec)); p.append(Data.be(frac))
        p.append(Data.be(rtpNow)); p.append(Data.be(packets)); p.append(Data.be(octets))
        socket.send(srtp.protectRTCP(p))
    }
}

// ---- main
let a = CommandLine.arguments
guard a.count >= 8, let port = UInt16(a[2]), let ssrc = UInt32(a[3]), let pt = UInt8(a[4]),
      let keySalt = Data(base64Encoded: a[5]), keySalt.count == 30, let ptime = Int(a[6]), let kbps = Int(a[7]),
      let sock = UDPOut(ip: a[1], port: port) else {
    elog("usage: eld-sender <ip> <port> <ssrc> <pt> <srtpKeySaltB64> <packetTimeMs> <kbps> [au|raw]"); exit(2)
}
let auHeaders = a.count < 9 || a[8] != "raw"
let sampleRate = 16000.0
let frames = AVAudioFrameCount(sampleRate * Double(ptime) / 1000.0)   // 30 мс → 480
let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
                                       mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
                                       mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
guard let eldFormat = AVAudioFormat(streamDescription: &asbd), let enc = AVAudioConverter(from: pcmFormat, to: eldFormat) else {
    elog("AAC-ELD: кодер не создался"); exit(1)
}
enc.bitRate = max(kbps, 16) * 1000
let n = Int(enc.outputFormat.streamDescription.pointee.mFramesPerPacket)
elog("eld-sender: \(auHeaders ? "RFC3640 AU-headers" : "raw"), AAC-ELD \(Int(sampleRate)) Гц, кадр \(n), \(enc.bitRate / 1000) кбит/с, cookie \((enc.magicCookie ?? Data()).map { String(format: "%02x", $0) }.joined()) → \(a[1]):\(port)")
let rtp = RTPSender(socket: sock, srtp: SRTPContext(masterKey: keySalt.prefix(16), masterSalt: keySalt.suffix(14)), ssrc: ssrc, pt: pt, clock: sampleRate)
var fifo: [Float] = []; var samples: UInt32 = 0; var lastSR = Date.distantPast
let stdin = FileHandle.standardInput
var leftover = Data()
while true {
    let chunk = stdin.availableData
    if chunk.isEmpty { break }                      // EOF — ffmpeg закончил
    var d = leftover + chunk
    let even = d.count & ~1
    leftover = d.count > even ? d.suffix(1) : Data()
    d = d.prefix(even)
    d.withUnsafeBytes { raw in
        for s in raw.bindMemory(to: Int16.self) { fifo.append(Float(Int16(littleEndian: s)) / 32768.0) }
    }
    while fifo.count >= n {
        let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(n))!
        buf.frameLength = AVAudioFrameCount(n)
        fifo.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: n) }
        fifo.removeFirst(n)
        let out = AVAudioCompressedBuffer(format: eldFormat, packetCapacity: 4, maximumPacketSize: 1024)
        var given = false; var err: NSError?
        _ = enc.convert(to: out, error: &err) { _, st in
            if given { st.pointee = .noDataNow; return nil }
            given = true; st.pointee = .haveData; return buf
        }
        for i in 0..<Int(out.packetCount) {
            guard let pd = out.packetDescriptions?[i], pd.mDataByteSize > 0 else { continue }
            let au = Data(bytes: out.data.advanced(by: Int(pd.mStartOffset)), count: Int(pd.mDataByteSize))
            var payload = Data()
            if auHeaders {
                let size = au.count
                payload.append(contentsOf: [0x00, 0x10, UInt8((size >> 5) & 0xFF), UInt8((size & 0x1F) << 3)])
            }
            payload.append(au)
            rtp.send(payload: payload, ts: samples, marker: true)
            samples &+= UInt32(n)
        }
    }
    if Date().timeIntervalSince(lastSR) > 5 { rtp.sendSR(); lastSR = Date() }
}
elog("eld-sender: конец потока, отправлено пакетов \(rtp.packets)")
