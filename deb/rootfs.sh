#!/bin/bash
# Build a Raspberry Pi OS trixie armhf (armv6) rootfs and import it as a docker image.
# Needs: sudo, mmdebstrap, qemu-user-binfmt.
set -euo pipefail
cd "$(dirname "$0")"

image=${IMAGE:-rpios-trixie-armv6}
work=$(mktemp -d)
trap 'sudo rm -rf "$work"' EXIT

mkdir "$work/keys"
# Use the keyring .debs, not the loose .key files: those only have SHA1 bindings,
# which apt's sqv rejects since 2026-02-01.
curl -sfLo "$work/rpi.deb" https://archive.raspberrypi.com/debian/pool/main/r/raspberrypi-archive-keyring/raspberrypi-archive-keyring_2025.1+rpt1_all.deb
# raspbian.raspberrypi.com has no https, so pin the key fingerprint instead
curl -sfLo "$work/rpb.deb" http://raspbian.raspberrypi.com/raspbian/pool/main/r/raspbian-archive-keyring/raspbian-archive-keyring_20120528.4_all.deb
dpkg-deb --fsys-tarfile "$work/rpi.deb" | tar -xO ./usr/share/keyrings/raspberrypi-archive-keyring.pgp > "$work/keys/raspberrypi.gpg"
dpkg-deb --fsys-tarfile "$work/rpb.deb" | tar -xO ./usr/share/keyrings/raspbian-archive-keyring.gpg > "$work/keys/raspbian.gpg"
gpg --show-keys --with-colons "$work/keys/raspbian.gpg" | grep -q '^fpr:*A0DA38D0D76E8B5D638872819165938D90FDDD2E:' \
	|| { echo "raspbian key fingerprint mismatch" >&2; exit 1; }
cat "$work/keys/"{raspbian,raspberrypi}.gpg > "$work/keys/all.gpg"
chmod -R a+rX "$work"  # apt verifies as the _apt user

# Same two repos a stock Raspberry Pi OS Lite 32-bit image uses
sudo mmdebstrap \
	--architectures=armhf --variant=minbase \
	--keyring="$work/keys/all.gpg" \
	--include=ca-certificates \
	--customize-hook='cp '"$work"'/keys/raspbian.gpg '"$work"'/keys/raspberrypi.gpg "$1/etc/apt/trusted.gpg.d/"' \
	trixie "$work/rootfs.tar" \
	"deb http://raspbian.raspberrypi.com/raspbian trixie main contrib non-free rpi" \
	"deb http://archive.raspberrypi.com/debian trixie main"

sudo cat "$work/rootfs.tar" | docker import --platform linux/arm/v6 - "$image"
echo "==> $image"
