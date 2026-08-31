{ pkgs, lib, config, ... }:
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

  tokenFile = "/var/lib/secrets/receipt-printer-token";

  bridgeSource = pkgs.writeText "escpos-bridge.py" (builtins.readFile ./escpos-bridge.py);

  # A test receipt written straight to the character device, with the bridge
  # taken out of the picture. This is what isolates "the USB path is broken"
  # from "the service is broken".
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
        printf 'Bypasses the print bridge.\n'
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
      echo
      echo "--- test receipt ---"
      curl -fsS -X POST \
        -H "Authorization: Bearer $token" \
        "http://127.0.0.1:${toString bridgePort}/print/test"
    '';
  };
in
{
  # The printer is driven through usblp as a character device rather than
  # through CUPS. That is a forced choice, not a shortcut:
  #
  #   * Epson ships no aarch64 CUPS driver for the TM-T20III, so any CUPS
  #     queue here would have to be a raw one.
  #   * CUPS cannot drive a raw queue over a file:// device at all -- see
  #     cups-files.conf(5): "File devices cannot be used with 'raw' print
  #     queues - a PPD file is required."
  #   * services.printing.enable sets boot.blacklistedKernelModules =
  #     [ "usblp" ], because the CUPS usb backend claims the device via
  #     libusb instead. So CUPS and /dev/escpos0 are mutually exclusive.
  #
  # Nothing is lost: ESC/POS *is* this printer's native language, so the
  # spooler was only ever going to be a pass-through. Ad-hoc printing is
  # `cat file > /dev/escpos0` or a curl at the bridge.
  services.printing.enable = false;

  # usblp exposes the printer as a character device. Kept next to the udev
  # rule and the blacklist assertion that make it usable.
  boot.kernelModules = [ "usblp" ];

  assertions = [
    {
      assertion = !(lib.elem "usblp" config.boot.blacklistedKernelModules);
      message = ''
        scribe drives the TM-T20III through usblp at ${device}, but usblp is
        blacklisted -- almost certainly because something enabled
        services.printing (services.ipp-usb enables it by default). The
        blacklist wins over boot.kernelModules, so ${device} would never
        appear and every print job would fail. Keep services.printing.enable
        false, or move printing to the CUPS usb backend instead.
      '';
    }
  ];

  # Give the printer a stable node regardless of which lpN it enumerates as,
  # and hand it to the lp group so the bridge does not need root.
  services.udev.extraRules = ''
    SUBSYSTEM=="usbmisc", KERNEL=="lp[0-9]*", ATTRS{idVendor}=="${epsonVendorId}", SYMLINK+="escpos0", GROUP="lp", MODE="0660", TAG+="systemd"
  '';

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
      # to a USB character device; ProtectSystem=strict leaves /dev writable.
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

  # The bridge is not reachable from the LAN or the WAN. tailscale0 is the
  # only interface it is published on.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ bridgePort ];

  environment.systemPackages = [ printTest bridgeTest ];
}
