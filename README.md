# Nix Pi

My NixOS configurations for Raspberry Pi. Using Github arm64 runners to build SD images.

## Hosts

| Host | Board | Role |
| --- | --- | --- |
| `cellar` | Pi 4 | nixarr media stack, NFS, Syncthing |
| `ward` | Pi 4 | AdGuard Home, Home Assistant |
| `scribe` | Pi 3B+ | Receipt printer + document scanner edge for the todo system on loge |

Build an image with `nix build .#<host>`.

## Tailnet

All three hosts join Tailscale as outbound-only clients (`modules/cloud-link.nix`):
no route or DNS is ever accepted from the tailnet, and each node advertises its
own `tag:<hostname>` (`tag:cellar`, `tag:ward`, `tag:scribe`) so the tailnet ACL
can grant per-host access instead of trusting every peer. That tag must exist in
the tailnet policy before a key for it can be issued — this is done in the
Tailscale admin console, not in this repo.

Every host expects a pre-authorized, single-use auth key at
`/var/lib/secrets/tailscale-authkey`, installed the same way as scribe's (see
below):

```sh
sudo install -Dm600 /dev/stdin /var/lib/secrets/tailscale-authkey <<< 'tskey-auth-...'
```

## scribe

`scribe` is the local hardware edge for the todo system hosted on loge. It owns
two USB devices and exposes them to loge over Tailscale. Nothing it runs is
reachable from the internet, and the home router needs no port forward.

### Hardware

- Raspberry Pi 3 Model B+, booting from SD (no bootloader EEPROM, unlike the Pi 4s)
- Epson TM-T20III receipt printer (`C31CH51001`), **USB** — this SKU is USB +
  serial, it has no Ethernet interface
- Brother ADS-1200 document scanner, USB

Wiring: both devices plug into the Pi's USB-A ports. The 3B+ shares roughly
1.2 A across all four ports, and the TM-T20III draws hard while the thermal head
fires. If the scanner resets or the printer stalls mid-receipt under simultaneous
use, move both devices behind a **powered** USB hub. Nothing in the config needs
to change for that — the udev rule matches on the device, not the port.

### First boot

1. Build and flash: `nix build .#scribe`, then write
   `result/sd-image/scribe-pi.img.zst` to the card.
2. Boot on Ethernet. `scribe` takes a DHCP lease — unlike `cellar` and `ward` it
   has no static address, because the 3B+ Ethernet is a USB device (`lan78xx`)
   and does not get the predictable `end0` name the Pi 4s have. Reach it at
   `scribe.local` via mDNS.
3. Log in as `pi` and install the two runtime secrets (see below).
4. `sudo systemctl restart tailscaled-autoconnect` and confirm with
   `tailscale status`.

### Secrets

Both live outside Git and outside the Nix store, under `/var/lib/secrets`,
matching the convention `cellar` already uses for its WireGuard config. Create
them with mode `0600`, owned by root:

```sh
# Tailscale: a pre-authorized, tagged, single-use auth key
sudo install -Dm600 /dev/stdin /var/lib/secrets/tailscale-authkey <<< 'tskey-auth-...'

# Shared bearer token for the ESC/POS bridge; loge needs the same value
sudo install -Dm600 /dev/stdin /var/lib/secrets/receipt-printer-token \
  <<< "$(head -c 32 /dev/urandom | base64)"
```

The print token is handed to the bridge by systemd `LoadCredential`, so it never
appears in the unit file, the Nix store, or the process environment of anything
else. The bridge refuses to start if the token is missing or shorter than 16
bytes. If the Tailscale key is absent, `tailscaled` still runs and you can bring
the node up by hand with `tailscale up`; only the autoconnect unit fails, and it
says so in the journal.

### Printing

The printer is driven through `usblp` as a character device at `/dev/escpos0`,
with an authenticated ESC/POS bridge in front of it. There is **no CUPS queue**,
and that is forced rather than a shortcut — three independent reasons:

- Epson ships no aarch64 CUPS driver for the TM-T20III, so any queue here would
  have to be a raw one.
- CUPS cannot drive a raw queue over a `file://` device at all. From
  `cups-files.conf(5)` as shipped: *"File devices cannot be used with 'raw'
  print queues - a PPD file is required."*
- `services.printing.enable` sets `boot.blacklistedKernelModules = [ "usblp" ]`,
  because the CUPS `usb` backend claims the device through libusb instead. CUPS
  and `/dev/escpos0` are mutually exclusive.

Nothing is lost: ESC/POS *is* this printer's native language, so a spooler was
only ever going to be a pass-through. Ad-hoc printing is
`cat receipt.bin > /dev/escpos0`, or a curl at the bridge.

`services.ipp-usb` (needed for the scanner) turns CUPS on by default, which would
silently reintroduce the `usblp` blacklist and break every print job. An
assertion in `modules/receipt-printer.nix` fails the build if `usblp` ever ends up
blacklisted, so this cannot regress quietly.

The bridge (`escpos-bridge.service`, port 9110) is bearer-token authenticated and
published on `tailscale0` only. It passes raw bytes straight through, so QR
codes, formatting, cuts and status commands stay available to whatever renders
receipts on loge; this host deliberately knows nothing about todos. Port 9100 is
not used anywhere — there is no unauthenticated JetDirect listener.

| Method | Path | Purpose |
| --- | --- | --- |
| `GET` | `/health` | Printer presence and last job result. Unauthenticated on purpose, so loge can tell "scribe is down" from "printer unplugged". |
| `POST` | `/print/raw` | Body is written to the printer byte for byte. |
| `POST` | `/print/text` | Body is UTF-8 text; the bridge adds init, feed and a partial cut, and encodes to CP437. |
| `POST` | `/print/test` | Prints a clearly marked test receipt. |

The listener is dual-stack, because MagicDNS hands out both an A and an AAAA
record for `scribe`. Bodies must use `Content-Length`; chunked requests are
rejected rather than silently printing an empty receipt. Jobs are capped at
1 MiB. Concurrent jobs are ordered by an in-process lock, and `usblp` refuses a
second opener with `EBUSY`, which surfaces as a 502.

```sh
curl -H "Authorization: Bearer $TOKEN" -X POST http://scribe:9110/print/test
curl -H "Authorization: Bearer $TOKEN" -X POST --data-binary @receipt.bin \
  http://scribe:9110/print/raw
```

### Scanning

`ipp-usb` presents the scanner as a local eSCL device and `sane-airscan` picks it
up. **This is the only viable path on aarch64** — see the driver note below.

```sh
scribe-scan-list   # ipp-usb endpoints + scanimage -L
scribe-scan        # capture the ADF into /var/lib/scribe/scans/<timestamp>/
```

`scribe-scan` writes pages to a staging directory and moves the finished run into
the spool in a single rename, so loge can never collect a half-written batch.
Pages are 300 dpi colour PNGs. Set `SCRIBE_SCANNER` to pin a specific SANE device
if a second scanner ever appears.

No `--source` is passed by default. `sane-airscan` spells its sources `Flatbed`
and `ADF Duplex` — a bare `ADF` is not a valid value and fails the option set
with `SANE_STATUS_INVAL`. The ADS-1200 is sheet-fed, so its default source is
already the feeder; run `scanimage -A` against the real unit and set
`SCRIBE_SCAN_SOURCE` if it needs pinning.

The spool is `/var/lib/scribe/scans`, mode `2770`, owned `pi:scanner`. loge
collects from it over SSH on the tailnet and does the OCR and interpretation;
`scribe` deliberately does neither. `saned` is disabled — the scanner is not
exposed as a network scanner.

#### Driver note: Brother ADS-1200 on aarch64

Brother's SANE backends cannot run on this board. `brscan5` and `brscan4` in
nixpkgs are repackaged closed-source binaries and both declare
`platforms = [ "i686-linux" "x86_64-linux" ]`; the derivation fetches only
`.i386.deb` and `.amd64.deb` and throws `Unsupported system` for
`aarch64-linux`. Brother publishes no ARM64 build. Verified against this flake's
nixpkgs:

```console
$ nix eval --json .#nixosConfigurations.ward.pkgs.brscan5.meta.platforms
["i686-linux","x86_64-linux"]
```

So the configuration uses the driverless route instead: `ipp-usb` + `sane-airscan`,
both of which build on aarch64. The ADS-1200 is documented by Brother as
supporting driverless scanning, but **this has not been confirmed against the
physical unit** — see the hardware test list below. If `scribe-scan-list` finds
nothing, the fallbacks in order are: run the scanner from an x86 host with
`brscan5`; or package the driver for ARM if Brother ever ships one.

### Recovery

- **Nothing prints.** `scribe-print-test` writes a receipt straight to
  `/dev/escpos0`, bypassing the bridge — it isolates the USB path. Then
  `scribe-print-bridge-test` (needs root, to read the token) exercises the full
  authenticated path.
- **Printer node missing.** `ls -l /dev/escpos0`; `lsmod | grep usblp`;
  `lsusb | grep -i epson`. If `usblp` is not loaded, check that nothing has
  turned CUPS back on. The
  udev rule matches Epson's vendor ID `04b8` plus the `usblp` character device,
  not a product ID, so it survives a printer swap within the TM series.
- **Check the services.** `systemctl status escpos-bridge ipp-usb tailscaled`,
  `journalctl -u escpos-bridge -b`. The bridge logs every job, rejection and
  disconnect. It deliberately keeps running when the printer is unplugged so
  `/health` stays answerable.
- **Link down.** `tailscale status`; `journalctl -u tailscaled -b`. `tailscaled`
  restarts on failure every 5s.
- Logs are persistent across reboots, capped at 200 MB so the SD card cannot
  fill.

### Hardware tests still outstanding

None of the following can be verified without the physical Pi, printer and
scanner; everything above was checked by evaluation, by unit-testing the bridge
against a stub device, or by inspecting the generated configuration.

1. The image boots on a 3B+ and Ethernet comes up under DHCP.
2. `/dev/escpos0` appears when the TM-T20III is plugged in — confirms the
   vendor-ID udev match and that `usblp` binds rather than something else.
3. `scribe-print-test` produces a legible receipt and cuts it.
4. `scribe-print-bridge-test` prints, and `/health` reports the job.
5. `scribe-scan-list` detects the ADS-1200 through `ipp-usb`/`sane-airscan`.
   **This is the one genuine unknown** — if it fails, the driver note above
   applies.
6. `scribe-scan` captures a multi-page ADF batch, and `scanimage -A` confirms
   whether the default source is the feeder or `SCRIBE_SCAN_SOURCE` is needed.
7. `lsmod | grep usblp` shows the module loaded (the assertion guards the
   config, but only the board proves the module binds this printer).
8. Both services come back cleanly after `reboot`, and after unplugging and
   replugging each device.
9. Both devices work simultaneously on bus power; if not, add a powered hub.
