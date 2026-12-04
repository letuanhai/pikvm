#!/bin/bash
# Flash Raspberry Pi OS Lite 32-bit onto an SD card and preseed it to become a PiKVM (Pi Zero W)
# with Tailscale on first boot. Runs on Linux and macOS (bash 3.2). Needs: curl, dd, xz or python3.
#
# Asks for everything it needs; any answer can be preset with its env var (PIKVM_DEVICE, PIKVM_HOSTNAME,
# PIKVM_USER, PIKVM_PASSWORD, PIKVM_SSH_KEYS, PIKVM_WIFI_SSID, PIKVM_WIFI_PASSWORD, PIKVM_WIFI_COUNTRY,
# PIKVM_TIMEZONE, PIKVM_KVMD_PASSWORD, PIKVM_TS_AUTHKEY, PIKVM_MSD_SIZE, PIKVM_YES=1 to skip the erase prompt).
# PIKVM_SSH_KEYS: one key file path or pasted public key per line, or "-" for none (password login).
# PIKVM_DEBS=dir installs kvmd_*.deb + ustreamer_*.deb from dir (e.g. ./out) instead of the latest release.
# Wi-Fi: the SSID defaults to the network this machine is on, and an empty password is looked up in the macOS
# Keychain (approval dialog) or NetworkManager.
#
# First boot (cloud-init) takes ~30-60 min on a Zero W: partitions the card (root 4G, PST 64M, MSD as asked),
# full-upgrade, kvmd + ustreamer, Tailscale, then makes the OS read-only (root on a RAM overlay, /boot/firmware
# mounted ro) and reboots once. Progress: /var/log/pikvm-firstboot.log on the Pi.
# Card size: ~4.9 GB + the MSD size (default 4G: a 16 GB card; MSD 0 or up to ~2.5G: an 8 GB card).
set -euo pipefail

REPO=letuanhai/pikvm
IMAGE_URL=https://downloads.raspberrypi.com/raspios_lite_armhf_latest
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/pikvm-setup
OS=$(uname -s)
SUDO=; [ "$(id -u)" = 0 ] || SUDO=sudo

die() { echo "error: $*" >&2; exit 1; }
# ask VAR "prompt" [default] [secret]: keeps $VAR if already set (env)
ask() {
	local var=$1 prompt=$2 def=${3-} secret=${4-} val
	if [ -n "${!var+x}" ]; then return; fi
	while :; do
		if [ -n "$secret" ]; then
			read -rs -p "$prompt: " val; echo >&2
			[ -z "$val" ] && [ -n "$def" ] && val=$def
			if [ -n "$val" ] && [ "$def" != "$val" ]; then
				local again; read -rs -p "  again: " again; echo >&2
				[ "$val" = "$again" ] || { echo "  don't match" >&2; continue; }
			fi
		else
			read -r -p "$prompt${def:+ [$def]}: " val
			val=${val:-$def}
		fi
		break
	done
	printf -v "$var" %s "$val"
}
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
unxz() {
	if command -v xz >/dev/null; then xz -dc "$1"
	else python3 -c 'import lzma, shutil, sys; shutil.copyfileobj(lzma.open(sys.argv[1]), sys.stdout.buffer, 4 << 20)' "$1"; fi
}
yq() { printf "'%s'" "$(printf %s "$1" | sed "s/'/''/g")"; }  # YAML single-quoted scalar
# Wi-Fi this machine is on / its saved password; print nothing if unknown
wifi_ssid() {
	local s=
	if [ "$OS" = Darwin ]; then
		local i; i=$(networksetup -listallhardwareports 2>/dev/null | awk '/Wi-Fi|AirPort/ {getline; print $2; exit}') || true
		i=${i:-en0}
		# macOS 14.4+ redacts the SSID everywhere unless the terminal has Location Services access, but the
		# scan record of the current network that configd keeps (an NSKeyedArchiver plist) still holds it
		local rec j
		rec=$(echo "show State:/Network/Interface/$i/AirPort" | scutil 2>/dev/null | sed -n 's/^ *CachedScanRecord : <data> 0x//p') || true
		if [ -n "$rec" ]; then
			# $objects index of the value stored under "SSID_STR" in the top-level dict
			j=$(printf %s "$rec" | xxd -r -p | plutil -p - 2>/dev/null | awk '
				/^    [0-9]+ => "SSID_STR"$/ { key = $1 }
				done { next }
				/"NS.keys" =>/ { sec = "k"; next }
				/"NS.objects" =>/ { sec = "o"; next }
				sec != "" && /value = [0-9]+\}/ { v = $0; sub(/.*value = /, "", v); sub(/\}.*/, "", v); if (sec == "k") K[$1] = v; else O[$1] = v; next }
				sec != "" && /^      \]/ { if (sec == "o") done = 1; sec = "" }
				END { if (key != "") for (n in K) if (K[n] == key) print O[n] }') || true
			[ -z "$j" ] || s=$(printf %s "$rec" | xxd -r -p | plutil -extract "\$objects.$j" raw -o - - 2>/dev/null) || s=
		fi
		# Older macOS: these work (newer ones redact the SSID in some of them, so try each)
		[ -n "$s" ] || s=$(ipconfig getsummary "$i" 2>/dev/null | sed -n 's/^ *SSID : //p' | head -1) || true
		[ -n "$s" ] && [ "$s" != "<redacted>" ] || s=$(networksetup -getairportnetwork "$i" 2>/dev/null | sed -n 's/^Current Wi-Fi Network: //p')
		[ -n "$s" ] && [ "$s" != "<redacted>" ] || s=$(system_profiler SPAirPortDataType 2>/dev/null |
			awk '/Current Network Information:/ {getline; sub(/^ */, ""); sub(/:$/, ""); print; exit}')
		[ "$s" != "<redacted>" ] || s=
	elif command -v nmcli >/dev/null; then
		s=$(nmcli -t -f active,ssid dev wifi 2>/dev/null | sed -n 's/^yes://p' | head -1) || true
	fi
	printf %s "$s"
}
wifi_psk() {
	if [ "$OS" = Darwin ]; then
		echo "  (macOS asks you to allow Keychain access to the Wi-Fi password)" >&2
		security find-generic-password -D "AirPort network password" -a "$1" -w 2>/dev/null
	elif command -v nmcli >/dev/null; then
		nmcli -s -g 802-11-wireless-security.psk connection show id "$1" 2>/dev/null ||
			$SUDO nmcli -s -g 802-11-wireless-security.psk connection show id "$1" 2>/dev/null
	fi
}

command -v curl >/dev/null || die "curl not found"
command -v xz >/dev/null || command -v python3 >/dev/null || die "need xz or python3 (macOS: brew install xz)"

# --- Target device ---
if [ -z "${PIKVM_DEVICE-}" ]; then
	echo "Disks:"
	if [ "$OS" = Darwin ]; then diskutil list external physical; else lsblk -dpo NAME,SIZE,TRAN,RM,MODEL -e 7; fi
fi
ask PIKVM_DEVICE "SD card device (e.g. /dev/sdb, /dev/mmcblk0, /dev/disk4)"
dev=$PIKVM_DEVICE
if [ "$OS" = Darwin ]; then
	[[ $dev =~ ^/dev/disk[0-9]+$ ]] || die "$dev: want a whole disk like /dev/disk4"
	diskutil info "$dev" | grep -qE 'Device Location: *External|Removable Media: *Removable' \
		|| die "$dev is not external/removable"
else
	[ -b "$dev" ] || die "$dev is not a block device"
	[ "$(lsblk -dno TYPE "$dev")" = disk ] || [ "$(lsblk -dno TYPE "$dev")" = loop ] || die "$dev: want a whole disk, not a partition"
	! lsblk -lnpo MOUNTPOINT "$dev" | grep -qxE '/|/boot|/boot/efi|/home|/usr|/var|\[SWAP\]' || die "$dev holds this system"
fi
if [ "$OS" = Darwin ]; then size=$(diskutil info "$dev" | sed -n 's/.*Disk Size:.*(\([0-9]*\) Bytes).*/\1/p')
else size=$(lsblk -bdno SIZE "$dev"); fi
size=${size:-0}

# --- Settings ---
ask PIKVM_HOSTNAME "Hostname" pikvm
[[ $PIKVM_HOSTNAME =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || die "bad hostname"
ask PIKVM_USER "Linux user" "$(printf %s "${SUDO_USER:-$(id -un)}" | tr "[:upper:]" "[:lower:]")"
[[ $PIKVM_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$PIKVM_USER" != root ] || die "bad user name '$PIKVM_USER' (lowercase, not root)"
ask PIKVM_PASSWORD "Password for $PIKVM_USER" "" secret
[ -n "$PIKVM_PASSWORD" ] || die "password required"
# SSH keys: one entry per line (a key file path or a pasted public key), empty line ends the list
defkeys=; for k in ~/.ssh/id_*.pub; do [ -f "$k" ] && defkeys="${defkeys:+$defkeys
}$k"; done
if [ -z "${PIKVM_SSH_KEYS+x}" ]; then
	echo "SSH public keys, one per line: a key file path or a pasted key. Empty line to finish." >&2
	dk="none (password login)"; [ -z "$defkeys" ] || dk=$(printf %s "$defkeys" | tr '\n' ' ')
	echo "  Empty first line = $dk; - = none (password login)" >&2
	PIKVM_SSH_KEYS=
	while IFS= read -r -p "  key> " line && [ -n "$line" ]; do
		PIKVM_SSH_KEYS="${PIKVM_SSH_KEYS:+$PIKVM_SSH_KEYS
}$line"
	done
	[ -n "$PIKVM_SSH_KEYS" ] || PIKVM_SSH_KEYS=${defkeys:--}
fi
sshkeys='' nkeys=0  # YAML flow list items
addkey() { sshkeys="${sshkeys:+$sshkeys, }$(yq "$1")"; nkeys=$((nkeys + 1)); }
if [ "$PIKVM_SSH_KEYS" != - ]; then
	while IFS= read -r e; do
		e=${e#"${e%%[![:space:]]*}"}; e=${e%"${e##*[![:space:]]}"}  # trim
		case $e in
			'') ;;
			ssh-* | ecdsa-* | sk-*) [[ $e == *" "?* ]] || die "not a full public key: $e"; addkey "$e" ;;
			*)
				f=${e/#\~/$HOME}; n=$nkeys
				[ -r "$f" ] || die "can't read SSH key file $f"
				while IFS= read -r line || [ -n "$line" ]; do  # a file may hold several keys (authorized_keys style)
					line=${line%$'\r'}  # CRLF files
					case $line in ssh-* | ecdsa-* | sk-*) addkey "$line" ;; esac
				done < "$f"
				[ "$nkeys" -gt "$n" ] || die "$f has no SSH public key"
				;;
		esac
	done <<< "$PIKVM_SSH_KEYS"
	[ "$nkeys" -gt 0 ] || die "no SSH keys given (use - for none)"
	echo "  $nkeys SSH key(s)" >&2
fi
ask PIKVM_WIFI_SSID "Wi-Fi SSID" "$([ -n "${PIKVM_WIFI_SSID+x}" ] || wifi_ssid)"
[ -n "$PIKVM_WIFI_SSID" ] || die "Wi-Fi SSID required (the Zero W has no Ethernet)"
while :; do
	ask PIKVM_WIFI_PASSWORD "Wi-Fi password (Enter = look it up on this machine)" "" secret
	if [ -z "$PIKVM_WIFI_PASSWORD" ]; then
		PIKVM_WIFI_PASSWORD=$(wifi_psk "$PIKVM_WIFI_SSID") || true
		if [ -z "$PIKVM_WIFI_PASSWORD" ]; then echo "  no saved password found for '$PIKVM_WIFI_SSID', type it" >&2; unset PIKVM_WIFI_PASSWORD; continue; fi
		echo "  using the saved password for '$PIKVM_WIFI_SSID'" >&2
	fi
	break
done
[ ${#PIKVM_WIFI_PASSWORD} -ge 8 ] && [ ${#PIKVM_WIFI_PASSWORD} -le 63 ] || die "WPA password must be 8-63 characters"
# Defaults only: never fatal if locale/defaults are missing
country=$(locale 2>/dev/null | sed -n 's/^LANG="*[a-z]*_\([A-Z][A-Z]\).*/\1/p' | head -1) || true
[ -n "$country" ] || [ "$OS" != Darwin ] || country=$(defaults read -g AppleLocale 2>/dev/null | sed -n 's/^[a-z]*_\([A-Z][A-Z]\).*/\1/p') || true
ask PIKVM_WIFI_COUNTRY "Wi-Fi country code" "$country"
[[ $PIKVM_WIFI_COUNTRY =~ ^[A-Z]{2}$ ]] || die "bad country code (e.g. DE, US, GB)"
tz=$(readlink /etc/localtime 2>/dev/null | sed 's|.*zoneinfo/||') || true
ask PIKVM_TIMEZONE "Timezone" "${tz:-UTC}"
[[ $PIKVM_TIMEZONE =~ ^[A-Za-z0-9/_+-]+$ ]] || die "bad timezone"
ask PIKVM_KVMD_PASSWORD "PiKVM web UI password for 'admin' (Enter = same as $PIKVM_USER)" "$PIKVM_PASSWORD" secret
# The OS is read-only, so the node key written at first boot must never need renewing
echo "Tailscale: use a tagged auth key (tagged devices don't expire) or disable key expiry for this device." >&2
ask PIKVM_TS_AUTHKEY "Tailscale auth key (tskey-auth-..., Enter = skip Tailscale)" "" secret

cat >&2 <<'NOTE'
Virtual USB drive (MSD): its own partition holding the ISO/IMG files PiKVM can show the target machine as a
USB stick or CD-ROM (to install an OS, boot a rescue image...). It can't be resized later without re-flashing.
Any card space after it stays unallocated. 0 = no MSD partition, and kvmd's MSD feature is turned off.
NOTE
ask PIKVM_MSD_SIZE "MSD size, e.g. 4G, 16G, 512M, or 0 to disable" 4G
[[ $PIKVM_MSD_SIZE =~ ^(0|[0-9]+[MmGg])$ ]] || die "MSD size: a number with M or G (like 4G), or 0"
case $PIKVM_MSD_SIZE in
	0) msd_mib=0 ;;
	*[Gg]) msd_mib=$(( ${PIKVM_MSD_SIZE%?} * 1024 )) ;;
	*) msd_mib=${PIKVM_MSD_SIZE%?} ;;
esac
[ "$msd_mib" = 0 ] || [ "$msd_mib" -ge 64 ] || die "MSD size: at least 64M (or 0 to disable)"
# boot + root 4G + PST 64M + MSD, at the offsets pikvm-firstboot.sh uses
need=$(( (1064960 + 8388608 + 131072) * 512 + msd_mib * 1048576 ))
if [ "$size" -lt "$need" ]; then
	max=$(( (size - need) / 1048576 + msd_mib ))
	[ "$max" -ge 64 ] && hint="the biggest MSD that fits is ${max}M, or use 0" || hint="even without MSD; use a bigger card"
	die "$dev is too small for root 4G + PST + MSD $PIKVM_MSD_SIZE: $hint"
fi

if [ -n "${PIKVM_DEBS-}" ]; then
	set -- "$PIKVM_DEBS"/kvmd_*.deb "$PIKVM_DEBS"/ustreamer_*.deb
	[ $# -eq 2 ] && [ -f "$1" ] && [ -f "$2" ] || die "want exactly one kvmd_*.deb and one ustreamer_*.deb in $PIKVM_DEBS"
else
	# The Pi downloads these on first boot; fail now rather than an hour from now
	curl -fsIL -o /dev/null "https://github.com/$REPO/releases/latest/download/SHA256SUMS" \
		|| die "no release assets at https://github.com/$REPO/releases/latest"
fi

# --- Download + verify image ---
mkdir -p "$CACHE"
url=$(curl -fsIL -o /dev/null -w '%{url_effective}' "$IMAGE_URL") || die "can't reach $IMAGE_URL"
img=$CACHE/${url##*/}
want=$(curl -fsSL "$url.sha256" | cut -d' ' -f1) || die "can't fetch $url.sha256"
if [ ! -f "$img" ] || [ "$(sha256 "$img" | cut -d' ' -f1)" != "$want" ]; then
	echo "==> Downloading ${url##*/}"
	curl -fL -C - -o "$img" "$url" || curl -fL -o "$img" "$url"
	[ "$(sha256 "$img" | cut -d' ' -f1)" = "$want" ] || { rm -f "$img"; die "checksum mismatch, deleted $img"; }
fi
echo "==> Image OK: $img"
find "$CACHE" -name '*.img.xz' ! -name "${url##*/}" -delete  # drop superseded releases

# --- Flash ---
if [ "${PIKVM_YES-}" != 1 ]; then
	read -r -p "ERASE everything on $dev? Type yes: " ok
	[ "$ok" = yes ] || die "aborted"
fi
echo "==> Flashing $dev"
if [ "$OS" = Darwin ]; then
	diskutil unmountDisk "$dev" >/dev/null
	unxz "$img" | $SUDO dd of="${dev/disk/rdisk}" bs=4194304
	sync
	diskutil mountDisk "$dev" >/dev/null || true
	boot=; for _ in $(seq 20); do
		boot=$(diskutil info "${dev}s1" 2>/dev/null | sed -n 's/^ *Mount Point: *//p') || true  # fails until s1 shows up
		[ -n "$boot" ] && break; sleep 1
	done
	[ -n "$boot" ] || die "boot partition ${dev}s1 didn't mount"
else
	for p in $(lsblk -lnpo NAME "$dev" | tail -n +2); do $SUDO umount "$p" 2>/dev/null || true; done
	unxz "$img" | $SUDO dd of="$dev" bs=4194304 conv=fsync status=progress
	$SUDO blockdev --rereadpt "$dev" 2>/dev/null || $SUDO partprobe "$dev" 2>/dev/null || true
	command -v udevadm >/dev/null && $SUDO udevadm settle || true
	p1=; for _ in $(seq 20); do
		p1=$(lsblk -lnpo NAME "$dev" | sed -n 2p) || true; [ -n "$p1" ] && [ -b "$p1" ] && break; sleep 1
	done
	[ -b "$p1" ] || die "no boot partition on $dev after flashing"
	boot=$(mktemp -d)
	$SUDO mount "$p1" "$boot"
fi

# --- First-boot config on the boot partition (cloud-init NoCloud) ---
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

{
	echo "#cloud-config"
	echo "hostname: $PIKVM_HOSTNAME"
	echo "manage_etc_hosts: true"
	echo "timezone: $PIKVM_TIMEZONE"
	echo "users:"
	echo "  - name: $PIKVM_USER"
	echo "    groups: [adm, dialout, cdrom, audio, users, sudo, video, plugdev, input, gpio, spi, i2c, netdev, render]"
	echo "    shell: /bin/bash"
	echo "    lock_passwd: false"  # password is set by pikvm-firstboot.sh, so it isn't left in this file
	if [ -n "$sshkeys" ]; then
		echo "    ssh_authorized_keys: [$sshkeys]"
		echo "ssh_pwauth: false"
	else
		echo "ssh_pwauth: true"
	fi
	echo "runcmd:"
	echo "  - [bash, /boot/firmware/pikvm-firstboot.sh]"
	echo "power_state:"
	echo "  mode: reboot"
	echo "  message: PiKVM installed, rebooting to load the CSI/OTG overlays"
	echo "  condition: [test, -e, /var/lib/pikvm-firstboot.done]"
} > "$work/user-data"

cat > "$work/network-config" <<EOF
network:
  version: 2
  wifis:
    wlan0:
      dhcp4: true
      optional: true
      regulatory-domain: $PIKVM_WIFI_COUNTRY
      access-points:
        $(yq "$PIKVM_WIFI_SSID"):
          password: $(yq "$PIKVM_WIFI_PASSWORD")
EOF

# Secrets for the first boot only; pikvm-firstboot.sh deletes this file (and the Wi-Fi password) when done
{
	printf 'PIKVM_USER=%q\n' "$PIKVM_USER"
	printf 'PIKVM_PASSWORD=%q\n' "$PIKVM_PASSWORD"
	printf 'PIKVM_KVMD_PASSWORD=%q\n' "$PIKVM_KVMD_PASSWORD"
	printf 'PIKVM_TS_AUTHKEY=%q\n' "$PIKVM_TS_AUTHKEY"
	printf 'PIKVM_MSD_MIB=%q\n' "$msd_mib"
	printf 'PIKVM_WIFI_COUNTRY=%q\n' "$PIKVM_WIFI_COUNTRY"
	printf 'PIKVM_REPO=%q\n' "$REPO"
} > "$work/pikvm-setup.env"

cat > "$work/pikvm-firstboot.sh" <<'EOF'
#!/bin/bash
# Run once by cloud-init (runcmd). Log: /var/log/pikvm-firstboot.log
# If it failed, fix the cause and rerun: sudo bash /boot/firmware/pikvm-firstboot.sh && sudo reboot
set -euo pipefail
exec > >(tee -a /var/log/pikvm-firstboot.log) 2>&1
B=/boot/firmware
echo "==> $(date) pikvm-firstboot"
. $B/pikvm-setup.env
echo "$PIKVM_USER:$PIKVM_PASSWORD" | chpasswd
# netplan's regulatory-domain doesn't survive NetworkManager taking over the connection; make it stick
raspi-config nonint do_wifi_country "$PIKVM_WIFI_COUNTRY" || echo "!!! couldn't set Wi-Fi country"

# The root fs goes read-only (RAM overlay) at the end, so PST and MSD get their own partitions, like on
# PiKVM OS. setup-sd.sh removed "resize" from cmdline.txt so the initramfs didn't grow root over the card.
root=$(findmnt -no SOURCE /)
disk=/dev/$(lsblk -no PKNAME "$root")
partdev() { case $disk in *[0-9]) echo "${disk}p$1" ;; *) echo "$disk$1" ;; esac; }
last=4 lastlabel=kvmd-msd; [ "$PIKVM_MSD_MIB" != 0 ] || { last=3; lastlabel=kvmd-pst; }
if ! blkid -L $lastlabel >/dev/null; then
	echo "==> Partitioning $disk: root 4G, PST 64M, MSD ${PIKVM_MSD_MIB}M (0 = none), rest unallocated"
	pst=$(( $(cat "/sys/class/block/${root#/dev/}/start") + 8388608 ))  # 512-byte sectors
	msd=$(( pst + 131072 ))
	[ $(( msd + PIKVM_MSD_MIB * 2048 )) -le "$(cat "/sys/class/block/${disk#/dev/}/size")" ] || { echo "card too small"; exit 1; }
	if [ ! -b "$(partdev $last)" ]; then
		{
			echo "start=$pst,size=131072,type=83"
			[ "$PIKVM_MSD_MIB" = 0 ] || echo "start=$msd,size=$(( PIKVM_MSD_MIB * 2048 )),type=83"
		} | sfdisk -q --append --no-reread "$disk"
		partx -a -n 3:$last "$disk" 2>/dev/null || true  # sfdisk may have told the kernel already
		udevadm settle; [ -b "$(partdev $last)" ]
	fi
	growpart "$disk" 2 || [ $? = 1 ]  # 1 = grown already (rerun), 2 = failed
	[ "$(cat "/sys/class/block/${root#/dev/}/size")" -ge 8388608 ] || { echo "root partition didn't grow to 4G"; exit 1; }
	resize2fs "$root"
	mkfs.ext4 -F -q -m 0 -L kvmd-pst "$(partdev 3)"
	[ "$PIKVM_MSD_MIB" = 0 ] || mkfs.ext4 -F -q -m 0 -L kvmd-msd "$(partdev 4)"
fi
# kvmd's postinst sees these and skips its loop images. "ro": kvmd remounts rw only while writing.
grep -q '^LABEL=kvmd-pst ' /etc/fstab ||
	echo "LABEL=kvmd-pst /var/lib/kvmd/pst ext4 nodev,nosuid,noexec,ro,errors=remount-ro,X-kvmd.pst-user=kvmd-pst,X-kvmd.pst-group=kvmd-pst 0 2" >> /etc/fstab
if [ "$PIKVM_MSD_MIB" != 0 ]; then
	grep -q '^LABEL=kvmd-msd ' /etc/fstab ||
		echo "LABEL=kvmd-msd /var/lib/kvmd/msd ext4 nodev,nosuid,noexec,ro,errors=remount-ro,X-kvmd.otgmsd-user=kvmd 0 2" >> /etc/fstab
else
	export KVMD_MSD_SIZE=0  # postinst: no MSD image either
	mkdir -p /etc/kvmd/override.d
	printf 'kvmd:\n    msd:\n        type: disabled\n' > /etc/kvmd/override.d/90-no-msd.yaml
fi

echo "==> Waiting for network"
for _ in $(seq 120); do curl -fsI -m 10 -o /dev/null https://github.com && break; sleep 5; done
# No RTC on the Pi: wait for NTP so apt doesn't see Release files from the "future"
for _ in $(seq 60); do [ "$(timedatectl show -p NTPSynchronized --value)" = yes ] && break; sleep 2; done

export DEBIAN_FRONTEND=noninteractive
# Retries: a mirror hiccup shouldn't fail an hour-long unattended first boot
apt_opts=(-y -o Acquire::Retries=10 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
echo "==> apt full-upgrade"
apt-get -o Acquire::Retries=10 update
apt-get "${apt_opts[@]}" full-upgrade

d=$(mktemp -d); cd "$d"
if [ -d $B/pikvm-debs ]; then
	echo "==> Installing kvmd + ustreamer from $B/pikvm-debs"
	cp $B/pikvm-debs/*.deb .
else
	echo "==> Installing kvmd + ustreamer from $PIKVM_REPO"
	curl -fsSL --retry 5 --remote-name-all "https://github.com/$PIKVM_REPO/releases/latest/download/{kvmd.deb,ustreamer.deb,SHA256SUMS}"
	sha256sum -c SHA256SUMS
fi
apt-get "${apt_opts[@]}" install ./ustreamer.deb ./kvmd.deb
printf '%s\n' "$PIKVM_KVMD_PASSWORD" | kvmd-htpasswd set -q -i admin
cd /; rm -rf "$d" $B/pikvm-debs

if [ -n "$PIKVM_TS_AUTHKEY" ]; then
	echo "==> Tailscale"
	curl -fsSL --retry 5 https://tailscale.com/install.sh | sh
	tailscale up --auth-key="$PIKVM_TS_AUTHKEY" --hostname="$(hostname)"
fi

echo "==> Swap in RAM only (a swap file would land on the RAM overlay)"
mkdir -p /etc/rpi/swap.conf.d
printf '[Main]\nMechanism=zram\n' > /etc/rpi/swap.conf.d/90-pikvm.conf
swapoff /var/swap 2>/dev/null || true; rm -f /var/swap

echo "==> Read-only: root on a RAM overlay, $B mounted ro (active after the reboot)"
raspi-config nonint do_overlayfs 0  # installs overlayroot, sets /boot/firmware ro in fstab
# recurse=0: without it overlayroot also puts the PST/MSD partitions under a RAM overlay (writes lost on reboot).
# raspi-config's own toggle can't remove "overlayroot=tmpfs:recurse=0", hence pikvm-overlay.
cat > /usr/local/sbin/pikvm-overlay <<'SH'
#!/bin/sh
# pikvm-overlay on|off: read-only root (RAM overlay) from the next boot on, or not
set -e
f=/boot/firmware/cmdline.txt
case "$1" in
	on | off) ;;
	*) echo "usage: pikvm-overlay on|off  (then reboot)" >&2; exit 2 ;;
esac
ro=; findmnt -no OPTIONS /boot/firmware | grep -q '^ro' && ro=1
[ -z "$ro" ] || mount -o remount,rw /boot/firmware
sed -i 's/overlayroot=[^ ]* *//' $f
[ "$1" = off ] || sed -i 's/^/overlayroot=tmpfs:recurse=0 /' $f
[ -z "$ro" ] || mount -o remount,ro /boot/firmware
echo "Overlay $1 after the next reboot. cmdline.txt: $(cat $f)"
SH
chmod 755 /usr/local/sbin/pikvm-overlay
pikvm-overlay on
grep -q '^overlayroot=tmpfs:recurse=0 ' $B/cmdline.txt && grep -q "$B .*defaults,ro" /etc/fstab

echo "==> Removing first-boot secrets from $B"
rm -f $B/pikvm-setup.env
echo "# Applied on first boot (Wi-Fi is now a NetworkManager connection)" > $B/network-config
touch /var/lib/pikvm-firstboot.done
echo "==> Done, cloud-init reboots now"
EOF

touch "$work/ssh"  # sshswitch.service enables sshd
# No initramfs root resize: pikvm-firstboot.sh lays out root/PST/MSD itself
sed 's/ resize//' "$boot/cmdline.txt" > "$work/cmdline.txt"
$SUDO cp "$work"/{user-data,network-config,pikvm-setup.env,pikvm-firstboot.sh,ssh,cmdline.txt} "$boot/"
if [ -n "${PIKVM_DEBS-}" ]; then
	$SUDO mkdir -p "$boot/pikvm-debs"
	$SUDO cp "$PIKVM_DEBS"/kvmd_*.deb "$boot/pikvm-debs/kvmd.deb"
	$SUDO cp "$PIKVM_DEBS"/ustreamer_*.deb "$boot/pikvm-debs/ustreamer.deb"
fi
sync
if [ "$OS" = Darwin ]; then
	diskutil eject "$dev" >/dev/null
else
	$SUDO umount "$boot" && rmdir "$boot"
	$SUDO eject "$dev" 2>/dev/null || true
fi

cat <<EOF
==> Done. Put the card in the Pi Zero W and power it on.
    First boot takes ~30-60 min (full-upgrade + PiKVM install), then it reboots once, read-only.
    Watch it:  ssh $PIKVM_USER@$PIKVM_HOSTNAME.local tail -f /var/log/pikvm-firstboot.log
    Then open: https://$PIKVM_HOSTNAME.local/ (admin / the web UI password)${PIKVM_TS_AUTHKEY:+
    or over Tailscale: https://$PIKVM_HOSTNAME/}
EOF
