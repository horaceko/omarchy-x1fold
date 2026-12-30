#!/usr/bin/env bash
# Install IR face unlock for the X1 Fold with the AUR package howdy-next: the IR camera's
# emitter is switched on by lkf-ir-emitter (udev rule at camera enumeration, and before each
# PAM face check), howdy is configured for the IR node, your face is enrolled, and PAM is set
# up so that sudo, polkit (pkexec, GUI prompts) and the Omarchy lock screen accept your face.
# The lock screen needs ./omarchy-lock-face.patch (a patch to Omarchy's shell lock plugin) and
# the polkit dialog ./omarchy-polkit-face.patch (face icon while howdy scans, like its fingerprint
# mode); the pacman hooks 92-lkf-face-shell.hook / 92-lkf-face-polkit.hook re-apply them after
# omarchy updates. Passwords keep
# working everywhere: face is "sufficient" for sudo/polkit, a parallel PAM service on the
# lock screen.
# Run as the user (uses sudo; yay builds the AUR package). Re-run after changing any file here.
# Add another enrolment (pose/lighting): ./setup.sh --add
# Undo everything (PAM, patch, hook, rule, tools; keeps howdy-next and your models):
#   ./setup.sh --remove
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../lib/lkf-common.sh"
LIB=/usr/local/lib/lkf-face
IR_DEV=/dev/v4l/by-path/pci-0000:00:14.0-usb-0:2.1:1.2-video-index0
RULE=/etc/udev/rules.d/73-lkf-face-ir.rules
HOOK=/etc/pacman.d/hooks/92-lkf-face-shell.hook
POLKIT_HOOK=/etc/pacman.d/hooks/92-lkf-face-polkit.hook
PAM_HOWDY=/usr/lib/security/pam_howdy.so
MARK='# lkf-face: face unlock (face-lkf/setup.sh)'
CREATED='# lkf-face: created by face-lkf/setup.sh'
EXEC_RULE="auth       optional     pam_exec.so quiet $LIB/lkf-ir-emitter --on"
# Same arguments as the pacman hook.
PATCH_ARGS=(--patch "$LIB/omarchy-lock-face.patch" --target plugins/lock/Service.qml --name face-unlock)
POLKIT_PATCH_ARGS=(--patch "$LIB/omarchy-polkit-face.patch" --target plugins/polkit/PolkitAgent.qml --name face-polkit)

# Rule lines (after the marker) per PAM file.
SUDO_RULES=("$EXEC_RULE" "auth       sufficient   pam_howdy.so workaround=native")
POLKIT_RULES=("$EXEC_RULE" "auth       sufficient   pam_howdy.so")

# Insert "$2" (text, may be several lines) right after the #%PAM-1.0 line of file "$1" (or at
# the top if there is none); print the result.
pam_insert() { # file text
	TXT=$2 awk '
		function emit() { if (!done) { print ENVIRON["TXT"]; done = 1 } }
		NR == 1 && $0 !~ /^#%PAM-1\.0/ { emit() }
		{ print }
		/^#%PAM-1\.0/ { emit() }
	' "$1"
}

# Print file "$1" without the marker line and the rule lines ("$@" after the file) right after it.
pam_strip() { # file rules...
	local f=$1 r=""
	shift
	for l in "$@"; do r+="$l"$'\n'; done
	MARK=$MARK RULES=$r awk '
		BEGIN { n = split(ENVIRON["RULES"], a, "\n"); for (i = 1; i < n; i++) rule[a[i]] = 1 }
		$0 == ENVIRON["MARK"] { skip = 1; next }
		skip && ($0 in rule) { next }
		{ skip = 0; print }
	' "$f"
}

# Install tmp file "$1" as /etc/pam.d/"$2" without ever leaving a half-written file.
pam_write() { # tmpfile name
	sudo install -m644 -o root -g root "$1" "/etc/pam.d/.$2.lkf-face.new"
	sudo mv -f "/etc/pam.d/.$2.lkf-face.new" "/etc/pam.d/$2"
}

pam_backup() { # name
	[[ -e /etc/pam.d/$1 && ! -e /etc/pam.d/$1.lkf-face.bak ]] &&
		sudo cp -p "/etc/pam.d/$1" "/etc/pam.d/$1.lkf-face.bak"
	return 0
}

pam_has_marker() { # name
	grep -qxF "$MARK" "/etc/pam.d/$1" 2>/dev/null
}

# Add the marker + rules to /etc/pam.d/"$1" (no-op if present). Rules = remaining arguments.
pam_add_block() { # name rules...
	local name=$1 tmp text
	shift
	if pam_has_marker "$name"; then echo "  /etc/pam.d/$name: already set up"; return 0; fi
	text=$MARK$'\n'$(printf '%s\n' "$@")
	text=${text%$'\n'}
	pam_backup "$name"
	tmp=$(mktemp)
	pam_insert "/etc/pam.d/$name" "$text" >"$tmp"
	pam_write "$tmp" "$name"
	rm -f "$tmp"
	echo "  /etc/pam.d/$name: face rule added"
}

pam_add_polkit() {
	local tmp base
	if [[ -e /etc/pam.d/polkit-1 ]]; then
		pam_add_block polkit-1 "${POLKIT_RULES[@]}"
		return
	fi
	if pam_has_marker polkit-1; then return 0; fi
	[[ -r /usr/lib/pam.d/polkit-1 ]] ||
		{ echo "  no /etc/pam.d/polkit-1 and no /usr/lib/pam.d/polkit-1; skipping polkit" >&2; return 0; }
	base=$(mktemp)
	tmp=$(mktemp)
	pam_insert /usr/lib/pam.d/polkit-1 "$MARK"$'\n'"${POLKIT_RULES[0]}"$'\n'"${POLKIT_RULES[1]}" >"$base"
	pam_insert "$base" "$CREATED" >"$tmp"
	pam_write "$tmp" polkit-1
	rm -f "$base" "$tmp"
	echo "  /etc/pam.d/polkit-1: created from /usr/lib/pam.d/polkit-1 with the face rule"
}

pam_remove() {
	local name tmp
	for name in sudo polkit-1; do
		[[ -e /etc/pam.d/$name ]] || continue
		if grep -qxF "$CREATED" "/etc/pam.d/$name"; then
			sudo rm -f "/etc/pam.d/$name"; echo "Removed /etc/pam.d/$name (created by face-lkf)"
		elif pam_has_marker "$name"; then
			tmp=$(mktemp)
			if [[ $name == sudo ]]; then
				pam_strip "/etc/pam.d/$name" "${SUDO_RULES[@]}" >"$tmp"
			else
				pam_strip "/etc/pam.d/$name" "${POLKIT_RULES[@]}" >"$tmp"
			fi
			pam_write "$tmp" "$name"
			rm -f "$tmp"
			echo "Removed the face rule from /etc/pam.d/$name"
		fi
		sudo rm -f "/etc/pam.d/$name.lkf-face.bak"
	done
	sudo rm -f /etc/pam.d/omarchy-lock-face
}

# True if howdy has a face model for the current user.
have_model() {
	local out
	out=$(sudo howdy list --user "$USER" 2>/dev/null) || return 1
	grep -qE '^[[:space:]]*[0-9]+' <<<"$out"
}

chk_cond() { # description condition-result(0/1)
	if (($2 == 0)); then
		echo "  ok:      $1"; CHK_OK=$((CHK_OK + 1))
	else
		echo "  MISSING: $1"; CHK_MISS=$((CHK_MISS + 1))
	fi
}

if [[ ${1:-} == --check ]]; then
	rc=0; pacman -Q howdy-next >/dev/null 2>&1 || rc=1
	chk_cond "howdy-next package" $rc
	chk_file "$LIB/lkf-ir-emitter"
	chk_file "$RULE"
	chk_file "$HOOK"
	chk_file "$LIB/lkf-omarchy-shell-patch"
	chk_file "$LIB/omarchy-lock-face.patch"
	chk_file "$POLKIT_HOOK"
	chk_file "$LIB/omarchy-polkit-face.patch"
	rc=1
	if [[ -x $LIB/lkf-omarchy-shell-patch ]]; then
		rc=0; "$LIB/lkf-omarchy-shell-patch" --status "${PATCH_ARGS[@]}" >/dev/null 2>&1 || rc=$?
		((rc == 0)) || rc=1
	fi
	chk_cond "lock screen face patch applied" $rc
	rc=1
	if [[ -x $LIB/lkf-omarchy-shell-patch ]]; then
		rc=0; "$LIB/lkf-omarchy-shell-patch" --status "${POLKIT_PATCH_ARGS[@]}" >/dev/null 2>&1 || rc=$?
		((rc == 0)) || rc=1
	fi
	chk_cond "polkit dialog face patch applied" $rc
	for name in sudo polkit-1; do
		rc=0; pam_has_marker $name || rc=1
		chk_cond "/etc/pam.d/$name face rule" $rc
	done
	chk_file /etc/pam.d/omarchy-lock-face
	rc=0; cmp -s "$HERE/pam.d/omarchy-lock-face" /etc/pam.d/omarchy-lock-face || rc=1
	chk_cond "/etc/pam.d/omarchy-lock-face matches the repo copy (rerun setup.sh to update)" $rc
	if [[ -x $LIB/lkf-ir-emitter ]]; then
		echo "  emitter: $("$LIB/lkf-ir-emitter" --status 2>&1 || true)"
	fi
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	pam_remove
	shell_reverted=0
	if [[ -x $LIB/lkf-omarchy-shell-patch ]]; then
		sudo "$LIB/lkf-omarchy-shell-patch" --revert "${PATCH_ARGS[@]}" || true
		sudo "$LIB/lkf-omarchy-shell-patch" --revert "${POLKIT_PATCH_ARGS[@]}" || true
		shell_reverted=1
	fi
	sudo rm -f "$HOOK" "$POLKIT_HOOK" "$RULE"
	sudo udevadm control --reload
	sudo rm -rf "$LIB"
	if ((shell_reverted)); then omarchy-restart-shell >/dev/null 2>&1 || true; fi
	echo "Removed. howdy-next and your face models stay. To remove them too:"
	echo "  sudo howdy clear           (delete your models)"
	echo "  yay -Rns howdy-next"
	exit 0
fi

if [[ ${1:-} == --add ]]; then
	[[ -x $LIB/lkf-ir-emitter ]] || { echo "Run ./setup.sh first." >&2; exit 1; }
	"$LIB/lkf-ir-emitter" --on
	echo "Sit in front of the camera in the pose/lighting you want to add."
	sudo howdy add --user "$USER"
	exit 0
fi

[[ -z ${1:-} ]] || { echo "usage: ${0##*/} [--check | --remove | --add]" >&2; exit 64; }

lkf_preflight
lkf_no_overlay
lkf_record_user

if ! pacman -Q howdy-next >/dev/null 2>&1; then
	command -v yay >/dev/null 2>&1 || {
		echo "howdy-next is an AUR package and yay is not installed. Install yay (or build" >&2
		echo "howdy-next by hand from the AUR), then rerun this script." >&2
		exit 1
	}
	yay -S --needed howdy-next
fi
sudo howdy download-models

echo "==> IR emitter tool and udev rule"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cc -O2 -Wall -Wextra -o "$tmp/lkf-ir-emitter" "$HERE/lkf-ir-emitter.c"
sudo install -Dm755 "$tmp/lkf-ir-emitter" "$LIB/lkf-ir-emitter"
sudo install -Dm644 "$HERE/73-lkf-face-ir.rules" "$RULE"
sudo udevadm control --reload
"$LIB/lkf-ir-emitter" --on
echo "IR emitter: $("$LIB/lkf-ir-emitter" --status)"

echo "==> Omarchy lock screen patch"
# Upgrade: a changed patch can't apply over the old one, so take the old one out first, with
# the installed script and patch file (before they are overwritten below).
if [[ -x $LIB/lkf-omarchy-shell-patch && -f $LIB/omarchy-lock-face.patch ]] &&
	! cmp -s "$HERE/omarchy-lock-face.patch" "$LIB/omarchy-lock-face.patch"; then
	sudo "$LIB/lkf-omarchy-shell-patch" --revert "${PATCH_ARGS[@]}" || true
fi
sudo install -Dm755 "$HERE/../fold-lkf/lkf-omarchy-shell-patch" "$LIB/lkf-omarchy-shell-patch"
sudo install -Dm644 "$HERE/omarchy-lock-face.patch" "$LIB/omarchy-lock-face.patch"
sudo install -Dm644 "$HERE/92-lkf-face-shell.hook" "$HOOK"
sudo "$LIB/lkf-omarchy-shell-patch" "${PATCH_ARGS[@]}"
patched=0
"$LIB/lkf-omarchy-shell-patch" --status "${PATCH_ARGS[@]}" >/dev/null 2>&1 && patched=1

echo "==> Omarchy polkit dialog patch"
if [[ -x $LIB/lkf-omarchy-shell-patch && -f $LIB/omarchy-polkit-face.patch ]] &&
	! cmp -s "$HERE/omarchy-polkit-face.patch" "$LIB/omarchy-polkit-face.patch"; then
	sudo "$LIB/lkf-omarchy-shell-patch" --revert "${POLKIT_PATCH_ARGS[@]}" || true
fi
sudo install -Dm644 "$HERE/omarchy-polkit-face.patch" "$LIB/omarchy-polkit-face.patch"
sudo install -Dm644 "$HERE/92-lkf-face-polkit.hook" "$POLKIT_HOOK"
sudo "$LIB/lkf-omarchy-shell-patch" "${POLKIT_PATCH_ARGS[@]}"
"$LIB/lkf-omarchy-shell-patch" --status "${POLKIT_PATCH_ARGS[@]}" >/dev/null 2>&1 && patched=1

echo "==> howdy configuration"
sudo howdy set device_path "$IR_DEV"
sudo howdy set rotate 1
sudo howdy set abort_if_ssh true
sudo howdy set abort_if_lid_closed true

echo "==> Face enrolment"
if have_model; then
	echo "A face model is already enrolled (./setup.sh --add adds another)."
else
	echo "Sit in front of the camera in the laptop pose, with normal lighting, and look at it."
	sudo howdy add --user "$USER"
fi

echo "==> PAM"
# An already installed lock-screen PAM file is refreshed on every run (no prompt), atomically.
if [[ -e /etc/pam.d/omarchy-lock-face ]] && ! cmp -s "$HERE/pam.d/omarchy-lock-face" /etc/pam.d/omarchy-lock-face; then
	pam_write "$HERE/pam.d/omarchy-lock-face" omarchy-lock-face
	echo "  /etc/pam.d/omarchy-lock-face updated"
fi
if [[ -e $PAM_HOWDY ]] && have_model; then
	echo "WARNING: this edits /etc/pam.d/sudo. Keep a root shell open in ANOTHER terminal"
	echo "WARNING: (sudo -i) until you have tested sudo, so a mistake cannot lock you out."
	read -rp "Set up PAM for sudo, polkit and the lock screen now? [y/N] " ans
	if [[ $ans == [yY]* ]]; then
		pam_add_block sudo "${SUDO_RULES[@]}"
		pam_add_polkit
		pam_write "$HERE/pam.d/omarchy-lock-face" omarchy-lock-face
		echo "  /etc/pam.d/omarchy-lock-face installed"
		sudo -k
		echo "Test in a NEW terminal: sudo true; pkexec true; omarchy system lock"
	else
		echo "PAM left alone; rerun ./setup.sh to set it up."
	fi
else
	echo "Skipped: needs $PAM_HOWDY and an enrolled face model. Rerun ./setup.sh afterwards."
fi

if ((patched)); then
	echo "==> Restarting the Omarchy shell (loads the patched lock and polkit plugins)"
	omarchy-restart-shell >/dev/null 2>&1 ||
		echo "Restart the Omarchy shell to load it: omarchy restart shell"
fi

echo
echo "Done. Check with ./setup.sh --check; undo with ./setup.sh --remove."
echo "Face models: sudo howdy list; add more poses/lighting with ./setup.sh --add."
