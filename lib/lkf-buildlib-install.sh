#!/usr/bin/env bash
# Install/remove/check the shared build library (lkf-build.sh + the pinned kernel signing key)
# at /usr/local/lib/lkf/. Source it from a component's setup.sh after lkf-common.sh:
#   lkf_install_build_lib     (re)install both files
#   lkf_remove_build_lib      call after removing the component's own /usr/local/lib/lkf-<comp>:
#                             deletes the shared files only when no installed
#                             lkf-<comp>-build script still sources them
#   lkf_check_build_lib       two chk_file lines for --check

LKF_SHARED_LIB=/usr/local/lib/lkf
LKF_LIB_SRC=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

lkf_install_build_lib() {
	sudo install -Dm644 "$LKF_LIB_SRC/lkf-build.sh" "$LKF_SHARED_LIB/lkf-build.sh"
	sudo install -Dm644 "$LKF_LIB_SRC/keys/gregkh.asc" "$LKF_SHARED_LIB/keys/gregkh.asc"
}

lkf_remove_build_lib() {
	local s
	for s in /usr/local/lib/lkf-*/lkf-*-build; do
		[[ -f $s ]] || continue
		if grep -q 'lkf/lkf-build.sh' "$s"; then
			echo "Keeping $LKF_SHARED_LIB (still used by $s)"
			return 0
		fi
	done
	sudo rm -rf "$LKF_SHARED_LIB"
}

lkf_check_build_lib() {
	chk_file "$LKF_SHARED_LIB/lkf-build.sh"
	chk_file "$LKF_SHARED_LIB/keys/gregkh.asc"
}
