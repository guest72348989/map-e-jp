#!/bin/sh
# Lightweight periodic loop for map-e-jp rule refresh and recovery retries.
# Actual API requests are strictly gated by calc.uc/fetch.uc (min_poll_interval >= 1200s).

CHECK_INTERVAL="${MAP_E_JP_DAEMON_INTERVAL:-300}"

while true; do
	sleep "$CHECK_INTERVAL"
	/usr/sbin/map-e-jp-ctl check-all >/dev/null 2>&1 || true
done
