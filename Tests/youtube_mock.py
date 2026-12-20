#!/usr/bin/env python3
"""Local stand-in for Google sign-in and YouTube's resumable upload, for Tests/run.sh only.

  GET  /o/oauth2/v2/auth            consent: redirects to the loopback redirect_uri with a code
                                    (?test_channel=UC… picks the channel, like Google's channel choice)
  POST /token                       authorization_code (checks PKCE) and refresh_token
  POST /revoke
  GET  /youtube/v3/channels         channel of the access token (snippet, contentDetails)
  GET  /youtube/v3/playlistItems    the channel's uploads list, a few per page
  GET  /youtube/v3/videos           videos of the channel's library by id (snippet, status, fileDetails)
  PUT  /youtube/v3/videos           videos.update part=snippet: replaces the whole snippet like YouTube
  POST /upload/youtube/v3/videos    starts a resumable session (Location header)
  PUT  /upload/session/<id>         status query (bytes */N) or a chunk (bytes a-b/N)
  GET  /stats                       counters and finished videos as JSON
"""
import argparse
import base64
import datetime
import hashlib
import json
import secrets
import socket
import socketserver
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlparse

parser = argparse.ArgumentParser()
parser.add_argument("--drop", type=int, default=0, help="Verbindung nach so vielen Body-Bytes eines PUT abbrechen")
parser.add_argument("--drops", type=int, default=3, help="so viele Abbrüche insgesamt")
parser.add_argument("--granularity", type=int, default=256 * 1024, help="bei Abbruch gespeicherte Bytes abrunden auf")
parser.add_argument("--rate", type=int, default=0, help="Bytes pro Sekunde beim Empfang (0 = unbegrenzt)")
parser.add_argument("--token-ttl", type=int, default=3600)
parser.add_argument("--invalid-grant", action="store_true", help="Refresh-Token wird abgelehnt")
parser.add_argument("--quota-after", type=int, default=0, help="nach so vielen Sitzungen quotaExceeded")
parser.add_argument("--session-lost", action="store_true", help="nach dem ersten Abbruch kennt der Server die Sitzung nicht mehr")
parser.add_argument("--lose-final", action="store_true", help="Antwort auf den letzten Teil einmal verschlucken")
parser.add_argument("--deny-scope", action="store_true", help="nur Leserecht erteilen")
parser.add_argument("--fail-5xx", type=int, default=0, help="so viele PUTs mit 503 beantworten")
parser.add_argument("--deny-manage", action="store_true", help="„YouTube-Konto verwalten“ nicht erteilen")
parser.add_argument("--update-quota-after", type=int, default=0, help="nach so vielen Änderungen quotaExceeded")
parser.add_argument("--refuse-file-details", action="store_true", help="part=fileDetails mit 403 ablehnen")
parser.add_argument("--page-size", type=int, default=2, help="Videos pro Seite der Upload-Liste")
args = parser.parse_args()

CLIENT_ID = "test-client.apps.googleusercontent.com"
CLIENT_SECRET = "test-geheim"
UPLOAD = "https://www.googleapis.com/auth/youtube.upload"
READONLY = "https://www.googleapis.com/auth/youtube.readonly"
MANAGE = "https://www.googleapis.com/auth/youtube"
CHANNELS = {"UC_A": "Kanal A", "UC_B": "Kanal B"}

lock = threading.Lock()
codes = {}       # code -> dict(challenge, redirect, channel, scope)
access = {}      # token -> (channel, expires, scope)
refresh = {}     # token -> (channel, scope)
sessions = {}    # id -> dict
stats = {"inserts": 0, "puts": 0, "status_queries": 0, "refreshes": 0, "drops": 0, "revoked": 0,
         "unauthorized": 0, "videos": [], "updates": 0, "update_attempts": 0, "lists": 0, "refused_details": 0}

# Videos already on the channels, newest first, as YouTube Studio shows them; uploads of the test are
# not added here (they are in stats["videos"]).
YEAR = datetime.date.today().year
library = {"UC_A": [
    {"id": "d-1", "title": "Blaue_Stunde 02 04 05 Kulturhaus +kamera video+", "description": "", "tags": ["Alt"],
     "categoryId": "10", "defaultLanguage": "de", "privacy": "private",
     "fileName": "Blaue_Stunde 02.04.05 Kulturhaus +kamera video+.mp4",
     "publishedAt": "2026-11-20T10:00:00Z"},
    {"id": "d-2", "title": "Probe - +KAMERA video+", "description": "Alte Beschreibung", "categoryId": "22",
     "privacy": "private", "fileName": "", "publishedAt": "2026-11-19T10:00:00Z"},
    {"id": "d-3", "title": "Fertig", "categoryId": "22", "privacy": "private", "fileName": "Fertig.mp4",
     "description": f"Fertig\n\n© {YEAR} Testkanal. Alle Rechte vorbehalten.\nDatei: Fertig.mp4",
     "publishedAt": "2026-11-18T10:00:00Z"},
    {"id": "d-4", "title": "Öffentlich +kamera video+", "description": "", "categoryId": "22", "privacy": "public",
     "fileName": "Öffentlich.mp4", "publishedAt": "2026-11-17T10:00:00Z"},
    {"id": "d-5", "title": "Vergleich a<b", "description": "", "categoryId": "22", "privacy": "private",
     "fileName": "Vergleich a<b.mp4", "publishedAt": "2026-11-16T10:00:00Z"},
], "UC_B": [
    {"id": "d-6", "title": "Kanal B Entwurf +kamera video+", "description": "", "categoryId": "22",
     "privacy": "private", "fileName": "Kanal B Entwurf.mp4", "publishedAt": "2026-11-15T10:00:00Z"},
]}
stats["library"] = library
state = {"drops_left": args.drops, "lost_final": False, "fail_5xx": args.fail_5xx}


def b64url(data):
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def new_access(channel, scope):
    token = "at-" + secrets.token_hex(8)
    access[token] = (channel, time.time() + args.token_ttl, scope)
    return token


def find_video(video_id):
    for channel, videos in library.items():
        for video in videos:
            if video["id"] == video_id:
                return channel, video
    return None, None


def resource(video, parts):
    item = {"id": video["id"], "kind": "youtube#video"}
    if "snippet" in parts:
        snippet = {"title": video["title"], "description": video["description"], "categoryId": video["categoryId"],
                   "publishedAt": video["publishedAt"]}
        for key in ("tags", "defaultLanguage", "defaultAudioLanguage"):
            if key in video:
                snippet[key] = video[key]
        item["snippet"] = snippet
    if "status" in parts:
        item["status"] = {"privacyStatus": video["privacy"], "uploadStatus": "processed"}
    if "fileDetails" in parts:
        item["fileDetails"] = {"fileName": video["fileName"]}
    return item


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, status, body=b"", headers=None, content_type="application/json"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, reason, message=""):
        self.reply(status, {"error": {"code": status, "message": message or reason, "errors": [{"reason": reason}]}})

    def channel(self):
        header = self.headers.get("Authorization") or ""
        token = header[7:] if header.startswith("Bearer ") else ""
        with lock:
            entry = access.get(token)
        if not entry or entry[1] < time.time():
            with lock:
                stats["unauthorized"] += 1
            return None
        return entry[0]

    def scope(self):
        header = self.headers.get("Authorization") or ""
        entry = access.get(header[7:] if header.startswith("Bearer ") else "")
        return entry[2].split() if entry else []

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    # GET

    def do_GET(self):
        url = urlparse(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/stats":
            with lock:
                return self.reply(200, stats)
        if url.path == "/o/oauth2/v2/auth":
            redirect = query.get("redirect_uri", "")
            ok = (query.get("client_id") == CLIENT_ID and redirect.startswith("http://127.0.0.1:")
                  and query.get("response_type") == "code" and query.get("code_challenge_method") == "S256"
                  and UPLOAD in query.get("scope", "") and query.get("access_type") == "offline")
            if not ok:
                return self.reply(400, b"bad request", content_type="text/plain")
            wanted = query.get("scope", "").split()
            denied = {UPLOAD} if args.deny_scope else {MANAGE} if args.deny_manage else set()
            scope = " ".join(s for s in wanted if s not in denied)
            code = "code-" + secrets.token_hex(8)
            with lock:
                codes[code] = {"challenge": query["code_challenge"], "redirect": redirect,
                               "channel": query.get("test_channel", "UC_A"), "scope": scope}
            target = redirect + "?" + urlencode({"state": query.get("state", ""), "code": code, "scope": scope})
            return self.reply(302, b"", {"Location": target}, "text/plain")
        if url.path == "/youtube/v3/channels":
            channel = self.channel()
            if channel is None:
                return self.error(401, "authError")
            return self.reply(200, {"items": [{"id": channel, "snippet": {"title": CHANNELS.get(channel, channel)},
                                               "contentDetails": {"relatedPlaylists": {"uploads": "UU" + channel[2:]}}}]})
        if url.path == "/youtube/v3/playlistItems":
            channel = self.channel()
            if channel is None:
                return self.error(401, "authError")
            if query.get("playlistId") != "UU" + channel[2:]:
                return self.error(404, "playlistNotFound")
            ids = [v["id"] for v in library.get(channel, [])]
            start = int(query.get("pageToken") or 0)
            size = min(int(query.get("maxResults") or 5), args.page_size)
            page = {"items": [{"contentDetails": {"videoId": i}} for i in ids[start:start + size]]}
            if start + size < len(ids):
                page["nextPageToken"] = str(start + size)
            return self.reply(200, page)
        if url.path == "/youtube/v3/videos":
            channel = self.channel()
            if channel is None:
                return self.error(401, "authError")
            parts = query.get("part", "").split(",")
            ids = [i for i in query.get("id", "").split(",") if i]
            with lock:
                stats["lists"] += 1
            if len(ids) > 50:
                return self.error(400, "badRequest", "too many ids")
            if "fileDetails" in parts and args.refuse_file_details:
                with lock:
                    stats["refused_details"] += 1
                return self.error(403, "forbidden", "fileDetails")
            items = []
            for video_id in ids:
                owner, video = find_video(video_id)
                if video is not None:
                    # Like YouTube: other channels' videos come without fileDetails.
                    items.append(resource(video, [p for p in parts if p != "fileDetails" or owner == channel]))
            return self.reply(200, {"items": items})
        self.reply(404, b"", content_type="text/plain")

    # POST

    def do_POST(self):
        url = urlparse(self.path)
        if url.path == "/token":
            form = {k: v[0] for k, v in parse_qs(self.body().decode()).items()}
            if form.get("client_id") != CLIENT_ID or form.get("client_secret") != CLIENT_SECRET:
                return self.reply(401, {"error": "invalid_client"})
            if form.get("grant_type") == "authorization_code":
                with lock:
                    entry = codes.pop(form.get("code"), None)
                if not entry or entry["redirect"] != form.get("redirect_uri"):
                    return self.reply(400, {"error": "invalid_grant"})
                if b64url(hashlib.sha256(form.get("code_verifier", "").encode()).digest()) != entry["challenge"]:
                    return self.reply(400, {"error": "invalid_grant", "error_description": "PKCE"})
                with lock:
                    token = new_access(entry["channel"], entry["scope"])
                    rt = "rt-" + secrets.token_hex(8)
                    refresh[rt] = (entry["channel"], entry["scope"])
                return self.reply(200, {"access_token": token, "expires_in": args.token_ttl, "refresh_token": rt,
                                        "scope": entry["scope"], "token_type": "Bearer"})
            if form.get("grant_type") == "refresh_token":
                with lock:
                    stats["refreshes"] += 1
                    entry = refresh.get(form.get("refresh_token"))
                if args.invalid_grant or entry is None:
                    return self.reply(400, {"error": "invalid_grant"})
                with lock:
                    token = new_access(*entry)
                return self.reply(200, {"access_token": token, "expires_in": args.token_ttl,
                                        "scope": entry[1], "token_type": "Bearer"})
            return self.reply(400, {"error": "unsupported_grant_type"})
        if url.path == "/revoke":
            self.body()
            with lock:
                stats["revoked"] += 1
            return self.reply(200, {})
        if url.path == "/upload/youtube/v3/videos":
            query = {k: v[0] for k, v in parse_qs(url.query).items()}
            raw = self.body()
            channel = self.channel()
            if channel is None:
                return self.error(401, "authError")
            if query.get("uploadType") != "resumable":
                return self.error(400, "badRequest", "uploadType")
            with lock:
                stats["inserts"] += 1
                inserts = stats["inserts"]
            if args.quota_after and inserts > args.quota_after:
                return self.error(403, "quotaExceeded", "The request cannot be completed because you have exceeded your quota.")
            meta = json.loads(raw)
            size = int(self.headers.get("X-Upload-Content-Length") or -1)
            session = secrets.token_hex(6)
            with lock:
                sessions[session] = {"channel": channel, "meta": meta, "size": size, "data": bytearray(),
                                     "notify": query.get("notifySubscribers"), "dead": False, "done": None}
            host = self.headers.get("Host")
            return self.reply(200, b"", {"Location": f"http://{host}/upload/session/{session}"}, "text/plain")
        self.reply(404, b"", content_type="text/plain")

    # PUT

    def do_PUT(self):
        url = urlparse(self.path)
        if url.path == "/youtube/v3/videos":
            return self.update(url)
        if not url.path.startswith("/upload/session/"):
            return self.reply(404, b"", content_type="text/plain")
        sid = url.path.rsplit("/", 1)[1]
        length = int(self.headers.get("Content-Length") or 0)
        with lock:
            session = sessions.get(sid)
            stats["puts"] += 1
        if session is None or session["dead"]:
            self.rfile.read(length)
            return self.error(404, "notFound")
        if self.channel() is None:
            self.rfile.read(length)
            return self.error(401, "authError")
        with lock:
            fail = state["fail_5xx"] > 0
            if fail:
                state["fail_5xx"] -= 1
        if fail:
            self.rfile.read(length)
            return self.error(503, "backendError")
        spec = (self.headers.get("Content-Range") or "").replace("bytes ", "")
        received = len(session["data"])
        if spec.startswith("*/"):
            self.rfile.read(length)
            with lock:
                stats["status_queries"] += 1
            if session["done"]:
                return self.reply(200, session["done"])
            return self.incomplete(received)
        start = int(spec.split("-")[0])
        if start != received:
            self.rfile.read(length)
            return self.incomplete(received)
        # Read the chunk, possibly slowly, possibly dropping the connection.
        with lock:
            drop = args.drop and state["drops_left"] > 0 and length > args.drop
            if drop:
                state["drops_left"] -= 1
        limit = args.drop if drop else length
        chunk = bytearray()
        began = time.time()
        while len(chunk) < limit:
            piece = self.rfile.read(min(64 * 1024, limit - len(chunk)))
            if not piece:
                break
            chunk.extend(piece)
            if args.rate:
                wait = len(chunk) / args.rate - (time.time() - began)
                if wait > 0:
                    time.sleep(wait)
        if drop or len(chunk) < length:
            keep = len(chunk) // args.granularity * args.granularity
            with lock:
                session["data"].extend(chunk[:keep])
                stats["drops"] += 1
                if args.session_lost:
                    session["dead"] = True
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return
        with lock:
            session["data"].extend(chunk)
        if len(session["data"]) < session["size"]:
            return self.incomplete(len(session["data"]))
        # Finished: record the video once.
        if session["done"] is None:
            meta = session["meta"]
            with lock:
                number = len(stats["videos"]) + 1
                video = {"id": f"vid-{number}", "channel": session["channel"], "size": len(session["data"]),
                         "sha256": hashlib.sha256(session["data"]).hexdigest(), "notify": session["notify"],
                         "title": meta["snippet"]["title"], "description": meta["snippet"]["description"],
                         "tags": meta["snippet"].get("tags", []), "categoryId": meta["snippet"].get("categoryId"),
                         "language": meta["snippet"].get("defaultLanguage"),
                         "privacy": meta["status"]["privacyStatus"],
                         "madeForKids": meta["status"]["selfDeclaredMadeForKids"]}
                stats["videos"].append(video)
            session["done"] = {"id": video["id"], "status": {"uploadStatus": "uploaded"}}
        with lock:
            lose = args.lose_final and not state["lost_final"]
            if lose:
                state["lost_final"] = True
        if lose:
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return
        self.reply(201, session["done"])

    def update(self, url):
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        raw = self.body()
        channel = self.channel()
        if channel is None:
            return self.error(401, "authError")
        with lock:
            stats["update_attempts"] += 1
        if MANAGE not in self.scope():
            return self.error(403, "insufficientPermissions", "Request had insufficient authentication scopes.")
        if args.update_quota_after and stats["updates"] >= args.update_quota_after:
            return self.error(403, "quotaExceeded", "The request cannot be completed because you have exceeded your quota.")
        if query.get("part") != "snippet":
            return self.error(400, "badRequest", "part")
        body = json.loads(raw)
        owner, video = find_video(body.get("id"))
        if video is None or owner != channel:
            return self.error(403 if video else 404, "forbidden" if video else "videoNotFound")
        snippet = body.get("snippet") or {}
        if not snippet.get("title") or "<" in snippet["title"] or ">" in snippet["title"]:
            return self.error(400, "invalidTitle")
        if not snippet.get("categoryId"):
            return self.error(400, "invalidCategoryId")
        with lock:
            # part=snippet replaces the snippet: what is left out is gone, like at YouTube.
            for key in ("tags", "defaultLanguage", "defaultAudioLanguage"):
                video.pop(key, None)
            video["title"] = snippet["title"]
            video["description"] = snippet.get("description", "")
            video["categoryId"] = snippet["categoryId"]
            for key in ("tags", "defaultLanguage", "defaultAudioLanguage"):
                if key in snippet:
                    video[key] = snippet[key]
            stats["updates"] += 1
        return self.reply(200, resource(video, ["snippet"]))

    def incomplete(self, received):
        headers = {"Range": f"bytes=0-{received - 1}"} if received > 0 else {}
        self.reply(308, b"", headers, "text/plain")


class Server(ThreadingHTTPServer):
    def server_bind(self):
        # Otherwise HTTPServer looks up its name via getfqdn(), which hangs for up to 35 s without DNS.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


server = Server(("127.0.0.1", 0), Handler)
print(json.dumps({"port": server.server_address[1]}), flush=True)
server.serve_forever()
