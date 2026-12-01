{
  lib,
  config,
  pkgs,
  inputs,
  ...
}: {
  options.modules.nfs.enable = lib.mkEnableOption "";

  config = lib.mkIf config.modules.nfs.enable {
    services.nfs.server = {
      enable = true;
      exports = ''
        /mnt/storage 100.64.0.0/10(rw,sync,no_subtree_check,no_root_squash) fd7a:115c:a1e0::/48(rw,sync,no_subtree_check,no_root_squash) 10.42.0.0/16(rw,sync,no_subtree_check,no_root_squash,insecure)
      '';
    };
    services.nfs.settings.nfsd = {
      vers3 = false;
      vers4 = true;
    };

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 2049 ];
  };
}
