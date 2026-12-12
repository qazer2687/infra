{
  lib,
  buildGoModule,
}:

buildGoModule (finalAttrs: {
  pname = "fern-status-api";
  version = "0.1.0";

  src = ./.;

  # Stdlib only — no Go module dependencies.
  vendorHash = null;

  ldflags = [
    "-s"
    "-w"
  ];

  meta = with lib; {
    description = "Host and cluster status API for the Glance rack dashboard on fern";
    homepage = "https://status-api.qazer.org";
    platforms = platforms.linux;
    mainProgram = "fern-status-api";
  };
})