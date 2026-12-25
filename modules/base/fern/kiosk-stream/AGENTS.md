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
- Touch: deferred. Dashboard content is out of scope (Glance, deployed via Flux from
  `~/Projects/manifests`).

## Pipeline at a glance

```
fern:  Xvfb :0 (1280x720x24)
         → ungoogled-chromium --kiosk  (https://glance.qazer.org)
         → ffmpeg x11grab (-draw_mouse 0, 15 fps)
         → libx264 ultrafast/zerolatency, 4M, yuv420p
         → MPEG-TS over UDP → 100.77.77.75:5000?pkt_size=1316
lily:  udpsrc → tsdemux(video_0_0100) → h264parse → avdec_h264
         → videoconvert → kmssink (sync=false) → HDMI panel
```

## fern side (in this repo)

Module: `modules/base/fern/kiosk-stream/default.nix`. Enabled in `hosts/fern/default.nix`:

```nix
modules.kiosk-stream = {
  enable = true;
  targetHost = "100.77.77.75";
};
```

Options: `url` (default `https://glance.qazer.org`), `resolution` (`1280x720`), `fps` (`15`),
`bitrate` (`4M`), `targetPort` (`5000`), `user` (`kiosk`). Three systemd services, all
`Restart=always`: `xvfb-kiosk`, `kiosk-chromium`, `kiosk-stream`.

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
```

`vc4-kms-v3d` enables KMS (required for kmssink); **reboot after changing it** so `/dev/dri/card0`
appears.

### Packages + timezone

```
apt install gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav
timedatectl set-timezone Europe/London
```

`avdec_h264` comes from libav (software decode); the Pi 3B GPU OMX decoder is finicky on Debian 13.

### `/etc/systemd/system/kiosk-stream.service` — receiver

```ini
[Unit]
Description=Kiosk stream receiver (UDP MPEG-TS -> panel via KMS)
After=network-online.target
Wants=network-online.target

[Service]
Restart=always
RestartSec=2
ExecStart=/usr/bin/gst-launch-1.0 -e udpsrc port=5000 caps="video/mpegts, systemstream=(boolean)true" ! tsdemux name=demux demux.video_0_0100 ! h264parse ! avdec_h264 ! videoconvert ! kmssink sync=false

[Install]
WantedBy=multi-user.target
```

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

- tsdemux names its video pad **`video_0_0100`** (stream index + PID `0x0100`), not `video_0`. The
  PID is deterministic for ffmpeg's mpegts muxer with a single video stream, but if the fern encode
  changes, re-check the pad name.
- udpsrc caps must be exactly `video/mpegts, systemstream=(boolean)true` — `application/x-mpegTS`
  fails to link.
- Use `avdec_h264` (software), not the GPU OMX decoder.
- Resolution `1280x720` everywhere (panel, Xvfb, capture).
- The panel auto-offs on HDMI signal loss — that's the mechanism the schedule relies on.
- Neither host has python3; fern's login shell is fish (use bash over ssh).

## Replication checklist (bare DietPi → running kiosk)

1. Flash DietPi (Debian 13 trixie) on the Pi 3B; bring it up on Tailscale (expect `100.77.77.75`).
2. Add the three `config.txt` lines; reboot; confirm `/dev/dri/card0` exists.
3. `apt install` the GStreamer packages; set timezone `Europe/London`.
4. Recreate the 7 files above verbatim; `systemctl daemon-reload`.
5. `systemctl enable --now kiosk-stream kiosk-display-off.timer kiosk-display-on.timer kiosk-display-sync.service`.
6. Confirm fern is streaming (its three kiosk services active) and the panel shows the dashboard.