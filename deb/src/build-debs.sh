#!/bin/bash
# Runs inside the rpios-trixie-armv6-build container. Builds ustreamer and kvmd .debs into /out.
set -euo pipefail

: "${KVMD_VER:?}" "${USTREAMER_VER:?}" "${PACKAGES_COMMIT:?}" "${DEB_REV:?}"
src=/src
out=/out
work=/work
rev=$DEB_REV
# Install Python bits to /usr/lib/python3/dist-packages + /usr/bin, not Debian's default /usr/local
export DEB_PYTHON_INSTALL_LAYOUT=deb
mkdir -p "$out" "$work"
cd "$work"

git clone -q --depth 1 --branch "v$USTREAMER_VER" https://github.com/pikvm/ustreamer.git
git clone -q --depth 1 --branch "v$KVMD_VER" https://github.com/pikvm/kvmd.git

gen_control() {  # $1=pkgdir $2=name $3=version $4=arch $5=depends $6=description
	[ ! -e "$1/usr/local" ] || { echo "$2: files landed in /usr/local" >&2; exit 1; }
	mkdir -p "$1/DEBIAN"
	cat > "$1/DEBIAN/control" <<EOF
Package: $2
Version: $3
Architecture: $4
Maintainer: Le Tuan Hai <lth.chromdev@gmail.com>
Installed-Size: $(du -sk --exclude=DEBIAN "$1" | cut -f1)
Depends: $5
Section: misc
Priority: optional
Description: $6
EOF
	# Everything under /etc is a conffile
	if [ -d "$1/etc" ]; then
		(cd "$1" && find etc -type f -printf '/%p\n' | sort) > "$1/DEBIAN/conffiles"
	fi
}


### ustreamer
# No Janus: the web UI falls back to Direct H.264 (kvmd-media) on its own.
pkg=$work/pkg-ustreamer
make -C ustreamer -j"$(nproc)" WITH_GPIO=1 WITH_SYSTEMD=1 WITH_PYTHON=1
make -C ustreamer WITH_GPIO=1 WITH_SYSTEMD=1 WITH_PYTHON=1 DESTDIR="$pkg" PREFIX=/usr install
bins=("$pkg"/usr/bin/* $(find "$pkg" -name '*.so'))
strip --strip-unneeded "${bins[@]}"
mkdir -p "$work/shlib/debian" && echo "Source: ustreamer" > "$work/shlib/debian/control"
depends=$(cd "$work/shlib" && dpkg-shlibdeps -O "${bins[@]}" | sed 's/^shlibs:Depends=//')
gen_control "$pkg" ustreamer "$USTREAMER_VER-$rev" armhf "$depends, python3 (>= 3.13~)" \
	"Lightweight MJPEG/H.264 video streamer (PiKVM build for Raspberry Pi OS)"
dpkg-deb --root-owner-group -Zxz --build "$pkg" "$out"


### kvmd
# Follows package_kvmd() + package_kvmd-platform-*() of upstream PKGBUILD,
# for a single platform: v2-hdmi (OTG HID + HDMI-CSI) on Pi Zero W.
pkg=$work/pkg-kvmd
cd "$work/kvmd"
for p in "$src"/patches/*.patch; do patch -p0 --no-backup-if-mismatch < "$p"; done
python3 "$src/py313-compat.py" kvmd
python3 -m compileall -q kvmd  # any 3.14-only syntax fails the build here
python3 -m build --wheel --no-isolation >/dev/null
python3 -m installer --destdir="$pkg" --prefix=/usr dist/*.whl

install -Dm755 -t "$pkg/usr/bin" scripts/kvmd-{gencert,certbot}
install -Dm755 -t "$pkg/usr/lib/kvmd" scripts/kvmd-udev-flash-pico

install -dm755 "$pkg/usr/lib/systemd/system"
cp -rd configs/os/services -T "$pkg/usr/lib/systemd/system"
# PiKVM-OS only: /boot/pikvm.txt handling, read-only rootfs wifi setup
rm "$pkg/usr/lib/systemd/system/kvmd-bootconfig.service"

install -DTm644 configs/os/sysusers.conf "$pkg/usr/lib/sysusers.d/kvmd.conf"
install -DTm644 configs/os/tmpfiles.conf "$pkg/usr/lib/tmpfiles.d/kvmd.conf"

mkdir -p "$pkg/usr/share/kvmd"
cp -r {firmware,hid,web,extras,contrib/keymaps} "$pkg/usr/share/kvmd"
find "$pkg/usr/share/kvmd/web" -name '*.pug' -exec rm -f '{}' \;

cfg=$pkg/usr/share/kvmd/configs.default
mkdir -p "$cfg"
cp -r configs/* "$cfg"
find "$pkg" -name ".gitignore" -delete
find "$cfg" -type f -exec chmod 444 '{}' \;
chmod 400 "$cfg/kvmd"/*passwd "$cfg/kvmd"/*.secret
chmod 750 "$cfg/os/sudoers"
chmod 400 "$cfg/os/sudoers"/*

mkdir -p "$pkg/etc/kvmd/"{nginx,vnc}"/ssl"
install -Dm444 -t "$pkg/etc/kvmd/nginx" "$cfg/nginx"/*.conf*
chmod 644 "$pkg/etc/kvmd/nginx/"{nginx,ssl}.conf*
install -Dm644 -t "$pkg/etc/kvmd" "$cfg/kvmd"/*.yaml "$cfg/kvmd"/web.css
install -Dm600 -t "$pkg/etc/kvmd" "$cfg/kvmd"/*passwd "$cfg/kvmd"/*.secret
mkdir -p "$pkg/etc/kvmd/override.d" "$pkg/var/lib/kvmd/"{msd,pst,images}
chmod 1775 "$pkg/var/lib/kvmd/pst"

# Platform: upstream v2-hdmi-zero2w, with the Zero W (BCM2835) CSI address
platform=v2-hdmi-zero2w
install -DTm644 configs/os/sysctl.conf "$pkg/usr/lib/sysctl.d/99-kvmd.conf"
install -DTm644 configs/os/udev/common.rules "$pkg/usr/lib/udev/rules.d/99-kvmd-common.rules"
sed 's/3f801000\.csi/20801000.csi/g' "configs/os/udev/$platform.rules" > "$pkg/usr/lib/udev/rules.d/99-kvmd.rules"
grep -q 20801000.csi "$pkg/usr/lib/udev/rules.d/99-kvmd.rules"
install -DTm644 "configs/kvmd/main/$platform.yaml" "$pkg/usr/lib/kvmd/main.yaml"
install -DTm644 configs/os/modules-load/v2-hdmi.conf "$pkg/usr/lib/modules-load.d/kvmd.conf"
install -DTm440 configs/os/sudoers/v2-hdmi "$pkg/etc/sudoers.d/99_kvmd"
chmod 750 "$pkg/etc/sudoers.d"
install -DTm444 configs/kvmd/edid/v2.hex "$pkg/etc/kvmd/tc358743-edid.hex"
ln -s tc358743-edid.hex "$pkg/etc/kvmd/switch-edid.hex"
printf 'PIKVM_MODEL=v2\nPIKVM_VIDEO=hdmi\nPIKVM_BOARD=zerow\n' > "$pkg/usr/lib/kvmd/platform"
chmod 444 "$pkg/usr/lib/kvmd/platform"
install -Dm644 "$src/kvmd/boot-config.txt" "$pkg/usr/share/kvmd/boot-config.txt"

# Web terminal: upstream's separate kvmd-webterm package (ttyd behind kvmd-nginx auth), folded in
git init -q "$work/packages"
git -C "$work/packages" fetch -q --depth 1 https://github.com/pikvm/packages.git "$PACKAGES_COMMIT"
git -C "$work/packages" checkout -q FETCH_HEAD
wt=$work/packages/packages/kvmd-webterm
install -Dm644 "$wt/kvmd-webterm.service" "$pkg/usr/lib/systemd/system/kvmd-webterm.service"
install -Dm644 "$src/kvmd/kvmd-webterm-renderer.conf" "$pkg/usr/lib/systemd/system/kvmd-webterm.service.d/renderer.conf"
install -Dm644 "$wt/sysusers.conf" "$pkg/usr/lib/sysusers.d/kvmd-webterm.conf"
install -Dm644 "$wt/terminal.svg" "$pkg/usr/share/kvmd/web/extras/webterm/terminal.svg"
install -Dm644 -t "$pkg/usr/share/kvmd/extras/webterm" "$wt"/nginx.*.conf "$wt/manifest.yaml"

depends=$(grep -vE '^\s*(#|$)' "$src/kvmd/depends" | paste -sd, - | sed 's/,/, /g')
gen_control "$pkg" kvmd "$KVMD_VER-$rev" all "$depends, ustreamer (>= $USTREAMER_VER)" \
	"PiKVM daemon for Raspberry Pi OS on Pi Zero W (HDMI-CSI + OTG, H.264)"
echo "Recommends: $(grep -vE '^\s*(#|$)' "$src/kvmd/recommends" | paste -sd, - | sed 's/,/, /g')" >> "$pkg/DEBIAN/control"
install -m755 "$src/kvmd/"{postinst,prerm,postrm} "$pkg/DEBIAN/"
dpkg-deb --root-owner-group -Zxz --build "$pkg" "$out"

ls -la "$out"
