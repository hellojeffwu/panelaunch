#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="$PWD/PaneLaunch.app"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
iconset="$build_dir/AppIcon.iconset"
mkdir -p "$iconset" "$app/Contents/MacOS" "$app/Contents/Resources"
for size in 16 32 128 256 512; do
  retina=$((size * 2))
  /usr/bin/sips -z "$size" "$size" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  /usr/bin/sips -z "$retina" "$retina" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
cp Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
cp -R Localization/en.lproj Localization/zh-Hans.lproj "$app/Contents/Resources/"
target="$(uname -m)-apple-macosx13.0"
xcrun swiftc -O -target "$target" Proxy.swift ProxyRelay.swift -o "$app/Contents/MacOS/ProxyRelay"
xcrun swiftc -O -target "$target" Localization.swift Proxy.swift ProxyKeychain.swift RunningProxyRelay.swift Launcher.swift App.swift \
  -o "$app/Contents/MacOS/SidecarWindows"
codesign --force --sign - "$app/Contents/MacOS/ProxyRelay"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
