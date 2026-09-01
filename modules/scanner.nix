{ pkgs, ... }:
let
  spool = "/var/lib/scribe/scans";
  incoming = "/var/lib/scribe/scans.incoming";

  # List whatever SANE can actually see. This is the first thing to run when
  # triaging the scanner, because the ADS-1200 is only reachable at all if it
  # speaks eSCL over ipp-usb (see README for the driver situation).
  scanList = pkgs.writeShellApplication {
    name = "scribe-scan-list";
    runtimeInputs = [ pkgs.sane-backends pkgs.curl ];
    text = ''
      echo "--- ipp-usb HTTP endpoints ---"
      curl -fsS http://127.0.0.1:60000/ 2>/dev/null || \
        echo "(ipp-usb is not answering on 127.0.0.1:60000)"
      echo
      echo "--- scanimage -L ---"
      scanimage -L
    '';
  };

  # Capture a batch from the ADF into the spool. Pages are written to a
  # staging directory first and the finished run is moved into place in one
  # rename, so loge can never collect a half-written batch.
  scan = pkgs.writeShellApplication {
    name = "scribe-scan";
    runtimeInputs = [ pkgs.sane-backends pkgs.coreutils ];
    text = ''
      run="$(date -u +%Y%m%dT%H%M%SZ)-$$"
      stage="${incoming}/$run"
      dest="${spool}/$run"

      mkdir -p "$stage"
      trap 'rm -rf "$stage"' EXIT

      # SCRIBE_SCANNER pins a specific SANE device; without it we let SANE
      # pick, which is correct while the ADS-1200 is the only scanner.
      args=()
      if [ -n "''${SCRIBE_SCANNER:-}" ]; then
        args+=(--device-name "$SCRIBE_SCANNER")
      fi
      # No --source by default. sane-airscan spells its sources "Flatbed" and
      # "ADF Duplex"; a bare "ADF" is not a valid value and would fail the
      # option set with SANE_STATUS_INVAL. The ADS-1200 is sheet-fed, so its
      # default source is already the feeder. Run `scanimage -A` against the
      # real unit and set SCRIBE_SCAN_SOURCE if it needs pinning.
      if [ -n "''${SCRIBE_SCAN_SOURCE:-}" ]; then
        args+=(--source "$SCRIBE_SCAN_SOURCE")
      fi

      echo "scribe-scan: starting run $run"
      # --batch keeps pulling pages until the ADF is empty; exit status 7
      # (SANE_STATUS_NO_DOCS) is the normal end of a batch, not a failure.
      rc=0
      scanimage "''${args[@]}" \
        --format=png \
        --batch="$stage/page-%03d.png" \
        --resolution 300 \
        --mode Color || rc=$?

      if [ "$rc" -ne 0 ] && [ "$rc" -ne 7 ]; then
        echo "scribe-scan: scanimage failed with status $rc" >&2
        exit "$rc"
      fi

      pages="$(find "$stage" -name 'page-*.png' | wc -l)"
      if [ "$pages" -eq 0 ]; then
        echo "scribe-scan: no pages captured; is the ADF loaded?" >&2
        exit 1
      fi

      mv "$stage" "$dest"
      trap - EXIT
      echo "scribe-scan: captured $pages page(s) into $dest"
    '';
  };
in
{
  # Driverless scanning. ipp-usb presents an IPP-over-USB device as a local
  # network scanner and pulls in sane-airscan, which is the only path that
  # works on aarch64: Brother's brscan5 blob is x86-only (see README).
  services.ipp-usb.enable = true;

  hardware.sane = {
    enable = true;
    extraBackends = [ pkgs.sane-airscan ];
  };

  # saned is left off deliberately: the scanner must not be reachable as a
  # network scanner. loge triggers scans over SSH on the tailnet instead.
  services.saned.enable = false;

  systemd.tmpfiles.rules = [
    "d /var/lib/scribe 0755 root root - -"
    # setgid so every captured batch stays group-readable by scanner members
    # regardless of who triggered the scan.
    "d ${spool} 2770 pi scanner - -"
    "d ${incoming} 2770 pi scanner - -"
  ];

  users.users.pi.extraGroups = [ "scanner" "lp" ];

  environment.systemPackages = [ scan scanList ];
}
