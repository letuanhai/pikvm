#!/bin/bash
# Install ./out/*.deb into a clean Raspberry Pi OS trixie armv6 rootfs, boot systemd in it and check
# what can be checked without Pi hardware. Everything runs with the CPU pinned to ARM1176 (Pi Zero W),
# so any armv7-only instruction in our builds or their deps fails here instead of on the Pi.
# Not covered (needs the real Zero W): CSI capture, M2M H.264/JPEG encoding, OTG gadget, GPIO.
set -euo pipefail
cd "$(dirname "$0")"
. ./versions

name=kvmd-test
fail=0
ok()  { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
pi() { docker exec -e QEMU_CPU=arm1176 "$name" "$@"; }

echo "==> Static checks"
work=$(mktemp -d); trap 'rm -rf "$work"; docker rm -f "$name" >/dev/null 2>&1 || true' EXIT
dpkg-deb -x out/ustreamer_*.deb "$work/u"
for f in "$work"/u/usr/bin/* $(find "$work/u" -name '*.so'); do
	arch=$(readelf -A "$f" | sed -n 's/.*Tag_CPU_arch: //p')
	if [ "$arch" = v6 ] || [ "$arch" = v6KZ ]; then ok "$(basename "$f") is $arch"; else bad "$(basename "$f") is '$arch', want v6"; fi
done

echo "==> Building test image (apt resolves our Depends against Raspbian)"
cp out/*.deb "$work/"
cat > "$work/Dockerfile" <<'EOF'
FROM rpios-trixie-armv6
COPY *.deb /opt/debs/
# Stock-looking config.txt to check postinst/postrm edits
RUN mkdir -p /boot/firmware && printf 'dtparam=audio=on\ncamera_auto_detect=1\ndtoverlay=vc4-kms-v3d\n\n[all]\n' > /boot/firmware/config.txt \
	&& apt-get update \
	&& DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd-sysv curl \
		python3-pytest python3-pytest-asyncio python3-pytest-mock python3-pytest-aiohttp \
	&& KVMD_MSD_SIZE=256M DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /opt/debs/*.deb \
	&& DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3-pip \
	&& pip install -q --break-system-packages aiohttp-basicauth  # test-only dep, not in Debian
EOF
docker build --platform linux/arm/v6 -q -t kvmd-test "$work" >/dev/null && ok "debs install with all dependencies"

echo "==> Units"
# systemd can't run as PID 1 under qemu-user (journald/tmpfiles/sysusers fail in emulation),
# so verify unit files offline and launch each unit's own ExecStart(Pre) as its User=/Group=.
units="kvmd-otg kvmd-pm kvmd-tc358743 kvmd-pst kvmd-nbd kvmd kvmd-media kvmd-nginx kvmd-webterm"
docker run --rm --platform linux/arm/v6 kvmd-test ls /etc/systemd/system/multi-user.target.wants/ > "$work/enabled"
for u in $units; do
	check "$u enabled" grep -qx "$u.service" "$work/enabled"
done
verify=$(docker run --rm --platform linux/arm/v6 -e QEMU_CPU=arm1176 kvmd-test sh -c \
	"cd /usr/lib/systemd/system && systemd-analyze verify --man=no $(printf '%s.service ' $units) 2>&1" || true)
if [ -z "$verify" ]; then ok "systemd-analyze verify"; else bad "systemd-analyze verify:"; echo "$verify" | sed 's/^/       /'; fi
check "stock nginx.service disabled" bash -c "! docker run --rm --platform linux/arm/v6 kvmd-test systemctl is-enabled nginx"

echo "==> Starting services"
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" --platform linux/arm/v6 --privileged -e QEMU_CPU=arm1176 \
	--tmpfs /run --tmpfs /tmp kvmd-test sleep infinity >/dev/null
check "tmpfiles" pi systemd-tmpfiles --create
check "fstab mounts (loop images)" pi mount -a
# No GPIO chip in the container; ATX over GPIO is the only plugin that refuses to start without one
pi sh -c 'printf "kvmd:\n    atx:\n        type: disabled\n" > /etc/kvmd/override.d/99-test-no-gpio.yaml'
start_unit() {
	docker exec -d -e QEMU_CPU=arm1176 "$name" bash -c '
		u=/usr/lib/systemd/system/$1.service
		get() { sed -e ":a;/\\\\$/N;s/\\\\\n//;ta" "$u" | sed -n "s/^$1=//p"; }  # joins continuation lines
		pre=$(get ExecStartPre) cmd=$(get ExecStart) user=$(get User) group=$(get Group)
		for f in "$u" "$u".d/*.conf; do
			[ ! -f "$f" ] || while read -r e; do eval "export $e"; done < <(sed -n "s/^Environment=//p" "$f")
		done
		[ -z "$(get UMask)" ] || umask "$(get UMask)"
		[ -z "$(get WorkingDirectory)" ] || cd "$(get WorkingDirectory)"
		[ -z "$pre" ] || eval "$pre"
		if [ -n "$user" ]; then cmd="setpriv --reuid=$user --regid=$group --init-groups $cmd"; fi
		eval "$cmd" > /tmp/$1.log 2>&1' _ "$1"
}
for u in kvmd-pst kvmd-nbd kvmd kvmd-media kvmd-webterm kvmd-nginx; do start_unit "$u"; done
sleep 40  # emulated Python is slow to start
# Daemons rename themselves (setproctitle), so check their sockets rather than process names
for sock in pst nbd kvmd media ttyd; do
	check "listening: /run/kvmd/$sock.sock" pi test -S "/run/kvmd/$sock.sock"
done
check "nginx running" pi sh -c 'kill -0 "$(cat /run/kvmd/nginx.pid)"'

echo "==> Storage images"
check "pst loop-mounted" pi findmnt -t ext4 /var/lib/kvmd/pst
check "msd loop-mounted" pi findmnt -t ext4 /var/lib/kvmd/msd
check "pst remount rw" pi kvmd-helper-pst-remount rw
check "pst writable after rw" pi su -s /bin/sh kvmd-pst -c 'touch /var/lib/kvmd/pst/data/.t && rm /var/lib/kvmd/pst/data/.t'
check "pst remount ro" pi kvmd-helper-pst-remount ro
check "rootfs still rw after pst ro" pi touch /var/tmp/.rwcheck
check "msd remount rw/ro" pi sh -c 'kvmd-helper-otgmsd-remount rw && kvmd-helper-otgmsd-remount ro'
# setuid doesn't work under qemu-user binfmt, so check the rule instead of running sudo as kvmd
check "sudoers file valid" pi visudo -cf /etc/sudoers.d/99_kvmd
check "sudo rule lets kvmd remount msd" pi sh -c 'sudo -l -U kvmd | grep -q "NOPASSWD: /usr/bin/kvmd-helper-otgmsd-remount"'

echo "==> Boot config / platform"
check "config.txt has kvmd block" pi grep -q '^dtoverlay=tc358743,i2c_pins_28_29=1' /boot/firmware/config.txt
check "udev rule targets BCM2835 CSI" pi grep -q '20801000.csi' /usr/lib/udev/rules.d/99-kvmd.rules
check "streamer config has H.264 sink" pi grep -q -- '--h264-sink=kvmd::ustreamer::h264' /usr/lib/kvmd/main.yaml
check "kvmd config validates" pi kvmd -m

echo "==> ustreamer"
check "ustreamer runs" pi ustreamer --version
pi ustreamer --features | sed 's/^/  /'
check "ustreamer python module imports" pi python3 -c 'import ustreamer'

echo "==> HTTP API (through kvmd-nginx)"
curl_in() { pi curl -sk -o /dev/null -w '%{http_code}' "$@"; }
for _ in $(seq 90); do [ "$(curl_in https://localhost/login/)" = 200 ] && break; sleep 2; done
check "login page 200" test "$(curl_in https://localhost/login/)" = 200
check "http redirects to https" test "$(curl_in http://localhost/)" = 301
check "wrong password rejected" test "$(curl_in -X POST -d user=admin -d passwd=wrong https://localhost/api/auth/login)" = 403
check "admin/admin login" test "$(curl_in -c /tmp/cj -X POST -d user=admin -d passwd=admin https://localhost/api/auth/login)" = 200
for api in info streamer hid atx msd; do
	check "/api/$api 200" test "$(curl_in -b /tmp/cj "https://localhost/api/$api")" = 200
done
pi curl -sk -b /tmp/cj https://localhost/api/info > "$work/info.json"
if python3 -c 'import json, sys; s = json.dumps(json.load(open(sys.argv[1]))); assert all(f in s for f in ["\"model\": \"v2\"", "\"video\": \"hdmi\"", "\"board\": \"zerow\""])' "$work/info.json"; then
	ok "info reports v2/hdmi/zerow platform"
else bad "info reports v2/hdmi/zerow platform"; head -c 800 "$work/info.json" | sed 's/^/       /'; echo; fi
check "streamer advertises H.264" bash -c "docker exec $name curl -sk -b /tmp/cj https://localhost/api/streamer | grep -q '\"h264\"'"
check "web terminal page (ttyd) 200" test "$(curl_in -b /tmp/cj https://localhost/extras/webterm/ttyd/)" = 200
check "web terminal needs login" test "$(curl_in https://localhost/extras/webterm/ttyd/)" != 200
# /api/info lists extras only after asking systemd over D-Bus, so that part is checked on the Pi
check "web terminal uses DOM renderer" pi sh -c 'for c in /proc/[0-9]*/comm; do [ "$(cat $c)" = ttyd ] && tr "\\0" " " < ${c%comm}cmdline; done | grep -q "rendererType.dom"'
check "web terminal extra installed" pi test -f /usr/share/kvmd/extras/webterm/manifest.yaml
check "WebRTC mode hidden in UI" bash -c "! docker exec $name curl -sk -b /tmp/cj https://localhost/kvm/ | grep -q stream-mode-radio-janus"
check "media websocket endpoint (Direct H.264)" test "$(curl_in --http1.1 -b /tmp/cj -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' https://localhost/api/media/ws)" = 101

echo "==> Upstream unit tests on trixie's Python $(pi python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
git clone -q --depth 1 --branch "v$KVMD_VER" https://github.com/pikvm/kvmd.git "$work/kvmd" 2>/dev/null
docker cp "$work/kvmd/testenv" "$name:/opt/testenv" >/dev/null  # not /tmp: it's a tmpfs
# Runs against the installed package, not the source tree. The deselected test hardcodes a pluggy
# internal module name that differs in trixie's older pluggy; nothing to do with kvmd.
if pi bash -c 'cd /opt && python3 -m pytest -q -p no:cacheprovider testenv/tests \
	--deselect "testenv/tests/test_logging.py::test_ok__get_logger[2-pluggy._execution]"' > "$work/pytest.log" 2>&1; then
	ok "upstream pytest: $(tail -1 "$work/pytest.log")"
else
	bad "upstream pytest: $(tail -1 "$work/pytest.log")"
	grep -E '^(FAILED|ERROR)' "$work/pytest.log" | head -20 | sed 's/^/       /'
	cp "$work/pytest.log" out/pytest.log
fi

echo "==> Upgrade (reinstall) and purge"
if pi sh -c 'dpkg -i /opt/debs/kvmd_*.deb' > "$work/reinstall.log" 2>&1; then ok "reinstall runs postinst upgrade path"
else bad "reinstall runs postinst upgrade path"; tail -5 "$work/reinstall.log" | sed 's/^/       /'; fi
check "config.txt block not duplicated" test "$(pi grep -c '^# >>> kvmd' /boot/firmware/config.txt)" = 1
check "purge" pi sh -c 'pkill -f "kvmd|nginx"; sleep 3; umount /var/lib/kvmd/pst /var/lib/kvmd/msd; DEBIAN_FRONTEND=noninteractive apt-get purge -y kvmd'
check "config.txt block removed" bash -c "! docker exec $name grep -q 'kvmd' /boot/firmware/config.txt"
check "fstab entries removed" bash -c "! docker exec $name grep -q 'kvmd' /etc/fstab"
check "original config.txt intact" pi grep -q '^dtoverlay=vc4-kms-v3d' /boot/firmware/config.txt

echo "==> Install with PST/MSD on their own partitions (setup-sd.sh's read-only layout)"
pi sh -c 'printf "LABEL=kvmd-pst /var/lib/kvmd/pst ext4 nodev,nosuid,noexec,ro,errors=remount-ro,X-kvmd.pst-user=kvmd-pst,X-kvmd.pst-group=kvmd-pst 0 2\nLABEL=kvmd-msd /var/lib/kvmd/msd ext4 nodev,nosuid,noexec,ro,errors=remount-ro,X-kvmd.otgmsd-user=kvmd 0 2\n" >> /etc/fstab'
check "reinstall" pi sh -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /opt/debs/*.deb'
check "no image files created" bash -c "! docker exec $name ls /var/lib/kvmd/images/pst.img /var/lib/kvmd/images/msd.img"
check "fstab untouched (2 kvmd lines)" test "$(pi grep -c kvmd /etc/fstab)" = 2
check "kvmd config validates" pi kvmd -m

echo "==> Install with MSD disabled (KVMD_MSD_SIZE=0, setup-sd.sh with MSD size 0)"
pi sh -c 'sed -i "/kvmd-msd/d" /etc/fstab && printf "kvmd:\n    msd:\n        type: disabled\n" > /etc/kvmd/override.d/90-no-msd.yaml'
check "reinstall" pi sh -c 'KVMD_MSD_SIZE=0 DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall --no-install-recommends /opt/debs/kvmd_*.deb'
check "no msd image created" bash -c "! docker exec $name ls /var/lib/kvmd/images/msd.img"
check "fstab untouched (1 kvmd line)" test "$(pi grep -c kvmd /etc/fstab)" = 1
check "kvmd config validates with msd disabled" pi sh -c 'kvmd -m | grep -A1 "^    msd:" | grep -q "type: disabled"'

if [ $fail != 0 ]; then
	for u in kvmd-pst kvmd-nbd kvmd kvmd-media kvmd-webterm kvmd-nginx; do docker exec "$name" cat "/tmp/$u.log" > "out/$u.log" 2>/dev/null || true; done
	echo "==> service logs saved to out/*.log"
fi
[ $fail = 0 ] && echo "==> ALL OK" || { echo "==> FAILURES"; exit 1; }
