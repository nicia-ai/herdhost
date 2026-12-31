{ config, lib, pkgs, ... }:
let
  cfg = config.herdhost;
in
{
  users.mutableUsers = false;

  # Owns the machine: sudo and deploys.
  users.users.admin = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = cfg.authorizedKeys;
  };

  # Runs the coding harnesses. Separate from `admin` so a misbehaving session
  # never has sudo.
  users.users.agent = {
    isNormalUser = true;
    uid = 1000;
    linger = true;
    openssh.authorizedKeys.keys = cfg.authorizedKeys ++ cfg.extraAgentKeys;
  };

  security.sudo.wheelNeedsPassword = false;

  services.openssh = {
    enable = true;
    openFirewall = cfg.publicSsh;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # SSH preserves the client's TERM value (e.g. xterm-ghostty).
  environment.systemPackages = [ pkgs.ghostty.terminfo ];

  # Run prebuilt Linux binaries downloaded by npm and uv (workerd, esbuild, ...).
  programs.nix-ld.enable = true;

  # Rootless, so `agent` never joins a root-equivalent docker group.
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    extraPackages = [ pkgs.docker-compose ];
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    trusted-users = [ "root" "admin" ];
    # Prebuilt harnesses from llm-agents.nix; without it they compile on the host.
    substituters = [ "https://cache.numtide.com" ];
    trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };

  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  system.stateVersion = lib.mkDefault "26.11";
}
