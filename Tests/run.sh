#!/bin/bash
# Tests sign-in, uploading, resuming, limits and the list against Tests/youtube_mock.py.
# Leaves the real data alone: each scenario runs in build/test/<name> (UPLOADHUB_HOME) with its
# tokens in a file instead of the keychain, and Google is never contacted (UPLOADHUB_GOOGLE).
#
#   Tests/run.sh
set -uo pipefail
cd "$(dirname "$0")/.."

./build.sh >/dev/null || exit 1
FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macos14.0")
[[ -f build/clt-overlay.yaml ]] && FLAGS+=(-vfsoverlay build/clt-overlay.yaml -Xcc -ivfsoverlay -Xcc build/clt-overlay.yaml)
SOURCES=()
for file in Sources/UploadHub/*.swift; do
  [[ "$file" == */UploadHubApp.swift ]] || SOURCES+=("$file")
done
echo "Kompiliere Test-Harness …"
swiftc "${FLAGS[@]}" -module-name UploadHub -o build/UploadTest "${SOURCES[@]}" Tests/harness/main.swift || exit 1

ROOT="$PWD/build/test"
rm -rf "$ROOT"
mkdir -p "$ROOT"
export UPLOADHUB_RETRY_SCALE=0.02
export UPLOADHUB_CHUNK=524288
FAILED=0
SERVER_PID=""
PORT=""

# Sample videos (random bytes; the server only compares content): underscores, a source tag the harness
# removes from titles, a decomposed umlaut as macOS stores it, a hyphen, and a file that is not a video.
python3 -I - "$ROOT/videos-standard" "$ROOT/videos-probleme" <<'EOF'
import os, sys, unicodedata
videos, problems = sys.argv[1], sys.argv[2]
for folder in (videos, problems):
    os.makedirs(folder)
files = {"01_Sommerfest_2019_Stadthalle_+kamera_video+.mp4": 1_500_000,
         unicodedata.normalize("NFD", "02 Müller Konzert.mov"): 2_300_000,
         "03-Interview.m4v": 900_000}
for name, size in files.items():
    for folder in (videos, problems):
        with open(os.path.join(folder, name), "wb") as handle:
            handle.write(os.urandom(size))
open(os.path.join(videos, "notizen.txt"), "w").write("keine Video-Datei")
with open(os.path.join(problems, "04 Vergleich a<b.mp4"), "wb") as handle:
    handle.write(os.urandom(300_000))
with open(os.path.join(problems, "05 " + "Sehr langer Titel " * 6 + ".mp4"), "wb") as handle:
    handle.write(os.urandom(300_000))
EOF

json() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }

start_server() {
  rm -f "$ROOT/server.json"
  python3 -I Tests/youtube_mock.py "$@" > "$ROOT/server.json" 2>> "$ROOT/server.log" &
  SERVER_PID=$!
  for _ in $(seq 100); do [[ -s "$ROOT/server.json" ]] && break; sleep 0.1; done
  PORT=$(json "$ROOT/server.json" port)
}

stop_server() {
  curl -s "http://127.0.0.1:$PORT/stats" > "$ROOT/stats.json"
  kill "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
}

stat_value() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/stats.json" "$1"; }

harness() { # <name> <scenario> [folder]
  UPLOADHUB_HOME="$ROOT/$1" UPLOADHUB_GOOGLE="http://127.0.0.1:$PORT" build/UploadTest "$2" "${3:-}" > "$ROOT/$1.out" 2>&1
  local status=$?
  grep -v '^  |' "$ROOT/$1.out" | sed 's/^/   /'
  return $status
}

check() { # <description> <condition …>
  local text="$1"; shift
  if "$@"; then echo "   ok: $text"; else echo "   FEHLER: $text"; FAILED=1; fi
}

videos() { # <check_videos.py options …>
  python3 -I Tests/check_videos.py "$ROOT/stats.json" "$@" | sed 's/^/   /'
  return "${PIPESTATUS[0]}"
}

echo "== Titel, Beschreibung, Grenzen"
start_server
harness metadata metadata; check "Regeln" test $? -eq 0
stop_server

echo "== Client-Datei"
start_server
harness client client; check "Client-Dateien" test $? -eq 0
stop_server

echo "== Anmeldung mit zwei Kanälen"
start_server
harness login login; check "Anmeldung" test $? -eq 0
stop_server

echo "== Anmeldung ohne Upload-Recht"
start_server --deny-scope
harness scope scope; check "abgelehnt" test $? -eq 0
stop_server

echo "== Drei Videos hochladen"
start_server
harness alles full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "Inhalt und Angaben auf dem Server" test $? -eq 0
check "Textdatei übersprungen" grep -q "1 andere Datei übersprungen" "$ROOT/alles/UploadHub.log"

echo "== Abbrüche mitten im Teil"
start_server --drop 300000 --drops 4
harness abbrueche full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "keine doppelten Videos" test $? -eq 0
check "4 Abbrüche, danach Stand abgefragt" test "$(stat_value drops)" -eq 4 -a "$(stat_value status_queries)" -ge 4

echo "== Server meldet 503"
start_server --fail-5xx 2
harness fehler503 full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "fertig nach neuen Versuchen" test $? -eq 0

echo "== Antwort auf den letzten Teil geht verloren"
start_server --lose-final
harness verloren full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "fertiges Video erkannt, nicht doppelt" test $? -eq 0

echo "== Server vergisst die Sitzung"
start_server --drop 300000 --drops 1 --session-lost
harness sitzung full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 4; check "ein Video mit neuer Sitzung" test $? -eq 0
check "Neubeginn im Protokoll" grep -q "kennt die Upload-Sitzung nicht mehr" "$ROOT/sitzung/UploadHub.log"

echo "== Zugangstoken läuft während des Uploads ab"
start_server --token-ttl 2 --rate 500000
harness token full "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "fertig mit erneuertem Token" test $? -eq 0
check "Token erneuert" test "$(stat_value refreshes)" -ge 2 -a "$(stat_value unauthorized)" -ge 1

echo "== Zwei Kanäle"
start_server
harness kanaele channels "$ROOT/videos-standard"; check "Uploads" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --channels UC_A,UC_B,UC_B --inserts 3; check "auf den gewählten Kanälen" test $? -eq 0

echo "== Beenden mitten im Upload, Neustart setzt fort"
start_server --rate 400000
harness neustart quit "$ROOT/videos-standard"; check "Zustand gespeichert" test $? -eq 0
harness neustart resume; check "nach dem Neustart" test $? -eq 0
stop_server
videos "$ROOT/videos-standard" --inserts 3; check "dieselbe Sitzung fortgesetzt" test $? -eq 0
check "Stand beim Server abgefragt" test "$(stat_value status_queries)" -ge 1

echo "== Anmeldung abgelaufen"
start_server --token-ttl 1 --invalid-grant
harness abgelaufen relogin "$ROOT/videos-standard"; check "hält an und fragt nach Anmeldung" test $? -eq 0
stop_server

echo "== Tageslimit"
start_server --quota-after 2
harness limit quota "$ROOT/videos-standard"; check "wartet auf den neuen Tag" test $? -eq 0
stop_server
check "kein Versuch nach dem Limit" test "$(stat_value inserts)" -eq 3

echo "== Titel, die YouTube ablehnen würde"
start_server
harness probleme problems "$ROOT/videos-probleme"; check "markiert, Rest hochgeladen" test $? -eq 0
stop_server
videos "$ROOT/videos-probleme" --skip "a<b" --inserts 4; check "nur passende Videos auf dem Server" test $? -eq 0

library() { # <python expression over v (videos by id) and s (stats)>
  python3 -I -c '
import json, sys
s = json.load(open(sys.argv[1]))
v = {x["id"]: x for videos in s["library"].values() for x in videos}
sys.exit(0 if eval(sys.argv[2]) else 1)' "$ROOT/stats.json" "$1"
}

echo "== Kanal-Videos: Entwürfe anpassen"
start_server
harness kanalvideos edit; check "Ablauf" test $? -eq 0
stop_server
check "d-1: Titel und Beschreibung neu" library 'v["d-1"]["title"] == "BLAUE STUNDE 02.04.2005 Kulturhaus" and v["d-1"]["description"].startswith("BLAUE STUNDE 02.04.2005 Kulturhaus\n\n©")'
check "d-1: Tags, Kategorie, Sprache, Sichtbarkeit unverändert" library 'v["d-1"].get("tags") == ["Alt"] and v["d-1"]["categoryId"] == "10" and v["d-1"].get("defaultLanguage") == "de" and v["d-1"]["privacy"] == "private"'
check "d-2 geändert" library 'v["d-2"]["title"] == "Probe" and "Alte Beschreibung" not in v["d-2"]["description"]'
check "andere Videos unberührt" library 'v["d-3"]["title"] == "Fertig" and v["d-4"]["title"] == "Öffentlich +kamera video+" and v["d-5"]["title"] == "Vergleich a<b" and v["d-6"]["title"].endswith("+kamera video+")'
check "genau 2 Änderungen" library 's["updates"] == 2 and s["update_attempts"] == 2'

echo "== Kanal-Videos ohne Recht zum Ändern"
start_server --deny-manage
harness kanalrecht editperm; check "Ablauf" test $? -eq 0
stop_server
check "nichts geändert, nur ein Versuch" library 's["updates"] == 0 and s["update_attempts"] == 1'

echo "== Kanal-Videos: Kontingent, ohne Dateinamen"
start_server --update-quota-after 1 --refuse-file-details
harness kanalkontingent editquota; check "Ablauf" test $? -eq 0
stop_server
check "eine Änderung, dann Schluss" library 's["updates"] == 1 and s["update_attempts"] == 2 and s["refused_details"] >= 1'

echo "== Unlesbare state.json"
mkdir -p "$ROOT/defekt/support"
echo '{"items": [{"path": ' > "$ROOT/defekt/support/state.json"
cp "$ROOT/defekt/support/state.json" "$ROOT/defekt/original.json"
start_server
harness defekt broken; check "beiseitegelegt statt überschrieben" test $? -eq 0
stop_server
check "Inhalt unverändert" cmp -s "$ROOT/defekt/original.json" "$ROOT"/defekt/support/state-defekt-*.json

echo
if [[ $FAILED -eq 0 ]]; then echo "Alle Prüfungen bestanden."; else echo "Es gibt Fehler (Ausgaben in build/test/)."; fi
exit $FAILED
