#!/usr/bin/env bash
# Shared flow of the lkf-<comp>-build scripts (i915, bt, ish): fetch the matching upstream
# kernel source for one kernel, verify the signed tag, patch, build one out-of-tree module,
# verify, install. Source it, don't run it. The component script sets the variables below,
# optionally defines the hooks, then calls:   lkf_build_main "$@"
#   <script> <kernel-release>                build + install to /usr/lib/modules/<kver>/updates
#   <script> <kernel-release> --no-install   build only (dry run), prints the module path
# On failure nothing is installed (the stock module stays) and the user gets a notification.
#
# Installed at /usr/local/lib/lkf/lkf-build.sh (+ keys/gregkh.asc) by each component's setup.sh.
#
# Variables (set by the component script before lkf_build_main):
#   COMP          short name: log prefix "lkf-$COMP", state dir /var/cache/lkf-$COMP
#   NOTIFY_APP    desktop notification application name
#   FAIL_TITLE    notification title on failure; "$FAIL_TITLE $KVER" is shown
#   FAIL_HINT     what failure means for the user (appended to the failure text)
#   SPARSE_PATHS  array: paths for `git sparse-checkout set --no-cone` (leading /)
#   CHECK_FILES   array: files (relative to the tree root) that must exist after checkout
#   SRC_REL       module build directory, relative to the tree root
#   PATCH_NAME    patch file in the script's directory (applied with -p1 inside $SRC)
#   KBUILD_NAME   optional: Kbuild file in the script's directory, copied to $SRC/Kbuild
#   MODULE        module name; the result is $MODULE.ko.zst in .../updates/
# Hooks (optional functions):
#   lkf_prepare              after patching, before the build; may add to MAKE_ARGS (array)
#   lkf_check_module <ko>    extra checks on the built module; call `fail` to reject it
#   lkf_post_install         after a successful install (notifications, initramfs, ...)
# Helpers for the hooks: log, notify, fail, lkf_wait_pacman_lock, lkf_rebuild_initramfs
# Other variables available to hooks: KVER, UPSTREAM, WORK, SRC, BUILD, LKF_SELF_DIR.
# Environment (set by the lkf-<comp>-sync --hook pacman hook, unset otherwise):
#   LKF_IN_PACMAN=1          running inside a pacman hook: pacman holds db.lck itself, so don't
#                            wait for it, and give up on a missing network after ~1 min, not 10
#   LKF_INITRAMFS_FOLLOWS=1  pacman's mkinitcpio hook runs after us and builds the UKI with the
#                            new module, so lkf_rebuild_initramfs does nothing
#
# Source verification: the tag v<ver> must be an annotated tag object named v<ver>, validly
# signed by the pinned key below (a private GNUPGHOME holding only keys/gregkh.asc). No
# fallback to unsigned sources: any failure aborts the build with nothing installed.

set -euo pipefail
set -E   # the ERR trap also fires inside functions

# Pinned signer of the stable tags we fetch: Greg Kroah-Hartman's primary key. The key file
# (keys/gregkh.asc, next to this library) must contain exactly this key.
LKF_GREGKH_FPR=647F28654894E3BD457199BE38DBBDC86092693E
LKF_LIB_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
LKF_TAG_REPO=https://github.com/gregkh/linux.git

log() { echo "lkf-$COMP: $*"; }
notify() { # best effort desktop notification to the user's session
	[[ $EUID -eq 0 && -n $USER_NOTIFY ]] || return 0
	systemd-run --quiet --machine="$USER_NOTIFY@.host" --user --collect \
		notify-send -a "$NOTIFY_APP" "$1" "$2" >/dev/null 2>&1 || true
}
fail() {
	log "FAILED: $*"
	log "$FAIL_HINT"
	notify "$FAIL_TITLE $KVER" "$*. $FAIL_HINT See: journalctl -t lkf-$COMP-build"
	exit 1
}

# Wait for pacman's transaction to end (a new kernel's own initramfs rebuild runs first).
# Inside a pacman hook the lock is pacman's own and is held until we return: don't wait.
lkf_wait_pacman_lock() {
	local i
	[[ ${LKF_IN_PACMAN:-} != 1 ]] || return 0
	for ((i = 0; i < 120; i++)); do
		[[ -e /var/lib/pacman/db.lck ]] || break
		(( i == 0 )) && log "waiting for pacman to finish before rebuilding the initramfs..."
		sleep 5
	done
}

# lkf_rebuild_initramfs <what> <consequence of failure>: rebuild the UKI for this kernel
lkf_rebuild_initramfs() {
	local pkgbase
	if [[ ${LKF_INITRAMFS_FOLLOWS:-} == 1 ]]; then
		log "initramfs: pacman's mkinitcpio hook rebuilds it next (with this module)"
		return 0
	fi
	pkgbase=$(cat "/usr/lib/modules/$KVER/pkgbase" 2>/dev/null || true)
	[[ -z $pkgbase ]] || lkf_wait_pacman_lock
	log "rebuilding the initramfs for $pkgbase ($1)"
	if [[ -z $pkgbase ]] || ! /usr/bin/limine-mkinitcpio "$pkgbase"; then
		log "WARNING: initramfs rebuild failed; $2. Run: sudo limine-mkinitcpio"
	fi
}

# Is the tag fetched into <git-dir> one we trust? Fails closed.
lkf_verify_tag() { # git-dir
	local g=$1 tag="v$UPSTREAM" key="" gh="$WORK/gnupg" fprs out header k
	for k in "$LKF_LIB_DIR/keys/gregkh.asc" "$LKF_LIB_DIR/gregkh.asc"; do
		[[ -r $k ]] && { key=$k; break; }
	done
	[[ -n $key ]] || fail "signing key missing ($LKF_LIB_DIR/keys/gregkh.asc); cannot verify the kernel source"
	rm -rf "$gh"; install -d -m700 "$gh"
	gpg --homedir "$gh" --batch --quiet --import "$key" >/dev/null 2>&1 || fail "cannot import $key"
	# primary key fingerprints in the keyring (first fpr after each pub line): exactly the pinned one
	fprs=$(gpg --homedir "$gh" --batch --with-colons --list-keys 2>/dev/null |
		awk -F: '$1=="pub"{p=1;next} p&&$1=="fpr"{print $10;p=0}')
	[[ $fprs == "$LKF_GREGKH_FPR" ]] || fail "key file $key does not hold exactly the pinned key $LKF_GREGKH_FPR"
	# a signed tag object (not a lightweight tag) whose own name is what we asked for
	# (stops replaying an older signed tag under a newer name)
	[[ $(git -C "$g" cat-file -t "refs/tags/$tag" 2>/dev/null) == tag ]] ||
		fail "$tag is not an annotated tag (unsigned); refusing the source"
	header=$(git -C "$g" cat-file tag "refs/tags/$tag" | sed -n 's/^tag //p' | head -1)
	[[ $header == "$tag" ]] || fail "tag object says '$header', expected '$tag'"
	out=$(GNUPGHOME="$gh" git -C "$g" -c gpg.program=gpg verify-tag --raw "refs/tags/$tag" 2>&1) ||
		{ log "$out"; fail "tag $tag has no valid signature"; }
	if ! grep -qE "^\[GNUPG:\] VALIDSIG [0-9A-F]+ .* $LKF_GREGKH_FPR\$" <<<"$out" ||
		grep -qE '^\[GNUPG:\] (EXPKEYSIG|EXPSIG|REVKEYSIG|BADSIG|ERRSIG)' <<<"$out"; then
		log "$out"; fail "tag $tag is not validly signed by the pinned key $LKF_GREGKH_FPR"
	fi
	log "tag $tag: valid signature by Greg Kroah-Hartman ($LKF_GREGKH_FPR)"
	rm -rf "$gh"
}

# Sparse, blob-filtered fetch of the component's paths for tag v$UPSTREAM from the stable
# maintainer's GitHub mirror (a few seconds; git.kernel.org lacks partial-clone filters).
# Only the tag is fetched here; it is verified before anything is checked out.
lkf_fetch_sparse() {
	local g="$WORK/git"
	rm -rf "$g"; mkdir -p "$g"
	git -C "$g" init -q &&
	git -C "$g" remote add origin "$LKF_TAG_REPO" &&
	git -C "$g" sparse-checkout set --no-cone "${SPARSE_PATHS[@]}" >/dev/null 2>&1 &&
	timeout 600 git -C "$g" -c protocol.version=2 fetch -q --depth 1 --filter=blob:none \
		--no-tags origin tag "v$UPSTREAM"
}
lkf_checkout() {
	local g="$WORK/git" f
	timeout 600 git -C "$g" checkout -q --detach "refs/tags/v$UPSTREAM^{commit}" || return 1
	for f in "${CHECK_FILES[@]}"; do [[ -f $g/$f ]] || return 1; done
	rm -rf "$g/.git"
	mv "$g" "$WORK/tree"
}

lkf_build_main() {
	KVER=${1:?usage: lkf-$COMP-build <kernel-release> [--no-install]}
	local INSTALL=1; [[ ${2:-} == --no-install ]] && INSTALL=0
	LKF_SELF_DIR=$(dirname "$(readlink -f "$0")")
	local PATCH="$LKF_SELF_DIR/$PATCH_NAME"
	local KBUILD=""; [[ -z ${KBUILD_NAME:-} ]] || KBUILD="$LKF_SELF_DIR/$KBUILD_NAME"
	BUILD="/usr/lib/modules/$KVER/build"
	local DEST="/usr/lib/modules/$KVER/updates/$MODULE.ko.zst"
	local CACHE=${LKF_CACHE:-/var/cache/lkf-$COMP}
	# whom to notify: LKF_USER from /etc/lkf/config (written by setup.sh); LKF_NOTIFY_USER
	# overrides; neither set = no desktop notification (the journal still has the failure)
	if [[ -r /etc/lkf/config ]]; then . /etc/lkf/config; fi
	USER_NOTIFY=${LKF_NOTIFY_USER:-${LKF_USER:-}}
	trap 'fail "unexpected error at line $LINENO"' ERR

	[[ -f $BUILD/Makefile ]] || fail "no kernel headers at $BUILD (install linux-omarchy-headers)"
	[[ -f $PATCH && ( -z $KBUILD || -f $KBUILD ) ]] || fail "patch or Kbuild missing in $LKF_SELF_DIR"

	# Upstream version from the headers' Makefile, e.g. 7.2.5 (or 7.3 for x.y.0)
	mkver() { sed -n "s/^$1 = //p" "$BUILD/Makefile" | head -1; }
	local V P S X
	V=$(mkver VERSION); P=$(mkver PATCHLEVEL); S=$(mkver SUBLEVEL); X=$(mkver EXTRAVERSION)
	[[ -n $V && -n $P ]] || fail "cannot parse kernel version from $BUILD/Makefile"
	[[ -z $X ]] || fail "unsupported pre-release kernel ($V.$P.$S$X)"
	UPSTREAM="$V.$P"; [[ ${S:-0} != 0 ]] && UPSTREAM+=".$S"
	log "kernel $KVER = upstream linux-$UPSTREAM"

	mkdir -p "$CACHE"
	exec 9>"$CACHE/.lock-$KVER"
	flock 9   # one build per kernel at a time (setup.sh vs the sync service)
	WORK="$CACHE/$KVER"
	rm -rf "$WORK"; mkdir -p "$WORK"

	# Omarchy masks the *-wait-online services, so network-online.target doesn't mean the
	# network is up (at boot the first lookups fail). Wait for DNS ourselves.
	# (In a pacman hook the update itself just used the network: give up after a minute.)
	local i tries=120 waited="10 minutes"
	if [[ ${LKF_IN_PACMAN:-} == 1 ]]; then tries=12; waited="1 minute"; fi
	for ((i = 0; i < tries; i++)); do
		getent hosts github.com >/dev/null 2>&1 && break
		(( i == 0 )) && log "waiting for network..."
		sleep 5
	done
	getent hosts github.com >/dev/null 2>&1 || fail "no network after $waited"

	log "fetching ${SPARSE_PATHS[*]} (sparse git from github.com/gregkh/linux, tag v$UPSTREAM)"
	local ok=0
	for i in 1 2 3; do
		if lkf_fetch_sparse; then ok=1; break; fi
		log "fetch attempt $i failed"; sleep $((i * 5))
	done
	(( ok )) || fail "could not fetch linux-$UPSTREAM source (offline?)"
	lkf_verify_tag "$WORK/git"
	lkf_checkout || fail "could not check out the verified tag v$UPSTREAM (or expected files missing)"
	SRC="$WORK/tree/$SRC_REL"

	log "applying patch"
	(cd "$SRC" && patch -p1 --forward --batch < "$PATCH") > "$WORK/patch.log" 2>&1 \
		|| { cat "$WORK/patch.log"; fail "patch does not apply to linux-$UPSTREAM (needs updating)"; }
	[[ -z $KBUILD ]] || cp "$KBUILD" "$SRC/Kbuild"   # takes precedence over the Makefile

	MAKE_ARGS=()
	if declare -F lkf_prepare >/dev/null; then lkf_prepare; fi

	log "building $MODULE"
	make -C "$BUILD" M="$SRC" "${MAKE_ARGS[@]}" -j"$(nproc)" modules > "$WORK/build.log" 2>&1 \
		|| { tail -30 "$WORK/build.log"; fail "build failed"; }

	local KO="$SRC/$MODULE.ko"
	[[ $(modinfo -F vermagic "$KO" | awk '{print $1}') == "$KVER" ]] || fail "built module has wrong vermagic"
	if declare -F lkf_check_module >/dev/null; then lkf_check_module "$KO"; fi
	strip --strip-debug "$KO"
	zstd -q -19 -f "$KO" -o "$WORK/$MODULE.ko.zst"

	if (( ! INSTALL )); then
		log "built OK (not installed): $WORK/$MODULE.ko.zst"
		exit 0
	fi

	install -Dm644 "$WORK/$MODULE.ko.zst" "$DEST"
	depmod -a "$KVER"
	rm -rf "$WORK"
	log "installed $DEST"
	if declare -F lkf_post_install >/dev/null; then lkf_post_install; fi
}
