#!/bin/zsh
# build.sh - builds the lid probe kit with the Command Line Tools only (no Xcode).
#   ./build.sh          -> las_probe, power_probe, lid_logger
#   ./build.sh app      -> additionally build/LASProbe.app (ad-hoc signed), for testing TCC attribution:
#                          open -W --stdout logs/app.txt --stderr logs/app.err build/LASProbe.app --args read
set -euo pipefail
cd "${0:A:h}"
SWIFTC=(swiftc -O -swift-version 5 -parse-as-library)
mkdir -p logs build
"${SWIFTC[@]}" LASCommon.swift las_probe.swift   -o las_probe
"${SWIFTC[@]}" LASCommon.swift power_probe.swift -o power_probe
"${SWIFTC[@]}" LASCommon.swift lid_logger.swift  -o lid_logger
echo "built: las_probe power_probe lid_logger"

if [[ "${1:-}" == "app" ]]; then
  A=build/LASProbe.app
  rm -rf "$A"; mkdir -p "$A/Contents/MacOS"
  cp las_probe "$A/Contents/MacOS/las_probe"
  cat > "$A/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.slapmac.probe.lasprobe</string>
  <key>CFBundleName</key><string>LASProbe</string>
  <key>CFBundleExecutable</key><string>las_probe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
  codesign --force -s - "$A"
  echo "built: $A"
fi
