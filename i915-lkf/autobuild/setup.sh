#!/usr/bin/env bash
# Install the Lakefield-patched i915 and its automatic rebuild on kernel updates, plus the
# Mesa PCI ID shim (lkf-mesa-pciid.service) that lets Mesa use the GPU. Builds for the
# running kernel in the foreground (~4 min, plus the UKI rebuild); reboot once it returns.
# Re-run after changing ../lakefield-9840.patch to deploy the new patch (it triggers
# a rebuild for installed kernels).
#   ./setup.sh           install
#   ./setup.sh --check   show what is installed (exit 0 = all, 1 = none, 2 = partial)
#   ./setup.sh --remove  undo everything, including the installed modules and the
#                        panel-orientation kernel option (rebuilds the initramfs/UKI)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
source "$HERE/../../lib/lkf-buildlib-install.sh"
LIB=/usr/local/lib/lkf-i915
KVER=$(uname -r)
PKGBASE=$(cat "/usr/lib/modules/$KVER/pkgbase" 2>/dev/null || echo linux-omarchy)
ORIENT=/etc/limine-entry-tool.d/lkf-panel-orientation.conf

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	chk_file "/usr/lib/modules/$KVER/updates/i915.ko.zst"
	chk_file "$LIB/lkf-i915-build"
	lkf_check_build_lib
	chk_file "$LIB/lkf-i915-sync"
	chk_file "$LIB/lakefield-9840.patch"
	chk_file /etc/systemd/system/lkf-i915-build@.service
	chk_file /etc/systemd/system/lkf-i915-sync.service
	chk_enabled lkf-i915-sync.service
	chk_file /etc/pacman.d/hooks/85-lkf-i915.hook
	chk_file "$ORIENT"
	chk_file /etc/systemd/system/lkf-mesa-pciid.service
	chk_enabled lkf-mesa-pciid.service
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	sudo systemctl stop 'lkf-i915-build@*.service' 2>/dev/null || true
	sudo systemctl disable lkf-i915-sync.service 2>/dev/null || true
	sudo systemctl disable --now lkf-mesa-pciid.service 2>/dev/null || true
	sudo rm -f /etc/pacman.d/hooks/85-lkf-i915.hook /etc/pacman.d/hooks/90-lkf-i915.hook \
		/etc/systemd/system/lkf-i915-sync.service /etc/systemd/system/lkf-i915-build@.service \
		/etc/systemd/system/lkf-mesa-pciid.service "$ORIENT"
	sudo rm -rf "$LIB" /var/cache/lkf-i915
	lkf_remove_build_lib
	sudo systemctl daemon-reload
	for mod in /usr/lib/modules/*/updates/i915.ko.zst; do
		[[ -f $mod ]] || continue
		kver=$(basename "$(dirname "$(dirname "$mod")")")
		sudo rm -f "$mod"
		sudo depmod -a "$kver"
		echo "Removed $mod"
	done
	# the initramfs still contains the patched i915 until it is rebuilt
	echo "==> Rebuilding the initramfs/UKI ($PKGBASE)"
	sudo /usr/bin/limine-mkinitcpio "$PKGBASE"
	echo "Removed. Reboot to go back to the stock i915 (simpledrm/llvmpipe on this machine)."
	echo "Also restore the software-rendering exports in ~/.config/uwsm/env if you changed them."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

# stop builds still running an older version of the script, drop partial downloads
sudo systemctl stop 'lkf-i915-build@*.service' 2>/dev/null || true
sudo rm -f /var/cache/lkf-i915/*.part
sudo install -Dm755 "$HERE/lkf-i915-build" "$LIB/lkf-i915-build"
lkf_install_build_lib
sudo install -Dm755 "$HERE/lkf-i915-sync" "$LIB/lkf-i915-sync"
sudo install -Dm644 "$HERE/../lakefield-9840.patch" "$LIB/lakefield-9840.patch"
sudo install -Dm644 "$HERE/lkf-i915-build@.service" /etc/systemd/system/lkf-i915-build@.service
sudo install -Dm644 "$HERE/lkf-i915-sync.service" /etc/systemd/system/lkf-i915-sync.service
sudo install -Dm644 "$HERE/85-lkf-i915.hook" /etc/pacman.d/hooks/85-lkf-i915.hook
sudo rm -f /etc/pacman.d/hooks/90-lkf-i915.hook   # old name (ran after pacman's initramfs hook)
# kernel option; lands in the UKI with the initramfs rebuild that follows each build
sudo install -Dm644 "$HERE/../lkf-panel-orientation.conf" "$ORIENT"
# GPU rendering: shadows the GPU's sysfs PCI ID with Ice Lake GT2's so Mesa accepts it
# (the kernel is unaffected; takes effect at the next boot)
sudo install -Dm644 "$HERE/../lkf-mesa-pciid.service" /etc/systemd/system/lkf-mesa-pciid.service
sudo systemctl daemon-reload
sudo systemctl enable lkf-i915-sync.service lkf-mesa-pciid.service
echo "Installed. Running a sync now (rebuilds modules whose patch changed, in the foreground):"
sudo "$LIB/lkf-i915-sync"
echo "Done. Reboot to use the new module."
