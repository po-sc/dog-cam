// Рисует заставку «Камера выключена» (1280×960, 4:3 как у камеры) → placeholder.png
import AppKit
let W = 1280.0, H = 960.0
let img = NSImage(size: NSSize(width: W, height: H))
img.lockFocus()
// фон: глубокий графит с мягким светом сверху (в духе «Дома»)
NSGradient(colors: [NSColor(calibratedRed: 0.17, green: 0.18, blue: 0.21, alpha: 1),
                    NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.10, alpha: 1)])!
    .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -90)
// круг с перечёркнутой камерой
let c = NSPoint(x: W / 2, y: H / 2 + 110), r = 120.0
NSColor(calibratedWhite: 1, alpha: 0.08).setFill()
NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).fill()
if let sym = NSImage(systemSymbolName: "video.slash.fill", accessibilityDescription: nil)?
    .withSymbolConfiguration(.init(pointSize: 110, weight: .regular)) {
    let tinted = NSImage(size: sym.size); tinted.lockFocus()
    sym.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
    NSColor(calibratedRed: 1, green: 0.62, blue: 0.04, alpha: 1).set()
    NSRect(origin: .zero, size: sym.size).fill(using: .sourceAtop); tinted.unlockFocus()
    tinted.draw(at: NSPoint(x: c.x - sym.size.width / 2, y: c.y - sym.size.height / 2), from: .zero, operation: .sourceOver, fraction: 1)
}
func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ alpha: CGFloat, _ y: Double) {
    let p = NSMutableParagraphStyle(); p.alignment = .center
    let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor(calibratedWhite: 1, alpha: alpha), .paragraphStyle: p]
    NSAttributedString(string: s, attributes: a).draw(in: NSRect(x: 0, y: y, width: W, height: size * 1.4))
}
text("Камера выключена", 76, .bold, 0.95, H / 2 - 120)
text("Звук и картинка с MacBook сейчас не передаются.", 34, .regular, 0.6, H / 2 - 190)
text("Включить: приложение «Камера собаки» на Mac", 34, .regular, 0.6, H / 2 - 240)
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "placeholder.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("ok", rep.pixelsWide, "x", rep.pixelsHigh)
