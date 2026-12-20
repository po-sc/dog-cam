#!/bin/zsh
# Сборка распространяемого «Камера собаки.app» (universal arm64 + x86_64) и dist/Камера-собаки.dmg.
# Всё нужное — внутри приложения: node, ffmpeg, mediamtx (vendor.sh → vendor/out), eld-sender, node_modules
# (homebridge + homebridge-camera-ffmpeg с patch-homekit.js), скрипты, заставка. Ни brew, ни Xcode у пользователя не нужны.
# Сборка: ./vendor.sh (один раз), затем app/build.sh. Нужны Xcode Command Line Tools.
set -e
cd "${0:A:h}/.."
ROOT=$PWD
V=$ROOT/vendor/out
for f in node ffmpeg mediamtx; do [ -x $V/$f ] || { echo "нет vendor/out/$f — сначала ./vendor.sh"; exit 1; }; done
VERSION=$(git rev-list --count HEAD 2>/dev/null || echo 1)   # CFBundleVersion — числом
SHORT=2.0
MIN=13.5            # node 24 требует macOS 13.5+
NAME="Камера собаки"
mkdir -p $ROOT/dist
B=$ROOT/dist/build; rm -rf $B; mkdir -p $B/icon.iconset
APP="$B/$NAME.app"   # временная копия: после сборки удаляется — на Маке остаётся только установленная

uni() {  # uni <out> <swift-файлы…> [-- флаги] — universal-бинарник из Swift
  local out=$1; shift
  swiftc -O -target arm64-apple-macos$MIN -o $out.arm64 "$@"
  swiftc -O -target x86_64-apple-macos$MIN -o $out.x86_64 "$@"
  lipo -create $out.arm64 $out.x86_64 -output $out; rm $out.arm64 $out.x86_64
}
echo "• приложение"; uni $B/DogCam app/main.swift
echo "• eld-sender"; uni $B/eld-sender eld-sender/main.swift

echo "• иконка"
cat > $B/icon.swift <<'S'
import Cocoa
let s = Int(CommandLine.arguments[2])!
let img = NSImage(size: NSSize(width: s, height: s)); img.lockFocus()
NSColor(calibratedRed: 0.42, green: 0.70, blue: 1.0, alpha: 1).setFill()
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

echo "• node_modules (npm ci + patch-homekit.js)"
NODE_DIR=$ROOT/vendor/src/node-$(uname -m | sed 's/x86_64/x64/')
mkdir -p $B/npm && cp package.json package-lock.json patch-homekit.js $B/npm/
(cd $B/npm && PATH="$NODE_DIR/bin:/usr/bin:/bin" npm ci --omit=dev --ignore-scripts --no-audit --no-fund --loglevel=error \
   && PATH="$NODE_DIR/bin:/usr/bin:/bin" node patch-homekit.js)
rm -rf $B/npm/node_modules/.bin $B/npm/node_modules/.package-lock.json
# Matter в мосте не используется: Homebridge грузит matter.js только если он включён в конфиге (−144 МБ)
rm -rf $B/npm/node_modules/@matter

echo "• бандл"
rm -rf "$APP"; R="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$R/bin" "$R/eld-sender" "$R/scripts" "$R/placeholder" "$R/licenses"
cp $B/DogCam "$APP/Contents/MacOS/DogCam"
cp $B/AppIcon.icns app/ui.html "$R/"
cp $V/node $V/ffmpeg $V/mediamtx "$R/bin/"
cp $B/eld-sender "$R/eld-sender/eld-sender"         # путь ../../../eld-sender/eld-sender из плагина (patch-homekit.js)
cp -R $B/npm/node_modules "$R/node_modules"
cp app/scripts/*.sh "$R/scripts/"; chmod +x "$R/scripts/"*.sh
cp placeholder/placeholder.png "$R/placeholder/"
cp $V/LICENSE.* $V/VERSIONS.txt "$R/licenses/"
cp THIRD_PARTY.md "$R/licenses/" 2>/dev/null || true
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>io.github.po-sc.dogcam</string>
<key>CFBundleExecutable</key><string>DogCam</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$SHORT</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>$MIN</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUsageDescription</key><string>Показывать комнату в приложении «Дом» (стрим, без записи).</string>
<key>NSMicrophoneUsageDescription</key><string>Передавать звук из комнаты в приложение «Дом».</string>
<key>NSLocalNetworkUsageDescription</key><string>Отправлять видео и звук камеры на iPhone/HomePod в домашней сети (HomeKit).</string>
<key>NSBonjourServices</key><array><string>_hap._tcp</string></array>
</dict></plist>
P

# Подпись: Developer ID (если есть, с hardened runtime — для нотаризации) → ad-hoc.
# Сертификат «Apple Development» для раздачи не годится (Gatekeeper его всё равно не пропускает) и раскрывает
# email Apple ID в подписи — используется только если явно задан: SIGN_ID="Apple Development: …".
ID=${SIGN_ID:-$(security find-identity -v -p codesigning | grep -o '"Developer ID Application[^"]*"' | head -1 | tr -d '"')}
[ -z "$ID" ] && ID=-
echo "• подпись: $ID"
OPTS=(--force --timestamp=none -s "$ID")
[[ "$ID" == Developer\ ID* ]] && OPTS=(--force --timestamp --options runtime -s "$ID")
ENT=$B/node.entitlements   # node (V8) с hardened runtime нужен JIT
cat > $ENT <<E
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.cs.allow-jit</key><true/>
<key>com.apple.security.cs.allow-unsigned-executable-memory</key><true/>
<key>com.apple.security.device.camera</key><true/>
<key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
E
for f in "$R/bin/ffmpeg" "$R/bin/mediamtx" "$R/eld-sender/eld-sender"; do codesign "${OPTS[@]}" --entitlements $ENT "$f"; done
codesign "${OPTS[@]}" --entitlements $ENT "$R/bin/node"
codesign "${OPTS[@]}" --entitlements $ENT "$APP"
codesign --verify --deep --strict "$APP" && echo "  подпись ок"

echo "• dmg"
DMG="$ROOT/dist/DogCam-$SHORT.dmg"   # латиницей — так и в релизе на GitHub
S=$B/dmg; rm -rf $S; mkdir -p $S
ditto "$APP" "$S/$NAME.app"
ln -s /Applications "$S/Программы (Applications)"
cp app/dmg-readme.txt "$S/Как установить.txt"
L="$S/Лицензии и исходники"; mkdir -p "$L"
cp $V/LICENSE.* $V/VERSIONS.txt THIRD_PARTY.md "$L/"
cp -R $V/sources "$L/sources"
cp vendor.sh "$L/sources/vendor.sh"          # как собран ffmpeg (GPL: «скрипты управления сборкой»)
rm -f "$DMG"
hdiutil create -quiet -volname "$NAME" -srcfolder $S -fs HFS+ -format ULFO "$DMG"
[ "$ID" != "-" ] && codesign --force -s "$ID" "$DMG"
du -sh "$APP" "$DMG"
# INSTALL=1 — поставить в /Applications (закрыть запущенное приложение — оно само выключит мост и камеру)
if [ -n "$INSTALL" ]; then
  osascript -e 'quit app id "io.github.po-sc.dogcam"' 2>/dev/null; sleep 1
  for i in {1..40}; do pgrep -f "/Applications/$NAME.app/Contents/MacOS/DogCam" >/dev/null || break; sleep 0.5; done
  rm -rf "/Applications/$NAME.app" && ditto "$APP" "/Applications/$NAME.app" && echo "установлено: /Applications/$NAME.app"
fi
# сборочные копии .app не оставляем: иначе Spotlight и Launchpad показывают вторую «Камеру собаки»
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LSR -u "$APP" "$S/$NAME.app" 2>/dev/null || true
rm -rf $B
echo "собрано: $DMG"
