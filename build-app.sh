#!/bin/bash
# Build Sidecar.app with the local swiftc. No Node, no network.
set -euo pipefail
cd "$(dirname "$0")"

ARCH="$(uname -m)"
SDK="$(xcrun --show-sdk-path)"
APP="Sidecar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc \
  -parse-as-library \
  -swift-version 5 \
  -O \
  -target "${ARCH}-apple-macosx13.0" \
  -sdk "$SDK" \
  -framework SwiftUI \
  -framework AppKit \
  -framework Vision \
  -framework PDFKit \
  -framework ImageIO \
  -framework CoreGraphics \
  -framework CoreText \
  -framework UniformTypeIdentifiers \
  -o "$APP/Contents/MacOS/Sidecar" \
  Sidecar/SidecarApp.swift \
  Sidecar/ContentView.swift \
  Sidecar/AppModel.swift \
  Sidecar/OCREngine.swift

cp Sidecar/Info.plist "$APP/Contents/Info.plist"
cp Sidecar/Sidecar.icns "$APP/Contents/Resources/Sidecar.icns"

codesign --force --sign - "$APP"
echo "已生成 $(pwd)/$APP"
