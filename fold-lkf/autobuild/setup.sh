#!/usr/bin/env bash
# Install keyboard-on-screen support for the X1 Fold: the lkf_fold_dock module (reports
# whether the keyboard lies on the lower half of the screen) as a DKMS module (pacman's dkms
# hook rebuilds it on kernel updates), and the Hyprland helper
# /usr/local/share/lkf-fold/fold-dock.lua that shrinks the desktop to the top half while it
# does. Needs battery support (ish-lkf) installed: the state is read through the ISH EC-Lite.
# Also installs automatic rotation: iio-sensor-proxy (reads the ISH accelerometer) and
# lkf-rotate, a user service passing its orientation to fold-dock.lua.
# Also installs lkf-fold-anim (user service: blurs and darkens the screen as the device folds
# shut, from the hinge angle) and the udev rule 70-lkf-hinge.rules that enables the ISH hinge
# sensor's IIO buffer at boot and gives the logged-in user the node.
# Also patches Omarchy's shell (Ui/ScreenMoveRemap.qml flashed the bar on every rotation);
# the pacman hook 92-lkf-omarchy-shell.hook re-applies the patch after omarchy updates.
# Run as the user (uses sudo). Re-run after changing ../lkf_fold_dock.c, ../fold-dock.lua,
# ../lkf-rotate, ../lkf-fold-anim or the rules/units here. An older install with the own
# autobuild pipeline (build script, sync and build units, pacman hook, modules in updates/) is
# migrated: those pieces are removed.
# Undo everything (including installed modules) with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
LIB=/usr/local/lib/lkf-fold
SHARE=/usr/local/share/lkf-fold
KVER=$(uname -r)
NAME=lkf_fold_dock
VER=1.0   # bump (and ../dkms.conf's PACKAGE_VERSION) when the module source changes
SRC=/usr/src/$NAME-$VER
DEV=/sys/bus/platform/devices/LEN009E:00
HINGE_RULE=/etc/udev/rules.d/70-lkf-hinge.rules

hinge_dev() { # sysfs dir of the hinge IIO device (name "hinge"), if any
	local d
	for d in /sys/bus/iio/devices/iio:device*; do
		[[ $(cat "$d/name" 2>/dev/null) == hinge ]] && { echo "$d"; return 0; }
	done
	return 1
}

# Old autobuild pieces (before DKMS). Left in place, updates/ would shadow updates/dkms/.
OLD_FILES=("$LIB/lkf-fold-build" "$LIB/lkf-fold-sync" "$LIB/lkf_fold_dock.c" "$LIB/Kbuild"
	/etc/systemd/system/lkf-fold-build@.service /etc/systemd/system/lkf-fold-sync.service
	/etc/pacman.d/hooks/91-lkf-fold.hook /var/cache/lkf-fold)

remove_old_autobuild() {
	local f mod kver found=0
	[[ -e /etc/systemd/system/lkf-fold-sync.service ]] &&
		{ sudo systemctl disable lkf-fold-sync.service 2>/dev/null || true; }
	sudo systemctl stop 'lkf-fold-build@*.service' 2>/dev/null || true
	for f in "${OLD_FILES[@]}"; do
		[[ -e $f ]] || continue
		sudo rm -rf "$f"; echo "Removed old autobuild piece: $f"; found=1
	done
	for mod in /usr/lib/modules/*/updates/lkf_fold_dock.ko.zst; do
		[[ -f $mod ]] || continue
		kver=$(basename "$(dirname "$(dirname "$mod")")")
		sudo rm -f "$mod"
		sudo depmod -a "$kver"
		echo "Removed old autobuild module: $mod"; found=1
	done
	if ((found)); then sudo systemctl daemon-reload; fi
	return 0
}

remove_dkms() {
	local v
	for v in $(dkms status -m "$NAME" 2>/dev/null | sed -n "s|^$NAME/\([^,:]*\).*|\1|p" | sort -u); do
		sudo dkms remove -m "$NAME" -v "$v" --all || true
		sudo rm -rf "/usr/src/$NAME-$v"
	done
}

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	mod=$(modinfo -k "$KVER" -n "$NAME" 2>/dev/null || true)
	if [[ $mod == */updates/dkms/* ]]; then
		echo "  ok:      $NAME module for $KVER ($mod)"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: $NAME DKMS module for $KVER (modinfo: ${mod:-none})"; CHK_MISS=$((CHK_MISS + 1))
	fi
	chk_file "$SRC/dkms.conf"
	chk_file "$LIB/lkf-rotate"
	chk_file "$SHARE/fold-dock.lua"
	chk_file /etc/systemd/user/lkf-rotate.service
	chk_enabled lkf-rotate.service global
	chk_file "$DEV/docked"
	chk_file "$LIB/lkf-fold-anim"
	chk_file /etc/systemd/user/lkf-fold-anim.service
	chk_enabled lkf-fold-anim.service global
	chk_file "$HINGE_RULE"
	if hd=$(hinge_dev); then
		echo "  info:    hinge $hd buffer/enable = $(cat "$hd/buffer/enable" 2>/dev/null)"
		if [[ -r /dev/$(basename "$hd") ]]; then echo "  info:    hinge node readable by $USER"
		else echo "  info:    hinge node NOT readable by $USER (no uaccess ACL; log in again or re-run setup.sh)"; fi
	else
		echo "  info:    no hinge IIO device"
	fi
	chk_file "$LIB/lkf-omarchy-shell-patch"
	chk_file /etc/pacman.d/hooks/92-lkf-omarchy-shell.hook
	if [[ -x $LIB/lkf-omarchy-shell-patch ]]; then
		rc=0
		LKF_SHELL_PATCH=$LIB/omarchy-shell-remap.patch "$LIB/lkf-omarchy-shell-patch" --status >/dev/null 2>&1 || rc=$?
		if ((rc == 0)); then
			echo "  ok:      Omarchy shell fix applied"; CHK_OK=$((CHK_OK + 1))
		else
			echo "  MISSING: Omarchy shell fix not applied (status $rc; 2 = upstream changed)"; CHK_MISS=$((CHK_MISS + 1))
		fi
	fi
	for f in "${OLD_FILES[@]}" /usr/lib/modules/*/updates/lkf_fold_dock.ko.zst; do
		[[ -e $f ]] && echo "  leftover: $f (old autobuild piece; re-run setup.sh to remove)"
	done
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	systemctl --user stop lkf-rotate.service 2>/dev/null || true
	sudo systemctl --global disable lkf-rotate.service 2>/dev/null || true
	sudo rm -f /etc/systemd/user/lkf-rotate.service
	systemctl --user daemon-reload
	rm -f "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/lkf-orientation"
	systemctl --user stop lkf-fold-anim.service 2>/dev/null || true
	sudo systemctl --global disable lkf-fold-anim.service 2>/dev/null || true
	sudo rm -f /etc/systemd/user/lkf-fold-anim.service "$LIB/lkf-fold-anim" "$HINGE_RULE"
	systemctl --user daemon-reload
	if hd=$(hinge_dev); then   # back to the stock state: buffer off, 10 Hz
		echo 0 | sudo tee "$hd/buffer/enable" >/dev/null || true
		echo 10 | sudo tee "$hd/in_angl_sampling_frequency" >/dev/null || true
	fi
	sudo udevadm control --reload
	sudo modprobe -r "$NAME" 2>/dev/null || sudo rmmod "$NAME" 2>/dev/null || true
	remove_dkms
	remove_old_autobuild
	shell_reverted=0
	if [[ -x $LIB/lkf-omarchy-shell-patch ]]; then
		sudo "$LIB/lkf-omarchy-shell-patch" --revert || true
		shell_reverted=1
	fi
	sudo rm -f /etc/pacman.d/hooks/92-lkf-omarchy-shell.hook
	sudo rm -rf "$LIB" "$SHARE"
	sudo systemctl daemon-reload
	if ((shell_reverted)); then omarchy-restart-shell >/dev/null 2>&1 || true; fi
	echo "Removed. ~/.config/hypr/monitors.lua falls back to a plain hl.monitor() if it uses"
	echo "the pcall(dofile, ...) form; otherwise restore its hl.monitor() line."
	echo "iio-sensor-proxy stays installed (sudo pacman -R iio-sensor-proxy to remove it)."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo pacman -S --needed --noconfirm iio-sensor-proxy dkms
[[ -d /usr/lib/modules/$KVER/build ]] ||
	{ echo "Kernel headers for $KVER are missing (linux-omarchy-headers)." >&2; exit 1; }
sudo install -Dm755 "$HERE/../lkf-rotate" "$LIB/lkf-rotate"
sudo install -Dm644 "$HERE/lkf-rotate.service" /etc/systemd/user/lkf-rotate.service
sudo install -Dm644 "$HERE/../fold-dock.lua" "$SHARE/fold-dock.lua"
sudo install -Dm755 "$HERE/../lkf-omarchy-shell-patch" "$LIB/lkf-omarchy-shell-patch"
sudo install -Dm644 "$HERE/../omarchy-shell-remap.patch" "$LIB/omarchy-shell-remap.patch"
sudo install -Dm644 "$HERE/92-lkf-omarchy-shell.hook" /etc/pacman.d/hooks/92-lkf-omarchy-shell.hook
sudo "$LIB/lkf-omarchy-shell-patch"
rc=0
"$LIB/lkf-omarchy-shell-patch" --status >/dev/null 2>&1 || rc=$?
if ((rc == 0)); then
	omarchy-restart-shell >/dev/null 2>&1 ||
		echo "Restart the Omarchy shell to load the fix: omarchy restart shell"
fi

remove_old_autobuild

sudo install -Dm755 "$HERE/../lkf-fold-anim" "$LIB/lkf-fold-anim"
sudo install -Dm644 "$HERE/lkf-fold-anim.service" /etc/systemd/user/lkf-fold-anim.service
sudo install -Dm644 "$HERE/70-lkf-hinge.rules" "$HINGE_RULE"
sudo udevadm control --reload
sudo udevadm trigger --action=add --attr-match=name=hinge -s iio   # apply without a reboot
# A later "change" event, as during boot, must keep the uaccess tag (it did not before).
sudo udevadm trigger --action=change --attr-match=name=hinge -s iio
sudo udevadm settle
sudo systemctl --global enable lkf-fold-anim.service
systemctl --user daemon-reload
systemctl --user restart lkf-fold-anim.service ||
	echo "lkf-fold-anim did not start (needs a graphical session; it starts at the next login)"

echo "==> Installing as DKMS module $NAME/$VER (build a few seconds)"
sudo modprobe -r "$NAME" 2>/dev/null || sudo rmmod "$NAME" 2>/dev/null || true
remove_dkms
sudo mkdir -p "$SRC"
sudo install -m644 "$HERE/../lkf_fold_dock.c" "$HERE/../Kbuild" "$SRC/"
sudo install -m644 "$HERE/../dkms.conf" "$SRC/dkms.conf"
sudo sed -i "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"$VER\"/" "$SRC/dkms.conf"
sudo dkms install -m "$NAME" -v "$VER" -k "$KVER"
# Other installed kernels that have headers.
for k in /usr/lib/modules/*/build; do
	k=$(basename "$(dirname "$k")")
	[[ $k == "$KVER" ]] && continue
	sudo dkms install -m "$NAME" -v "$VER" -k "$k" || echo "warning: build for $k failed" >&2
done

echo "==> Loading $NAME"
sudo rmmod "$NAME" 2>/dev/null || true
sudo modprobe "$NAME"
echo "modprobe loads: $(modinfo -n "$NAME")"
for i in $(seq 1 30); do
	[[ $(cat "$DEV/docked" 2>/dev/null) != -1 ]] && break
	sleep 1
done
echo
if [[ -e $DEV/docked ]]; then
	echo "Keyboard on screen: $(cat "$DEV/docked") (1 = yes, 0 = no, -1 = unknown); visible area: $(cat "$DEV/half_area")"
	if grep -q fold-dock.lua ~/.config/hypr/monitors.lua 2>/dev/null; then
		hyprctl reload >/dev/null 2>&1 || true   # monitors.lua loads the helper at config load
		sudo systemctl --global enable lkf-rotate.service
		systemctl --user daemon-reload
		systemctl --user restart lkf-rotate.service
		echo "Rotation: lkf-rotate $(systemctl --user is-active lkf-rotate.service)," \
			"orientation $(/usr/local/lib/lkf-fold/lkf-rotate status)"
	else
		echo "Hyprland: make ~/.config/hypr/monitors.lua use $SHARE/fold-dock.lua (see its header)."
	fi
else
	echo "Installed, but LEN009E:00 has no docked attribute. Kernel log:"
	sudo dmesg | grep -iE 'lkf-fold|LEN009E' | tail -10
	exit 1
fi
