{ config, lib, pkgs, ... }:
let
  inherit (config.herdhost) idleMinutes;
  locks = "${config.users.users.agent.home}/herdhost/locks";
in
lib.mkIf (idleMinutes != null) {
  # A client that vanished must not count as a session forever.
  services.openssh.settings = {
    ClientAliveInterval = 60;
    ClientAliveCountMax = 5;
  };

  systemd.services.herdhost-idle = {
    description = "Power off when no job and no SSH session needs this host";
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Restart = "on-failure";
    path = [ pkgs.coreutils pkgs.gnugrep pkgs.iproute2 pkgs.systemd pkgs.util-linux ];
    script = ''
      # job-runner.sh holds one of these locks from start to end of a job.
      busy() {
        ss -Htn state established "( sport = :ssh )" | grep -q . && return 0
        for lock in ${locks}/*; do
          [ -e "$lock" ] || continue
          flock --nonblock "$lock" true || return 0
        done
        return 1
      }
      idle=0
      while [ "$idle" -lt ${toString idleMinutes} ]; do
        sleep 60
        if busy; then idle=0; else idle=$((idle + 1)); fi
      done
      systemctl poweroff
    '';
  };
}
