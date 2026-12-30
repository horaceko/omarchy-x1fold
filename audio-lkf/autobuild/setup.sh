#!/usr/bin/env bash
# Install audio for the X1 Fold (Lakefield audio controller 8086:98c8). Run as the desktop
# user (uses sudo). Modes:
#   ./setup.sh            DSP mode (default): speakers + internal microphones via the avs driver.
#                         Downloads Lenovo's Windows audio package once (~200 MB, checksummed)
#                         for its DSP base firmware: Intel's linux-firmware image for LKF is
#                         rejected by this machine's security engine (ROADBLOCKS #13).
#                         Takes effect after a reboot.
#   ./setup.sh --legacy   speakers only: bind snd_hda_intel to 98c8 via a udev rule (no DSP).
#   ./setup.sh --check    show what is active (exit 0 = installed, 1 = none, 2 = files missing).
#   ./setup.sh --remove   undo everything (no audio driver binds 98c8 after a reboot).
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
HDA=/sys/bus/pci/devices/0000:00:1f.3

LEGACY_RULE=/etc/udev/rules.d/90-lkf-audio.rules
DMIC_RULE=/etc/udev/rules.d/91-lkf-audio-dmic.rules
MODPROBE=/etc/modprobe.d/lkf-audio.conf
TEST_MODPROBE=/etc/modprobe.d/lkf-avs-test.conf
FW=/usr/lib/firmware/updates/intel/avs/lkf/dsp_basefw.bin
PW_CONF=/etc/pipewire/pipewire.conf.d/51-lkf-mic.conf
WP_CONF=/etc/wireplumber/wireplumber.conf.d/51-lkf-dmic.conf
LIBDIR=/usr/local/lib/lkf-audio

# Lenovo "Realtek Audio Driver" for X1 Fold Gen 1 (20RK/20RL), 6.0.9225.1, 2025-07-09; its Intel
# SST part holds the Lakefield DSP base firmware 10.28.0.5995 (IntcOED 10.28.00.6539).
PKG_URL=https://download.lenovo.com/pccbbs/mobiles/n2pa115w.exe
PKG_SHA256=d266d6c712238d5fa90ce0f95d3d15d080ee9d92a2c9e63591995a399e722165
PKG_FW='IntelHDASST/Fw/dsp_fw_release.bin'
FW_SHA256=1d81fd4e80151906d367294ad44ccdfe6dca62550f0d1a00727decf734b61ecd
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/lkf-audio

restart_user_audio() {
	systemctl --user restart pipewire pipewire-pulse wireplumber 2>/dev/null || true
}

remove_dsp() {
	sudo rm -f "$MODPROBE" "$TEST_MODPROBE" "$DMIC_RULE" "$FW" "$PW_CONF" "$WP_CONF"
	sudo rm -rf "$LIBDIR"
}

check() {
	local drv=none
	[[ -e $HDA/driver ]] && drv=$(basename "$(readlink -f "$HDA/driver")")
	echo "driver bound to 00:1f.3: $drv"
	echo "dsp_driver option: $(cat /sys/module/snd_intel_dspcfg/parameters/dsp_driver 2>/dev/null || echo -)"
	local mode=none files=()
	if [[ -e $MODPROBE ]]; then
		mode="DSP (speakers + mics)"
		files=("$MODPROBE" "$DMIC_RULE" "$FW" "$PW_CONF" "$WP_CONF" "$LIBDIR/lkf-mic-fadein.so")
	elif [[ -e $LEGACY_RULE ]]; then
		mode="legacy (speakers only)"
		files=("$LEGACY_RULE")
	fi
	echo "installed mode: $mode"
	for f in "${files[@]}"; do
		chk_file "$f"
	done
	[[ $mode == DSP* && -e $LEGACY_RULE ]] && echo "  note: legacy rule $LEGACY_RULE also present (harmless)"
	echo "cards:"; sed 's/^/  /' /proc/asound/cards
	if command -v pactl >/dev/null; then
		echo "default source: $(pactl get-default-source 2>/dev/null)"
		echo "default sink:   $(pactl get-default-sink 2>/dev/null)"
	fi
	chk_finish
}

if [[ ${1:-} == --check ]]; then
	check
fi

if [[ ${1:-} == --remove ]]; then
	remove_dsp
	sudo rm -f "$LEGACY_RULE"
	sudo udevadm control --reload
	restart_user_audio
	echo "Removed. After a reboot no driver binds the audio controller (Dummy Output)."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

if [[ ${1:-} == --legacy ]]; then
	remove_dsp
	sudo install -Dm644 "$HERE/90-lkf-audio.rules" "$LEGACY_RULE"
	sudo udevadm control --reload
	restart_user_audio
	if [[ ! -e $HDA/driver ]]; then
		echo "==> Binding the audio controller (udev rule)"
		sudo udevadm trigger --action=add --settle "$HDA"
		sleep 3
	fi
	drv=$(basename "$(readlink -f "$HDA/driver" 2>/dev/null)" 2>/dev/null || true)
	if [[ $drv == snd_soc_avs ]]; then
		echo "Installed (speakers only). The DSP driver is still active; reboot to switch."
	else
		echo "driver: $drv"
		echo "Installed (speakers only, no microphones)."
	fi
	exit 0
fi

[[ -z ${1:-} ]] || { echo "unknown option: $1" >&2; exit 2; }

# --- DSP mode ---------------------------------------------------------------------------
echo "==> DSP base firmware"
if [[ -f $FW ]] && echo "$FW_SHA256  $FW" | sha256sum -c --status; then
	echo "already installed: $FW"
else
	command -v innoextract >/dev/null || sudo pacman -S --needed --noconfirm innoextract
	mkdir -p "$CACHE"
	pkg=$CACHE/${PKG_URL##*/}
	if ! { [[ -f $pkg ]] && echo "$PKG_SHA256  $pkg" | sha256sum -c --status; }; then
		echo "downloading $PKG_URL (~200 MB)"
		curl -fL --retry 3 -o "$pkg.part" "$PKG_URL"
		mv "$pkg.part" "$pkg"
		echo "$PKG_SHA256  $pkg" | sha256sum -c --status ||
			{ echo "checksum mismatch for $pkg (Lenovo changed the file?)" >&2; exit 1; }
	fi
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	innoextract -s -d "$tmp" -I "$PKG_FW" "$pkg"
	fw_src=$(find "$tmp" -type f -name "${PKG_FW##*/}" | head -1)
	[[ -n $fw_src ]] && echo "$FW_SHA256  $fw_src" | sha256sum -c --status ||
		{ echo "firmware not found in $pkg or checksum mismatch" >&2; exit 1; }
	sudo install -Dm644 "$fw_src" "$FW"
	echo "installed: $FW (Lenovo/Intel 10.28.0.5995)"
fi

echo "==> Mic start-up fade-in plugin"
tmpso=$(mktemp --suffix=.so)
cc -O2 -Wall -shared -fPIC -o "$tmpso" "$HERE/lkf-mic-fadein.c"
sudo install -Dm755 "$tmpso" "$LIBDIR/lkf-mic-fadein.so"
rm -f "$tmpso"

echo "==> Driver selection, DMIC gain, PipeWire/WirePlumber config"
sudo rm -f "$LEGACY_RULE" "$TEST_MODPROBE"
sudo install -Dm644 "$HERE/lkf-audio.modprobe.conf" "$MODPROBE"
sudo install -Dm644 "$HERE/91-lkf-audio-dmic.rules" "$DMIC_RULE"
sudo install -Dm644 "$HERE/51-lkf-mic.pipewire.conf" "$PW_CONF"
sudo install -Dm644 "$HERE/51-lkf-dmic.wireplumber.conf" "$WP_CONF"
sudo udevadm control --reload

drv=none
[[ -e $HDA/driver ]] && drv=$(basename "$(readlink -f "$HDA/driver")")
if [[ $drv == snd_soc_avs ]]; then
	sudo amixer -q -c DMIC cset name='DMIC Volume' 2147483647 2>/dev/null || true
	restart_user_audio
	echo "Installed; the DSP driver is already active (config reloaded)."
else
	echo "Installed. Reboot to switch the audio controller to the DSP driver (now: $drv)."
fi
echo "Check afterwards with: $0 --check"
