#!/bin/sh
# map_e_jp.sh - Dedicated OpenWrt 25.12+ netifd protocol handler for Japanese MAP-E
# Supports both automatic rule-API provisioning and manual BMR/static configurations,
# DHCPv6-PD (/56) and RA (/64) prefixes, and fw4/nftables multi-port-set SNAT.

[ -n "$INCLUDE_ONLY" ] || {
	. /lib/functions.sh
	. /lib/functions/network.sh
	. ../netifd-proto.sh
	init_proto "$@"
}

MAP_E_JP_CALC="/usr/libexec/map-e-jp/calc.uc"

map_e_jp_reload_fw4() {
	[ -x /sbin/fw4 ] && /sbin/fw4 reload >/dev/null 2>&1 || true
}

proto_map_e_jp_setup() {
	local cfg="$1"
	local iface="$2"
	local link="mape-$cfg"

	local tunlink mtu ttl encaplimit zone
	json_get_vars tunlink mtu ttl encaplimit zone

	[ -z "$tunlink" ] && tunlink="wan6"
	[ "$zone" = "-" ] && zone=""
	[ -z "$encaplimit" ] && encaplimit="ignore"

	( proto_add_host_dependency "$cfg" "::" "$tunlink" )

	local result rc
	result="$(/usr/bin/ucode "$MAP_E_JP_CALC" setup "$cfg" 2>/dev/null)"
	rc="$?"

	local ok="" err="" dmr="" ce_ipv6="" ipv4="" fmrs_lines=""
	if [ -n "$result" ]; then
		local old_ns
		json_set_namespace mape_res old_ns
		json_init
		if json_load "$result"; then
			json_get_vars ok dmr ce_ipv6 ipv4
			json_get_var err error
			if json_is_a fmrs array; then
				json_select fmrs
				local idx=1 f_p6 f_p4 f_ea f_off
				while json_is_a "$idx" object; do
					json_select "$idx"
					f_p6="" f_p4="" f_ea="" f_off=""
					json_get_var f_p6 prefix6
					json_get_var f_p4 prefix4
					json_get_var f_ea ealen
					json_get_var f_off offset
					json_select ..
					if [ -n "$f_p6" ] && [ -n "$f_p4" ] && [ -n "$f_ea" ] && [ -n "$f_off" ]; then
						fmrs_lines="${fmrs_lines}${f_p6}|${f_p4}|${f_ea}|${f_off}
"
					fi
					idx=$((idx + 1))
				done
				json_select ..
			fi
		fi
		json_cleanup
		json_set_namespace "$old_ns"
	fi

	if [ "$rc" != "0" ] || [ "$ok" != "1" ] || [ -z "$dmr" ] || [ -z "$ce_ipv6" ] || [ -z "$ipv4" ]; then
		[ -z "$err" ] && err="SETUP_FAILED"
		logger -t "map-e-jp[$cfg]" -p daemon.err "setup failed: $err"
		map_e_jp_reload_fw4
		proto_notify_error "$cfg" "$err"
		case "$err" in
			PREFIX_CHANGED|NO_MATCHING_RULE|INCOMPLETE_MANUAL_CONFIG|INVALID_MANUAL_RULES|ALL_PORTS_EXCLUDED|INVALID_STATIC_*|COOLDOWN_NO_CACHE|NO_API_URL)
				proto_block_restart "$cfg"
				;;
			*)
				proto_setup_failed "$cfg"
				;;
		esac
		return 1
	fi

	# Optional MediaTek proprietary mtkhnat compatibility (no-op on stock OpenWrt)
	local hnat_mape="/sys/kernel/debug/hnat/mape_toggle"
	[ -w "$hnat_mape" ] && echo 1 > "$hnat_mape"

	proto_init_update "$link" 1
	proto_add_ipv4_address "$ipv4" "" "" ""

	proto_add_tunnel
	json_add_string mode ipip6
	json_add_int mtu "${mtu:-1460}"
	json_add_int ttl "${ttl:-64}"
	json_add_string local "$ce_ipv6"
	json_add_string remote "$dmr"
	json_add_string link "$tunlink"
	json_add_object "data"
		[ -n "$encaplimit" ] && json_add_string encaplimit "$encaplimit"
		if [ -n "$fmrs_lines" ]; then
			json_add_array "fmrs"
			local line p6 p4 ea off
			local old_ifs="$IFS"
			IFS='
'
			for line in $fmrs_lines; do
				[ -z "$line" ] && continue
				IFS='|'
				set -- $line
				p6="$1"
				p4="$2"
				ea="$3"
				off="$4"
				IFS='
'
				json_add_object ""
				json_add_string prefix6 "$p6"
				json_add_string prefix4 "$p4"
				json_add_int ealen "$ea"
				json_add_int offset "$off"
				json_close_object
			done
			IFS="$old_ifs"
			json_close_array
		fi
	json_close_object
	proto_close_tunnel

	proto_add_ipv4_route "0.0.0.0" 0
	proto_add_data
	[ -n "$zone" ] && json_add_string zone "$zone"
	proto_close_data

	proto_send_update "$cfg"

	# Attach CE IPv6 address to the underlying tunlink interface via dynamic interface
	local old_ns_dyn
	json_set_namespace mape_dyn old_ns_dyn
	json_init
	json_add_string name "${cfg}_"
	json_add_string ifname "@${tunlink}"
	json_add_string proto "static"
	json_add_array ip6addr
	json_add_string "" "$ce_ipv6"
	json_close_array
	ubus call network add_dynamic "$(json_dump)" >/dev/null 2>&1
	json_cleanup
	json_set_namespace "$old_ns_dyn"

	map_e_jp_reload_fw4
	logger -t "map-e-jp[$cfg]" -p daemon.info "up: ipv4=$ipv4 ce_ipv6=$ce_ipv6 dmr=$dmr"
}

proto_map_e_jp_teardown() {
	local cfg="$1"

	ifdown "${cfg}_" >/dev/null 2>&1 || true
	/usr/bin/ucode "$MAP_E_JP_CALC" teardown "$cfg" >/dev/null 2>&1 || true
	map_e_jp_reload_fw4
	logger -t "map-e-jp[$cfg]" -p daemon.info "down"
}

proto_map_e_jp_init_config() {
	no_device=1
	available=1

	proto_config_add_string "tunlink"
	proto_config_add_string "mode"
	proto_config_add_string "prefix_source"
	proto_config_add_string "user_prefix"

	# Auto mode options
	proto_config_add_string "api_url"
	proto_config_add_string "api_format"
	proto_config_add_int "min_poll_interval"
	proto_config_add_int "refresh_interval"
	proto_config_add_int "fetch_timeout"
	proto_config_add_boolean "tls_verify"
	proto_config_add_string "cache_file"
	proto_config_add_boolean "fallback_manual"

	# Manual mode options
	proto_config_add_string "rules_file"
	proto_config_add_string "peeraddr"
	proto_config_add_string "ip6prefix"
	proto_config_add_int "ip6prefixlen"
	proto_config_add_string "ipaddr"
	proto_config_add_int "ip4prefixlen"
	proto_config_add_int "ealen"
	proto_config_add_int "psidlen"
	proto_config_add_int "offset"
	proto_config_add_string "static_ipv4"
	proto_config_add_string "static_ipv6"
	proto_config_add_int "static_psid"

	# Safety & notifications
	proto_config_add_boolean "strict_prefix"
	proto_config_add_string "expected_prefix"
	proto_config_add_string "notify_cmd"

	# Tunnel & NAT options
	proto_config_add_boolean "legacymap"
	proto_config_add_int "mtu"
	proto_config_add_int "ttl"
	proto_config_add_string "encaplimit"
	proto_config_add_string "zone"
	proto_config_add_array "exclude_port"
}

[ -n "$INCLUDE_ONLY" ] || {
	add_protocol map_e_jp
}
