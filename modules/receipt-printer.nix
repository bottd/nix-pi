{ pkgs, lib, ... }:
let
  # Seiko Epson. The TM-T20III's product ID is not pinned here on purpose:
  # scribe has exactly one Epson printer attached, and matching the vendor
  # plus the usblp character device is more robust than a product ID guessed
  # from a datasheet. Run `lsusb` on the host and add
  # ATTRS{idProduct}=="...." below if a second Epson device ever appears.
  epsonVendorId = "04b8";

  # Stable name for the printer, independent of usblp enumeration order.
  device = "/dev/escpos0";

  # Port for the authenticated ESC/POS bridge. Deliberately not 9100: no raw,
  # unauthenticated JetDirect listener exists on this host.
  bridgePort = 9110;

  # Tailscale's CGNAT range. Every tailnet peer lives inside it, so this is
  # the only source range CUPS will answer to.
  tailnetCidr = "100.64.0.0/10";

  tokenFile = "/var/lib/secrets/receipt-printer-token";

  bridgeSource = pkgs.writeText "escpos-bridge.py" ''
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
    import socketserver
    import sys
    import threading
    import time

    DEVICE = os.environ.get("ESCPOS_DEVICE", "/dev/escpos0")
    LISTEN_HOST = os.environ.get("ESCPOS_HOST", "0.0.0.0")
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

        The in-process lock orders our own jobs; flock additionally keeps us from
        interleaving with anything else that opens the node, such as a CUPS job
        going through the file backend.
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
            if code >= 400:
                # We may not have drained the request body on the error paths, so
                # do not try to keep the connection alive and resynchronise.
                self.close_connection = True
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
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
        allow_reuse_address = True
        daemon_threads = True
        # A 1 GB Pi 3B+ has no business fielding a flood of concurrent jobs.
        request_queue_size = 8


    def main():
        present, detail = device_status()
        log("startup: %s" % detail)
        log("listening on %s:%d" % (LISTEN_HOST, LISTEN_PORT))
        Server((LISTEN_HOST, LISTEN_PORT), Handler).serve_forever()


    if __name__ == "__main__":
        main()
  '';

  # A test receipt written straight to the character device. This checks the
  # USB path only, with CUPS and the bridge taken out of the picture, which is
  # what you want when triaging "nothing prints".
  printTest = pkgs.writeShellApplication {
    name = "scribe-print-test";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      set -euo pipefail
      dev="${device}"
      if [ ! -e "$dev" ]; then
        echo "scribe-print-test: $dev is absent; printer unplugged or powered off" >&2
        exit 1
      fi
      if [ ! -w "$dev" ]; then
        echo "scribe-print-test: $dev is not writable; run as root or join the lp group" >&2
        exit 1
      fi
      {
        printf '\033@'
        printf '================================\n'
        printf '   SCRIBE DIRECT USB TEST\n'
        printf '================================\n\n'
        printf 'host   : %s\n' "$(uname -n)"
        printf 'time   : %s\n' "$(date -Is)"
        printf 'device : %s\n\n' "$dev"
        printf 'Bypasses CUPS and the bridge.\n'
        printf 'This is a test. Not a todo.\n'
        printf '================================\n'
        printf '\n\n\n\n'
        printf '\035VB\000'
      } > "$dev"
      echo "scribe-print-test: test receipt sent to $dev"
    '';
  };

  # Exercises the full authenticated path that loge will use. Needs root in
  # order to read the shared token.
  bridgeTest = pkgs.writeShellApplication {
    name = "scribe-print-bridge-test";
    runtimeInputs = [ pkgs.curl pkgs.coreutils ];
    text = ''
      set -euo pipefail
      if [ ! -r "${tokenFile}" ]; then
        echo "scribe-print-bridge-test: cannot read ${tokenFile}; run as root" >&2
        exit 1
      fi
      token="$(tr -d '\n' < "${tokenFile}")"
      echo "--- health ---"
      curl -fsS "http://127.0.0.1:${toString bridgePort}/health" || true
      echo "--- test receipt ---"
      curl -fsS -X POST \
        -H "Authorization: Bearer $token" \
        "http://127.0.0.1:${toString bridgePort}/print/test"
    '';
  };
in
{
  # Give the printer a stable node regardless of which lpN it enumerates as,
  # and hand it to the lp group so neither CUPS nor the bridge needs root.
  services.udev.extraRules = ''
    SUBSYSTEM=="usbmisc", KERNEL=="lp[0-9]*", ATTRS{idVendor}=="${epsonVendorId}", SYMLINK+="escpos0", GROUP="lp", MODE="0660", TAG+="systemd"
  '';

  services.printing = {
    enable = true;
    # Bound to every interface but gated twice: allowFrom restricts CUPS
    # itself to loopback and the tailnet, and the firewall below only opens
    # 631 on tailscale0. The tailnet address is not known at build time, which
    # is why this cannot simply be a listenAddresses entry.
    listenAddresses = [ "*:631" ];
    allowFrom = [ "localhost" tailnetCidr ];
    # scribe must not advertise or accept queues from the LAN.
    browsing = false;
    defaultShared = false;
    webInterface = false;
    # No aarch64 driver exists for the TM-T20III (see README), so the queue is
    # raw and writes through the file backend to the same udev-stable node the
    # bridge uses. FileDevice is off by default in CUPS.
    extraConf = ''
      FileDevice Yes
    '';
  };

  hardware.printers.ensurePrinters = [
    {
      name = "receipt";
      description = "Epson TM-T20III (raw ESC/POS)";
      location = "scribe";
      deviceUri = "file://${device}";
      # Raw: CUPS passes the job through untouched, so ESC/POS survives.
      model = "raw";
    }
  ];
  hardware.printers.ensureDefaultPrinter = "receipt";

  systemd.services.escpos-bridge = {
    description = "Authenticated ESC/POS bridge for the receipt printer";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    # Deliberately not bound to dev-escpos0.device: the bridge stays up when
    # the printer is unplugged so that /health can report the difference
    # between "scribe is down" and "printer is missing".
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.python3Minimal} ${bridgeSource}";
      Environment = [
        "ESCPOS_DEVICE=${device}"
        "ESCPOS_PORT=${toString bridgePort}"
      ];
      # The shared secret is staged by systemd from outside the Nix store and
      # is readable only by this unit, never by the world or by other services.
      LoadCredential = [ "token:${tokenFile}" ];

      DynamicUser = true;
      SupplementaryGroups = [ "lp" ];

      Restart = "always";
      RestartSec = "5s";

      # Hardening. PrivateDevices stays off because the whole job is to write
      # to a USB character device.
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectClock = true;
      ProtectProc = "invisible";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
      CapabilityBoundingSet = "";
      # A 1 GB board: fail loudly rather than driving the system into swap.
      MemoryMax = "128M";
    };
  };

  # Neither the CUPS queue nor the bridge is reachable from the LAN or the
  # WAN. tailscale0 is the only interface they are published on.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [
    631
    bridgePort
  ];

  environment.systemPackages = [ printTest bridgeTest ];
}
