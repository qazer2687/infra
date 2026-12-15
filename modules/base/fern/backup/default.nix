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

    # Hetzner Storage Box (u753441) host keys, verified against Hetzner's
    # published fingerprints (docs: Storage Box Overview, "SSH host keys").
    programs.ssh.knownHosts."storagebox-23-ed25519" = {
      hostNames = ["[u753441.your-storagebox.de]:23"];
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIICf9svRenC/PLKIL9nk6K/pxQgoiFC41wTNvoIncOxs";
    };

    programs.ssh.knownHosts."storagebox-23-ecdsa" = {
      hostNames = ["[u753441.your-storagebox.de]:23"];
      publicKey = "ecdsa-sha2-nistp521 AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBAGK0po6usux4Qv2d8zKZN1dDvbWjxKkGsx7XwFdSUCnF19Q8psHEUWR7C/LtSQ5crU/g+tQVRBtSgoUcE8T+FWp5wBxKvWG2X9gD+s9/4zRmDeSJR77W6gSA/+hpOZoSE+4KgNdnbYSNtbZH/dN74EG7GLb/gcIpbUUzPNXpfKl7mQitw==";
    };

    programs.ssh.knownHosts."storagebox-23-rsa" = {
      hostNames = ["[u753441.your-storagebox.de]:23"];
      publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA5EB5p/5Hp3hGW1oHok+PIOH9Pbn7cnUiGmUEBrCVjnAw+HrKyN8bYVV0dIGllswYXwkG/+bgiBlE6IVIBAq+JwVWu1Sss3KarHY3OvFJUXZoZyRRg/Gc/+LRCE7lyKpwWQ70dbelGRyyJFH36eNv6ySXoUYtGkwlU5IVaHPApOxe4LHPZa/qhSRbPo2hwoh0orCtgejRebNtW5nlx00DNFgsvn8Svz2cIYLxsPVzKgUxs8Zxsxgn+Q/UvR7uq4AbAhyBMLxv7DjJ1pc7PJocuTno2Rw9uMZi1gkjbnmiOh6TTXIEWbnroyIhwc8555uto9melEUmWNQ+C+PwAK+MPw==";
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

    sops.secrets."storagebox-key" = {
      sopsFile = ../../../../secrets/default.yaml;
      key = "backup/storagebox-key";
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
