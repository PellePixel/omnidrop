#!/bin/bash
# Builds the Mac app and signs it with the local "OmniDrop Utveckling"
# certificate, so macOS keeps the Accessibility permission across updates
# (an ad-hoc signed app counts as a new app after every build).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/development/flutter/bin:$PATH"

flutter build macos --release
APP=build/macos/Build/Products/Release/omnidrop.app

ID=$(security find-identity -p codesigning | awk '/"OmniDrop Utveckling"/ {print $2; exit}')
if [ -z "$ID" ]; then
  echo "Hittade inget certifikat \"OmniDrop Utveckling\" – appen är bara ad hoc-signerad."
  exit 0
fi
codesign --force --deep --sign "$ID" \
  --entitlements macos/Runner/Release.entitlements "$APP"
codesign --verify --deep "$APP"
echo "Signerad med OmniDrop Utveckling: $APP"
