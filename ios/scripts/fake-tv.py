#!/usr/bin/env python3
# A test receiver on loopback for the simulator (PROTOCOL.md 3, 4a, 4b): the plain port, a welcome that shows photos
# and plays media, and it fetches what it is given the way a TV does: each photo with HTTP/1.0 GET, a video with
# Range requests. What it fetched is written to the log (status, type, size, SHA-256), the proof that the phone served
# the original file. Run: fake-tv.py PORT LOG [--zoom|--no-zoom]; launch the app with `-luchFakeTV 127.0.0.1:PORT`.
# --zoom: two seconds after a photo the "remote" zooms into it (photo_view), which the phone follows; --no-zoom: an
# older receiver, photo_view answered unknown.
# SPDX-License-Identifier: GPL-3.0-or-later
import hashlib
import json
import socket
import sys
import threading
import time
import urllib.parse

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 47999
FLAGS = set(sys.argv[3:])
LOG = open(sys.argv[2] if len(sys.argv) > 2 else "/dev/stdout", "a", buffering=1)

WELCOME = {
    "t": "welcome", "v": 0, "id": "fake-tv", "name": "Living room TV", "model": "Test receiver",
    "modes": ["photo", "media"], "decoders": ["video/avc", "video/hevc"], "max": "3840x2160",
    "hw": {"video": {"video/hevc": {"max": "3840x2160", "2160p30": True, "2160p60": True, "10bit": True},
                     "video/avc": {"max": "3840x2160", "2160p30": True, "2160p60": False, "10bit": False}},
           "display": {"hdr": True, "type": "tv"}},
    "media_types": ["video/mp4", "video/quicktime"],
    # A receiver that reads no HEIF: the phone sends its HEICs as JPEG.
    "image_types": ["image/jpeg", "image/png", "image/webp", "image/gif", "image/bmp"],
}


def log(*a):
    LOG.write(time.strftime("%H:%M:%S ") + " ".join(str(x) for x in a) + "\n")


def fetch(url, rng=None):
    """A TV's fetch: HTTP/1.0 GET, the whole answer read."""
    u = urllib.parse.urlparse(url)
    s = socket.create_connection((u.hostname, u.port), timeout=200)
    head = f"GET {u.path} HTTP/1.0\r\nHost: {u.hostname}\r\n"
    if rng:
        head += f"Range: {rng}\r\n"
    s.sendall((head + "\r\n").encode())
    data = b""
    while True:
        chunk = s.recv(1 << 20)
        if not chunk:
            break
        data += chunk
    s.close()
    head, _, body = data.partition(b"\r\n\r\n")
    lines = head.decode(errors="replace").split("\r\n")
    status = lines[0].split(" ")[1] if lines and " " in lines[0] else "?"
    h = {k.lower(): v.strip() for k, _, v in (ln.partition(":") for ln in lines[1:])}
    log("fetch", rng or "whole", status, h.get("content-type"), h.get("content-range", ""), len(body), "bytes",
        "sha256", hashlib.sha256(body).hexdigest()[:16], u.path.split("/")[-1])
    return status, h, body


class Session:
    def __init__(self, conn):
        self.conn = conn
        self.lock = threading.Lock()
        self.photos = []
        self.state = None

    def say(self, o):
        with self.lock:
            self.conn.sendall((json.dumps(o) + "\n").encode())

    def media_state(self, by="receiver"):
        s = dict(self.state)
        if s["state"] == "playing":
            s["pos"] = min(s["dur"], s["pos"] + (time.time() - s.pop("_at")) * s["rate"])
            self.state["pos"], self.state["_at"] = s["pos"], time.time()
        else:
            s.pop("_at", None)
        s["by"] = by
        self.say(s)

    def run(self):
        buf = b""
        while True:
            chunk = self.conn.recv(65536)
            if not chunk:
                log("closed")
                return
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                m = json.loads(line)
                log("got", json.dumps(m)[:300])
                self.handle(m)

    def handle(self, m):
        t = m.get("t")
        if t == "hello":
            self.say(WELCOME)
        elif t == "ping":
            self.say({"t": "pong", "n": m.get("n")})
        elif t == "photo":
            self.photos = [i["url"] for i in m["items"]]
            self.say({"t": "photo_ready"})
            self.up = m.get("index", 0)
            threading.Thread(target=fetch, args=(self.photos[self.up],), daemon=True).start()
            if "--zoom" in FLAGS:
                up = self.up
                threading.Timer(2, lambda: self.say({"t": "photo_view", "index": up, "zoom": 3,
                                                     "cx": 0.62, "cy": 0.4})).start()
        elif t == "photo_view" and "--no-zoom" in FLAGS:
            self.say({"t": "error", "code": "unknown", "for": "photo_view"})
        elif t == "photo_index":
            i = m.get("index", 0)
            self.up = i
            if 0 <= i < len(self.photos):
                threading.Thread(target=fetch, args=(self.photos[i],), daemon=True).start()
        elif t == "media":
            src = m["src"][0]
            self.say({"t": "media_ready"})
            self.state = {"t": "media_state", "state": "playing", "pos": 31.0, "dur": 95.0, "rate": 1.0, "live": False,
                          "w": src.get("w"), "h": src.get("h"), "_at": time.time(),
                          "tracks": {"audio": [{"id": "a0", "lang": "en", "label": "English"},
                                               {"id": "a1", "lang": "ru", "label": "Русский"}],
                                     "sub": [{"id": "s1", "lang": "en", "label": "English"}]},
                          "sel": {"audio": "a0", "sub": None}}

            def play():
                _, h, _ = fetch(src["url"], "bytes=0-65535")
                size = int(h.get("content-range", "/0").split("/")[-1] or 0)
                if size > 65536:
                    fetch(src["url"], f"bytes={size - 65536}-")
                self.media_state()
            threading.Thread(target=play, daemon=True).start()
        elif t == "media_cmd" and self.state:
            d = m.get("do")
            if d == "pause":
                self.media_state()
                self.state["state"] = "paused"
            elif d == "play":
                self.state["state"], self.state["_at"] = "playing", time.time()
            elif d == "seek":
                self.state["pos"], self.state["_at"] = m.get("pos", 0), time.time()
            elif d == "rate":
                self.state["rate"] = m.get("rate", 1)
            elif d == "audio":
                self.state["sel"]["audio"] = m.get("id")
            elif d == "sub":
                self.state["sel"]["sub"] = m.get("id")
            self.state.setdefault("_at", time.time())
            self.media_state("sender")
        elif t == "stop":
            self.state = None


def main():
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", PORT))
    srv.listen(4)
    log("listening on 127.0.0.1:%d" % PORT)
    while True:
        c, _ = srv.accept()
        log("connected")
        threading.Thread(target=Session(c).run, daemon=True).start()


if __name__ == "__main__":
    main()
