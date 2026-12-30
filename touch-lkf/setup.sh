#!/usr/bin/env bash
# Install touch + pen support for the X1 Fold: the out-of-tree ithc driver (Intel Touch Host
# Controller, github.com/quo/ithc-linux) with ithc-lkf.patch, as a DKMS module, so pacman's
# dkms hook rebuilds it on kernel updates. Loads it right away. See README.md.
# The patch makes MSI work by pointing the THC's own interrupt remapping entry at the
# requester ID the hardware really uses (01:05.0); --intx instead sets `options ithc intx=1`
# (legacy interrupt line, occasional lost interrupts recovered within ~100 ms; no change to
# the IOMMU entry). Plain re-run = back to the default.
# With --intx it also installs the dock workaround: a udev rule re-probes ithc on every keyboard
# dock change (90-lkf-touch.rules -> lkf-touch-reprobe.service -> lkf-touch-reprobe). MSI mode
# doesn't need it (removed if an older install left it).
# Always installed: 91-lkf-touch-dock.rules -> lkf-touch-dock sets ithc's lkf_visible_rows from the
# dock state, so touch keeps working on the visible half while docked.
# Mapping touch/pen to the rotated / half screen is in fold-lkf's fold-dock.lua.
# Re-run after changing ithc-lkf.patch. Undo with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
# Usage: ./setup.sh [--intx | --remove | --check]
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../lib/lkf-common.sh"
REPO=https://github.com/quo/ithc-linux
COMMIT=6d53c9c21797df5da975bd27db22bd89ee0cead3
NAME=ithc
VER=0.1.lkf4
SRC=/usr/src/$NAME-$VER
KVER=$(uname -r)
LIB=/usr/local/lib/lkf-touch
RULE=/etc/udev/rules.d/90-lkf-touch.rules
DOCKRULE=/etc/udev/rules.d/91-lkf-touch-dock.rules
UNIT=/etc/systemd/system/lkf-touch-reprobe.service
MODCONF=/etc/modprobe.d/lkf-touch.conf

# Unload whatever ithc is loaded (modprobe -r can't when the module isn't installed yet,
# e.g. a test build loaded with insmod).
unload() {
	sudo modprobe -r "$NAME" 2>/dev/null || sudo rmmod "$NAME" 2>/dev/null || true
}

remove_all() {
	local v
	for v in $(dkms status -m "$NAME" 2>/dev/null | sed -n "s|^$NAME/\([^,:]*\).*|\1|p" | sort -u); do
		sudo dkms remove -m "$NAME" -v "$v" --all || true
		sudo rm -rf "/usr/src/$NAME-$v"
	done
}

if [[ ${1:-} == --check ]]; then
	echo "kernel: $KVER"
	if modinfo -k "$KVER" "$NAME" >/dev/null 2>&1; then
		echo "  ok:      $NAME module for $KVER ($(modinfo -k "$KVER" -n "$NAME"))"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: $NAME module for $KVER"; CHK_MISS=$((CHK_MISS + 1))
	fi
	chk_file "$SRC/dkms.conf"
	chk_file "$LIB/lkf-touch-dock"
	chk_file "$DOCKRULE"
	if [[ -e $MODCONF ]]; then
		echo "interrupt mode: INTx ($MODCONF)"
		chk_file "$LIB/lkf-touch-reprobe"
		chk_file "$UNIT"
		chk_file "$RULE"
	else
		echo "interrupt mode: MSI with requester ID fix (default)"
		for f in "$LIB/lkf-touch-reprobe" "$UNIT" "$RULE"; do
			if [[ -e $f ]]; then echo "  leftover: $f (dock re-probe not needed with MSI; re-run setup.sh to remove)"
			else echo "  not needed: $f"; fi
		done
	fi
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	unload
	remove_all
	sudo rm -rf "$RULE" "$DOCKRULE" "$UNIT" "$LIB" "$MODCONF"
	sudo systemctl daemon-reload
	sudo udevadm control --reload
	echo "Removed. Touch and pen are off."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

sudo pacman -S --needed --noconfirm dkms
[[ -d /usr/lib/modules/$KVER/build ]] ||
	{ echo "Kernel headers for $KVER are missing (linux-omarchy-headers)." >&2; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "==> Fetching ithc ($COMMIT)"
# fetch the pinned commit itself (git checks every object against its hash, unlike a tarball)
git -c init.defaultBranch=lkf init -q "$tmp/src"
git -C "$tmp/src" fetch -q --depth 1 "$REPO" "$COMMIT"
git -C "$tmp/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
[[ $(git -C "$tmp/src" rev-parse HEAD) == "$COMMIT" ]] || { echo "fetched ithc is not $COMMIT" >&2; exit 1; }
rm -rf "$tmp/src/.git"
patch -d "$tmp/src/src" -p1 < "$HERE/ithc-lkf.patch"
sed -i "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"$VER\"/" "$tmp/src/dkms.conf"

echo "==> Installing as DKMS module $NAME/$VER (build ~30 s)"
unload
remove_all
sudo mkdir -p "$SRC"
sudo cp -r "$tmp/src/Makefile" "$tmp/src/dkms.conf" "$tmp/src/src" "$SRC/"
sudo dkms install -m "$NAME" -v "$VER" -k "$KVER"
# Other installed kernels that have headers.
for k in /usr/lib/modules/*/build; do
	k=$(basename "$(dirname "$k")")
	[[ $k == "$KVER" ]] && continue
	sudo dkms install -m "$NAME" -v "$VER" -k "$k" || echo "warning: build for $k failed" >&2
done

if [[ ${1:-} == --intx ]]; then
	echo "==> Installing the dock workaround (udev rule + lkf-touch-reprobe.service)"
	sudo install -Dm755 "$HERE/lkf-touch-reprobe" "$LIB/lkf-touch-reprobe"
	sudo install -Dm644 "$HERE/lkf-touch-reprobe.service" "$UNIT"
	sudo install -Dm644 "$HERE/90-lkf-touch.rules" "$RULE"
	echo "==> Interrupt mode: legacy INTx ($MODCONF)"
	echo "options ithc intx=1  # x1fold/touch-lkf: INTx instead of MSI (see README.md)" |
		sudo tee "$MODCONF" >/dev/null
else
	if [[ -e $RULE || -e $UNIT || -e $LIB/lkf-touch-reprobe ]]; then
		echo "==> Removing the dock workaround from an older install (not needed with MSI)"
		sudo rm -rf "$RULE" "$UNIT" "$LIB/lkf-touch-reprobe"
	fi
	echo "==> Interrupt mode: MSI with the requester ID fix (default)"
	sudo rm -f "$MODCONF"
fi
echo "==> Installing the dock state helper (touch on the visible half while docked)"
sudo install -Dm755 "$HERE/lkf-touch-dock" "$LIB/lkf-touch-dock"
sudo install -Dm644 "$HERE/91-lkf-touch-dock.rules" "$DOCKRULE"
sudo systemctl daemon-reload
sudo udevadm control --reload

echo "==> Loading $NAME"
unload
sudo modprobe "$NAME"
sudo "$LIB/lkf-touch-dock"
echo "loaded: $(modinfo -n "$NAME") ($(cat /sys/module/$NAME/srcversion 2>/dev/null) = installed $(modinfo -F srcversion "$NAME"))"
for i in $(seq 1 10); do
	compgen -G '/sys/bus/pci/devices/0000:00:11.0/*/input/input*' >/dev/null && break
	sleep 1
done
echo
found=0
for e in /sys/class/input/event*; do
	readlink -f "$e/device" | grep -q '0000:00:11' || continue
	echo "  /dev/input/$(basename "$e"): $(cat "$e/device/name")"
	found=1
done
sudo dmesg | tail -40 | grep -E 'ithc .*(MSI|INTx|requester|falling back|unexpected)' || true
grep ithc /proc/interrupts || true
if [[ $found == 1 ]]; then
	echo "Touch/pen input devices are up. Kernel log: sudo dmesg | grep ithc"
else
	echo "Installed, but no input device appeared. Kernel log:"
	sudo dmesg | grep -iE 'ithc|0000:00:11|DMAR' | tail -20
	exit 1
fi
