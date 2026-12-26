#!/bin/bash
# RingVolume 构建脚本
# 直接用 clang 编单切片 arm64e dylib，再手搓 deb。
# 不用 Theos / Logos，不链接 CydiaSubstrate —— rootless / roothide（/var/jb、.jbroot）下都能加载。
# 只依赖 Xcode 自带工具：签名优先 ldid，缺失退 codesign；打包优先 dpkg-deb，缺失退 python3（不装 Homebrew）。
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(awk '/^Version:/{print $2}' control)
ARCH=arm64e
OUT="com.fan.ring_${VERSION}_iphoneos-arm64e.deb"
DYLIB=build/RingVolume.dylib
ROOT=build/root

rm -rf build
mkdir -p "$ROOT/Library/MobileSubstrate/DynamicLibraries" "$ROOT/DEBIAN"

if command -v xcrun >/dev/null 2>&1; then
  SDK=$(xcrun --sdk iphoneos --show-sdk-path)
  CLANG="xcrun --sdk iphoneos clang"
  STRIP="xcrun --sdk iphoneos strip"
else
  SDK="${SDK:-/home/user/theos/sdks/iPhoneOS16.5.sdk}"
  CLANG="clang -target ${ARCH}-apple-ios15.0"
  STRIP="strip"
fi
echo "SDK: $SDK"

$CLANG \
  -dynamiclib -arch ${ARCH} -miphoneos-version-min=15.0 \
  -fobjc-arc -fblocks -O2 -fvisibility=hidden \
  -isysroot "$SDK" \
  -framework Foundation -framework UIKit -framework CoreGraphics -framework QuartzCore \
  -install_name "@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/RingVolume.dylib" \
  -o "$DYLIB" \
  RingVolume.m RingVolumeRingerSliderView.m

$STRIP -x "$DYLIB" || true

# 签名：CI 自带 codesign，本地有 ldid 就用 ldid。
if command -v ldid >/dev/null 2>&1; then
  ldid -S "$DYLIB"
elif command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "$DYLIB"
else
  echo "!! no ldid/codesign, dylib left unsigned" >&2
fi
chmod 755 "$DYLIB"

cp "$DYLIB" RingVolume.plist "$ROOT/Library/MobileSubstrate/DynamicLibraries/"
cp control "$ROOT/DEBIAN/control"
chmod 644 "$ROOT/DEBIAN/control"
chmod 755 "$ROOT/DEBIAN"

if command -v dpkg-deb >/dev/null 2>&1; then
  dpkg-deb -Zxz -b "$ROOT" "$OUT"
else
  # 无 dpkg 时用 python 手搓标准 deb：ar(debian-binary, control.tar.gz, data.tar.gz)
  python3 - "$ROOT" "$OUT" <<'PY'
import io, os, sys, tarfile, time

root, out = sys.argv[1], sys.argv[2]


def norm(ti):
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    ti.mtime = int(time.time())
    return ti


def tar_dir(base, skip_top=False):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz", format=tarfile.GNU_FORMAT) as tf:
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames.sort()
            rel = os.path.relpath(dirpath, base)
            if not (skip_top and rel == "."):
                arc = "./" if rel == "." else "./" + rel + "/"
                tf.addfile(norm(tf.gettarinfo(dirpath, arc)))
            for fn in sorted(filenames):
                full = os.path.join(dirpath, fn)
                arc = "./" + (fn if rel == "." else os.path.join(rel, fn))
                ti = norm(tf.gettarinfo(full, arc))
                with open(full, "rb") as fh:
                    tf.addfile(ti, fh)
    return buf.getvalue()


def ar(name, data):
    # ar(5) 头：name(16) mtime(12) uid(6) gid(6) mode(8) size(10) "`\n"
    hdr = "%-16s%-12d%-6d%-6d%-8s%-10d`\n" % (name, int(time.time()), 0, 0, "100644", len(data))
    body = data + (b"\n" if len(data) % 2 else b"")
    return hdr.encode() + body


control_tar = tar_dir(os.path.join(root, "DEBIAN"))
data_tar = tar_dir(root, skip_top=True)
with open(out, "wb") as fh:
    fh.write(b"!<arch>\n")
    fh.write(ar("debian-binary", b"2.0\n"))
    fh.write(ar("control.tar.gz", control_tar))
    fh.write(ar("data.tar.gz", data_tar))
print("packed", out)
PY
fi

echo "== built $OUT"
if command -v dpkg-deb >/dev/null 2>&1; then dpkg-deb -c "$OUT"; fi
