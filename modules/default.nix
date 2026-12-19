{ lib, ... }:
{
  imports = [
    ./base.nix
    ./boot.nix
    ./development-tools.nix
    ./harnesses.nix
  ];

  options.herdhost = {
    disk = lib.mkOption {
      type = lib.types.strMatching "/dev/.+";
      description = "Disk NixOS is installed on. It is erased when the host is provisioned.";
    };

    authorizedKeys = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.nonEmptyStr;
      description = "SSH public keys that may log in as `agent` and `admin`.";
    };

    publicSsh = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Accept SSH on every interface. When false, only over Tailscale.";
    };

    grubSerialUnit = lib.mkOption {
      type = lib.types.enum [ 0 1 ];
      default = 0;
      description = "Serial port GRUB uses: 0 on EC2 and most VPSes, 1 for OVH Serial-over-LAN.";
    };

    deniedCommands = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [
        "npm publish"
        "pnpm publish"
        "yarn publish"
        "wrangler deploy"
        "cf deploy"
        "terraform apply"
      ];
      description = "Irreversible commands that every harness refuses to run.";
    };
  };
}
