#!/bin/bash
# Builds a snapshot variant (with Tests/Snapshot.swift) and saves images of the windows.
# Leaves the real data alone: own data folder (UPLOADHUB_HOME), own bundle ID, tokens in a file;
# sign-in and uploads go to the local test server (Tests/youtube_mock.py), never to Google.
#
#   scripts/snapshot.sh [output folder]   → default: build/snapshot/
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:-build/snapshot}"
HOME_DIR="$PWD/build/snapshot-home"
./build.sh >/dev/null

FLAGS=(-O -swift-version 5 -parse-as-library -D SNAPSHOT -target "$(uname -m)-apple-macos14.0")
[[ -f build/clt-overlay.yaml ]] && FLAGS+=(-vfsoverlay build/clt-overlay.yaml -Xcc -ivfsoverlay -Xcc build/clt-overlay.yaml)
swiftc "${FLAGS[@]}" -module-name UploadHub -o build/UploadHubSnapshot Sources/UploadHub/*.swift Tests/Snapshot.swift

APP="build/UploadHubSnapshot.app"
rm -rf "$APP"
cp -R build/UploadHub.app "$APP"
cp build/UploadHubSnapshot "$APP/Contents/MacOS/UploadHub"
plutil -replace CFBundleIdentifier -string local.uploadhub.snapshot "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" 2>/dev/null

rm -rf "$HOME_DIR" "$OUT"
mkdir -p "$HOME_DIR/Videos" "$OUT"
python3 -I Tests/youtube_mock.py --rate 1500000 --deny-manage > "$HOME_DIR/server.json" 2> "$HOME_DIR/server.log" &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null; rm -rf "$HOME_DIR"' EXIT
for _ in $(seq 100); do [[ -s "$HOME_DIR/server.json" ]] && break; sleep 0.1; done
PORT=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["port"])' "$HOME_DIR/server.json")

# Sample videos: three small ones that finish at once, one running, the rest waiting (sparse files).
python3 -I - "$HOME_DIR/Videos" <<'PY'
import os, sys
folder = sys.argv[1]
GB = 1 << 30
# Concert recordings as the app is used: band, date (in different spellings), venue.
files = [("Abendrot 12.03.05 Stadthalle in Görlitz.mp4", 300_000),
         ("Abendrot 13.03.05 Stadthalle in Görlitz - Zugabe.mp4", 300_000),
         ("Blaue Stunde 02_04_05 Kulturhaus in Lichtenstein.mp4", 300_000),
         ("Funkenflug 30.10.2004 Kulturhaus in Zittau.mp4", 90 << 20),
         ("Funkenflug am 24.04.04 Jugendhaus in Berlin.mp4", int(1.4 * GB)),
         ("Graufeld 17_10_2004 Holzhalle in Niesky.mov", int(0.8 * GB)),
         ("Rückblick <2021>.mp4", int(0.3 * GB)),
         ("Sturmglas 21.08.04 Open Air in Hohenstein.mp4", int(2.1 * GB)),
         ("Tiefdruck 29.04.06 Klubhaus in Saalfeld_final_v2.mp4", int(0.6 * GB)),
         ("Wellenbrecher 03.02.06 Kesselhaus in Chemnitz.mp4", int(1.1 * GB))]
for name, size in files:
    with open(os.path.join(folder, name), "wb") as handle:
        if size < (1 << 24):
            handle.write(os.urandom(size))
        else:
            handle.truncate(size)
PY

UPLOADHUB_HOME="$HOME_DIR" UPLOADHUB_GOOGLE="http://127.0.0.1:$PORT" UPLOADHUB_SNAPSHOT="$(cd "$OUT" && pwd)" \
  UPLOADHUB_SNAPSHOT_VIDEOS="$HOME_DIR/Videos" "$APP/Contents/MacOS/UploadHub"
echo "Bilder: $OUT"
