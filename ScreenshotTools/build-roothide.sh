#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
while read -r key value; do if [ "$key" = Version: ]; then VERSION="$value"; break; fi; done < "$ROOT/control"
SRC="${1:-$ROOT/dist/ScreenshotTools_${VERSION}_Rootless.deb}"
DST="${2:-$ROOT/dist/ScreenshotTools_${VERSION}_RootHide.deb}"
LDID="${LDID:-${THEOS:-$HOME/theos}/bin/ldid}"
[ -f "$SRC" ] || { echo "missing Rootless DEB: $SRC"; exit 1; }
[ -x "$LDID" ] || { echo "missing ldid"; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PAYLOAD="$WORK/payload"
dpkg-deb -R "$SRC" "$PAYLOAD"
if [ -d "$PAYLOAD/var/jb" ]; then cp -a "$PAYLOAD/var/jb/." "$PAYLOAD/"; rm -rf "$PAYLOAD/var"; fi
chmod -R a+rX,u+w "$PAYLOAD"; chmod 0755 "$PAYLOAD/DEBIAN"
# Keep one executable-matched filter plist; it targets SpringBoard and UIKit apps.
DYLIB="$PAYLOAD/Library/MobileSubstrate/DynamicLibraries/ScreenshotTools.dylib"
PREFS="$PAYLOAD/Library/PreferenceBundles/ScreenshotToolsSettings.bundle/ScreenshotToolsSettings"
OCRTOOL="$PAYLOAD/usr/bin/stocrtool"
[ -f "$DYLIB" ] && [ -f "$PREFS" ] && [ -f "$OCRTOOL" ] || { echo "missing tweak/settings/OCR tool binary"; exit 1; }
rewrite_deps() {
  local bin="$1" dep
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    case "$dep" in
      *[Ss]ubstrate*) install_name_tool -change "$dep" '@loader_path/.jbroot/usr/lib/libsubstrate.dylib' "$bin" ;;
      /var/jb/*) install_name_tool -change "$dep" "@loader_path/.jbroot${dep#/var/jb}" "$bin" ;;
      /Library/*) install_name_tool -change "$dep" "@loader_path/.jbroot${dep}" "$bin" ;;
      @rpath/*) install_name_tool -change "$dep" "@loader_path/.jbroot/usr/lib/${dep#@rpath/}" "$bin" ;;
    esac
  done < <(otool -L "$bin" | tail -n +2 | awk '{print $1}')
}
rewrite_deps "$DYLIB"; rewrite_deps "$PREFS"; rewrite_deps "$OCRTOOL"
chmod 0755 "$OCRTOOL"
# roothide 包内 LaunchDaemon plist 的 Program 去掉 rootless 的
# /var/jb 前缀占位（postinst 探测实际 .jbroot-* 后重写实际路径）。
DAEMON_PLIST="$PAYLOAD/Library/LaunchDaemons/com.netskao.screenshottools.ocrd.plist"
[ -f "$DAEMON_PLIST" ] || { echo "missing ocrd LaunchDaemon plist"; exit 1; }
python3 - "$DAEMON_PLIST" <<'PY'
import pathlib,plistlib,sys
p=pathlib.Path(sys.argv[1]); d=plistlib.loads(p.read_bytes())
d['Program']='/usr/bin/stocrtool'
p.write_bytes(plistlib.dumps(d))
PY
DYLIB_ID="$(otool -D "$DYLIB" | tail -n +2 | head -n 1 || true)"
if [ -n "$DYLIB_ID" ]; then install_name_tool -id '@loader_path/.jbroot/Library/MobileSubstrate/DynamicLibraries/ScreenshotTools.dylib' "$DYLIB"; fi
PREFS_ID="$(otool -D "$PREFS" | tail -n +2 | head -n 1 || true)"
if [ -n "$PREFS_ID" ]; then install_name_tool -id '/Library/PreferenceBundles/ScreenshotToolsSettings.bundle/ScreenshotToolsSettings' "$PREFS"; fi
"$LDID" -S "$DYLIB"; "$LDID" -S "$PREFS"; "$LDID" -S"$ROOT/stocrtool-entitlements.plist" "$OCRTOOL"
python3 - "$PAYLOAD/DEBIAN/control" <<'PY'
import pathlib,re,sys
p=pathlib.Path(sys.argv[1]); s=p.read_text()
s=re.sub(r'(?m)^Architecture:.*$','Architecture: iphoneos-arm64e',s)
# 版本号不带 +roothide 后缀（主人定版）：隐根包与无根包同为
# 纯版本号（如 1.0.2），靠 Architecture iphoneos-arm64e 区分。
s=re.sub(r'(?m)^Version: ([^+\s]+)(?:\+roothide)?[ \t]*$',r'Version: \1',s)
# Sileo 图标走 control 的 https 远程图（file:// 本地图 Sileo 不读，
# 隐根 jbroot 随机路径更写不死），无根/隐根共用同一 URL，不改写。
p.write_text(s)
PY
mkdir -p "$(dirname "$DST")"
dpkg-deb -Zgzip --root-owner-group -b "$PAYLOAD" "$DST"
dpkg-deb -f "$DST" Package Version Architecture Depends
