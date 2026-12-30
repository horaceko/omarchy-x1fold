#!/usr/bin/env bash
# Install the per-suspend battery logger: a systemd system-sleep hook that appends battery
# state before/after every systemd-driven suspend to /var/log/lkf-suspend.tsv, and
# lkf-suspend-report to summarise it. Nothing to build; effective at the next suspend.
# Show what is installed with: ./setup.sh --check (exit 0 = all, 1 = none, 2 = partial)
# Undo with: ./setup.sh --remove [--purge]   (--purge also deletes the log)
set -euo pipefail
HERE=$(dirname "$(readlink -f "$0")")
source "$HERE/../../lib/lkf-common.sh"
HOOK=/usr/lib/systemd/system-sleep/lkf-suspend-log
REPORT=/usr/local/bin/lkf-suspend-report
LOG=/var/log/lkf-suspend.tsv

if [[ ${1:-} == --check ]]; then
	chk_file "$HOOK"
	chk_file "$REPORT"
	chk_file "$LOG"
	[[ -e $LOG ]] && echo "  log: $(($(wc -l <"$LOG") - 1)) entries (pre+post lines)"
	chk_finish
fi

if [[ ${1:-} == --remove ]]; then
	sudo rm -f "$HOOK" "$REPORT"
	if [[ ${2:-} == --purge ]]; then
		sudo rm -f "$LOG"
		echo "Removed hook, report and log."
	else
		echo "Removed hook and report; kept $LOG (--remove --purge deletes it)."
	fi
	exit 0
fi

sudo install -Dm755 "$HERE/lkf-suspend-log" "$HOOK"
sudo install -Dm755 "$HERE/lkf-suspend-report" "$REPORT"
if [[ ! -s $LOG ]]; then
	printf 'realtime_epoch_ms\tboot_id8\tphase\taction\tenergy_now_uWh\tenergy_full_uWh\tcapacity_pct\tbat_status\tac_online\tlpit_us\twakeup_irq\n' |
		sudo install -Dm644 /dev/stdin "$LOG"
fi
echo "Installed. Only systemd-driven suspends are logged (not rtcwake)."
echo "Run lkf-suspend-report after a few suspends."
