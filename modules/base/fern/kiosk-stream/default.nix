{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.modules.kiosk-stream;
in
{
  options.modules.kiosk-stream = {
    enable = lib.mkEnableOption "headless Chromium kiosk, captured and streamed to the rack panel host";

    url = lib.mkOption {
      type = lib.types.str;
      default = "https://glance.qazer.org";
      description = "Page the kiosk renders.";
    };

    resolution = lib.mkOption {
      type = lib.types.str;
      default = "1280x720";
      description = "Virtual display and capture resolution (WxH), matching the panel.";
    };

    fps = lib.mkOption {
      type = lib.types.int;
      default = 30;
      description = "Capture framerate.";
    };

    bitrate = lib.mkOption {
      type = lib.types.str;
      default = "8M";
      description = "H.264 bitrate target (VAAPI CBR encode).";
    };

    streamPort = lib.mkOption {
      type = lib.types.port;
      default = 5000;
      description = "TCP port the stream is served on. The receiver (lily) connects to fern; fern never initiates.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "kiosk";
      description = "Unprivileged user the display, browser and capture run as.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.${cfg.user} = {
      isNormalUser = true;
      home = "/var/lib/kiosk";
      description = "Chromium kiosk user";
    };

    # VAAPI hardware encoding: libva loads the radeonsi driver from /run/opengl-driver.
    hardware.graphics = {
      enable = true;
      extraPackages = [ pkgs.libva ];
    };

    systemd.services.xvfb-kiosk = {
      description = "Virtual X display for the kiosk browser";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-user-sessions.service" ];
      serviceConfig = {
        User = cfg.user;
        ExecStart = "${pkgs.xvfb}/bin/Xvfb :0 -screen 0 ${cfg.resolution}x24 -nolisten tcp";
        Restart = "always";
        RestartSec = "2s";
      };
    };

    systemd.services.kiosk-chromium = {
      description = "Headless Chromium kiosk on the virtual display";
      after = [ "xvfb-kiosk.service" ];
      requires = [ "xvfb-kiosk.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = cfg.user;
        StateDirectory = "kiosk";
        Environment = [
          "DISPLAY=:0"
          "HOME=/var/lib/kiosk"
        ];
        ExecStart = "${pkgs.ungoogled-chromium}/bin/chromium --kiosk --no-first-run --no-default-browser-check --password-store=basic --ozone-platform=x11 --user-data-dir=/var/lib/kiosk --window-position=0,0 --window-size=${lib.replaceStrings ["x"] [","] cfg.resolution} --force-device-scale-factor=1 ${cfg.url}";
        Restart = "always";
        RestartSec = "3s";
      };
    };

    systemd.services.kiosk-stream = {
      description = "Capture the kiosk display and stream H.264/MPEG-TS to the panel host";
      after = [
        "kiosk-chromium.service"
        "network-online.target"
      ];
      requires = [ "xvfb-kiosk.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        User = cfg.user;
        Environment = [ "DISPLAY=:0" "LD_LIBRARY_PATH=/run/opengl-driver/lib" ];
        ExecStart = "${pkgs.ffmpeg-full}/bin/ffmpeg -loglevel warning -f x11grab -framerate ${toString cfg.fps} -video_size ${cfg.resolution} -draw_mouse 0 -i :0 -vaapi_device /dev/dri/renderD128 -vf format=nv12,hwupload=extra_hw_frames=10 -c:v h264_vaapi -profile:v 77 -rc_mode CBR -b:v ${cfg.bitrate} -bufsize ${cfg.bitrate} -g 30 -f mpegts tcp://0.0.0.0:${toString cfg.streamPort}?listen=1&listen_timeout=-1";
        Restart = "always";
        RestartSec = "3s";
      };
    };
  };
}