# Custom packages, that can be defined similarly to ones from nixpkgs
# You can build them using 'nix build .#example'
pkgs: {
  fern-status-api = pkgs.callPackage ./fern-status-api { };
}
