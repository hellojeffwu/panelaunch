#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh

app="$PWD/PaneLaunch.app"
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
minimum="$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")"
architectures="$(lipo -archs "$app/Contents/MacOS/SidecarWindows" | tr ' ' ',')"
identifier=net.local.sidecar-windows.installer
package_name="PaneLaunch-v${version}-macOS-${architectures}-Installer"
work="$(mktemp -d -t panelaunch-installer)"
trap '/usr/bin/find "$work" -depth -delete' EXIT
mkdir -p "$work/root" "$work/resources" "$work/disk-image" dist
ditto "$app" "$work/root/PaneLaunch.app"
ditto Packaging "$work/resources"
cp LICENSE "$work/resources/LICENSE.txt"

cat > "$work/components.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "https://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
    <dict>
        <key>RootRelativeBundlePath</key><string>PaneLaunch.app</string>
        <key>BundleIsRelocatable</key><false/>
        <key>BundleHasStrictIdentifier</key><true/>
        <key>BundleIsVersionChecked</key><true/>
        <key>BundleOverwriteAction</key><string>upgrade</string>
    </dict>
</array>
</plist>
PLIST

cat > "$work/distribution.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>PaneLaunch</title>
    <welcome file="Welcome.html"/>
    <license file="LICENSE.txt"/>
    <options customize="never" require-scripts="false" hostArchitectures="$architectures"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="$minimum"/>
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="application"/>
    </choices-outline>
    <choice id="application" visible="false">
        <pkg-ref id="$identifier"/>
    </choice>
    <pkg-ref id="$identifier" version="$version">PaneLaunchComponent.pkg</pkg-ref>
</installer-gui-script>
XML

pkgbuild --root "$work/root" --component-plist "$work/components.plist" \
  --identifier "$identifier" --version "$version" --install-location /Applications \
  "$work/PaneLaunchComponent.pkg"
productbuild --distribution "$work/distribution.xml" --package-path "$work" \
  --resources "$work/resources" "$work/$package_name.pkg"

cp "$work/$package_name.pkg" "$work/disk-image/$package_name.pkg"
hdiutil create -srcfolder "$work/disk-image" -volname 'PaneLaunch Installer' \
  -fs HFS+ -format UDZO "$work/$package_name.dmg"
mv "$work/$package_name.pkg" "$work/$package_name.dmg" "$PWD/dist/"
