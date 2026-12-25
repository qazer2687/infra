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
  (currently `http://100.89.124.24:8090/live`); changing content doesn't require touching this rig.

## Pipeline at a glance

```
fern:  Xvfb :0 (1280x720x24)
         → ungoogled-chromium --kiosk  (http://100.89.124.24:8090/live)
         → ffmpeg x11grab (-draw_mouse 0, 30 fps)
         → libx264 veryfast/zerolatency, CRF 21 capped at 8M, yuv420p, 1s keyframes
         → MPEG-TS over UDP → 100.77.77.75:5000?pkt_size=1128
lily:  udpsrc → tsdemux(video_0_0100) → h264parse → v4l2h264dec (hardware)
         → videoconvert → kmssink (sync=false skip-vsync=true) → HDMI panel
```

**`pkt_size=1128` is mandatory, not a preference.** tailscale0 has MTU 1280; a 1316-byte datagram
(1316 + 8 UDP + 20 IP = 1344) gets IP-fragmented by the kernel into 1276 + 88. Fragment pairs can
complete out of order through Tailscale's userspace stack, so datagrams are *delivered* out of
order even when nothing is lost — tsdemux sees continuity-counter mismatches, marks the PES
discontinuous, and the decoder smears until the next keyframe. 1128 = 6 × 188; 1128 + 28 = 1156 <
1280, so no fragmentation, no reordering. Verified by A/B test on 2026-12-25: `pkt_size=1128` →
0 `CONTINUITY` warnings over 30s; `pkt_size=1316` → 9 in the same window. pcap analysis at both
ends showed fern egress perfectly contiguous, lily ingress with order inversions despite zero
kernel drops (`RcvbufErrors`/`InErrors` flat) — the loss was reordering, not dropping.

## fern side (in this repo)

Module: `modules/base/fern/kiosk-stream/default.nix`. Enabled in `hosts/fern/default.nix`:

```nix
modules.kiosk-stream = {
  enable = true;
  targetHost = "100.77.77.75";
  url = "http://100.89.124.24:8090/live";
};
```

Options: `url` (module default `https://glance.qazer.org`, overridden on fern to
`http://100.89.124.24:8090/live`), `resolution` (`1280x720`), `fps` (`30`),
`bitrate` (`8M` — the CRF encode's cap, not a target), `targetPort` (`5000`),
`user` (`kiosk`). Three systemd services, all `Restart=always`: `xvfb-kiosk`,
`kiosk-chromium`, `kiosk-stream`.

**Stream encoding: 30 fps, CRF-capped VBR, 1s keyframes.** The only continuously
moving dashboard content is the video block, whose source is 27 fps — 60 fps capture
doubled capture/encode/network work for zero extra unique frames. The encode is
CRF 21 + `-maxrate/-bufsize 8M` + veryfast + zerolatency: bits follow content
(static screens → near-zero bitrate, the idle win; motion gets what it needs up to
the 8M cap) instead of a constant 8M CBR. The constant rate stressed the tailscale
path under video load — observed 2026-12-25: ~3,875 continuity errors in 2 min
(~32/s) on lily, decoder smearing until the next keyframe; content-adaptive rate
(~1–3M) + 30 fps removes the burst pressure. `-g 30` = 1s keyframes (was keyint
250 @ 60fps ≈ 4.2s), so any residual loss recovers within a second.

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

### UDP receive buffer — `/etc/sysctl.d/99-kiosk-stream.conf`

```
net.core.rmem_default=8388608
net.core.rmem_max=8388608
```

**Burst safety margin, not the root cause of the smear.** `udpsrc` does not set `SO_RCVBUF`, so the
socket gets the kernel default (`net.core.rmem_default` ≈ 208KB) — under a second of an 8M stream.
The 8MB buffer absorbs x264's bursty output (scene cuts, page loads) plus path jitter. It was
raised during the smear investigation, but the actual backlog cause was kmssink consuming at 30fps
(see the `skip-vsync` note under the receiver unit below); with that fixed, `Recv-Q` stays 0 and
`RcvbufErrors` never climbs. Keep it anyway — it costs nothing and protects against bursts. Apply
with `sysctl -p`, then restart `kiosk-stream` (socket size is fixed at creation).

A few `CONTINUITY` warnings in the first ~20s after a restart are normal startup sync — they must
stop after that. Persistent warnings mean the stream itself is broken (reordering/drops), not a
buffer problem — see the fragmentation gotcha below.

### `/etc/systemd/system/kiosk-stream.service` — receiver

```ini
[Unit]
Description=Kiosk stream receiver (UDP MPEG-TS -> panel via KMS)
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2
ExecStart=/usr/bin/gst-launch-1.0 -e udpsrc port=5000 caps="video/mpegts, systemstream=(boolean)true" ! tsdemux name=demux demux.video_0_0100 ! h264parse ! v4l2h264dec ! videoconvert ! kmssink sync=false skip-vsync=true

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
- udpsrc caps must be exactly `video/mpegts, systemstream=(boolean)true` — `application/x-mpegTS`
  fails to link.
- Decode is **hardware** (`v4l2h264dec` via `bcm2835-codec`), not software `avdec_h264`. It needs
  `gpu_mem` ≥ 64MB and the DietPi codec blacklist removed (see Hardware codec enablement above).
  `avdec_h264` remains as a software fallback if the hardware path ever breaks.
- If the panel smears (blocks resetting every ~1s, i.e. per keyframe), work through these in
  order: (1) `journalctl -u kiosk-stream | grep -c CONTINUITY` — persistent warnings mean the
  stream is losing/reordering datagrams; (2) `RcvbufErrors` in `/proc/net/snmp` on lily — climbing
  means the receiver can't keep up (kmssink vsync backlog — see `skip-vsync` above — or buffer
  overflow); (3) reordering with zero kernel drops means IP fragmentation + out-of-order fragment
  completion (see `pkt_size` note at the top). Flat counters + no new `CONTINUITY` warnings =
  stream healthy.
- Diagnosing stream integrity: capture simultaneously at both ends (`tcpdump -i tailscale0` on
  fern with `src/dst host` filters — note a `udp port` filter misses non-first fragments since they
  carry no UDP header; use `host` filters), then compare MPEG-TS continuity counters on PID 0x0100
  after reassembling IP fragments. fern egress contiguous + lily ingress gapped = loss in the
  tailscale path; fern already gapped = encoder problem. `pkt_size` must keep each datagram under
  the tailscale0 MTU (1280) — see the pipeline note above.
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