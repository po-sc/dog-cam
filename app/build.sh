#!/bin/zsh
# Сборка «Камера собаки.app» → ~/Applications (без Xcode: swiftc + ad-hoc подпись)
set -e
cd "${0:A:h}"
APP="$HOME/Applications/Камера собаки.app"
B=build; rm -rf $B; mkdir -p $B/icon.iconset
swiftc -O -o $B/DogCam main.swift
# иконка из эмодзи
cat > $B/icon.swift <<'S'
import Cocoa
let s = Int(CommandLine.arguments[2])!
let img = NSImage(size: NSSize(width: s, height: s)); img.lockFocus()
NSColor(calibratedRed: 0.98, green: 0.85, blue: 0.55, alpha: 1).setFill()
NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: s, height: s), xRadius: CGFloat(s)/4.5, yRadius: CGFloat(s)/4.5).fill()
let t = NSAttributedString(string: "🐶", attributes: [.font: NSFont.systemFont(ofSize: CGFloat(s)*0.7)])
let sz = t.size(); t.draw(at: NSPoint(x: (CGFloat(s)-sz.width)/2, y: (CGFloat(s)-sz.height)/2))
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
S
swiftc -o $B/mkicon $B/icon.swift
for x in 16 32 128 256 512; do
  $B/mkicon $B/icon.iconset/icon_${x}x${x}.png $x
  $B/mkicon $B/icon.iconset/icon_${x}x${x}@2x.png $((x*2))
done
iconutil -c icns $B/icon.iconset -o $B/AppIcon.icns
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp $B/DogCam "$APP/Contents/MacOS/DogCam"; cp $B/AppIcon.icns ui.html "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Камера собаки</string>
<key>CFBundleDisplayName</key><string>Камера собаки</string>
<key>CFBundleIdentifier</key><string>io.github.po-sc.dogcam</string>
<key>CFBundleExecutable</key><string>DogCam</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>Показывать комнату в приложении «Дом» (стрим, без записи).</string>
<key>NSMicrophoneUsageDescription</key><string>Передавать звук из комнаты в приложение «Дом».</string>
<key>NSLocalNetworkUsageDescription</key><string>Отправлять видео и звук камеры на iPhone/HomePod в домашней сети (HomeKit).</string>
<key>NSBonjourServices</key><array><string>_hap._tcp</string></array>
</dict></plist>
P
# Подпись сертификатом разработчика (если есть): разрешение macOS на камеру/микрофон
# привязывается к сертификату и не слетает при пересборке. Иначе — ad-hoc.
ID=$(security find-identity -v -p codesigning | grep -o '"Apple Development[^"]*"' | head -1 | tr -d '"')
if [ -n "$ID" ]; then codesign --force --deep -s "$ID" "$APP"; else codesign --force --deep -s - "$APP"; fi
echo "собрано: $APP"
