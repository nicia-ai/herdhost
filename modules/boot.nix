{ config, lib, pkgs, modulesPath, ... }:
let
  isX86 = pkgs.stdenv.hostPlatform.isx86_64;
  serialUnit = toString config.herdhost.grubSerialUnit;
in
{
  # Storage and network drivers for any cloud VM or dedicated server, so hosts
  # need no generated hardware configuration.
  imports = [ (modulesPath + "/profiles/all-hardware.nix") ];

  hardware.enableRedistributableFirmware = true;
  hardware.cpu.intel.updateMicrocode = isX86;
  hardware.cpu.amd.updateMicrocode = isX86;

  disko.devices.disk.main = {
    type = "disk";
    device = config.herdhost.disk;
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "1G";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      }
      // lib.optionalAttrs isX86 {
        BOOT = {
          size = "1M";
          type = "EF02"; # GRUB core image for BIOS boot; disko points GRUB at this disk
        };
      };
    };
  };

  # Boots under both BIOS and UEFI. The removable path is needed because the
  # kexec installer cannot write EFI variables.
  boot.loader.grub = {
    enable = true;
    efiSupport = true;
    efiInstallAsRemovable = true;
    device = lib.mkIf (!isX86) "nodev";
    # GRUB's default gfxpayload=keep hangs on some OVH servers' UEFI.
    gfxpayloadEfi = "text";
    extraConfig = ''
      serial --unit=${serialUnit} --speed=115200 --word=8 --parity=no --stop=1
      terminal_input --append serial
      terminal_output --append serial
    '';
  };

  boot.kernelParams = [
    "console=tty0"
    "console=ttyS0,115200n8"
    "console=ttyS1,115200n8"
    "nomodeset" # pairs with gfxpayloadEfi above
  ];

  # No account has a password, so an emergency shell could not be entered. Keep
  # booting degraded instead, so the host stays reachable over SSH.
  boot.initrd.systemd.emergencyAccess = true;
  systemd.enableEmergencyMode = false;
}
