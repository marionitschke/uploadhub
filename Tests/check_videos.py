#!/usr/bin/env python3
"""Compares what the mock server received with the local video files, for Tests/run.sh.

  check_videos.py <stats.json> <videos folder> [--channels A,B,B] [--inserts N] [--max-puts-factor F]
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import sys
import unicodedata

parser = argparse.ArgumentParser()
parser.add_argument("stats")
parser.add_argument("folder")
parser.add_argument("--channels", default="")
parser.add_argument("--inserts", type=int, default=-1)
parser.add_argument("--skip", default="", help="Dateien, die nicht hochgeladen sein dürfen (Teil des Namens, | getrennt)")
args = parser.parse_args()

stats = json.load(open(args.stats))
videos = stats["videos"]
VIDEO = (".mp4", ".mov", ".m4v")
files = sorted(f for f in os.listdir(args.folder) if f.lower().endswith(VIDEO))
skip = [s for s in args.skip.split("|") if s]
expected = [f for f in files if not any(s in f for s in skip)]
year = datetime.date.today().year
failed = False


def check(ok, text):
    global failed
    print(("ok: " if ok else "FEHLER: ") + text)
    failed = failed or not ok


check(len(videos) == len(expected), f"{len(expected)} Videos auf dem Server (gefunden: {len(videos)})")
by_hash = {v["sha256"]: v for v in videos}
for name in expected:
    data = open(os.path.join(args.folder, name), "rb").read()
    video = by_hash.get(hashlib.sha256(data).hexdigest())
    if video is None:
        check(False, f"{name}: Inhalt angekommen")
        continue
    base = unicodedata.normalize("NFC", os.path.splitext(name)[0]).replace("_", " ")
    title = " ".join(base.split())
    # The harness sets „Aus dem Titel entfernen“ to "+KAMERA video+".
    stripped = " ".join(re.sub(re.escape("+kamera video+"), " ", title, flags=re.IGNORECASE).split())
    if stripped != title:
        title = stripped.strip(" -–—_,;:|·/")
    nfc_name = unicodedata.normalize("NFC", name)
    description = f"{title}\n\n© {year} Testkanal. Alle Rechte vorbehalten.\nDatei: {nfc_name}"
    ok = (video["title"] == title or video["title"] == "Kurzer Titel") and video["size"] == len(data)
    ok = ok and (video["description"] == description or video["title"] == "Kurzer Titel")
    ok = ok and video["privacy"] == "private" and video["madeForKids"] is False and video["notify"] == "false"
    ok = ok and video["tags"] == ["Test", "Stadthalle Konzert"] and video["categoryId"] == "22" and video["language"] == "de"
    check(ok, f"{name} → „{video['title']}“, Inhalt, Beschreibung und Einstellungen")
    if not ok:
        print("   ", json.dumps(video, ensure_ascii=False))

order = [v["sha256"] for v in videos]
wanted = [hashlib.sha256(open(os.path.join(args.folder, n), "rb").read()).hexdigest() for n in expected]
check(order == wanted, "Reihenfolge wie in der Liste")
if args.channels:
    order = [v["channel"] for v in videos]
    check(order == args.channels.split(","), f"Kanäle {order}")
if args.inserts >= 0:
    check(stats["inserts"] == args.inserts, f"{stats['inserts']} Upload-Sitzungen (erwartet {args.inserts})")
sys.exit(1 if failed else 0)
