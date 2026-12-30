#!/usr/bin/env bash
# Remove the patched i915 override and go back to the stock (llvmpipe) setup.
set -euo pipefail

KVER=${1:-$(uname -r)}
sudo rm -f "/lib/modules/$KVER/updates/i915.ko.zst"
sudo depmod -a "$KVER"
sudo rm -f /etc/limine-entry-tool.d/lkf-panel-orientation.conf
# the initramfs still contains the patched i915 until it is rebuilt
sudo /usr/bin/limine-mkinitcpio "$(cat "/lib/modules/$KVER/pkgbase")"
sudo systemctl disable --now lkf-mesa-pciid.service 2>/dev/null || true
sudo rm -f /etc/systemd/system/lkf-mesa-pciid.service
sudo systemctl daemon-reload
echo "Removed. modprobe now resolves i915 to: $(modinfo -k "$KVER" -n i915)"
