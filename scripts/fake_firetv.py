#!/usr/bin/env python3
"""Fake Fire TV for local end-to-end tests of FireTVKit and the app.

Simulates the remote API as decoded from the shipped app (not a real TV):
  :8009  POST /apps/FireTVRemote              starts the API listener (with --cold)
  :8080  HTTPS (self-signed), HTTP/1.1 keep-alive, pipelining
         POST /v1/FireTV/pin/display          {"description":"OK"}, PIN is 1234
         POST /v1/FireTV/pin/verify           {"description":"<token>"} or 403
         POST /v1/FireTV?action=<key>         needs x-client-token
         POST /v1/media?action=play|scan
         POST /v1/FireTV/text, GET /v1/FireTV/apps, GET /v1/FireTV/keyboard
         POST /v1/FireTV/app/<id>, POST /v1/FireTV/voiceCommand?action=start|stop
  :9090  WSS voice socket: counts binary PCM bytes
  :41951 WhisperLink media player (plain TCP): "POST /whisperlink" header handshake, then
         strict Thrift TBinaryProtocol calls of service SimplePlayer, pipelining
  :47101 Fire Remote Receiver (with --receiver; docs/receiver-protocol.md): line JSON. A load
         fetches the first 64 KiB of the URL, then plays a 120 s item (status every 1 s).
         --receiver-cold starts it only after POST /v1/FireTV/app/<receiver package>.

Each request is printed as one JSON line on stdout.
Usage: fake_firetv.py [--cold] [--idle-close SECONDS] [--delay-ms N] [--host 127.0.0.1]
                      [--no-wl] [--wl-port 41951] [--wl-reject] [--wl-stall METHOD]
                      [--receiver | --receiver-cold]
"""
import argparse, base64, hashlib, json, os, socket, ssl, struct, subprocess, sys, tempfile, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

API_KEY = "0987654321"
TOKEN = "tok-fake-123"
PIN = "1234"
LOCK = threading.Lock()
KB = {"visible": False, "text": "star"}  # the TV keyboard opens on "select", with text already in the field


def log(**kw):
    with LOCK:
        print(json.dumps(kw), flush=True)


def make_cert(directory):
    cert, key = os.path.join(directory, "cert.pem"), os.path.join(directory, "key.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert,
                    "-days", "2", "-subj", "/CN=fake-firetv"], check=True, capture_output=True)
    return cert, key


class Api(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    delay = 0.0

    def log_message(self, *a):
        pass

    def reply(self, status, obj=None):
        body = json.dumps(obj if obj is not None else {"description": "OK"}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self, method):
        if self.delay:
            time.sleep(self.delay)
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        try:
            body = json.loads(raw) if raw else {}
        except ValueError:
            body = {"_invalid": raw.decode(errors="replace")}
        log(method=method, path=u.path, query=q, body=body, token=self.headers.get("x-client-token"),
            t=round(time.monotonic(), 3), peer=self.client_address[1])
        if self.headers.get("x-api-key") != API_KEY:
            return self.reply(403, {"description": "bad api key"})
        if u.path == "/v1/FireTV/pin/display":
            return self.reply(200)
        if u.path == "/v1/FireTV/pin/verify":
            pin = q.get("pin") or body.get("pin")
            return self.reply(200, {"description": TOKEN}) if pin == PIN else self.reply(403, {"description": "wrong pin"})
        if self.headers.get("x-client-token") != TOKEN:
            return self.reply(401, {"description": "unauthorized"})
        if u.path == "/v1/FireTV/apps":
            return self.reply(200, [{"appId": "com.netflix.ninja", "name": "Netflix", "iconArtSmallUri": ""},
                                    {"appId": "com.amazon.avod", "name": "Prime Video", "iconArtSmallUri": ""}])
        if u.path == "/v1/FireTV/keyboard":
            with LOCK:
                return self.reply(200, {"state": "VISIBLE" if KB["visible"] else "HIDDEN", "text": KB["text"]})
        if u.path == "/v1/FireTV/text":
            with LOCK:
                KB["text"] += body.get("text", "")
        if u.path == "/v1/FireTV" and q.get("action") in ("select", "backspace", "back"):
            with LOCK:
                if q["action"] == "select":
                    KB["visible"] = True
                elif q["action"] == "back":
                    KB["visible"] = False
                else:
                    KB["text"] = KB["text"][:-1]
        if u.path == "/v1/FireTV/app/" + RECEIVER_PACKAGE:
            RECEIVER_STARTED.set()
        if u.path == "/v1/FireTV" and q.get("action", "").startswith("__"):
            return self.reply(400, {"description": "unknown action"})
        return self.reply(200)

    def do_POST(self):
        self.handle_any("POST")

    def do_GET(self):
        self.handle_any("GET")


class IdleClosingServer(ThreadingHTTPServer):
    daemon_threads = True
    idle_close = 0.0

    def get_request(self):
        sock, addr = super().get_request()
        if self.idle_close:
            sock.settimeout(self.idle_close)
        return sock, addr


def serve_api(host, cert, key, idle_close, delay):
    Api.delay = delay
    srv = IdleClosingServer((host, 8080), Api)
    srv.idle_close = idle_close
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    log(event="api-listening", port=8080)
    srv.serve_forever()


def serve_voice(host, cert, key):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind((host, 9090))
    ls.listen(4)

    def client(conn):
        try:
            s = ctx.wrap_socket(conn, server_side=True)
            req = b""
            while b"\r\n\r\n" not in req:
                req += s.recv(4096)
            head = req.split(b"\r\n\r\n")[0].decode()
            hdr = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in head.split("\r\n")[1:] if ":" in l}
            accept = base64.b64encode(hashlib.sha1((hdr["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            s.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n").encode())
            log(event="voice-open", token=hdr.get("x-client-token"), path=head.split(" ")[1])
            total, frames = 0, 0
            buf = b""
            while True:
                while len(buf) < 2:
                    d = s.recv(65536)
                    if not d:
                        raise EOFError
                    buf += d
                op, ln = buf[0] & 0x0F, buf[1] & 0x7F
                off = 2
                if ln == 126:
                    while len(buf) < 4: buf += s.recv(65536)
                    ln = struct.unpack(">H", buf[2:4])[0]; off = 4
                elif ln == 127:
                    while len(buf) < 10: buf += s.recv(65536)
                    ln = struct.unpack(">Q", buf[2:10])[0]; off = 10
                need = off + 4 + ln
                while len(buf) < need:
                    d = s.recv(65536)
                    if not d:
                        raise EOFError
                    buf += d
                buf = buf[need:]
                if op == 2:
                    total += ln; frames += 1
                elif op == 8:
                    log(event="voice-close", bytes=total, frames=frames)
                    return
        except Exception as e:
            log(event="voice-error", error=str(e))

    while True:
        c, _ = ls.accept()
        threading.Thread(target=client, args=(c,), daemon=True).start()


class Dial(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    started = None

    def log_message(self, *a):
        pass

    def do_POST(self):
        log(method="POST", path=self.path, port=8009)
        if self.path == "/apps/FireTVRemote" and Dial.started is not None and not Dial.started.is_set():
            Dial.started.set()
        self.send_response(201)
        self.send_header("Content-Length", "0")
        self.end_headers()


# WhisperLink media player (service amzn.thin.pl, Thrift service SimplePlayer).
T_STOP, T_BOOL, T_BYTE, T_DOUBLE, T_I16, T_I32, T_I64, T_STRING, T_STRUCT, T_MAP, T_SET, T_LIST = 0, 2, 3, 4, 6, 8, 10, 11, 12, 13, 14, 15
NO_MEDIA, PREPARING, READY_TO_PLAY, PLAYING, PAUSED, SEEKING, DONE, ERROR = range(8)
STATE_NAMES = ["NO_MEDIA", "PREPARING_MEDIA", "READY_TO_PLAY", "PLAYING", "PAUSED", "SEEKING", "DONE", "ERROR"]
ARG_NAMES = {
    "setMediaSource": {1: "source", 2: "metadataJson", 3: "autoPlay", 4: "playInBg", 5: "info"},
    "seek": {1: "seekMode", 2: "positionMilliseconds"},
    "setVolume": {1: "volume"}, "setMute": {1: "mute"}, "isMimeTypeSupported": {1: "mimeType"},
    "setPlayerStyle": {1: "styleJson"}, "setPositionUpdateInterval": {1: "freqMs"}, "sendCommand": {1: "command"},
}
MAX_STRING, MAX_ELEMENTS, MAX_DEPTH = 1 << 20, 10000, 32


class WlReader:
    """Reads Thrift binary values from a socket; blocks until enough bytes arrive."""

    def __init__(self, sock, data):
        self.sock, self.buf, self.off = sock, bytearray(data), 0

    def read(self, n):
        while len(self.buf) - self.off < n:
            d = self.sock.recv(65536)
            if not d:
                raise EOFError
            del self.buf[:self.off]
            self.off = 0
            self.buf += d
        b = bytes(self.buf[self.off:self.off + n])
        self.off += n
        return b

    def unpack(self, fmt):
        return struct.unpack(fmt, self.read(struct.calcsize(fmt)))[0]

    def length(self, cap):
        n = self.unpack(">i")
        if n < 0 or n > cap:
            raise ValueError("bad length %d" % n)
        return n

    def value(self, t, depth):
        if t == T_BOOL:
            return self.read(1)[0] != 0
        if t == T_BYTE:
            return self.unpack(">b")
        if t == T_I16:
            return self.unpack(">h")
        if t == T_I32:
            return self.unpack(">i")
        if t == T_I64:
            return self.unpack(">q")
        if t == T_DOUBLE:
            return self.unpack(">d")
        if t == T_STRING:
            raw = self.read(self.length(MAX_STRING))
            try:
                return raw.decode("utf-8")
            except UnicodeDecodeError:
                return {"hex": raw.hex()}
        if depth >= MAX_DEPTH:
            raise ValueError("nesting too deep")
        if t == T_STRUCT:
            return self.fields(depth + 1)
        if t == T_MAP:
            kt, vt = self.read(1)[0], self.read(1)[0]
            n = self.length(MAX_ELEMENTS)
            return [[self.value(kt, depth + 1), self.value(vt, depth + 1)] for _ in range(n)]
        if t in (T_SET, T_LIST):
            et = self.read(1)[0]
            n = self.length(MAX_ELEMENTS)
            return [self.value(et, depth + 1) for _ in range(n)]
        raise ValueError("unknown type %d" % t)

    def fields(self, depth=1):
        out = {}
        while True:
            t = self.read(1)[0]
            if t == T_STOP:
                return out
            fid = self.unpack(">h")
            out[fid] = self.value(t, depth)


class WlPlayer:
    """A little media player: position advances with the wall clock while PLAYING."""

    def __init__(self):
        self.lock = threading.Lock()
        self.state, self.duration, self.base, self.since = NO_MEDIA, 0, 0, 0.0
        self.volume, self.mute, self.source = 1.0, False, None

    def position(self):  # caller holds the lock
        if self.state != PLAYING:
            return self.base
        p = self.base + int((time.monotonic() - self.since) * 1000)
        if p >= self.duration:
            self.state, self.base = DONE, self.duration
            return self.duration
        return p


WL_PLAYER = WlPlayer()


def wl_field(t, fid, payload):
    return bytes([t]) + struct.pack(">h", fid) + payload


def wl_result(t, payload):
    """A REPLY result struct with field 0 (success) of type t."""
    return wl_field(t, 0, payload) + b"\x00"


def wl_player_error(code, message):
    m = message.encode()
    ex = wl_field(T_I32, 1, struct.pack(">i", code)) + wl_field(T_STRING, 2, struct.pack(">i", len(m)) + m) + b"\x00"
    return wl_field(T_STRUCT, 1, ex) + b"\x00"


def wl_handle(name, args):
    """The result struct bytes for a call, or None for an unknown method."""
    void = b"\x00"
    p = WL_PLAYER
    with p.lock:
        pos = p.position()
        now = time.monotonic()
        if name == "setMediaSource":
            p.source, p.duration, p.base, p.since = args.get(1), 120000, 0, now
            p.state = PLAYING if args.get(3, True) else READY_TO_PLAY
            return void
        if name in ("play", "pause", "seek") and p.state == NO_MEDIA:
            return wl_player_error(1, "no media")
        if name == "play":
            p.base, p.since, p.state = (0 if p.state == DONE else pos), now, PLAYING
            return void
        if name == "pause":
            p.base, p.state = pos, PAUSED
            return void
        if name == "stop":
            p.state, p.base, p.duration, p.source = NO_MEDIA, 0, 0, None
            return void
        if name == "seek":
            target = (pos if args.get(1) == 1 else 0) + int(args.get(2, 0))
            p.base, p.since = max(0, min(p.duration, target)), now
            if p.state == DONE:
                p.state = PAUSED
            return void
        if name == "getStatus":
            st = (wl_field(T_I32, 1, struct.pack(">i", p.state)) + wl_field(T_I32, 2, struct.pack(">i", 0))
                  + wl_field(T_BOOL, 3, bytes([p.mute])) + wl_field(T_DOUBLE, 4, struct.pack(">d", p.volume)) + b"\x00")
            return wl_result(T_STRUCT, st)
        if name == "getPosition":
            return wl_result(T_I64, struct.pack(">q", pos))
        if name == "getDuration":
            return wl_result(T_I64, struct.pack(">q", p.duration))
        if name == "getVolume":
            return wl_result(T_DOUBLE, struct.pack(">d", p.volume))
        if name == "setVolume":
            p.volume = float(args.get(1, p.volume))
            return void
        if name == "isMute":
            return wl_result(T_BOOL, bytes([p.mute]))
        if name == "setMute":
            p.mute = bool(args.get(1))
            return void
        if name == "isMimeTypeSupported":
            return wl_result(T_BOOL, b"\x01")
        if name in ("setPlayerStyle", "setPositionUpdateInterval", "sendCommand"):
            return void
    return None


def wl_message(name, mtype, seqid, body):
    n = name.encode()
    return struct.pack(">Ii", 0x80010000 | mtype, len(n)) + n + struct.pack(">i", seqid) + body


def wl_arg(v):
    if isinstance(v, str) and v.startswith("{"):
        try:
            return json.loads(v)
        except ValueError:
            pass
    return v


def serve_whisperlink(host, port, reject, stall):
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        ls.bind((host, port))
    except OSError as e:
        log(event="wl-error", error="bind %d: %s" % (port, e))
        return
    ls.listen(8)
    log(event="wl-listening", port=port, reject=reject, stall=stall or None)

    def client(conn, peer):
        try:
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            data = b""
            while b"\r\n\r\n" not in data:
                d = conn.recv(65536)
                if not d:
                    raise EOFError
                data += d
                if len(data) > 65536:
                    raise ValueError("handshake header too long")
            head, rest = data.split(b"\r\n\r\n", 1)
            lines = head.decode("utf-8", "replace").split("\r\n")
            headers = {}
            for line in lines[1:]:
                k, _, v = line.partition(":")
                headers[k] = v.strip()
            keys = list(headers)
            log(event="wl-handshake", request=lines[0], headers=headers, sorted=keys == sorted(keys),
                raw=head.decode("utf-8", "replace") + "\r\n\r\n", peer=peer)
            if reject:
                conn.sendall(b"HTTP/1.0 403 Forbidden\r\n\r\n")
                return
            conn.sendall(b"HTTP/1.0 200 OK\r\n\r\n")
            r = WlReader(conn, rest)
            stalled = False
            while True:
                v = r.unpack(">I")
                if v & 0xFFFF0000 != 0x80010000:
                    raise ValueError("not a strict TBinaryProtocol message: %08x" % v)
                mtype = v & 0xFF
                name = r.read(r.length(MAX_STRING)).decode("utf-8", "replace")
                seqid = r.unpack(">i")
                args = r.fields()
                names = ARG_NAMES.get(name, {})
                log(event="wl-call", method=name, type=mtype, seqid=seqid,
                    args={names.get(k, "f%d" % k): wl_arg(a) for k, a in args.items()}, t=round(time.monotonic(), 3), peer=peer)
                if mtype != 1:
                    continue  # ONEWAY gets no reply
                if stalled or name == stall:
                    # A hung player: this call and every later one on the connection get no reply.
                    stalled = True
                    log(event="wl-stall", method=name, peer=peer)
                    continue
                body = wl_handle(name, args)
                if body is None:
                    m = ("unknown method " + name).encode()
                    ex = wl_field(T_STRING, 1, struct.pack(">i", len(m)) + m) + wl_field(T_I32, 2, struct.pack(">i", 1)) + b"\x00"
                    conn.sendall(wl_message(name, 3, seqid, ex))
                else:
                    conn.sendall(wl_message(name, 2, seqid, body))
                    if name in ("getStatus", "setMediaSource", "play", "pause", "stop", "seek"):
                        with WL_PLAYER.lock:
                            log(event="wl-state", state=STATE_NAMES[WL_PLAYER.state], position=WL_PLAYER.position(),
                                duration=WL_PLAYER.duration, volume=WL_PLAYER.volume, peer=peer)
        except EOFError:
            log(event="wl-close", peer=peer)
        except Exception as e:
            log(event="wl-error", error=str(e), peer=peer)
        finally:
            conn.close()

    while True:
        c, addr = ls.accept()
        threading.Thread(target=client, args=(c, addr[1]), daemon=True).start()


RECEIVER_PACKAGE = "com.anujkaushik1.fireremote.receiver"
RECEIVER_STARTED = threading.Event()


class Receiver:
    """The fake receiver app: one player shared by every client, status broadcast to all."""

    def __init__(self):
        self.lock = threading.Lock()
        self.clients = []
        self.id, self.state, self.pos, self.dur, self.err = 0, "idle", 0, 0, None
        self.since = time.monotonic()

    def position(self):
        if self.state == "playing":
            return min(self.dur, self.pos + int((time.monotonic() - self.since) * 1000))
        return self.pos

    def set(self, state, pos=None):
        self.pos = self.position() if pos is None else max(0, min(pos, self.dur) if self.dur else pos)
        self.state, self.since = state, time.monotonic()

    def status(self):
        o = {"ev": "status", "id": self.id, "state": self.state, "pos": self.position(), "dur": self.dur}
        if self.err:
            o["err"] = self.err
        return o

    def broadcast(self):
        line = (json.dumps(self.status(), separators=(",", ":")) + "\n").encode()
        for c in list(self.clients):
            try:
                c.sendall(line)
            except OSError:
                self.clients.remove(c)

    def handle(self, m):
        op = m.get("op")
        with self.lock:
            if op == "load":
                self.id, self.err, self.dur = int(m.get("id") or 0), None, 0
                self.set("loading", 0)
                job = self.id
                threading.Thread(target=self.fetch, args=(job, m), daemon=True).start()
            elif op in ("play", "pause", "toggle") and self.state in ("playing", "paused"):
                playing = op == "play" or (op == "toggle" and self.state == "paused")
                self.set("playing" if playing else "paused")
            elif op == "seek" and self.state in ("playing", "paused"):
                self.set(self.state, int(m["ms"]) if "ms" in m else self.position() + int(m.get("by") or 0))
            elif op == "stop":
                self.err, self.dur = None, 0
                self.set("idle", 0)
            self.broadcast()

    def fetch(self, job, m):
        t0 = time.monotonic()
        try:
            req = urllib.request.Request(m["url"], headers={"Range": "bytes=0-65535"})
            with urllib.request.urlopen(req, timeout=5) as r:
                got = len(r.read())
                code = r.status
            log(event="rx-fetch", url=m["url"], status=code, bytes=got, ms=round((time.monotonic() - t0) * 1000, 1))
            ok, err = True, None
        except Exception as e:  # noqa: BLE001 - a fake: report every failure as a status error
            log(event="rx-fetch-failed", url=m.get("url"), error=str(e))
            ok, err = False, "fetch failed"
        with self.lock:
            if job != self.id or self.state != "loading":
                return
            if not ok:
                self.err = err
                self.set("error", 0)
            elif m.get("kind") == "image":
                self.set("showing", 0)
            else:
                self.dur = 120000
                self.set("playing" if m.get("autoplay", True) else "paused", int(m.get("pos") or 0))
            self.broadcast()

    def ticker(self):
        while True:
            time.sleep(1)
            with self.lock:
                if self.state == "playing":
                    if self.position() >= self.dur:
                        self.set("ended", self.dur)
                    self.broadcast()


def serve_receiver(host, cold):
    if cold:
        RECEIVER_STARTED.wait()
        time.sleep(0.3)  # app start
    rx = Receiver()
    threading.Thread(target=rx.ticker, daemon=True).start()
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, 47101))
    srv.listen(8)
    log(event="rx-listening", port=47101)

    def client(c, peer):
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with rx.lock:
            rx.clients.append(c)
            c.sendall(b'{"ev":"hello","v":1,"app":"fake","model":"FAKE"}\n')
        buf = b""
        try:
            while True:
                d = c.recv(65536)
                if not d:
                    break
                buf += d
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    try:
                        m = json.loads(line)
                    except ValueError:
                        continue
                    log(event="rx-op", peer=peer, t=round(time.monotonic(), 3), **{k: v for k, v in m.items() if k != "url"})
                    rx.handle(m)
                if len(buf) > 65536:
                    break
        except OSError:
            pass
        with rx.lock:
            if c in rx.clients:
                rx.clients.remove(c)
        c.close()

    while True:
        c, addr = srv.accept()
        threading.Thread(target=client, args=(c, addr[1]), daemon=True).start()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--cold", action="store_true", help="start :8080 only after the DIAL wake")
    ap.add_argument("--idle-close", type=float, default=0.0)
    ap.add_argument("--delay-ms", type=float, default=0.0)
    ap.add_argument("--no-wl", action="store_true", help="do not start the WhisperLink media player")
    ap.add_argument("--wl-port", type=int, default=41951)
    ap.add_argument("--wl-reject", action="store_true", help="answer the WhisperLink handshake with 403")
    ap.add_argument("--wl-stall", default="", metavar="METHOD", help="stop answering on a connection from this Thrift method on")
    ap.add_argument("--receiver", action="store_true", help="run the Fire Remote Receiver on :47101")
    ap.add_argument("--receiver-cold", action="store_true", help="like --receiver, but start it on an open-app request")
    a = ap.parse_args()
    if a.receiver or a.receiver_cold:
        threading.Thread(target=serve_receiver, args=(a.host, a.receiver_cold), daemon=True).start()
    if not a.no_wl:
        threading.Thread(target=serve_whisperlink, args=(a.host, a.wl_port, a.wl_reject, a.wl_stall), daemon=True).start()
    directory = tempfile.mkdtemp(prefix="fake-firetv-")
    cert, key = make_cert(directory)
    Dial.started = threading.Event()
    dial = ThreadingHTTPServer((a.host, 8009), Dial)
    threading.Thread(target=dial.serve_forever, daemon=True).start()
    threading.Thread(target=serve_voice, args=(a.host, cert, key), daemon=True).start()
    log(event="ready", cold=a.cold)
    if a.cold:
        Dial.started.wait()
        time.sleep(0.2)
    serve_api(a.host, cert, key, a.idle_close, a.delay_ms / 1000)


if __name__ == "__main__":
    main()
