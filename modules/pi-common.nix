{ pkgs, config, modulesPath, ... }:
{
  imports = [
    "${modulesPath}/installer/sd-card/sd-image-aarch64.nix"
  ];

  fileSystems = {
    "/" = { device = "/dev/disk/by-label/NIXOS_SD"; fsType = "ext4"; };
    "/boot/firmware" = { device = "/dev/disk/by-label/FIRMWARE"; fsType = "vfat"; };
  };

  boot.tmp.cleanOnBoot = true;

  hardware.deviceTree.enable = true;

  powerManagement.cpuFreqGovernor = "ondemand";

  zramSwap.enable = true;

  image.fileName = "${config.networking.hostName}-pi.img";

  environment.systemPackages = with pkgs; [
    neovim
    git
    curl
    htop
    libraspberrypi
  ];
}
