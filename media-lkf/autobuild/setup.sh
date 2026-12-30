#!/usr/bin/env bash
# Install the Lakefield-patched intel-media-driver (VA-API iHD) and its automatic rebuild on
# intel-media-driver / intel-gmmlib / libva updates. Re-run after changing
# ../lakefield-9840-media.patch to deploy it (forces a rebuild). Undo with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
# Apps use the driver via LIBVA_DRIVERS_PATH=/usr/local/lib/lkf-media/dri:/usr/lib/dri
# (set in ~/.config/uwsm/env); package files are never touched.
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
LIB=/usr/local/lib/lkf-media

if [[ ${1:-} == --check ]]; then
	chk_file "$LIB/dri/iHD_drv_video.so"
	chk_file "$LIB/built-for"
	chk_file "$LIB/lkf-media-build"
	chk_file "$LIB/lkf-media-sync"
	chk_file "$LIB/lakefield-9840-media.patch"
	chk_file /etc/systemd/system/lkf-media-build.service
	chk_file /etc/systemd/system/lkf-media-sync.service
	chk_enabled lkf-media-sync.service
	chk_file /etc/pacman.d/hooks/91-lkf-media.hook
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	sudo systemctl disable lkf-media-sync.service 2>/dev/null || true
	sudo systemctl stop lkf-media-build.service 2>/dev/null || true
	sudo rm -f /etc/pacman.d/hooks/91-lkf-media.hook \
		/etc/systemd/system/lkf-media-sync.service /etc/systemd/system/lkf-media-build.service
	sudo rm -rf "$LIB" /var/cache/lkf-media
	sudo systemctl daemon-reload
	echo "Removed. Also drop LIBVA_DRIVERS_PATH from ~/.config/uwsm/env."
	exit 0
fi

# Retired 2026-10-05: the patched i915 reports the chip as Ice Lake GT2 (0x8a52), so the stock
# intel-media-driver works (bit-exact decode, 0 hangs). Installing is refused unless forced.
if [[ ${LKF_MEDIA_FORCE:-} != 1 ]]; then
	echo "media-lkf is retired: the stock intel-media-driver works with the patched i915." >&2
	echo "Use --remove to uninstall an old copy; LKF_MEDIA_FORCE=1 installs anyway." >&2
	exit 1
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo systemctl stop lkf-media-build.service 2>/dev/null || true
sudo install -Dm755 "$HERE/lkf-media-build" "$LIB/lkf-media-build"
sudo install -Dm755 "$HERE/lkf-media-sync" "$LIB/lkf-media-sync"
sudo install -Dm644 "$HERE/../lakefield-9840-media.patch" "$LIB/lakefield-9840-media.patch"
sudo install -Dm644 "$HERE/lkf-media-build.service" /etc/systemd/system/lkf-media-build.service
sudo install -Dm644 "$HERE/lkf-media-sync.service" /etc/systemd/system/lkf-media-sync.service
sudo install -Dm644 "$HERE/91-lkf-media.hook" /etc/pacman.d/hooks/91-lkf-media.hook
sudo rm -f "$LIB/built-for"   # force a rebuild with the (possibly changed) patch
sudo systemctl daemon-reload
sudo systemctl enable lkf-media-sync.service
echo "Installed. Starting the first build in the background (~25 min):"
sudo "$LIB/lkf-media-sync"
echo "Follow progress with:  journalctl -f -t lkf-media-build"
