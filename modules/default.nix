{ lib, ... }:
{
  imports = [
    ./base.nix
    ./boot.nix
    ./development-tools.nix
    ./expiry.nix
    ./harnesses.nix
    ./idle.nix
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

    extraAgentKeys = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      description = "Further SSH public keys that may log in as `agent` only, such as another host's agent.";
    };

    harnesses = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Install the coding harnesses. Workers that only run jobs leave them out.";
    };

    expiresAt = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 1798000000;
      description = ''
        Unix time at which the host powers off, also after a reboot past it. On EC2
        instances launched by `herdhost pool`, powering off terminates them.
      '';
    };

    idleMinutes = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 30;
      description = ''
        Power off after this many minutes with no `herdhost job` and no SSH
        session. On workers made with `herdhost pool up --keep`, powering off
        stops them and keeps the disk.
      '';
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
