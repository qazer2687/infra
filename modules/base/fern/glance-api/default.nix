{
  lib,
  pkgs,
  config,
  ...
}: {
  options.modules.glance-api.enable = lib.mkEnableOption "";

  config = lib.mkIf config.modules.glance-api.enable {
    # Status API for the Glance rack dashboard. Runs as root on the host so it
    # can read the k3s kubeconfig (kubectl) and host hwmon/procfs. Exposed to
    # the tailnet/LAN only via the firewall (8787/tcp) and a selectorless
    # Endpoints object in the manifests repo (status-api.qazer.org).
    systemd.services.fern-status-api = {
      description = "Fern status API for the Glance rack dashboard";
      after = [
        "network-online.target"
        "k3s.service"
      ];
      wants = ["network-online.target"];
      wantedBy = ["multi-user.target"];
      path = [
        pkgs.kubectl
        pkgs.systemd
        pkgs.util-linux
      ];
      serviceConfig = {
        ExecStart = "${pkgs.fern-status-api}/bin/fern-status-api";
        Restart = "always";
        RestartSec = "3s";
        User = "root";
        Environment = [
          "KUBECONFIG=/etc/rancher/k3s/k3s.yaml"
          "STATUS_API_ADDR=:8787"
          # QTH (south of Cambridge) and the compass bearing the rack screen
          # faces — screen-up equals this bearing.
          "STATUS_API_LAT=50.967941"
          "STATUS_API_LON=0.085831"
          "STATUS_API_AZIMUTH=207"
          "STATUS_API_RANGE_NM=150"
        ];
      };
    };
  };
}