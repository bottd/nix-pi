_:
{
  imports = [
    ../../modules/pi3-hardware.nix
    ../../modules/nix-settings.nix
    ../../modules/networking.nix
    ../../modules/users.nix
    ../../modules/cloud-link.nix
    ../../modules/receipt-printer.nix
    ../../modules/scanner.nix
  ];

  networking = {
    hostName = "scribe";
    # DHCP rather than the static addresses cellar and ward use. The 3B+
    # ethernet is a USB device (lan78xx), so it does not get the predictable
    # end0 name the Pi 4s have, and scribe is reached over the tailnet by
    # name anyway. On the LAN it is scribe.local via the mDNS setup in
    # modules/networking.nix.
    useDHCP = true;
  };

  time.timeZone = "America/Chicago";
  i18n.defaultLocale = "en_US.UTF-8";

  # The Pi has no RTC, so the clock is wrong on every boot until NTP settles.
  # Receipt timestamps and TLS to the Tailscale control plane both depend on
  # this being correct.
  services.timesyncd.enable = true;

  # Keep logs across reboots so that a printer or link failure that happened
  # overnight is still diagnosable, capped so the SD card does not fill.
  services.journald.extraConfig = ''
    Storage=persistent
    SystemMaxUse=200M
    SystemMaxFileSize=20M
  '';

  # SSH is reachable on the LAN and over the tailnet, never from the WAN
  # (no port forward exists). Root login is off. Password auth is still on
  # because it is the only way in on first boot; drop an SSH key in
  # users.users.pi.openssh.authorizedKeys.keys and set
  # PasswordAuthentication = false once you have verified key access.
  services.openssh.settings = {
    PermitRootLogin = "no";
    KbdInteractiveAuthentication = false;
  };
}
