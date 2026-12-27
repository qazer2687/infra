# Rack panel kiosk (fern drives the panel directly)

> **Keep this file current.** It is the source of truth for the rig. Any change to the module
> options, the nightly schedule, the display-cut mechanism, resolution, URL, or cabling must update
> this file in the same change. Verify against the live host (`ssh root@fern`, bash over ssh —
> fern's login shell is fish) before trusting it.

## What / why

fern drives the rack touchscreen panel **directly**: cage (wlroots) composites ungoogled-chromium
on Wayland at the panel's native 1280x720, and touch rides USB. This replaced the old
fern → lily → panel streaming rig (Xvfb + ffmpeg H.264 over Tailscale, Pi decode on lily) — the Pi
was the 30fps bottleneck, and direct drive gets 60fps with zero app changes. The lily pieces were
removed 2026-12-27; lily is idle and **not** a Proxmox QDevice (do not invent roles for it).

- Panel: **GeeekPi 9-inch 3U rackmount**, 1280x720, EDID `RTK 9Cun` (Realtek-based). Factory
  config: **powers off on HDMI signal loss, wakes on signal** — the nightly schedule relies on it.
- fern: HP EliteDesk 705 G4 DM 65W, Ryzen 2400G (Raven) Vega iGPU, NixOS, tailnet `100.77.88.58`.
- Content: the dashboard server runs as a k8s pod (manifests repo, `clusters/home/apps/dashboard/`)
  bound to `hostPort 127.0.0.1:8090`; the kiosk loads `http://127.0.0.1:8090/live`. Changing
  content never touches this module.

## Cabling (verified 2026-12-27 — do not move these)

- **Video: DP-4 only.** The passive DP→HDMI adapter works **only on DP-4** — that port carries
  DP++ (HDMI signaling); DP-1..3 do not. If the cable moves to another port, video breaks.
- **Panel power: C2 (DC5V)** port.
- **Touch: C1 (DC5V+Touch) → fern USB-A.** ILITEK-TOUCH, VID/PID `222a:0001`, `hid-multitouch`
  bound (`/dev/input/event*` + `/dev/input/mouse*`; the event number drifts across boots — the
  udev rule keys on VID/PID, never the event path).
- **fern's USB-C port0 is dead for this purpose:** it never negotiates CC (no partner, no
  orientation) — a USB-C touch path is a dead end, documented and out of scope.

## Module

`modules/base/fern/kiosk/default.nix`, enabled in `hosts/fern/default.nix`:

```nix
modules.kiosk = {
  enable = true;
  url = "http://127.0.0.1:8090/live";
};
```

Options: `url`, `user` (`kiosk`). What it provides:

- **`services.seatd.enable = true`** — kept inside this module. The kiosk runs
  outside any login session, so libseat's logind/builtin backends cannot grant
  a session (observed 2026-12-27: tty permission denied → "Timeout waiting
  session to become active" → no DRM session, crash-loop). The seatd daemon
  (root) owns the seat and opens the tty; `kiosk` joins the `seat` group and
  cage's libseat connects via the socket. Chromium stays sandboxed as the
  unprivileged `kiosk` user — no root, no `--no-sandbox`.
- `hardware.graphics` (Mesa EGL/GBM for cage on Vega). **No libva** — the VAAPI encode is gone
  with the streaming rig. Add `pkgs.libva` to `extraPackages` only if in-browser video decode
  ever needs VA-API.
- **udev rules:** `kiosk` gets `/dev/dri/card0` + `renderD128` (DRM master + render) and the
  touch digitizer (`222a:0001`).
- **`kiosk.service`:** `cage -- ungoogled-chromium --ozone-platform=wayland
  --app=<url> --touch-events=enabled ...`, `RuntimeDirectory=kiosk`,
  `XDG_RUNTIME_DIR=/run/kiosk`, `StateDirectory=kiosk` (browser profile at `/var/lib/kiosk`),
  `Restart=always`. Plain systemd service — **not** `services.cage` (that module is
  TTY1/getty-oriented, too invasive for headless fern).
- **Nightly schedule** (repo-managed, ported from lily): `kiosk-display-off.timer` (01:00),
  `kiosk-display-on.timer` (10:00), `kiosk-display-sync.service` (boot). All run the generated
  `kiosk-display` script: `off` = stop `kiosk.service` + `echo 4 > /sys/class/graphics/fb0/blank`;
  `on` = `echo 0 > blank` + start; `sync` = pick from the clock (off window 01:00–10:00).

**Why the DPMS blank is required:** stopping cage alone does NOT cut the display — fbcon takes the
panel over and keeps emitting a signal (the tty), so the panel never sees signal loss. Writing `4`
to `/sys/class/graphics/fb0/blank` flips the connector's `dpms` to Off, stopping the HDMI
transmitter; the panel then powers off (factory config). `blank=0` restores. Verified on the old
rig 2026-12-25/26; the connector sysfs `dpms`/`enabled` files are read-only — `blank` is the
writable knob.

## Verify on arrival (first deploy)

1. `systemctl status kiosk` — cage must acquire DRM master **via seatd**. The
   original risk (a systemd service outside a login session fails seat
   acquisition) was real on first deploy and is resolved by the module's seatd
   daemon + `seat` group membership. Last-resort fallback (accepted,
   single-user threat model): `User = "root"` — but root also forces
   `--no-sandbox` on chromium, which is why seatd is preferred.
2. `cage` picks the EDID-preferred mode; confirm the panel gets 1280x720@60
   (`sudo cat /sys/class/drm/card0-DP-4/modes`, `journalctl -u kiosk`). Fallback if the wrong mode
   sticks: a `wlr-randr` wrapper before chromium, or `video=DP-4:1280x720@60` kernel param.
3. Touch: tap the panel → `sudo libinput measure touch-quality` or watch `journalctl`/`evtest`
   on the `222a:0001` device; chromium flag `--touch-events=enabled` (harmless if ignored —
   wlroots exposes the touch device, single output).
4. 60fps: the dashboard's live view animates; compositor-driven, no encode step.

## Rebuild workflow

Edit on sage → commit → push → deliver to fern via **git bundle** (fern's `git pull` is broken —
a dangling sops-nix ssh-keys symlink) → **Alex rebuilds fern** (the assistant never runs
`nixos-rebuild` on fern). fern's repo copy lives at `/home/alex/infra` (not `~/Projects/infra`).

```sh
# on sage
cd ~/Projects/infra && git bundle create /tmp/infra.bundle origin/master..master  # or master..HEAD
scp /tmp/infra.bundle fern:/tmp/
# on fern (Alex runs the rebuild)
cd /home/alex/infra && git fetch /tmp/infra.bundle master && git reset --hard FETCH_HEAD
sudo nixos-rebuild switch
```

## Gotchas

- **App mode, not `--kiosk`:** chromium 148 on Wayland ignores `--kiosk`
  (observed 2026-12-27: browser window with tab strip, plus NTP "incorrect
  profile type" log spam). `--app=<url>` opens an app window — no tab bar, no
  omnibox — and cage makes it fullscreen. Verified on the panel 2026-12-27;
  don't "fix" it back to `--kiosk`.
- **DP-4-only DP++** — the single most fragile fact; cabling changes break video silently.
- fern's USB-C port0 never negotiates CC — touch must stay on USB-A.
- The event number for touch drifts (`event7` today); anything keying on `eventN` is wrong — use
  `222a:0001`.
- The panel cuts power on signal loss — a crashed kiosk (no cage → no signal) looks like a dead
  panel; check `systemctl status kiosk` before suspecting the panel or cable.
- Nightly off at 01:00 / on at 10:00 local time (Europe/London, chrony-managed). The boot sync
  service lands any reboot in the right state.
- The dashboard pod's nightly backup quiesce (07:00, manifests BACKUPS.MD) scales the dashboard
  Deployment to 0 — the kiosk tolerates it (the live view self-heals via SSE reconnect); the pod
  is restored before the 10:00 wake.
- No `lsusb`/`xxd`/`python3`/`edid-decode` on fern; login shell is fish (use bash over ssh).