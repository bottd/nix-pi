{ pkgs, ... }:
{
  imports = [ ./pi-common.nix ];

  boot = {
    initrd.availableKernelModules = [ "usbhid" "usb_storage" "vc4" "pcie_brcmstb" ];
  };

  hardware.deviceTree.filter = "*rpi-4-*.dtb";

  environment.systemPackages = [ pkgs.raspberrypi-eeprom ];

  system.stateVersion = "25.05";
}
