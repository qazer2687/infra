{
  lib,
  pkgs,
  config,
  ...
}: let
  backupScript = pkgs.writeShellScript "fern-backup" (builtins.readFile ./backup.sh);
  retentionScript = pkgs.writeShellScript "fern-retention" (builtins.readFile ./retention.sh);
  checkScript = pkgs.writeShellScript "fern-restic-check" (builtins.readFile ./check.sh);
  commonPath = [
    pkgs.bash
    pkgs.coreutils
    pkgs.findutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.jq
    pkgs.curl
    pkgs.openssh
    pkgs.restic
    pkgs.systemd
  ];
in {
  options.modules.backup.enable = lib.mkEnableOption "";

  config = lib.mkIf config.modules.backup.enable {
    environment.systemPackages = [pkgs.restic];

    programs.ssh.knownHosts."100.89.124.24" = {
      hostNames = ["100.89.124.24" "sage"];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPQqFBndbZZESb/C/To0968aduEEoJgOMRS2Jr+TFQTI";
    };

    sops.secrets."restic-password" = {
      sopsFile = ../../../../secrets/default.yaml;
      key = "restic/password";
      owner = "root";
      group = "root";
      mode = "0400";
    };

    sops.secrets."discord-webhook" = {
      sopsFile = ../../../../secrets/default.yaml;
      key = "alerts/discord-webhook";
      owner = "root";
      group = "root";
      mode = "0400";
    };

    systemd.services.fern-backup = {
      description = "Fern nightly backup";
      after = ["mnt-storage.mount" "network-online.target" "tailscaled.service"];
      wants = ["network-online.target" "tailscaled.service"];
      requires = ["mnt-storage.mount"];
      path = commonPath ++ [pkgs.kubectl pkgs.fluxcd pkgs.util-linux];
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = backupScript;
        ExecStartPost = "-${pkgs.systemd}/bin/systemctl start --no-block fern-retention.service";
        TimeoutStartSec = "3h 10m";
        TimeoutStopSec = "20m";
        Restart = "no";
      };
    };

    systemd.timers.fern-backup = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 07:00:00";
        Persistent = false;
      };
    };

    systemd.services.fern-retention = {
      description = "Fern restic retention";
      after = ["network-online.target" "tailscaled.service"];
      wants = ["network-online.target" "tailscaled.service"];
      path = commonPath;
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = retentionScript;
        Restart = "no";
      };
    };

    systemd.services.fern-restic-check = {
      description = "Fern monthly restic check";
      after = ["network-online.target" "tailscaled.service"];
      wants = ["network-online.target" "tailscaled.service"];
      path = commonPath;
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = checkScript;
        Restart = "no";
      };
    };

    systemd.timers.fern-restic-check = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "Sun *-*-01..07 15:00:00";
        Persistent = false;
      };
    };
  };
}
