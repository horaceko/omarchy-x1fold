#!/usr/bin/env bash
# Install the patched intel-lpss-pci for the X1 Fold: it adds the Lakefield LPSS SPI1
# controller (00:1e.3, PCI 8086:98ab), which has no driver upstream. A driverless PCI function
# stays in D0 through s2idle and blocks S0ix (deep platform sleep), so the suspended machine
# drains more battery. Also installs the automatic rebuild on kernel updates. Builds for the
# running kernel now and rebuilds the initramfs; the fix applies after a REBOOT (the module
# drives the Bluetooth UART and I2C buses, so it is not reloaded live).
# Re-run after changing ../intel-lpss-pci-lkf.patch to deploy it. Undo everything
# (including installed modules) with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
source "$HERE/../../lib/lkf-buildlib-install.sh"
LIB=/usr/local/lib/lkf-lpss
KVER=$(uname -r)
SPI1=/sys/bus/pci/devices/0000:00:1e.3

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	chk_file "/usr/lib/modules/$KVER/updates/intel-lpss-pci.ko.zst"
	chk_file "$LIB/lkf-lpss-build"
	lkf_check_build_lib
	chk_file "$LIB/lkf-lpss-sync"
	chk_file "$LIB/intel-lpss-pci-lkf.patch"
	chk_file "$LIB/Kbuild.lpss"
	chk_file /etc/systemd/system/lkf-lpss-build@.service
	chk_file /etc/systemd/system/lkf-lpss-sync.service
	chk_enabled lkf-lpss-sync.service
	chk_file /etc/pacman.d/hooks/87-lkf-lpss.hook
	if [[ -L $SPI1/driver ]]; then
		echo "  ok:      00:1e.3 (LPSS SPI1) bound to $(basename "$(readlink "$SPI1/driver")")"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: 00:1e.3 (LPSS SPI1) has no driver (the fix is active after a reboot)"; CHK_MISS=$((CHK_MISS + 1))
	fi
	chk_finish
fi

# rebuild the UKI(s): the module may be inside the initramfs
rebuild_uki() {
	local d pkgbase
	for d in /usr/lib/modules/*/; do
		pkgbase=$(cat "$d/pkgbase" 2>/dev/null || true)
		[[ -f $d/vmlinuz && $pkgbase == linux-omarchy ]] || continue
		sudo /usr/bin/limine-mkinitcpio "$pkgbase" || echo "WARNING: initramfs rebuild failed; run: sudo limine-mkinitcpio"
		break
	done
}

if [[ ${1:-} == --remove ]]; then
	sudo systemctl disable lkf-lpss-sync.service 2>/dev/null || true
	sudo rm -f /etc/pacman.d/hooks/87-lkf-lpss.hook \
		/etc/systemd/system/lkf-lpss-sync.service /etc/systemd/system/lkf-lpss-build@.service
	sudo rm -rf "$LIB" /var/cache/lkf-lpss
	lkf_remove_build_lib
	sudo systemctl daemon-reload
	removed=0
	for mod in /usr/lib/modules/*/updates/intel-lpss-pci.ko.zst; do
		[[ -f $mod ]] || continue
		kver=$(basename "$(dirname "$(dirname "$mod")")")
		sudo rm -f "$mod"
		sudo depmod -a "$kver"
		echo "Removed $mod"
		removed=1
	done
	(( removed )) && rebuild_uki
	echo "Removed. After a reboot LPSS SPI1 has no driver again (S0ix blocked, higher suspend drain)."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo systemctl stop 'lkf-lpss-build@*.service' 2>/dev/null || true
sudo install -Dm755 "$HERE/lkf-lpss-build" "$LIB/lkf-lpss-build"
lkf_install_build_lib
sudo install -Dm755 "$HERE/lkf-lpss-sync" "$LIB/lkf-lpss-sync"
sudo install -Dm644 "$HERE/../intel-lpss-pci-lkf.patch" "$LIB/intel-lpss-pci-lkf.patch"
sudo install -Dm644 "$HERE/../Kbuild.lpss" "$LIB/Kbuild.lpss"
sudo install -Dm644 "$HERE/lkf-lpss-build@.service" /etc/systemd/system/lkf-lpss-build@.service
sudo install -Dm644 "$HERE/lkf-lpss-sync.service" /etc/systemd/system/lkf-lpss-sync.service
sudo install -Dm644 "$HERE/87-lkf-lpss.hook" /etc/pacman.d/hooks/87-lkf-lpss.hook
sudo systemctl daemon-reload
sudo systemctl enable lkf-lpss-sync.service

echo "==> Building for the running kernel ($KVER), under a minute (also rebuilds the initramfs)"
sudo "$LIB/lkf-lpss-build" "$KVER"
echo "==> Building for other installed kernels (if any)"
sudo "$LIB/lkf-lpss-sync"

echo
echo "Installed. REBOOT to apply: intel-lpss-pci is not reloaded live (it drives the Bluetooth"
echo "UART and I2C buses). Afterwards 00:1e.3 should have the intel-lpss-pci driver bound"
echo "(./setup.sh --check) and S0ix should be reachable in suspend."
echo "Future rebuilds:  journalctl -f -t lkf-lpss-build"
