{ pkgs, config, modulesPath, ... }:
{
  imports = [
    "${modulesPath}/installer/sd-card/sd-image-aarch64.nix"
  ];

  fileSystems = {
    "/" = { device = "/dev/disk/by-label/NIXOS_SD"; fsType = "ext4"; };
    "/boot/firmware" = { device = "/dev/disk/by-label/FIRMWARE"; fsType = "vfat"; };
  };

  boot = {
    tmp.cleanOnBoot = true;
    # The 3B+ hangs everything off the USB controller: the LAN7515 ethernet
    # (lan78xx) as well as the printer and scanner. There is no PCIe bridge,
    # so pcie_brcmstb is deliberately absent compared to pi4-hardware.nix.
    initrd.availableKernelModules = [ "usbhid" "usb_storage" "lan78xx" ];
    # usblp exposes the receipt printer as a character device, which is what
    # both the ESC/POS bridge and the CUPS file backend write to.
    kernelModules = [ "usblp" ];
  };

  hardware = {
    deviceTree = {
      enable = true;
      filter = "*rpi-3-*.dtb";
    };
    enableRedistributableFirmware = true;
  };

  powerManagement.cpuFreqGovernor = "ondemand";

  # Only 1 GB of RAM on this board, and swapping to the SD card wears it out,
  # so give zram a larger share than the Pi 4s need.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  image.fileName = "${config.networking.hostName}-pi.img";

  # No raspberrypi-eeprom here: the 3B+ boots from SD and has no bootloader
  # EEPROM to manage.
  environment.systemPackages = with pkgs; [
    neovim
    git
    curl
    htop
    libraspberrypi
  ];

  system.stateVersion = "25.11";
}
