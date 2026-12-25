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

Each request is printed as one JSON line on stdout.
Usage: fake_firetv.py [--cold] [--idle-close SECONDS] [--delay-ms N] [--host 127.0.0.1]
"""
import argparse, base64, hashlib, json, os, socket, ssl, struct, subprocess, sys, tempfile, threading, time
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--cold", action="store_true", help="start :8080 only after the DIAL wake")
    ap.add_argument("--idle-close", type=float, default=0.0)
    ap.add_argument("--delay-ms", type=float, default=0.0)
    a = ap.parse_args()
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
