"""Authenticated ESC/POS bridge for the Epson TM-T20III attached to scribe.

loge posts jobs here over the tailnet; the firewall pins this listener to
tailscale0 so nothing on the LAN or the WAN can reach it. Raw jobs are passed
to the printer byte for byte, so the renderer on loge keeps full ESC/POS
control (QR codes, formatting, cuts, status commands) without this bridge
needing to understand any of it.
"""

import fcntl
import hmac
import http.server
import json
import os
import socket
import socketserver
import sys
import threading
import time

DEVICE = os.environ.get("ESCPOS_DEVICE", "/dev/escpos0")
LISTEN_HOST = os.environ.get("ESCPOS_HOST", "::")
LISTEN_PORT = int(os.environ.get("ESCPOS_PORT", "9110"))
MAX_BODY = int(os.environ.get("ESCPOS_MAX_BODY", str(1 << 20)))

# The TM-T20III powers on in code page 437 unless told otherwise.
CODEPAGE = "cp437"

INIT = b"\x1b@"
FEED = b"\n\n\n\n"
PARTIAL_CUT = b"\x1dVB\x00"

_device_lock = threading.Lock()
_last_job = {"at": None, "ok": None, "detail": "no jobs since boot", "bytes": 0}


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def load_token():
    """Read the shared secret from the systemd credential directory.

    The token never enters the Nix store or the unit file; systemd stages it
    from /var/lib/secrets and exposes it to this process alone.
    """
    creds = os.environ.get("CREDENTIALS_DIRECTORY")
    if not creds:
        log("fatal: CREDENTIALS_DIRECTORY unset; refusing to run unauthenticated")
        sys.exit(1)
    path = os.path.join(creds, "token")
    try:
        with open(path, "rb") as fh:
            token = fh.read().strip()
    except OSError as exc:
        log("fatal: cannot read print token: %s" % exc)
        sys.exit(1)
    if len(token) < 16:
        log("fatal: print token is shorter than 16 bytes; refusing to run")
        sys.exit(1)
    return token


TOKEN = load_token()


def device_status():
    """Describe the printer node without opening it for writing."""
    if not os.path.exists(DEVICE):
        return False, "printer node %s is absent (printer unplugged or powered off)" % DEVICE
    if not os.access(DEVICE, os.W_OK):
        return False, "printer node %s exists but is not writable by this service" % DEVICE
    return True, "printer node %s present and writable" % DEVICE


def write_job(payload):
    """Write one job to the printer, serialised against every other job.

    The in-process lock orders our own jobs. The flock is advisory and only
    binds cooperating writers; usblp is what actually keeps a second opener
    out, by failing the open with EBUSY, which surfaces here as a 502.
    """
    with _device_lock:
        fd = os.open(DEVICE, os.O_WRONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            sent = 0
            while sent < len(payload):
                sent += os.write(fd, payload[sent:])
            try:
                os.fsync(fd)
            except OSError:
                # usblp does not implement fsync; the write itself already
                # reached the printer, so this is not an error.
                pass
        finally:
            os.close(fd)


def record(ok, detail, size):
    _last_job.update(
        {
            "at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
            "ok": ok,
            "detail": detail,
            "bytes": size,
        }
    )


def render_text(text):
    body = text.encode(CODEPAGE, "replace")
    return INIT + body + b"\n" + FEED + PARTIAL_CUT


def test_receipt():
    stamp = time.strftime("%Y-%m-%d %H:%M:%S")
    lines = [
        "================================",
        "     SCRIBE TEST RECEIPT",
        "================================",
        "",
        "host   : %s" % os.uname().nodename,
        "time   : %s" % stamp,
        "device : %s" % DEVICE,
        "",
        "If you can read this, the USB",
        "path from scribe to the",
        "TM-T20III is working.",
        "",
        "This is a test. Not a todo.",
        "================================",
    ]
    return render_text("\n".join(lines))


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "scribe-escpos"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        log("%s %s" % (self.address_string(), fmt % args))

    def reply(self, code, obj):
        body = json.dumps(obj).encode() + b"\n"
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if code >= 400:
            # We may not have drained the request body on the error paths, so
            # do not try to keep the connection alive and resynchronise. Say so
            # in the response, or an HTTP/1.1 client will assume keep-alive and
            # hit a reset on its next request.
            self.close_connection = True
            self.send_header("Connection", "close")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authed(self):
        header = self.headers.get("Authorization", "")
        prefix = "Bearer "
        if not header.startswith(prefix):
            return False
        offered = header[len(prefix):].strip().encode()
        return hmac.compare_digest(offered, TOKEN)

    def read_body(self):
        # We only understand Content-Length framing. A chunked body would
        # otherwise read as zero bytes: an empty receipt reported as printed,
        # with the chunk framing left to be misparsed as the next request.
        if self.headers.get("Transfer-Encoding"):
            return None, "chunked bodies are not supported; send Content-Length"
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return None, "Content-Length is not an integer"
        if length < 0:
            return None, "negative Content-Length"
        if length > MAX_BODY:
            return None, "job is %d bytes, limit is %d" % (length, MAX_BODY)
        return self.rfile.read(length), None

    def do_GET(self):
        if self.path != "/health":
            self.reply(404, {"error": "not found"})
            return
        # /health is deliberately unauthenticated: it leaks nothing beyond
        # hardware presence and it is only reachable from the tailnet, which
        # lets loge distinguish "scribe is down" from "printer unplugged".
        present, detail = device_status()
        self.reply(
            200 if present else 503,
            {"printer_present": present, "detail": detail, "last_job": _last_job},
        )

    def do_POST(self):
        if not self.authed():
            self.reply(401, {"error": "bad or missing bearer token"})
            return

        # Always drain the body, even for routes that ignore it, so that a
        # keep-alive connection stays in sync for the next request.
        payload, err = self.read_body()

        if self.path == "/print/test":
            payload = test_receipt()
        elif self.path == "/print/raw":
            pass
        elif self.path == "/print/text":
            if err is None:
                try:
                    payload = render_text(payload.decode("utf-8"))
                except UnicodeDecodeError:
                    err = "body is not valid UTF-8"
        else:
            self.reply(404, {"error": "not found"})
            return

        if err is not None:
            record(False, err, 0)
            log("job rejected: %s" % err)
            self.reply(400, {"error": err})
            return

        present, detail = device_status()
        if not present:
            record(False, detail, len(payload))
            log("job failed: %s" % detail)
            self.reply(503, {"error": detail})
            return

        try:
            write_job(payload)
        except OSError as exc:
            detail = "write to %s failed: %s" % (DEVICE, exc)
            record(False, detail, len(payload))
            log("job failed: %s" % detail)
            self.reply(502, {"error": detail})
            return

        record(True, "printed", len(payload))
        log("job printed: %d bytes via %s" % (len(payload), self.path))
        self.reply(200, {"status": "printed", "bytes": len(payload)})


class Server(socketserver.ThreadingTCPServer):
    # Dual stack. MagicDNS hands loge both an A (100.x) and an AAAA (fd7a:)
    # record for scribe, and a client pinned to the v6 address must not get
    # connection-refused.
    address_family = socket.AF_INET6
    allow_reuse_address = True
    daemon_threads = True
    # A 1 GB Pi 3B+ has no business fielding a flood of concurrent jobs.
    request_queue_size = 8

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        socketserver.ThreadingTCPServer.server_bind(self)


def main():
    present, detail = device_status()
    log("startup: %s" % detail)
    log("listening on %s:%d" % (LISTEN_HOST, LISTEN_PORT))
    Server((LISTEN_HOST, LISTEN_PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
