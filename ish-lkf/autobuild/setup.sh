#!/usr/bin/env bash
# Install battery support for the X1 Fold: a udev rule that binds intel_ish_ipc to the
# Lakefield ISH, plus the patched intel_ishtp_eclite and its automatic rebuild on kernel
# updates. Builds for the running kernel now and brings the battery up without a reboot.
# Re-run after changing ../ishtp-eclite-lkf.patch to deploy it. Undo everything
# (including installed modules) with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
source "$HERE/../../lib/lkf-buildlib-install.sh"
LIB=/usr/local/lib/lkf-ish
RULE=/etc/udev/rules.d/90-lkf-ish.rules
KVER=$(uname -r)
ISH=/sys/bus/pci/devices/0000:00:12.0

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	chk_file "/usr/lib/modules/$KVER/updates/intel_ishtp_eclite.ko.zst"
	chk_file "$RULE"
	chk_file "$LIB/lkf-ish-build"
	lkf_check_build_lib
	chk_file "$LIB/lkf-ish-sync"
	chk_file "$LIB/ishtp-eclite-lkf.patch"
	chk_file "$LIB/Kbuild.eclite"
	chk_file /etc/systemd/system/lkf-ish-build@.service
	chk_file /etc/systemd/system/lkf-ish-sync.service
	chk_enabled lkf-ish-sync.service
	chk_file /etc/pacman.d/hooks/91-lkf-ish.hook
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	sudo systemctl disable lkf-ish-sync.service 2>/dev/null || true
	sudo rm -f /etc/pacman.d/hooks/91-lkf-ish.hook "$RULE" \
		/etc/systemd/system/lkf-ish-sync.service /etc/systemd/system/lkf-ish-build@.service
	sudo rm -rf "$LIB" /var/cache/lkf-ish
	lkf_remove_build_lib
	sudo systemctl daemon-reload
	sudo udevadm control --reload
	for mod in /usr/lib/modules/*/updates/intel_ishtp_eclite.ko.zst; do
		[[ -f $mod ]] || continue
		kver=$(basename "$(dirname "$(dirname "$mod")")")
		sudo rm -f "$mod"
		sudo depmod -a "$kver"
		echo "Removed $mod"
	done
	echo "Removed. After a reboot the ISH stays unbound (no battery level, no ISH sensors)."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo systemctl stop 'lkf-ish-build@*.service' 2>/dev/null || true
sudo install -Dm755 "$HERE/lkf-ish-build" "$LIB/lkf-ish-build"
lkf_install_build_lib
sudo install -Dm755 "$HERE/lkf-ish-sync" "$LIB/lkf-ish-sync"
sudo install -Dm644 "$HERE/../ishtp-eclite-lkf.patch" "$LIB/ishtp-eclite-lkf.patch"
sudo install -Dm644 "$HERE/../Kbuild.eclite" "$LIB/Kbuild.eclite"
sudo install -Dm644 "$HERE/lkf-ish-build@.service" /etc/systemd/system/lkf-ish-build@.service
sudo install -Dm644 "$HERE/lkf-ish-sync.service" /etc/systemd/system/lkf-ish-sync.service
sudo install -Dm644 "$HERE/91-lkf-ish.hook" /etc/pacman.d/hooks/91-lkf-ish.hook
sudo install -Dm644 "$HERE/90-lkf-ish.rules" "$RULE"
sudo systemctl daemon-reload
sudo systemctl enable lkf-ish-sync.service
sudo udevadm control --reload

echo "==> Building for the running kernel ($KVER), under a minute"
sudo "$LIB/lkf-ish-build" "$KVER"
echo "==> Building for other installed kernels (if any)"
sudo "$LIB/lkf-ish-sync"

echo "==> Binding the ISH (udev rule) and reloading intel_ishtp_eclite"
if [[ ! -e $ISH/driver ]]; then
	sudo udevadm trigger --action=add --settle "$ISH"
	sleep 3
fi
# the rule's power/wakeup only applies on "add"; set it now too (already-bound ISH)
[[ -w $ISH/power/wakeup || -e $ISH/power/wakeup ]] && echo enabled | sudo tee "$ISH/power/wakeup" >/dev/null
sudo modprobe -r intel_ishtp_eclite 2>/dev/null || true
sudo modprobe intel_ishtp_eclite
echo "modprobe loads: $(modinfo -n intel_ishtp_eclite)"
sleep 3
# BAT1's first probe fails if it ran against the unpatched module; retry the bind.
for p in /sys/bus/platform/devices/PNP0C0A:*; do
	[[ -e $p && ! -e $p/driver ]] && echo "$(basename "$p")" | sudo tee /sys/bus/platform/drivers/acpi-battery/bind >/dev/null 2>&1 || true
done
for i in $(seq 1 15); do
	[[ -e /sys/class/power_supply/BAT1 ]] && break
	sleep 1
done
echo
if [[ -e /sys/class/power_supply/BAT1 ]]; then
	echo "Battery: $(cat /sys/class/power_supply/BAT1/capacity)% ($(cat /sys/class/power_supply/BAT1/status)), AC online: $(cat /sys/class/power_supply/AC/online)"
	echo "Future rebuilds:  journalctl -f -t lkf-ish-build"
else
	echo "Installed, but no battery appeared. Kernel log:"
	sudo dmesg | grep -iE 'eclite|ishtp|BAT1|intel_ish' | tail -15
	exit 1
fi
