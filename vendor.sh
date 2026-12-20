#!/bin/zsh
# Сборка сторонних бинарников для «Камера собаки.app» (universal arm64 + x86_64) → vendor/out/
#   node     — официальный релиз nodejs.org (проверка SHA-256 по SHASUMS256.txt)
#   mediamtx — официальный релиз GitHub bluenviron/mediamtx (проверка checksums.sha256)
#   ffmpeg   — из исходников ffmpeg.org + x264 (videolan), статически, GPL: libx264 + VideoToolbox + AudioToolbox
#   nasm     — только для сборки (ассемблер x86), из исходников, в систему не ставится
set -e
cd "${0:A:h}"
NODE_V=24.24.0; MTX_V=1.22.1; FF_V=8.0.4; NASM_V=2.16.03
X264_COMMIT=b35605ace3ddf7c1a5d67a2eb553f034aef41d55   # ветка stable на 2026-12-20
# официальных .sha256 у ffmpeg и nasm нет — суммы зафиксированы при первой сборке (проверены по https)
FF_SHA=4ac09a40b68b0d5328c195b264ed92021d821bfc26dfba80c3be25c47aec2e3a
NASM_SHA=1412a1c760bbd05db026b6c0d1657affd6631cd0a63cddb6f73cc6d4aa616148
sha_ok() { echo "$2  $1" | shasum -a 256 -c - >/dev/null || { echo "SHA-256 не совпал: $1"; exit 1; }; }
V=$PWD/vendor; mkdir -p $V/dl $V/src $V/out $V/tools
J=$(sysctl -n hw.ncpu)
export MACOSX_DEPLOYMENT_TARGET=12.0
log() { echo "$(date '+%T') $*"; }

# ---- node
if [ ! -x $V/out/node ]; then
  log node $NODE_V
  (cd $V/dl && curl -fsSLO https://nodejs.org/dist/v$NODE_V/SHASUMS256.txt)
  for a in arm64 x64; do
    f=node-v$NODE_V-darwin-$a.tar.gz
    (cd $V/dl && [ -f $f ] || curl -fsSLO https://nodejs.org/dist/v$NODE_V/$f)
    (cd $V/dl && grep " $f\$" SHASUMS256.txt | shasum -a 256 -c -)
    mkdir -p $V/src/node-$a && tar -xzf $V/dl/$f -C $V/src/node-$a --strip-components 1
  done
  lipo -create $V/src/node-arm64/bin/node $V/src/node-x64/bin/node -output $V/out/node
  cp $V/src/node-arm64/LICENSE $V/out/LICENSE.node
fi

# ---- mediamtx
if [ ! -x $V/out/mediamtx ]; then
  log mediamtx $MTX_V
  (cd $V/dl && curl -fsSLO https://github.com/bluenviron/mediamtx/releases/download/v$MTX_V/checksums.sha256)
  for a in arm64 amd64; do
    f=mediamtx_v${MTX_V}_darwin_$a.tar.gz
    (cd $V/dl && [ -f $f ] || curl -fsSLO https://github.com/bluenviron/mediamtx/releases/download/v$MTX_V/$f)
    (cd $V/dl && grep " [*]\{0,1\}$f\$" checksums.sha256 | shasum -a 256 -c -)
    mkdir -p $V/src/mtx-$a && tar -xzf $V/dl/$f -C $V/src/mtx-$a
  done
  lipo -create $V/src/mtx-arm64/mediamtx $V/src/mtx-amd64/mediamtx -output $V/out/mediamtx
  curl -fsSL https://raw.githubusercontent.com/bluenviron/mediamtx/v$MTX_V/LICENSE -o $V/out/LICENSE.mediamtx
fi

# ---- nasm (для x86_64-ассемблера x264/ffmpeg)
if [ ! -x $V/tools/bin/nasm ]; then
  log nasm $NASM_V
  (cd $V/dl && [ -f nasm-$NASM_V.tar.xz ] || curl -fsSLO https://www.nasm.us/pub/nasm/releasebuilds/$NASM_V/nasm-$NASM_V.tar.xz)
  sha_ok $V/dl/nasm-$NASM_V.tar.xz $NASM_SHA
  rm -rf $V/src/nasm && mkdir -p $V/src/nasm && tar -xJf $V/dl/nasm-$NASM_V.tar.xz -C $V/src/nasm --strip-components 1
  (cd $V/src/nasm && ./configure --prefix=$V/tools >/dev/null && make -j$J >/dev/null && make install >/dev/null)
fi
PKGC=$(command -v pkg-config || command -v pkgconf) || { echo "нужен pkg-config (brew install pkg-config) — только для сборки"; exit 1; }
export PATH="$V/tools/bin:/usr/bin:/bin:/usr/sbin:/sbin"   # без brew: никаких чужих библиотек в сборке

# ---- x264 + ffmpeg по архитектурам
[ -d $V/src/x264 ] || git clone -q --branch stable https://code.videolan.org/videolan/x264.git $V/src/x264
git -C $V/src/x264 checkout -q $X264_COMMIT
(cd $V/dl && [ -f ffmpeg-$FF_V.tar.xz ] || curl -fsSLO https://ffmpeg.org/releases/ffmpeg-$FF_V.tar.xz)
sha_ok $V/dl/ffmpeg-$FF_V.tar.xz $FF_SHA
# ffmpeg вшивает строку configure (с путями -I/-L) в бинарник: собираем через нейтральный путь,
# чтобы в раздаваемом ffmpeg не было путей и имени пользователя с машины сборки
VB=/tmp/dogcam-vendor; ln -sfn "$V" $VB
for a in arm64 x86_64; do
  [ -x $V/out/ffmpeg-$a ] && continue
  P=$VB/build-$a; rm -rf $P; mkdir -p $P/prefix
  host=$([ $a = arm64 ] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  log x264 $a
  rsync -a --delete $VB/src/x264/ $P/x264/
  (cd $P/x264 && CC="clang -arch $a" ./configure --host=$host --prefix=$P/prefix --enable-static --disable-cli --enable-pic \
      --extra-cflags="-mmacosx-version-min=12.0" >$P/x264.log 2>&1 && make -j$J >>$P/x264.log 2>&1 && make install >>$P/x264.log 2>&1)
  log ffmpeg $a
  mkdir -p $P/ffmpeg && tar -xJf $VB/dl/ffmpeg-$FF_V.tar.xz -C $P/ffmpeg --strip-components 1
  (cd $P/ffmpeg && PKG_CONFIG_LIBDIR=$P/prefix/lib/pkgconfig ./configure \
      --arch=$a --target-os=darwin --enable-cross-compile --cc="clang -arch $a" --cxx="clang++ -arch $a" \
      --extra-cflags="-mmacosx-version-min=12.0 -I$P/prefix/include" --extra-ldflags="-mmacosx-version-min=12.0 -L$P/prefix/lib" \
      --pkg-config=$PKGC --pkg-config-flags=--static \
      --enable-gpl --enable-libx264 --enable-videotoolbox --enable-audiotoolbox \
      --disable-ffplay --disable-ffprobe --disable-doc --disable-debug --disable-shared --enable-static \
      --disable-sdl2 --disable-libxcb --disable-xlib --disable-securetransport --disable-iconv --disable-lzma --disable-bzlib \
      --disable-libdrm --disable-vaapi --disable-vdpau --disable-appkit \
      >$P/ffmpeg.log 2>&1 && make -j$J >>$P/ffmpeg.log 2>&1)
  cp $P/ffmpeg/ffmpeg $V/out/ffmpeg-$a
done
lipo -create $V/out/ffmpeg-arm64 $V/out/ffmpeg-x86_64 -output $V/out/ffmpeg
cp $V/build-arm64/ffmpeg/COPYING.GPLv2 $V/out/LICENSE.ffmpeg
cp $V/src/x264/COPYING $V/out/LICENSE.x264
$V/build-arm64/ffmpeg/ffbuild/version.sh >/dev/null 2>&1 || true
{ echo "ffmpeg $FF_V https://ffmpeg.org/releases/ffmpeg-$FF_V.tar.xz"; echo "x264 $(git -C $V/src/x264 rev-parse HEAD) https://code.videolan.org/videolan/x264"
  echo "node $NODE_V https://nodejs.org/dist/v$NODE_V/"; echo "mediamtx $MTX_V https://github.com/bluenviron/mediamtx/releases/tag/v$MTX_V"
  echo; $V/out/ffmpeg-arm64 -hide_banner -buildconf | head -40; } > $V/out/VERSIONS.txt
# исходники GPL-компонентов — кладутся в .dmg рядом с приложением (GPL: бинарник раздаётся вместе с исходниками)
mkdir -p $V/out/sources
cp $V/dl/ffmpeg-$FF_V.tar.xz $V/out/sources/
git -C $V/src/x264 archive --format=tar.gz --prefix=x264/ -o $V/out/sources/x264-$(git -C $V/src/x264 rev-parse --short HEAD).tar.gz HEAD
log готово; ls -la $V/out
