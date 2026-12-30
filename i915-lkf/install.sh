#!/usr/bin/env bash
# Install the Lakefield-patched i915 module as an override for the running kernel.
# Run from a terminal (uses sudo). Undo with ./uninstall.sh
set -euo pipefail

KVER=$(uname -r)
HERE=$(cd "$(dirname "$0")" && pwd)
KO="$HERE/linux-7.2.5/drivers/gpu/drm/i915/i915.ko"
DEST="/lib/modules/$KVER/updates/i915.ko.zst"

if [[ $(findmnt -no FSTYPE /) == overlay ]]; then
  echo "Root is a snapshot overlay; changes would be lost. Boot the normal entry (with module_blacklist=i915) and rerun." >&2
  exit 1
fi
[[ -f $KO ]] || { echo "Build output not found: $KO" >&2; exit 1; }

# Refuse to install a module built for a different kernel
built_for=$(modinfo -F vermagic "$KO" | awk '{print $1}')
[[ $built_for == "$KVER" ]] || { echo "Module is for $built_for, running $KVER" >&2; exit 1; }
aliases=$(modinfo -F alias "$KO"); [[ ${aliases,,} == *d00009840* ]] || { echo "Module lacks the 9840 alias; patch not applied?" >&2; exit 1; }

echo "==> Taking a snapper snapshot (bootable from the Limine 'Snapshots' menu)"
sudo snapper -c root create -d "before patched i915 (Lakefield 9840)"

echo "==> Installing $DEST"
strip --strip-debug -o "$HERE/i915.ko" "$KO"
zstd -q -19 -f --rm "$HERE/i915.ko" -o "$HERE/i915.ko.zst"
sudo install -Dm644 "$HERE/i915.ko.zst" "$DEST"
sudo depmod -a "$KVER"

echo "==> Installing the panel orientation kernel option and rebuilding the initramfs"
echo "    (puts i915 in the initramfs, so it also drives the LUKS prompt)"
sudo install -Dm644 "$HERE/lkf-panel-orientation.conf" /etc/limine-entry-tool.d/lkf-panel-orientation.conf
sudo /usr/bin/limine-mkinitcpio "$(cat "/lib/modules/$KVER/pkgbase")"

echo "==> Installing Mesa PCI ID shim unit (enable it only for GPU experiments)"
sudo install -Dm644 "$HERE/lkf-mesa-pciid.service" /etc/systemd/system/lkf-mesa-pciid.service
sudo systemctl daemon-reload
echo "    lkf-mesa-pciid.service is $(systemctl is-enabled lkf-mesa-pciid.service 2>/dev/null || echo disabled)"

echo "==> Verifying"
echo "modprobe will now load: $(modinfo -n i915)"
modinfo -F alias i915 | grep -i 'd00009840' >/dev/null && echo "9840 alias: present"
echo
echo "Done. Reboot to use it:  omarchy system reboot"
