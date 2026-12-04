# PiKVM on Raspberry Pi OS (Pi Zero W)

`kvmd` + `ustreamer` packaged as .debs for **Raspberry Pi OS Lite 32-bit, trixie** (armv6), so the
Zero W PiKVM runs on an OS that still gets security updates instead of the frozen last Arch image.

Platform: HDMI-CSI (TC358743) + OTG HID/MSD, i.e. upstream `v2-hdmi-zero2w` adapted to the Zero W.
Video: **H.264 via Direct mode** (`kvmd-media`, WebCodecs over the websocket). MJPEG is still there as a fallback.
Janus/WebRTC is not packaged, and the WebRTC option is removed from the UI (Direct covers H.264;
the Zero W's CSI bridge has no audio anyway). Includes the web terminal (upstream's `kvmd-webterm`, on ttyd).

Measured on a Zero W over Wi-Fi: Direct H.264 ~24 fps; MJPEG ~8 fps (the last official armv6 image did ~4 fps).

Pinned to kvmd 4.234 / ustreamer 6.67 / pikvm/packages (for webterm) in `versions`. It doesn't track upstream.

## Build

```sh
sudo apt install qemu-user-binfmt mmdebstrap arch-test   # once
./rootfs.sh   # once: RPi OS trixie armv6 rootfs -> docker image rpios-trixie-armv6
./build.sh    # -> out/ustreamer_*.deb out/kvmd_*.deb
./test.sh     # install + smoke test under emulation, CPU pinned to ARM1176
```

## Release

`.github/workflows/deb.yml` builds, runs `test.sh` and publishes a GitHub Release when a tag is pushed:

```sh
# bump DEB_REV in versions (zerow1 -> zerow2), commit, then
git tag v4.234-zerow2 && git push origin v4.234-zerow2   # tag must be v$KVMD_VER-$DEB_REV
```

Package versions are `<upstream>-zerow<N>` (e.g. `kvmd 4.234-zerow2`), so `apt` upgrades over older builds.
Updating the Pi is the same as installing: download the latest release and `apt install` it.

## Install on the Pi

Unattended, from Linux or macOS: `./setup-sd.sh` downloads and verifies Raspberry Pi OS Lite 32-bit, flashes the SD card
(root 4G + the MSD size you pick: 4G by default needs a 16 GB card, 0 fits on 8 GB), and preseeds cloud-init (user, SSH key, Wi-Fi, timezone) plus a first-boot script that does the steps below,
`tailscale up` and makes the OS [read-only](#read-only-os). It asks for what it needs (or takes `PIKVM_*` env vars, see
the header; `PIKVM_DEBS=out` installs a local build).
SSH: enter keys one per line (a key file path or a pasted public key; a file may hold several keys), then an empty
line to finish. An empty first line takes `~/.ssh/id_*.pub`, `-` means none (password login).
Wi-Fi: the SSID defaults to the network this machine is on; leave the password empty to read it from the macOS
Keychain (approve the dialog) or NetworkManager. First boot takes ~30-60 min, log in `/var/log/pikvm-firstboot.log`;
secrets are deleted from the boot partition when it's done.

By hand (no read-only OS):

1. Flash **Raspberry Pi OS Lite (32-bit)** onto a *new* SD card (keep the old PiKVM card as a fallback).
   Set hostname, user, Wi-Fi and SSH in Raspberry Pi Imager.
2. Install the latest release (or `./ustreamer_*.deb ./kvmd_*.deb` from a local build):
   ```sh
   sudo apt update && sudo apt full-upgrade
   cd /tmp && curl -fsSL --remote-name-all "https://github.com/letuanhai/pikvm/releases/latest/download/{kvmd.deb,ustreamer.deb,SHA256SUMS}"
   sha256sum -c SHA256SUMS
   sudo env KVMD_MSD_SIZE=8G apt install ./ustreamer.deb ./kvmd.deb   # MSD image size, default 4G, 0 = none
   sudo kvmd-htpasswd set admin      # default is admin/admin
   sudo reboot
   ```
3. Open `https://<host>/` (it has to be HTTPS: browsers only allow WebCodecs/Direct H.264 in a secure context).
   **System** menu → video mode **Direct** (picked automatically) → tune **H.264 kbps** (default 5000) and **gop**.

Tailscale installs as usual next to it. kvmd-nginx owns :80/:443, so other web services need other ports.

## What the package changes on the OS

| What | Where | Undone by |
|---|---|---|
| Overlays (`tc358743`, `dwc2` peripheral, `cma-96`, `gpu_mem=96`) | marked block at the end of `/boot/firmware/config.txt` (backup in `config.txt.kvmd-bak`) | `apt remove` |
| PST (64M) and MSD (`KVMD_MSD_SIZE`) as loop-mounted ext4 images | `/var/lib/kvmd/images/*.img`, `/etc/fstab` lines for `/var/lib/kvmd/images/*` | `apt purge` |
| users/groups, udev rules, modules-load, sysctl, sudoers | `/usr/lib/...`, `/etc/sudoers.d/99_kvmd` | `apt remove` |
| stock `nginx.service` disabled, if it only serves the default site | | – |
| Debian's standalone `ttyd.service` (lo:7681) disabled, if it has the default config | | – |
| enabled: `kvmd-otg kvmd-pm kvmd-tc358743 kvmd-pst kvmd-nbd kvmd kvmd-media kvmd-nginx kvmd-webterm` | | `apt remove` |

If `/etc/fstab` already mounts `/var/lib/kvmd/pst` or `/var/lib/kvmd/msd` (own partitions, as `setup-sd.sh` makes them),
no image is created for it.

Settings go in `/etc/kvmd/override.yaml`, same as on PiKVM OS. Not ported, because they're PiKVM-OS only:
`kvmd-bootconfig` (`/boot/pikvm.txt`), the `rw`/`ro` commands, `pikvm-update`.

## Read-only OS

`setup-sd.sh` makes the card survive power cuts (e.g. a Pi powered from a server's USB port):

- **Root** runs on Raspberry Pi OS's overlay file system (`overlayroot`): the SD card's root partition is never
  written, changes live in RAM and are gone after a reboot. `cmdline.txt` has `overlayroot=tmpfs:recurse=0`; without
  `recurse=0` overlayroot would put PST/MSD under the RAM overlay too. Toggle it with `pikvm-overlay on|off`, not
  `raspi-config` (which can't remove the `:recurse=0` form).
- **`/boot/firmware`** is mounted read-only.
- **PST** (64M, kvmd's persistent settings store) and **MSD** (virtual USB drive images, size asked by `setup-sd.sh`,
  default 4G) are their own ext4 partitions `LABEL=kvmd-pst`/`kvmd-msd`, mounted `ro`. kvmd remounts them rw only while
  writing, like on PiKVM OS. Card space after MSD stays unallocated. MSD size 0: no MSD partition, and
  `/etc/kvmd/override.d/90-no-msd.yaml` sets `kvmd.msd.type: disabled` (no USB storage on the target either).
- **Swap** is zram only (`/etc/rpi/swap.conf.d/90-pikvm.conf`); journald logs are in RAM.
- **Tailscale** state is written at first boot, before the overlay is on. Later key rotations wouldn't be saved, so use a
  tagged auth key (no key expiry) or disable key expiry for the device.
- **Clock**: no RTC, and the saved clock is frozen too, so until NTP syncs each boot starts at the first-boot date.

Changing something permanently (password, `override.yaml`):

```sh
sudo overlayroot-chroot              # shell on the real root partition
kvmd-htpasswd set admin; exit
sudo reboot                          # the running system only sees the change after a reboot
```

Upgrading (`apt` needs a writable root, and kernel/kvmd upgrades write to `/boot/firmware`):

```sh
sudo pikvm-overlay off && sudo reboot
sudo mount -o remount,rw /boot/firmware      # stays ro in fstab
sudo apt update && sudo apt full-upgrade
sudo pikvm-overlay on && sudo reboot
```

## Deviations from upstream

- **Python 3.13**: kvmd 4.234 targets 3.14 and relies on its lazy annotations (PEP 649).
  `src/py313-compat.py` adds `from __future__ import annotations` to every module at build time.
- **Zero W CSI address**: udev rule uses `20801000.csi` (BCM2835) instead of `3f801000.csi` (Zero 2 W).
- **PST/MSD**: loop images instead of dedicated partitions; the remount helpers work unchanged.
  Not mounted `ro` in fstab, because a read-only loop device can't be remounted RW later.
- **No NFS remote for MSD** (`src/patches/no-nfs-remote.patch`): kvmd binds libnfs 6's ABI, trixie has libnfs 5.
  HTTP/SMB/SFTP/NBD remote images still work.
- **OTG without PiKVM's kernel** (`src/patches/otg-optional-cdrom-inquiry.patch`): `lun.0/inquiry_string_cdrom`
  only exists in PiKVM's patched kernel and failed `kvmd-otg` (so no keyboard/mouse). It's now optional, like
  `no_out_endpoint`; in CD-ROM mode the host just sees the flash-drive inquiry string.
- **WebRTC option hidden** (`src/patches/hide-webrtc-mode.patch`): without Janus it was selectable and showed a blank stream.
- **Web terminal on ttyd 1.7.4** (trixie; upstream wants 1.7.7, the flags used are older). Its default WebGL renderer
  leaves a blank terminal on some mobile browsers (Samsung Internet), so a drop-in sets `-t rendererType=dom`.
  Override with `KVMD_WEBTERM_ARGS=...` in `/etc/conf.d/kvmd-webterm`.
- `python3-pyghmi` (IPMI) and `python3-luma.oled` (OLED) are only Recommends: trixie's versions are older than upstream wants.
  `ipmitool` isn't recommended: it pulls in `openipmi`, whose init script fails without IPMI hardware.

## Testing

`./test.sh` boots the packages in emulation with the CPU pinned to ARM1176, so armv7-only code fails like it
would on the Zero W. systemd can't run as PID 1 under qemu-user, so units are verified with `systemd-analyze`
and their `ExecStart`s are run as their `User=`. It covers install/upgrade/purge, the storage images and
remount helpers, nginx/auth/API, Direct H.264 websocket, web terminal, and upstream's unit tests on Python 3.13.
Not covered (needs the Pi): CSI capture, hardware H.264/JPEG encoding, OTG HID/MSD, GPIO/ATX.
