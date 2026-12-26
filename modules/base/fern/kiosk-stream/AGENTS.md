# Kiosk stream rig (fern → lily → rack panel)

> **Keep this file current.** It is the source of truth for the whole rig. Any change to the
> pipeline — fern module options, lily units, the nightly schedule, the display-cut mechanism,
> resolution, URL, or IPs — must update this file in the same change. Verify it against the live
> hosts (`ssh root@lily`, `ssh root@fern`) before trusting it.

## What / why

Interim setup for the rack touchscreen dashboard (GeeekPi/DeskPi 1280x720 HDMI panel). fern
renders ungoogled-chromium headlessly (Xvfb), captures it, encodes H.264/MPEG-TS, and streams it
over Tailscale to lily, which decodes and scans it out to the panel via KMS. This exists only
because the HDMI cable to connect the panel directly to fern isn't available yet. **When the cable
arrives, fern drives the panel directly via the cage module and this whole rig is removed.**

- Panel: 1280x720, factory-configured to cut its power when it loses the HDMI signal.
- fern: NixOS, tailnet `100.77.88.58` — stream sender.
- lily: Raspberry Pi 3B, DietPi (Debian 13 trixie, arm64), tailnet `100.77.77.75` — receiver +
  panel driver. Runs from flash storage, so it can die; this file is how it gets rebuilt.
- Touch: deferred. Dashboard content is out of scope — the kiosk renders whatever `url` points at
  (currently `http://127.0.0.1:8090/live`, the dashboard server running on fern itself); changing
  content doesn't require touching this rig.

## Pipeline at a glance

```
fern:  Xvfb :0 (1280x720x24)
         → ungoogled-chromium --kiosk  (http://127.0.0.1:8090/live)
         → ffmpeg x11grab (-draw_mouse 0, 30 fps)
         → VAAPI hardware encode (h264_vaapi, CBR, 1s keyframes) via /dev/dri/renderD128
         → MPEG-TS over TCP → listens on 0.0.0.0:5000 (lily connects to fern)
lily:  tcpclientsrc (→ fern:5000) → tsdemux(video_0_0100) → h264parse → v4l2h264dec (hardware)
         → videoconvert → kmssink (sync=false skip-vsync=true) → HDMI panel
```

**Transport is TCP, and the direction is lily → fern.** MPEG-TS over UDP was dropped
because the tailscale path reorders datagrams under real load: measured 2026-12-25 with a
playing video block, lily received ~407 datagrams/s with `RcvbufErrors` flat (no loss, no
buffer overflow) yet logged ~15 `CONTINUITY` errors/s — arrival-order inversions. The old
`pkt_size=1128` fix only removed IP fragmentation; its "0 errors" A/B ran on static content
at near-zero bitrate, so there were no packets to reorder. TCP hands lily an ordered, lossless
byte stream (the kernel TCP stack reassembles order regardless of what tailscale does to the
underlying packets), so tsdemux never sees a discontinuity. GStreamer has no TCP *server*
source, so fern listens (`tcp://0.0.0.0:5000?listen=1&listen_timeout=-1`) and lily's
`tcpclientsrc` connects to fern's tailnet address. When the receiver stops (nightly off),
ffmpeg loses its client, exits, and systemd restarts it into an idle listen — it reconnects
when lily comes back at 10:00.

## fern side (in this repo)

Module: `modules/base/fern/kiosk-stream/default.nix`. Enabled in `hosts/fern/default.nix`:

```nix
modules.kiosk-stream = {
  enable = true;
  url = "http://127.0.0.1:8090/live";
};
```

Options: `url` (module default `https://glance.qazer.org`, overridden on fern to
`http://127.0.0.1:8090/live` — the dashboard server runs on fern itself), `resolution` (`1280x720`), `fps` (`30`),
`bitrate` (`8M` — CBR target for the VAAPI encoder), `streamPort` (`5000` — the TCP port
fern listens on), `user` (`kiosk`). fern needs no knowledge of lily's address — lily
connects to fern. Three systemd services, all `Restart=always`: `xvfb-kiosk`,
`kiosk-chromium`, `kiosk-stream`.

**Stream encoding: VAAPI hardware encode (h264_vaapi), Main profile, CBR, 30 fps, 1s keyframes.** The Ryzen 2400G's Vega iGPU has a VCN encoder that handles H.264; mesa's radeonsi VAAPI driver exposes it (verified on fern 2026-12-26: CBR/VBR/ICQ all encode, dmesg clean). The module enables `hardware.graphics` with libva to provide the VAAPI stack; libva loads the radeonsi driver from `/run/opengl-driver/lib/dri/radeonsi_drv_video.so` (hardcoded first search path — the symlink the graphics module creates). **`-profile:v 77` (Main) is required, not optional:** radeonsi tags its default High-profile output with the constraint flags that make it *Constrained High*, and lily's `v4l2h264dec` (Pi 3B VPU) rejects that profile string at caps negotiation — the receiver fails preroll with `not-negotiated (-4)` and both ends crash-loop. Observed 2026-12-26: High/Constrained High rejected, Main and Baseline accepted (verified through the exact receiver pipeline). Main is ample for a 720p dashboard. Note ffmpeg's `-profile` is ambiguous between audio/video here — the module uses the explicit `-profile:v`. CBR at the configured bitrate keeps the rate stable; over TCP the receiver's flow control handles it (the 2026-12-25 continuity-error episode was UDP reordering under load, fixed by the TCP transport, not the encode rate). `-g 30` = 1s keyframes, so any residual loss recovers within a second. Reverting to software x264: replace the VAAPI flags with `-c:v libx264 -preset veryfast -tune zerolatency -pix_fmt yuv420p -crf 21 -maxrate ${cfg.bitrate} -bufsize ${cfg.bitrate}` and drop `-vaapi_device`/`-vf`/`LD_LIBRARY_PATH`.

**Chromium needs explicit window bounds.** Xvfb runs with no window manager, so `--kiosk`
cannot go fullscreen via the EWMH `_NET_WM_STATE_FULLSCREEN` hint — there is nothing to
honor it, and Chromium falls back to sizing its own window from whatever RandR reports at
startup, then persists that size in its profile (`/var/lib/kiosk`). Observed 2026-12-25:
the window opened as ~1001x620 at (108,51), letterboxed on the 1280x720 screen — the
dashboard rendered as a small gray rectangle with blocks cut off at the window edge. The
ExecStart therefore passes `--window-position=0,0 --window-size=<resolution>
--force-device-scale-factor=1` (window-size derived from `resolution` via
`lib.replaceStrings`). If a stale window placement ever persists in the profile, removing
`/var/lib/kiosk` resets it.

**Rebuild workflow:** edit on sage → commit → push → deliver to fern via **git bundle** (fern's
`git pull` is broken — a dangling sops-nix ssh-keys symlink) → **Alex rebuilds fern** (the
assistant never runs `nixos-rebuild` on fern). fern's repo copy lives at `/home/alex/infra`
(not `~/Projects/infra`).

## lily side — verbatim (rebuild from here)

lily is **not** managed by this repo; everything below lives directly on the host. Recreate these
byte-for-byte if the flash dies.

### Boot config — `/boot/firmware/config.txt`

```
dtparam=audio=off
dtoverlay=vc4-kms-v3d,noaudio
dtoverlay=disable-wifi
gpu_mem_1024=64
```

`vc4-kms-v3d` enables KMS (required for kmssink); **reboot after changing it** so `/dev/dri/card0`
appears. `gpu_mem_1024=64` is **required for the hardware video codec**: DietPi defaults to 16MB,
which is too little for the VPU to run the codec service (the `bcm2835_mmal_vchiq` connection fails
with status=-22 and no `/dev/video*` appears). 64MB is the minimum DietPi itself uses for the codec.

### Packages + timezone

```
apt install gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav
timedatectl set-timezone Europe/London
```

`v4l2h264dec` (the hardware decoder the receiver uses) comes from the `v4l2codecs` plugin in
`gstreamer1.0-plugins-bad` (already in the list above). `gstreamer1.0-libav` provides `avdec_h264`
as a software fallback.

### Hardware codec enablement (required for `v4l2h264dec`)

The Pi 3B's hardware H.264 decode runs on the VideoCore VPU via the `bcm2835-codec` V4L2 M2M driver.
DietPi **blacklists it by default** and caps the VPU at 16MB, so both must be fixed (see the
`gpu_mem_1024=64` note under boot config):

1. Remove the codec blacklist: `rm -f /etc/modprobe.d/dietpi-disable_rpi_codec.conf`
2. Ensure `gpu_mem_1024=64` in `/boot/firmware/config.txt`.
3. Auto-load the module at boot — create `/etc/modules-load.d/bcm2835-codec.conf`:

```
bcm2835_codec
```

4. Reboot, then confirm `/dev/video10` (and siblings) exist and `gst-inspect-1.0 v4l2h264dec`
   reports the element is registered.

### UDP receive buffer — `/etc/sysctl.d/99-kiosk-stream.conf` (UDP-era, kept but moot)

```
net.core.rmem_default=8388608
net.core.rmem_max=8388608
```

**Historical — the transport is now TCP, so this no longer matters.** This buffer was raised
during the UDP smear investigation (the kernel default ~208KB was under a second of an 8M
stream). The real backlog cause back then was kmssink consuming at 30fps (see the
`skip-vsync` note below); after that fix `Recv-Q` stayed 0 and `RcvbufErrors` never climbed.
The residual continuity errors turned out to be tailscale reordering under load, which TCP
eliminates entirely (see the transport note at the top). Kept on the host because it costs
nothing; TCP flow control handles buffering now. Apply with `sysctl -p` if ever recreated.

A few `CONTINUITY` warnings in the first ~20s after a restart are normal startup sync — they must
stop after that. Persistent warnings mean the stream itself is broken, not a buffer problem.

### `/etc/systemd/system/kiosk-stream.service` — receiver

```ini
[Unit]
Description=Kiosk stream receiver (UDP MPEG-TS -> panel via KMS)
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2
ExecStart=/usr/bin/gst-launch-1.0 -e tcpclientsrc host=100.77.88.58 port=5000 ! tsdemux name=demux demux.video_0_0100 ! h264parse ! v4l2h264dec ! videoconvert ! kmssink sync=false skip-vsync=true

[Install]
WantedBy=multi-user.target
```

**`skip-vsync=true` is mandatory.** kmssink waits for vsync internally *and* its pageflip syncs to
vsync, so each frame costs two vblank periods — consumption caps at 30fps on a 60Hz display. The
backlog grows until the UDP buffer overflows, the kernel drops datagrams, and lost packets corrupt
H.264 reference frames: smeared blocks resetting at each keyframe (~4.2s = keyint 250 @ 60fps).
With `skip-vsync=true` the decoder consumes at full 60fps: verified 2026-12-25 — `Recv-Q` stays 0,
`RcvbufErrors` delta 0 over 60s, gst CPU ~10% (full-rate hardware decode).

### `/usr/local/bin/kiosk-display.sh`

```bash
#!/usr/bin/env bash
# Rack panel display power control (lily / DietPi).
#
#   off   - stop the kiosk stream and cut HDMI (DPMS off) so the panel loses signal
#   on    - restore HDMI (DPMS on) and start the kiosk stream
#   sync  - pick off/on from the local clock (off window is 01:00-10:00)
#
# The panel is factory-configured to cut its power when it loses the HDMI
# connection, so cutting DPMS here is what actually switches the display off.
# Stopping kiosk-stream alone is NOT enough: the kernel console (fbcon) then
# takes the panel over and keeps emitting a signal (the tty).
set -euo pipefail

FB=/sys/class/graphics/fb0/blank

cut() {
    systemctl stop kiosk-stream.service
    echo 4 > "$FB"
}

restore() {
    echo 0 > "$FB"
    systemctl start kiosk-stream.service
}

case "${1:-sync}" in
    off) cut ;;
    on)  restore ;;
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
        echo "usage: $0 {off|on|sync}" >&2
        exit 2
        ;;
esac
```

### Nightly schedule units — `/etc/systemd/system/`

`kiosk-display-off.service`:

```ini
[Unit]
Description=Rack panel: nightly display off (stop stream + cut HDMI so the panel loses signal)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kiosk-display.sh off
```

`kiosk-display-off.timer`:

```ini
[Unit]
Description=Stop the kiosk stream daily at 01:00 local time (panel auto-offs on signal loss)

[Timer]
OnCalendar=*-*-* 01:00:00
Unit=kiosk-display-off.service

[Install]
WantedBy=timers.target
```

`kiosk-display-on.service`:

```ini
[Unit]
Description=Rack panel: daily display on (restore HDMI + start stream)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kiosk-display.sh on
```

`kiosk-display-on.timer`:

```ini
[Unit]
Description=Start the kiosk stream daily at 10:00 local time (panel wakes on signal)

[Timer]
OnCalendar=*-*-* 10:00:00
Unit=kiosk-display-on.service

[Install]
WantedBy=timers.target
```

`kiosk-display-sync.service`:

```ini
[Unit]
Description=Rack panel: sync display power state with the schedule at boot
After=kiosk-stream.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/kiosk-display.sh sync

[Install]
WantedBy=multi-user.target
```

Enable everything:

```
systemctl daemon-reload
systemctl enable --now kiosk-stream kiosk-display-off.timer kiosk-display-on.timer kiosk-display-sync.service
```

## Nightly display schedule

- **01:00** `kiosk-display-off.timer` → `kiosk-display.sh off` → stop kiosk-stream + DPMS-off the
  HDMI → panel loses signal → powers off.
- **10:00** `kiosk-display-on.timer` → `kiosk-display.sh on` → DPMS-on + start kiosk-stream →
  panel wakes.
- **boot** `kiosk-display-sync.service` → `kiosk-display.sh sync` → picks off/on from the clock
  (off window 01:00–10:00) so any reboot lands in the right state.

**Why the DPMS blank is required:** stopping kiosk-stream alone does NOT cut the display — the
kernel console (fbcon) takes the panel over and keeps emitting a signal (the tty), so the panel
never sees signal loss. Writing `4` to `/sys/class/graphics/fb0/blank` flips the connector's `dpms`
to Off, which stops the HDMI transmitter. Verified on-device: `blank=4` → `dpms=Off`; `blank=0` →
`dpms=On`. The connector sysfs `dpms`/`enabled` files are read-only; `blank` is the writable knob.

## Gotchas

- `--kiosk` alone does not size the window when there is no window manager (Xvfb here):
  Chromium picks its own size/position and persists it. The module passes explicit
  `--window-position=0,0 --window-size=W,H --force-device-scale-factor=1`; if the browser
  ever shows up letterboxed again, suspect a stale persisted window placement in
  `/var/lib/kiosk` (delete it) before suspecting the flags.
- tsdemux names its video pad **`video_0_0100`** (stream index + PID `0x0100`), not `video_0`. The
  PID is deterministic for ffmpeg's mpegts muxer with a single video stream, but if the fern encode
  changes, re-check the pad name.
- The stream is **TCP, lily → fern** (fern listens on `streamPort`, lily's `tcpclientsrc` connects).
  If the panel freezes, check on fern that `kiosk-stream` is listening (`ss -ltn | grep 5000`) and on
  lily that `tcpclientsrc` connected; a receiver restart reconnects automatically. If fern's ffmpeg
  exits with "Broken pipe", that's the receiver disconnecting (normal on nightly off) — systemd
  restarts it into an idle listen.
- fern's firewall must allow inbound TCP on the stream port from the tailnet. The tailscale
  `ts-input` interface rule sits before nixos-fw, so tailnet traffic needs no explicit allowance;
  only add `networking.firewall.allowedTCPPorts` if the receiver is ever off-tailnet.
- Decode is **hardware** (`v4l2h264dec` via `bcm2835-codec`), not software `avdec_h264`. It needs
  `gpu_mem` ≥ 64MB and the DietPi codec blacklist removed (see Hardware codec enablement above).
  `avdec_h264` remains as a software fallback if the hardware path ever breaks.
- If the panel smears (blocks resetting every ~1s, i.e. per keyframe), work through these in
  order: (1) `journalctl -u kiosk-stream | grep -c CONTINUITY` — persistent warnings mean the
  stream is losing/reordering datagrams; over TCP this should be ~0 forever, so any recurrence
  means the receiver fell back or the encode broke; (2) `RcvbufErrors` in `/proc/net/snmp` on lily
  — climbing means the receiver can't keep up (kmssink vsync backlog — see `skip-vsync` above);
  (3) if continuity is clean but it still smears, suspect the encoder or the panel side, not the
  transport. Flat counters + no new `CONTINUITY` warnings = stream healthy.
- Diagnosing stream integrity (UDP-era technique, kept for reference): capture simultaneously at
  both ends (`tcpdump -i tailscale0` with `host` filters — a `udp port` filter misses non-first
  fragments), then compare MPEG-TS continuity counters on PID 0x0100. Over TCP, packet-level
  integrity is the kernel's job; continuity warnings at the receiver point upstream (encoder) or
  at the receiver itself, not the network.
- Resolution `1280x720` everywhere (panel, Xvfb, capture).
- The panel auto-offs on HDMI signal loss — that's the mechanism the schedule relies on.
- Neither host has python3; fern's login shell is fish (use bash over ssh).

## Replication checklist (bare DietPi → running kiosk)

1. Flash DietPi (Debian 13 trixie) on the Pi 3B; bring it up on Tailscale (expect `100.77.77.75`).
2. Add the `config.txt` lines (incl. `gpu_mem_1024=64`); remove the DietPi codec blacklist and add
   the `modules-load.d` file; reboot; confirm `/dev/dri/card0` and `/dev/video10` exist.
3. `apt install` the GStreamer packages; set timezone `Europe/London`.
4. Recreate the files above verbatim (receiver, display units, `modules-load.d`, `sysctl.d`);
   `sysctl -p /etc/sysctl.d/99-kiosk-stream.conf`; `systemctl daemon-reload`.
5. `systemctl enable --now kiosk-stream kiosk-display-off.timer kiosk-display-on.timer kiosk-display-sync.service`.
6. Confirm fern is streaming (its three kiosk services active) and the panel shows the dashboard.