#!/usr/bin/env bash
# Shared helpers for the setup.sh scripts. Source it, don't run it:
#   source "$HERE/../../lib/lkf-common.sh"     (path relative to the script's own location)
#
#   lkf_preflight        refuse unless this is an X1 Fold Gen 1 (override: LKF_FORCE=1)
#   lkf_no_overlay       refuse to install on a snapshot/overlay boot
#   lkf_record_user      remember the desktop user in /etc/lkf/config (build notifications)
#   chk_file / chk_enabled / chk_finish   building blocks for each script's --check
#                        (exit 0 = fully installed, 1 = not installed, 2 = partial)

LKF_CONFIG=/etc/lkf/config

# "vendor device subvendor subsystem" of the GPU, from PCI config space. With the Mesa shim
# (lkf-mesa-pciid.service) active, sysfs `device` and lspci say 0x8a52, so don't use those.
lkf_gpu_ids() {
	local cfg=/sys/bus/pci/devices/0000:00:02.0/config v d sv sd
	[[ -r $cfg ]] || return 1
	read -r v d <<<"$(od -An -v -tx2 -j0 -N4 "$cfg")"
	read -r sv sd <<<"$(od -An -v -tx2 -j44 -N4 "$cfg")"
	[[ -n $v && -n $d && -n $sv && -n $sd ]] || return 1
	echo "$v $d $sv $sd"
}

lkf_preflight() {
	local want="8086 9840 17aa 22c6" got
	got=$(lkf_gpu_ids) || got=unreadable
	[[ $got == "$want" ]] && return 0
	if [[ ${LKF_FORCE:-} == 1 ]]; then
		echo "WARNING: LKF_FORCE=1: this does not look like a ThinkPad X1 Fold Gen 1 (GPU config" >&2
		echo "WARNING: space says '$got', expected '$want'). Installing anyway; the patches" >&2
		echo "WARNING: are Lakefield-specific and can break the display or boot on other hardware." >&2
		return 0
	fi
	echo "This machine does not look like a ThinkPad X1 Fold Gen 1 (GPU 0000:00:02.0: PCI IDs" >&2
	echo "'$got', expected '$want' = 8086:9840, subsystem 17aa:22c6). Refusing to install." >&2
	echo "Override with LKF_FORCE=1 at your own risk." >&2
	exit 1
}

lkf_no_overlay() {
	if [[ $(findmnt -no FSTYPE /) == overlay ]]; then
		echo "Root is a snapshot overlay; changes would be lost. Boot the normal entry and rerun." >&2
		exit 1
	fi
}

# Create/update only the LKF_USER line of /etc/lkf/config (shared by all components, so
# --remove never deletes it). The build services run as root and read it to know whom to notify.
lkf_record_user() {
	local u=${SUDO_USER:-${USER:-$(id -un)}} tmp
	[[ $u != root ]] || return 0
	tmp=$(mktemp)
	{ grep -v '^LKF_USER=' "$LKF_CONFIG" 2>/dev/null || true; echo "LKF_USER=$u"; } >"$tmp"
	sudo install -Dm644 "$tmp" "$LKF_CONFIG"
	rm -f "$tmp"
}

CHK_OK=0
CHK_MISS=0
chk_file() { # path
	if [[ -e $1 ]]; then
		echo "  ok:      $1"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: $1"; CHK_MISS=$((CHK_MISS + 1))
	fi
}
chk_enabled() { # unit [global]  (global = enabled for all users' sessions)
	local scope=()
	[[ ${2:-} == global ]] && scope=(--global)
	if systemctl "${scope[@]}" is-enabled "$1" >/dev/null 2>&1; then
		echo "  ok:      $1 enabled"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: $1 enabled"; CHK_MISS=$((CHK_MISS + 1))
	fi
}
chk_finish() {
	if ((CHK_OK == 0)); then
		echo "status: not installed"; exit 1
	elif ((CHK_MISS == 0)); then
		echo "status: installed"; exit 0
	else
		echo "status: partial ($CHK_MISS missing)"; exit 2
	fi
}
