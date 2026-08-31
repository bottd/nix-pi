_:
{
  imports = [ ./pi-common.nix ];

  boot = {
    # The 3B+ hangs everything off the USB controller: the LAN7515 ethernet
    # (lan78xx) as well as the printer and scanner. There is no PCIe bridge,
    # so pcie_brcmstb is deliberately absent compared to pi4-hardware.nix.
    initrd.availableKernelModules = [ "usbhid" "usb_storage" "lan78xx" ];
  };

  hardware = {
    deviceTree.filter = "*rpi-3-*.dtb";
    enableRedistributableFirmware = true;
  };

  # Only 1 GB of RAM on this board, and swapping to the SD card wears it out,
  # so give zram a larger share than the Pi 4s need.
  zramSwap.memoryPercent = 50;

  # No raspberrypi-eeprom here: the 3B+ boots from SD and has no bootloader
  # EEPROM to manage.

  system.stateVersion = "25.11";
}
