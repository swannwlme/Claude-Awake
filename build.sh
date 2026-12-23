#!/bin/bash
# Generates the Xcode project and builds Claude Awake in Release.
set -euo pipefail
cd "$(dirname "$0")"

xcodegen generate --quiet
xcodebuild -project "Claude Awake.xcodeproj" -scheme "Claude Awake" -configuration Release \
  -derivedDataPath build/DerivedData -destination "generic/platform=macOS" \
  CODE_SIGN_IDENTITY=- build | tail -n 3

rm -rf "build/Claude Awake.app"
ditto "build/DerivedData/Build/Products/Release/Claude Awake.app" "build/Claude Awake.app"
echo "✅ $(pwd)/build/Claude Awake.app"
