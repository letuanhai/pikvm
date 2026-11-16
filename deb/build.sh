#!/bin/bash
# Build ustreamer + kvmd .debs for Raspberry Pi OS trixie armhf (armv6, Pi Zero W) into ./out.
# One-time setup: sudo apt install qemu-user-binfmt mmdebstrap arch-test && ./rootfs.sh
set -euo pipefail
cd "$(dirname "$0")"

. ./versions

docker build --platform linux/arm/v6 -q -t rpios-trixie-armv6-build . >/dev/null
rm -rf out && mkdir out
# Sources are piped in rather than bind-mounted: root in docker can't read this NFS share.
tar -C src -c . | docker run --rm -i --platform linux/arm/v6 -e QEMU_CPU=arm1176 \
	-e KVMD_VER="$KVMD_VER" -e USTREAMER_VER="$USTREAMER_VER" -e PACKAGES_COMMIT="$PACKAGES_COMMIT" -e DEB_REV="$DEB_REV" \
	rpios-trixie-armv6-build bash -c 'mkdir /src && tar -C /src -x && /src/build-debs.sh >&2 && tar -C /out -c .' \
	| tar -C out -x
ls -la out
