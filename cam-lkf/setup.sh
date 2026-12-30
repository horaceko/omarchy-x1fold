#!/usr/bin/env bash
# Install the turned webcam for the X1 Fold: v4l2loopback (DKMS, so kernel updates rebuild it
# by themselves) with one virtual camera "Integrated Camera" (/dev/video10), the relay
# lkf-camera-relay (Rust, built here from relay/) that feeds it with the real camera's frames
# turned to the orientation lkf-rotate reports (needs fold-lkf's rotation installed), and a
# udev rule hiding the real camera from apps so they use the turned one. The relay decodes on
# the GPU (needs media-lkf's VA-API driver and the Vulkan driver, i.e. i915-lkf's GPU setup).
# Run as the user (uses sudo); the relay runs as lkf-camera-relay@$USER.service.
# Re-run after changing any file here. Undo everything with: ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../lib/lkf-common.sh"
LIB=/usr/local/lib/lkf-cam
UNIT="lkf-camera-relay@$USER.service"
RULE=/etc/udev/rules.d/72-lkf-camera.rules

retrigger_camera() {
	sudo udevadm control --reload
	sudo udevadm trigger --action=change --subsystem-match=video4linux \
		--property-match=ID_VENDOR_ID=174f
	sudo udevadm settle
}

if [[ ${1:-} == --check ]]; then
	echo "kernel: $(uname -r)"
	if modinfo -k "$(uname -r)" v4l2loopback >/dev/null 2>&1; then
		echo "  ok:      v4l2loopback module for $(uname -r)"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: v4l2loopback module for $(uname -r)"; CHK_MISS=$((CHK_MISS + 1))
	fi
	chk_file "$LIB/lkf-camera-relay"
	chk_file /etc/systemd/system/lkf-camera-relay@.service
	chk_enabled "$UNIT"
	chk_file /etc/modprobe.d/lkf-camera.conf
	chk_file /etc/modules-load.d/lkf-camera.conf
	chk_file "$RULE"
	chk_file /dev/video10
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	sudo systemctl disable --now "lkf-camera-relay@*.service" 2>/dev/null || true
	sudo systemctl disable --now "$UNIT" 2>/dev/null || true
	sudo rm -f /etc/systemd/system/lkf-camera-relay@.service "$RULE" \
		/etc/modprobe.d/lkf-camera.conf /etc/modules-load.d/lkf-camera.conf
	sudo rm -rf "$LIB"
	sudo systemctl daemon-reload
	sudo modprobe -r v4l2loopback 2>/dev/null || true
	retrigger_camera
	echo "Removed. The real camera is visible to apps again (if an app still can't open it,"
	echo "reboot). v4l2loopback-dkms stays installed (sudo pacman -R v4l2loopback-dkms)."
	exit 0
fi

lkf_preflight
lkf_no_overlay
lkf_record_user

echo "==> Installing v4l2loopback (DKMS build for the installed kernels, a minute or so) and build tools"
sudo pacman -S --needed --noconfirm v4l2loopback-dkms rust shaderc clang libva
echo "==> Building the relay (first time a few minutes: downloads and builds its crates)"
(cd "$HERE/relay" && cargo build --release --locked)
sudo install -Dm755 "$HERE/relay/target/release/lkf-camera-relay" "$LIB/lkf-camera-relay"
sudo install -Dm644 "$HERE/lkf-camera-relay@.service" /etc/systemd/system/lkf-camera-relay@.service
sudo install -Dm644 "$HERE/lkf-camera.modprobe.conf" /etc/modprobe.d/lkf-camera.conf
echo v4l2loopback | sudo tee /etc/modules-load.d/lkf-camera.conf >/dev/null
sudo install -Dm644 "$HERE/72-lkf-camera.rules" "$RULE"
sudo systemctl daemon-reload

echo "==> Loading v4l2loopback"
sudo systemctl stop "$UNIT" 2>/dev/null || true
sudo modprobe -r v4l2loopback 2>/dev/null || true
sudo modprobe v4l2loopback

echo "==> Hiding the real camera from apps"
retrigger_camera
for dev in /sys/class/video4linux/video*; do
	props=$(udevadm info -q property -p "$dev")
	[[ $'\n'$props$'\n' == *$'\nID_VENDOR_ID=174f\n'* &&
		$'\n'$props$'\n' == *$'\nID_USB_INTERFACE_NUM=00\n'* ]] || continue
	# the ACL given at login stays until the next login otherwise
	sudo setfacl -b "/dev/$(basename "$dev")"
done

sudo systemctl enable --now "$UNIT"
sudo systemctl restart "$UNIT"
sleep 2
echo
echo "Relay: $(systemctl is-active "$UNIT")"
journalctl -b -u "$UNIT" --no-pager -n 5 -o cat || true
ls -l /dev/video*
echo "Apps should now offer \"Integrated Camera\". Logs: journalctl -u $UNIT"
