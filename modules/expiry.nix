{ config, lib, pkgs, ... }:
let
  inherit (config.herdhost) expiresAt;
in
lib.mkIf (expiresAt != null) {
  # A service rather than a calendar timer: a timer whose time passed while the
  # host was down never fires, and an expired host must not stay up.
  systemd.services.herdhost-expiry = {
    description = "Power off at the host's expiry time";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Restart = "on-failure";
    script = ''
      remaining=$(( ${toString expiresAt} - $(${pkgs.coreutils}/bin/date +%s) ))
      if [ "$remaining" -gt 0 ]; then
        ${pkgs.coreutils}/bin/sleep "$remaining"
      fi
      ${pkgs.systemd}/bin/systemctl poweroff
    '';
  };
}
