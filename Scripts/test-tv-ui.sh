#!/bin/bash
# Siri Remote acceptance on a tvOS simulator, in a separate bundle (com.tvbox.yingxia.qa.tv) with
# no JAR runtime and isolated data, against Scripts/qa-server.py. The user's app is never touched.
set -euo pipefail
cd "$(dirname "$0")/.."
SIMULATOR_ID="${1:?Usage: Scripts/test-tv-ui.sh <tvOS simulator UUID> [xcodebuild args]}"
shift
OUT=build/TVUI
mkdir -p "$OUT"
xcrun simctl terminate "$SIMULATOR_ID" com.tvbox.yingxia.qa.tv-tests.xctrunner 2>/dev/null || true
# Downloads live outside -qaIsolatedData; start each run without the last run's.
xcrun simctl uninstall "$SIMULATOR_ID" com.tvbox.yingxia.qa.tv 2>/dev/null || true
if lsof -tiTCP:8776 -sTCP:LISTEN >/dev/null; then
  echo 'Port 8776 is occupied; stop the previous QA server first.' >&2
  exit 1
fi
python3 Scripts/qa-server.py --port 8776 --media "$OUT/clip.mp4" > "$OUT/server.log" 2>&1 &
QA_SERVER_PID=$!
trap 'kill "$QA_SERVER_PID" 2>/dev/null || true' EXIT
cat > "$OUT/RuntimeUnavailable.c" <<'C'
#include <stdlib.h>
#include <string.h>
char *TVAppleRuntimeRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"JAR runtime excluded from isolated UI acceptance\"}");
}
char *TVPythonRequest(const char *resources, const char *request) {
    return strdup("{\"error\":\"Python runtime excluded from isolated UI acceptance\"}");
}
C
cat > "$OUT/project.yml" <<'YAML'
name: TVUI
options:
  deploymentTarget:
    tvOS: '26.0'
packages:
  TVCore:
    path: ../../Packages/TVCore
targets:
  TVUI:
    type: application
    platform: tvOS
    sources:
      - path: ../../App
      - path: ../../Config/tvOS/Assets.xcassets
      - path: RuntimeUnavailable.c
    dependencies:
      - package: TVCore
    settings:
      SWIFT_VERSION: '6.0'
      PRODUCT_BUNDLE_IDENTIFIER: com.tvbox.yingxia.qa.tv
      ENABLE_DEBUG_DYLIB: NO
      ASSETCATALOG_COMPILER_APPICON_NAME: App Icon & Top Shelf Image
    info:
      path: Info.plist
      properties:
        CFBundleDisplayName: Remote UI QA
        UILaunchScreen: {}
        NSAppTransportSecurity:
          NSAllowsArbitraryLoads: true
  TVUITests:
    type: bundle.ui-testing
    platform: tvOS
    sources:
      - path: ../../UITests/TVNavigationUITests.swift
    dependencies:
      - target: TVUI
    settings:
      SWIFT_VERSION: '6.0'
      PRODUCT_BUNDLE_IDENTIFIER: com.tvbox.yingxia.qa.tv-tests
      GENERATE_INFOPLIST_FILE: YES
schemes:
  TVAcceptance:
    build:
      targets:
        TVUI: all
        TVUITests: [test]
    test:
      targets: [TVUITests]
YAML
xcodegen generate --spec "$OUT/project.yml"
if [[ " $* " == *" -only-testing:compare-startup "* ]]; then
  bundle=com.tvbox.yingxia.qa.tv
  base=1b21a033
  mkdir -p shots
  # Keep all screenshot labels and application arguments synthetic; exercise both builds on the same runner.
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/00-home-before-app.png
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  probe() {
    local label=$1 sec=$2 pid
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    pid=$(xcrun simctl launch "$SIMULATOR_ID" "$bundle" -qaSection "$sec" -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US)
    printf '%s %s\n' "$label" "$pid"
    sleep 8
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/$label-8s.png"
    sleep 28
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/$label-36s.png"
    pid=${pid##*: }
    if [[ "$pid" =~ ^[0-9]+$ ]]; then sample "$pid" 3 10 -file "shots/$label-sample.txt" || true; fi
    xcrun simctl spawn "$SIMULATOR_ID" log show --last 45s --style compact --predicate 'process == "TVUI"' | tail -250 > "shots/$label-system.log" || true
  }
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  probe current-watch home
  probe current-music music
  # Only replace checked-in app/package sources in this disposable checkout. The QA project and logs stay intact.
  git fetch --no-tags origin 1b21a033bb81b2b89ba25f74f8af7b2d6c818cdf
  git restore --source="$base" --worktree -- App Packages/TVCore Sources/TVCore
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  xcrun simctl uninstall "$SIMULATOR_ID" "$bundle"
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  probe baseline-watch home
  probe baseline-music music
  shasum -a 256 shots/*.png
  exit 0
fi
if [[ " $* " == *" -only-testing:direct-music-share "* ]]; then
  xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
    -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
    -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO build
  bundle=com.tvbox.yingxia.qa.tv
  xcrun simctl install "$SIMULATOR_ID" "$OUT/DerivedData/Build/Products/Debug-appletvsimulator/TVUI.app"
  mkdir -p shots
  launch() {
    xcrun simctl terminate "$SIMULATOR_ID" "$bundle" || true
    xcrun simctl launch "$SIMULATOR_ID" "$bundle" -qaSection music -qaIsolatedData 1 -AppleLanguages '(en)' -AppleLocale en_US "$@"
  }
  launch
  sleep 10
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/music-plain.png
  share='QA https://music.163.com/playlist?id=123'
  launch -qaQuery "$share" -qaMusicShareFixture 1
  sleep 10
  xcrun simctl io "$SIMULATOR_ID" screenshot shots/music-prefill.png
  for attempt in 1 2; do
    launch -qaQuery "$share" -qaMusicShareFixture 1 -qaMusicShareDirect 1
    sleep 12
    xcrun simctl io "$SIMULATOR_ID" screenshot "shots/music-saved-$attempt.png"
  done
  xcrun simctl terminate "$SIMULATOR_ID" "$bundle"
  appdata=$(xcrun simctl get_app_container "$SIMULATOR_ID" "$bundle" data)
  python3 - "$appdata/Library/Preferences/$bundle.plist" <<'PYQA'
import json, plistlib, sys
with open(sys.argv[1], 'rb') as f:
    prefs = plistlib.load(f)
liked = json.loads(prefs['favoriteMusicCollections'])
playlists = json.loads(prefs['musicPlaylists'])
a = [x for x in liked if x['collectionID'] == 'qa-share']
b = [x for x in playlists if x.get('source', {}).get('collectionID') == 'qa-share']
assert len(a) == len(b) == 1, (len(a), len(b))
assert b[0]['source'] == a[0] and b[0]['name'] == a[0]['title'] and not b[0]['tracks']
print('After two launches: one identical catalog playlist persisted in each store; no copied tracks.')
PYQA
  exit 0
fi
xcodebuild -project "$OUT/TVUI.xcodeproj" -scheme TVAcceptance \
  -destination "platform=tvOS Simulator,id=$SIMULATOR_ID" \
  -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO -collect-test-diagnostics never test "$@"
