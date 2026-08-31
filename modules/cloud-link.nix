{ config, ... }:
{
  # Tailnet client, shared across all hosts.
  #
  # Tailscale is used strictly as an outbound client: tailscaled dials out to
  # the control plane and to peers, so the home router needs no inbound port
  # forward and no service is ever reachable from the internet through it.
  # Services meant for the tailnet are published on tailscale0 only (e.g.
  # scribe's receipt-printer.nix), never on end0/eth0 or the WAN.
  services.tailscale = {
    enable = true;
    # Opens tailscaled's UDP port so peers can negotiate a direct connection
    # instead of relaying through DERP. This is a LAN-side hole punch, not a
    # WAN exposure.
    openFirewall = true;
    # "client" also relaxes reverse-path filtering, which tailscaled needs in
    # order to accept traffic arriving on the tunnel interface.
    useRoutingFeatures = "client";

    # Runtime secret. Kept out of Git and out of the Nix store: place a
    # single-use, pre-authorized, tagged auth key here before first boot.
    # Follows the same /var/lib/secrets convention as cellar's nixarr wgConf.
    #
    #   install -Dm600 /dev/stdin /var/lib/secrets/tailscale-authkey <<< 'tskey-auth-...'
    #
    # If the file is absent, tailscaled still starts and the node can be
    # brought up by hand with `tailscale up`; only the autoconnect unit fails,
    # and it says so in the journal.
    authKeyFile = "/var/lib/secrets/tailscale-authkey";

    extraUpFlags = [
      # These hosts are appliances: they should never accept routes or DNS
      # from the tailnet, and never act as an exit node.
      "--accept-routes=false"
      # ward is the LAN's own DNS server (AdGuard on port 53); accepting
      # MagicDNS there would let the tailnet rewrite ward's resolv.conf with
      # a resolver that is itself ward, which is circular. Keep this false
      # everywhere for consistency.
      "--accept-dns=false"
      # Tag the node (tag:<hostname>) so the tailnet ACL can grant per-host
      # access instead of trusting every peer. The tag must exist in the
      # tailnet policy before a key for it can be issued.
      "--advertise-tags=tag:${config.networking.hostName}"
    ];
  };

  # Keep the tunnel observable: a flapping link should be obvious in the
  # journal rather than silently degrading into "the tailnet peer is
  # unreachable" with no clue why.
  systemd.services.tailscaled = {
    serviceConfig.Restart = "always";
    serviceConfig.RestartSec = "5s";
  };
}
