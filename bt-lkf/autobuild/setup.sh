#!/usr/bin/env bash
# Install the patched hci_uart (X1 Fold UART Bluetooth) and its automatic rebuild on
# kernel updates. Builds for the running kernel now, then reloads hci_uart so Bluetooth
# comes up without a reboot. Re-run after changing ../hci-intel-int33e4.patch to deploy
# it. Undo everything (including installed modules) with: ./setup.sh --remove
# Also installs lkf-swiftpair-alias (a user service that names Swift Pair devices such as the
# Fold keyboard so the desktop's Bluetooth picker lists them); only that: --alias-helper
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
source "$HERE/../../lib/lkf-buildlib-install.sh"
LIB=/usr/local/lib/lkf-bt
KVER=$(uname -r)
INITCONF=/etc/mkinitcpio.conf.d/zz-lkf-bluetooth.conf
PKGBASE=$(cat "/usr/lib/modules/$KVER/pkgbase" 2>/dev/null || echo linux-omarchy)

install_alias_helper() {
	sudo install -Dm755 "$HERE/lkf-swiftpair-alias" "$LIB/lkf-swiftpair-alias"
	sudo install -Dm644 "$HERE/lkf-swiftpair-alias.service" /etc/systemd/user/lkf-swiftpair-alias.service
	sudo systemctl --global enable lkf-swiftpair-alias.service
	systemctl --user daemon-reload
	systemctl --user restart lkf-swiftpair-alias.service
	echo "Swift Pair alias helper: $(systemctl --user is-active lkf-swiftpair-alias.service)"
}

CODECS=/etc/wireplumber/wireplumber.conf.d/52-lkf-bt-codecs.conf

# Only light A2DP codecs: LDAC wedges the controller (ROADBLOCKS #7)
install_codecs() {
	sudo install -Dm644 "$HERE/52-lkf-bt-codecs.wireplumber.conf" "$CODECS"
	systemctl --user restart wireplumber.service
}

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	chk_file "$CODECS"
	chk_file "/usr/lib/modules/$KVER/updates/hci_uart.ko.zst"
	chk_file "$LIB/lkf-bt-build"
	lkf_check_build_lib
	chk_file "$LIB/lkf-bt-sync"
	chk_file "$LIB/hci-intel-int33e4.patch"
	chk_file "$LIB/Kbuild.hci_uart"
	chk_file /etc/systemd/system/lkf-bt-build@.service
	chk_file /etc/systemd/system/lkf-bt-sync.service
	chk_enabled lkf-bt-sync.service
	chk_file /etc/pacman.d/hooks/86-lkf-bt.hook
	chk_file "$LIB/lkf-swiftpair-alias"
	chk_file /etc/systemd/user/lkf-swiftpair-alias.service
	chk_enabled lkf-swiftpair-alias.service global
	if [[ -e $INITCONF ]]; then
		echo "optional: Bluetooth keyboard at the LUKS prompt (--initramfs): installed"
	else
		echo "optional: Bluetooth keyboard at the LUKS prompt (--initramfs): not installed"
	fi
	chk_finish
fi

if [[ ${1:-} == --alias-helper ]]; then
	lkf_preflight
	install_alias_helper
	exit 0
fi

# Bluetooth keyboard at the LUKS prompt (opt-in: copies the keyboard's pairing keys into the
# unencrypted initramfs). Re-run after re-pairing the keyboard.
drop_initramfs_hook() {
	sudo rm -f "$INITCONF" /etc/initcpio/install/lkf-bluetooth /etc/initcpio/hooks/lkf-bluetooth \
		"$LIB/initramfs-dbus.conf"
}
rebuild_initramfs() {
	echo "==> Rebuilding the initramfs without Bluetooth"
	sudo /usr/bin/limine-mkinitcpio "$PKGBASE"
}
if [[ ${1:-} == --remove-initramfs ]]; then
	drop_initramfs_hook
	rebuild_initramfs
	echo "Removed. Reboot to use the initramfs without Bluetooth."
	exit 0
fi
if [[ ${1:-} == --initramfs ]]; then
	lkf_preflight
	lkf_no_overlay
	sudo install -Dm644 "$HERE/lkf-bluetooth.initcpio-install" /etc/initcpio/install/lkf-bluetooth
	sudo install -Dm644 "$HERE/lkf-bluetooth.initcpio-hook" /etc/initcpio/hooks/lkf-bluetooth
	sudo install -Dm644 "$HERE/lkf-bluetooth-initramfs-dbus.conf" "$LIB/initramfs-dbus.conf"
	sudo install -Dm644 "$HERE/zz-lkf-bluetooth.conf" "$INITCONF"

	echo "==> Test build of an initramfs image (the boot image is not touched yet)"
	test_img=$(mktemp --suffix=.img)
	if ! sudo mkinitcpio -k "$KVER" -g "$test_img"; then
		sudo rm -f "$INITCONF" "$test_img"
		echo "Test build failed; hook disabled again, boot image untouched." >&2
		exit 1
	fi
	contents=$(sudo lsinitcpio "$test_img")
	sudo rm -f "$test_img"
	missing=()
	for want in hooks/lkf-bluetooth usr/lib/bluetooth/bluetoothd usr/bin/dbus-daemon usr/bin/btmgmt \
		etc/lkf-bt-dbus.conf updates/hci_uart.ko crypto/cmac.ko intel/ibt-20-1-3.sfi \
		var/lib/bluetooth/.*/info; do
		grep -qE "$want" <<<"$contents" || missing+=("$want")
	done
	# btmon is only in the image while the conf.d file enables the HCI snoop
	if grep -qE '^LKF_BT_INITRAMFS_SNOOP=1' "$HERE/zz-lkf-bluetooth.conf"; then
		grep -qE 'usr/bin/btmon' <<<"$contents" || missing+=(usr/bin/btmon)
	fi
	if (( ${#missing[@]} )); then
		sudo rm -f "$INITCONF"
		echo "Test image lacks: ${missing[*]}; hook disabled again, boot image untouched." >&2
		exit 1
	fi
	echo "Test image OK: $(grep -cE 'var/lib/bluetooth/.*/info' <<<"$contents") paired device(s) included"

	echo "==> Rebuilding the boot image ($PKGBASE)"
	sudo /usr/bin/limine-mkinitcpio "$PKGBASE"
	echo
	echo "Done. Reboot; at the password prompt press a key on the Fold keyboard and wait a few"
	echo "seconds for it to reconnect. Undo with: $0 --remove-initramfs"
	exit 0
fi

if [[ ${1:-} == --remove ]]; then
	# the initramfs hook goes too: left behind without $LIB/initramfs-dbus.conf it would make
	# every mkinitcpio run fail (no UKI on the next kernel update)
	had_initramfs=0
	if [[ -e $INITCONF || -e /etc/initcpio/install/lkf-bluetooth ]]; then had_initramfs=1; fi
	drop_initramfs_hook
	systemctl --user stop lkf-swiftpair-alias.service 2>/dev/null || true
	sudo systemctl --global disable lkf-swiftpair-alias.service 2>/dev/null || true
	sudo rm -f /etc/systemd/user/lkf-swiftpair-alias.service
	systemctl --user daemon-reload
	sudo rm -f "$CODECS"
	systemctl --user restart wireplumber.service
	sudo systemctl disable lkf-bt-sync.service 2>/dev/null || true
	sudo rm -f /etc/pacman.d/hooks/86-lkf-bt.hook /etc/pacman.d/hooks/91-lkf-bt.hook \
		/etc/systemd/system/lkf-bt-sync.service /etc/systemd/system/lkf-bt-build@.service
	sudo rm -rf "$LIB" /var/cache/lkf-bt
	lkf_remove_build_lib
	sudo systemctl daemon-reload
	for mod in /usr/lib/modules/*/updates/hci_uart.ko.zst; do
		[[ -f $mod ]] || continue
		kver=$(basename "$(dirname "$(dirname "$mod")")")
		sudo rm -f "$mod"
		sudo depmod -a "$kver"
		echo "Removed $mod"
	done
	if (( had_initramfs )); then rebuild_initramfs; fi
	echo "Removed. The stock hci_uart (no Bluetooth on this machine) is used after a reboot."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo systemctl stop 'lkf-bt-build@*.service' 2>/dev/null || true
sudo install -Dm755 "$HERE/lkf-bt-build" "$LIB/lkf-bt-build"
lkf_install_build_lib
sudo install -Dm755 "$HERE/lkf-bt-sync" "$LIB/lkf-bt-sync"
sudo install -Dm644 "$HERE/../hci-intel-int33e4.patch" "$LIB/hci-intel-int33e4.patch"
sudo install -Dm644 "$HERE/../Kbuild.hci_uart" "$LIB/Kbuild.hci_uart"
sudo install -Dm644 "$HERE/lkf-bt-build@.service" /etc/systemd/system/lkf-bt-build@.service
sudo install -Dm644 "$HERE/lkf-bt-sync.service" /etc/systemd/system/lkf-bt-sync.service
sudo install -Dm644 "$HERE/86-lkf-bt.hook" /etc/pacman.d/hooks/86-lkf-bt.hook
sudo rm -f /etc/pacman.d/hooks/91-lkf-bt.hook   # old name (ran after pacman's initramfs hook)
sudo systemctl daemon-reload
sudo systemctl enable lkf-bt-sync.service
install_alias_helper
install_codecs

echo "==> Building for the running kernel ($KVER), about a minute"
sudo "$LIB/lkf-bt-build" "$KVER"
echo "==> Building for other installed kernels (if any)"
sudo "$LIB/lkf-bt-sync"

echo "==> Reloading hci_uart"
sudo modprobe -r hci_uart 2>/dev/null || true
sudo modprobe hci_uart
echo "modprobe loads: $(modinfo -n hci_uart)"
for i in $(seq 1 30); do   # firmware download at 3 Mbaud takes ~5 s
	info=$(sudo btmgmt --index 0 info 2>/dev/null || true)
	[[ $info == *"current settings: powered"* ]] && break
	sleep 1
done
sudo systemctl start bluetooth.service
echo
if [[ ${info:-} == *"current settings: powered"* ]]; then
	echo "$info" | head -3
	echo
	echo "Bluetooth is up. Future rebuilds:  journalctl -f -t lkf-bt-build"
else
	echo "Installed, but the Bluetooth controller did not come up. Kernel log:"
	sudo dmesg | grep -E 'hci0|hci_uart_intel' | tail -15
	exit 1
fi
