{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.modules.kiosk;

  # Nightly display power control. The panel is factory-configured to cut its
  # power when it loses the HDMI signal, so cutting DPMS is what actually
  # switches the display off. Stopping the kiosk alone is NOT enough: the
  # kernel console (fbcon) takes the panel over and keeps emitting a signal
  # (the tty), so the panel never sees signal loss. Writing 4 to
  # /sys/class/graphics/fb0/blank flips the connector dpms to Off.
  # writeShellScriptBin (not writeShellScript): the Bin variant places the
  # script at $out/bin/<name>, which is what the ExecStart paths below expect.
  kioskDisplay = pkgs.writeShellScriptBin "kiosk-display" ''
    set -euo pipefail
    FB=/sys/class/graphics/fb0/blank

    cut() {
      systemctl stop kiosk.service
      echo 4 > "$FB"
    }

    restore() {
      echo 0 > "$FB"
      systemctl start kiosk.service
    }

    case "''${1:-sync}" in
      off) cut ;;
      on) restore ;;
      sync)
        h=$(date +%H)
        m=$(date +%M)
        minutes=$((10#$h * 60 + 10#$m))
        if (( minutes >= 60 && minutes < 600 )); then
          cut
        else
          restore
        fi
        ;;
      *)
        echo "usage: kiosk-display {off|on|sync}" >&2
        exit 2
        ;;
    esac
  '';
in
{
  options.modules.kiosk = {
    enable = lib.mkEnableOption "cage + Chromium Wayland kiosk driving the rack panel directly";

    url = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:8090/live";
      description = "Page the kiosk renders.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "kiosk";
      description = "Unprivileged user the compositor and browser run as.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${cfg.user} = {
      isNormalUser = true;
      home = "/var/lib/kiosk";
      description = "Rack panel kiosk user (cage + Chromium)";
      extraGroups = [ "seat" ];
    };

    # Seat management for cage. The kiosk runs outside any login session, so
    # libseat's logind and builtin (embedded seatd) backends cannot grant a
    # session — observed 2026-12-27: "Could not open tty0 ... Permission
    # denied" then "Timeout waiting session to become active" -> no DRM
    # session. The seatd daemon (root) owns the seat and opens the tty; the
    # kiosk user joins its group and cage's libseat connects via the socket.
    # Chromium stays sandboxed as the unprivileged kiosk user — no root, no
    # --no-sandbox.
    services.seatd.enable = true;

    # Mesa EGL/GBM stack for cage/wlroots on the Vega iGPU. No libva: the
    # VAAPI encode is gone with the streaming rig. (If in-browser video decode
    # ever needs VA-API, add pkgs.libva to extraPackages.)
    hardware.graphics = {
      enable = true;
    };

    # DRM master + render node for the compositor, and the ILITEK touch
    # digitizer (GeeekPi panel C1 -> USB-A) keyed on its stable VID/PID rather
    # than the fragile eventN path.
    services.udev.extraRules = lib.mkBefore ''
      # kiosk: DRM + render node access
      KERNEL=="card0", SUBSYSTEM=="drm", OWNER="${cfg.user}", GROUP="users", MODE="0660"
      KERNEL=="renderD128", SUBSYSTEM=="drm", OWNER="${cfg.user}", GROUP="users", MODE="0660"
      # ILITEK-TOUCH (rack panel): 222a:0001, hid-multitouch
      SUBSYSTEM=="input", ATTRS{idVendor}=="222a", ATTRS{idProduct}=="0001", OWNER="${cfg.user}", GROUP="input", MODE="0660"
    '';

    systemd.services.kiosk = {
      description = "Rack panel kiosk (cage + Chromium on Wayland)";
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "systemd-user-sessions.service"
        # Ordering only (not a hard requires): seatd is wantedBy multi-user
        # too; without this, a boot race can leave cage crash-looping until
        # the seatd socket appears. Restart=always self-heals regardless.
        "seatd.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = cfg.user;
        RuntimeDirectory = "kiosk";
        StateDirectory = "kiosk";
        Environment = [
          "HOME=/var/lib/kiosk"
          "XDG_RUNTIME_DIR=/run/kiosk"
        ];
        # App mode (--app=URL), not --kiosk: chromium 148 on Wayland ignores
        # --kiosk (observed 2026-12-27: browser window with tab strip, plus the
        # NTP "incorrect profile type" log spam). An app window has no tab bar
        # or omnibox by construction; cage makes it fullscreen, so the panel
        # gets a chromeless dashboard. Verified on the panel 2026-12-27.
        ExecStart = "${pkgs.cage}/bin/cage -- ${pkgs.ungoogled-chromium}/bin/chromium --ozone-platform=wayland --app=${cfg.url} --touch-events=enabled --no-first-run --no-default-browser-check --password-store=basic --user-data-dir=/var/lib/kiosk --force-device-scale-factor=1";
        Restart = "always";
        RestartSec = "3s";
      };
    };

    # Nightly schedule (ported from the lily rig, now repo-managed):
    # 01:00 off (stop kiosk + DPMS off -> panel loses signal -> powers off),
    # 10:00 on (DPMS on + start kiosk -> panel wakes), boot sync picks the
    # state from the clock so a reboot lands correctly (off window 01:00-10:00).
    systemd.services.kiosk-display-off = {
      description = "Rack panel: nightly display off (stop kiosk + cut HDMI so the panel loses signal)";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${kioskDisplay}/bin/kiosk-display off";
      };
    };

    systemd.timers.kiosk-display-off = {
      description = "Stop the kiosk daily at 01:00 local time (panel auto-offs on signal loss)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 01:00:00";
        Unit = "kiosk-display-off.service";
      };
    };

    systemd.services.kiosk-display-on = {
      description = "Rack panel: daily display on (restore HDMI + start kiosk)";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${kioskDisplay}/bin/kiosk-display on";
      };
    };

    systemd.timers.kiosk-display-on = {
      description = "Start the kiosk daily at 10:00 local time (panel wakes on signal)";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 10:00:00";
        Unit = "kiosk-display-on.service";
      };
    };

    systemd.services.kiosk-display-sync = {
      description = "Rack panel: sync display power state with the schedule at boot";
      after = [ "kiosk.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${kioskDisplay}/bin/kiosk-display sync";
      };
    };
  };
}