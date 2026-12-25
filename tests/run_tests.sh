#!/bin/sh
# Automated test runner for map-e-jp (POSIX shell syntax + ucode unit & CLI tests).

set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UCODE="${UCODE:-$(command -v ucode || true)}"

if [ -z "$UCODE" ]; then
	echo "ERROR: ucode binary not found. Set UCODE=/path/to/ucode" >&2
	exit 1
fi

echo "=== 1. POSIX shell syntax checks (sh -n) ==="
for f in \
	"$ROOT_DIR/package/map-e-jp/files/lib/netifd/proto/map_e_jp.sh" \
	"$ROOT_DIR/package/map-e-jp/files/etc/hotplug.d/iface/90-map-e-jp" \
	"$ROOT_DIR/package/map-e-jp/files/etc/init.d/map-e-jp" \
	"$ROOT_DIR/package/map-e-jp/files/usr/libexec/map-e-jp/daemon.sh" \
	"$ROOT_DIR/package/map-e-jp/files/usr/sbin/map-e-jp-ctl"; do
	sh -n "$f"
	echo "  OK: ${f#$ROOT_DIR/}"
done

echo "=== 2. ucode library & fetcher unit tests ==="
"$UCODE" "$ROOT_DIR/tests/test_map_e_jp.uc"

echo "=== 3. calc.uc end-to-end CLI tests (manual BMR, strict prefix, teardown) ==="
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

cat > "$TMPDIR/ubus_ra64.json" <<'EOF'
{
  "ipv6-prefix": [],
  "ipv6-address": [
    { "address": "2001:0db8:1234:5600::abcd", "mask": 64 }
  ]
}
EOF

cat > "$TMPDIR/ubus_ra64_new_in_bmr.json" <<'EOF'
{
  "ipv6-prefix": [],
  "ipv6-address": [
    { "address": "2001:0db8:5678:9a00::1", "mask": 64 }
  ]
}
EOF

cat > "$TMPDIR/ubus_ra64_outside_bmr.json" <<'EOF'
{
  "ipv6-prefix": [],
  "ipv6-address": [
    { "address": "2001:0db9:1234:5600::1", "mask": 64 }
  ]
}
EOF

cat > "$TMPDIR/notify.sh" <<EOF
#!/bin/sh
printf '%s|%s|%s|%s\n' "\$MAPE_IFACE" "\$MAPE_EVENT" "\$MAPE_OLD_PREFIX" "\$MAPE_NEW_PREFIX" >> "$TMPDIR/notify.log"
EOF
chmod +x "$TMPDIR/notify.sh"

CALC="$ROOT_DIR/package/map-e-jp/files/usr/libexec/map-e-jp/calc.uc"

CFG_MANUAL='{
  "tunlink": "wan6",
  "mode": "manual",
  "prefix_source": "auto",
  "peeraddr": "2001:db8:ffff::64",
  "ip6prefix": "2001:db8::",
  "ip6prefixlen": 32,
  "ipaddr": "198.51.0.0",
  "ip4prefixlen": 16,
  "ealen": 24,
  "offset": 4,
  "legacymap": 1,
  "exclude_port": ["5472"],
  "notify_cmd": "'"$TMPDIR/notify.sh"'"
}'

# 3a. Initial manual setup on RA /64
OUT="$("$UCODE" "$CALC" setup wan6mape \
	--config-json "$CFG_MANUAL" \
	--ubus-file "$TMPDIR/ubus_ra64.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"

echo "$OUT" | grep -q '"ipv4": "198.51.18.52"'
echo "$OUT" | grep -q '"ce_ipv6": "2001:db8:1234:5600:c6:3312:3400:5600"'
test -f "$TMPDIR/run/nft/mape-wan6mape.nft"
test -f "$TMPDIR/run/nft/chains/mape-wan6mape.nft"
test -f "$TMPDIR/run/wan6mape.state.json"
grep -q 'numgen inc mod 15 vmap' "$TMPDIR/run/nft/mape-wan6mape.nft"
grep -q 'snat ip to 198.51.18.52 : 5473-5487' "$TMPDIR/run/nft/chains/mape-wan6mape.nft"
echo "  OK: manual setup on RA /64 + nftables generation"

# 3b. check with same prefix -> noop
CHK1="$("$UCODE" "$CALC" check wan6mape \
	--config-json "$CFG_MANUAL" \
	--ubus-file "$TMPDIR/ubus_ra64.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$CHK1" | grep -q '"action": "noop"'
echo "  OK: check unchanged -> noop"

# 3c. check with new prefix inside same BMR -> reload
CHK2="$("$UCODE" "$CALC" check wan6mape \
	--config-json "$CFG_MANUAL" \
	--ubus-file "$TMPDIR/ubus_ra64_new_in_bmr.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$CHK2" | grep -q '"action": "reload"'
echo "  OK: check prefix change inside BMR -> reload"

# 3d. check with prefix outside BMR -> teardown + notify NO_MATCHING_RULE
CHK3="$("$UCODE" "$CALC" check wan6mape \
	--config-json "$CFG_MANUAL" \
	--ubus-file "$TMPDIR/ubus_ra64_outside_bmr.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$CHK3" | grep -q '"action": "teardown"'
grep -q 'wan6mape|NO_MATCHING_RULE|' "$TMPDIR/notify.log"
test ! -f "$TMPDIR/run/nft/mape-wan6mape.nft"
echo "  OK: check prefix outside BMR -> teardown + notify"

# 3e. strict_prefix mode halts & notifies on ANY prefix change (even inside same BMR)
CFG_STRICT='{
  "tunlink": "wan6",
  "mode": "manual",
  "strict_prefix": 1,
  "expected_prefix": "2001:db8:1234:5600::/64",
  "peeraddr": "2001:db8:ffff::64",
  "ip6prefix": "2001:db8::",
  "ip6prefixlen": 32,
  "ipaddr": "198.51.0.0",
  "ip4prefixlen": 16,
  "ealen": 24,
  "offset": 4,
  "legacymap": 1,
  "notify_cmd": "'"$TMPDIR/notify.sh"'"
}'
CHK4="$("$UCODE" "$CALC" check wan6mape \
	--config-json "$CFG_STRICT" \
	--ubus-file "$TMPDIR/ubus_ra64_new_in_bmr.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$CHK4" | grep -q '"action": "teardown"'
grep -q 'wan6mape|PREFIX_CHANGED|2001:db8:1234:5600::/64|2001:db8:5678:9a00::/64' "$TMPDIR/notify.log"
echo "  OK: strict_prefix mode -> teardown + PREFIX_CHANGED notify"

# 3f. local rules_file mode (multi-FMR JSONP) + PD /56
cat > "$TMPDIR/rules.jsonp" <<'EOF'
cb({"dmr":"2001:db8:225:100::64","ipv6_fixlen":56,"fmr":[
  {"ipv6":"2001:db8::/32","ipv4":"198.51.0.0/16","psid_offset":4,"ea_length":24},
  {"ipv6":"2001:db9::/32","ipv4":"203.0.0.0/16","psid_offset":4,"ea_length":24}
]})
EOF
cat > "$TMPDIR/ubus_pd56.json" <<'EOF'
{
  "ipv6-prefix": [
    { "address": "2001:0db9:0a14:1e00::", "mask": 56 }
  ],
  "ipv6-address": []
}
EOF
CFG_RFILE='{
  "tunlink": "wan6",
  "mode": "manual",
  "rules_file": "'"$TMPDIR/rules.jsonp"'",
  "legacymap": 1
}'
OUT_RF="$("$UCODE" "$CALC" setup wan6pd \
	--config-json "$CFG_RFILE" \
	--ubus-file "$TMPDIR/ubus_pd56.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$OUT_RF" | grep -q '"prefix_source": "pd"'
echo "$OUT_RF" | grep -q '"ipv4": "203.0.10.20"'
echo "$OUT_RF" | grep -q '"psid": 30'
echo "  OK: rules_file multi-FMR + PD /56 setup"

# 3f-2. OCN basicMapRules rules_file setup (verifies per-rule BR & empty fmrs)
cat > "$TMPDIR/ocn_rules.json" <<'EOF'
{
  "basicMapRules": [
    {
      "ipv6Prefix": "2001:db8::",
      "ipv6PrefixLength": 32,
      "ipv4Prefix": "198.51.0.0",
      "ipv4PrefixLength": 16,
      "eaBitLength": 22,
      "psIdOffset": 6,
      "brIpv6Address": "2001:db8:ffff::99"
    }
  ]
}
EOF
cat > "$TMPDIR/ubus_ocn_ra64.json" <<'EOF'
{
  "ipv6-prefix": [],
  "ipv6-address": [
    { "address": "2001:0db8:1234:1400::1", "mask": 64 }
  ]
}
EOF
CFG_OCN='{
  "tunlink": "wan6",
  "mode": "manual",
  "api_format": "ocn",
  "rules_file": "'"$TMPDIR/ocn_rules.json"'",
  "legacymap": 1
}'
OUT_OCN="$("$UCODE" "$CALC" setup wan6ocn \
	--config-json "$CFG_OCN" \
	--ubus-file "$TMPDIR/ubus_ocn_ra64.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc")"
echo "$OUT_OCN" | grep -q '"dmr": "2001:db8:ffff::99"'
echo "$OUT_OCN" | grep -q '"ipv4": "198.51.18.52"'
echo "$OUT_OCN" | grep -q '"psid": 5'
echo "$OUT_OCN" | grep -q '"fmrs": \[ \]'
grep -q 'numgen inc mod 63 vmap' "$TMPDIR/run/nft/mape-wan6ocn.nft"
echo "  OK: OCN basicMapRules setup + 63-block nftables generation"

# 3g. status command & teardown command
"$UCODE" "$CALC" setup wan6mape \
	--config-json "$CFG_MANUAL" \
	--ubus-file "$TMPDIR/ubus_ra64.json" \
	--run-dir "$TMPDIR/run" \
	--etc-dir "$TMPDIR/etc" >/dev/null
"$UCODE" "$CALC" status wan6mape --run-dir "$TMPDIR/run" --etc-dir "$TMPDIR/etc" | grep -q 'Shared IPv4:   198.51.18.52/32'
"$UCODE" "$CALC" teardown wan6mape --run-dir "$TMPDIR/run" >/dev/null
test ! -f "$TMPDIR/run/nft/mape-wan6mape.nft"
test ! -f "$TMPDIR/run/nft/chains/mape-wan6mape.nft"
test -f "$TMPDIR/run/nft/00-empty.nft"
echo "  OK: status & teardown verified"

# 3h. Auto mode hotplug ifupdate with unchanged prefix must respect 24h refresh_interval (not poll!)
mkdir -p "$TMPDIR/auto_etc" "$TMPDIR/auto_run"
cp "$TMPDIR/rules.jsonp" "$TMPDIR/auto_etc/wan6auto.rules.json"
printf '2001:db8:1234:5600::/64\n' > "$TMPDIR/auto_etc/wan6auto.prefix"
# Write a poll state 1 hour in the past (past 20-min cooldown, inside 24h refresh_interval)
"$UCODE" -e '
	import * as fs from "fs";
	let mc = clock(true);
	let now_m = mc ? mc[0] : time();
	let p = {
		last_attempt_mono: now_m - 3600,
		last_success_mono: now_m - 3600,
		last_attempt_epoch: time() - 3600,
		last_success_epoch: time() - 3600,
		last_http_code: 200,
		consecutive_errors: 0,
		last_error: null
	};
	fs.writefile(ARGV[0], sprintf("%J\n", p));
' "$TMPDIR/auto_run/wan6auto.poll.json"
CFG_AUTO='{
  "tunlink": "wan6",
  "mode": "auto",
  "api_url": "https://rules.example.invalid/should_not_be_called",
  "refresh_interval": 86400,
  "legacymap": 1
}'
CHK_IFUPD="$("$UCODE" "$CALC" check wan6auto \
	--reason ifupdate \
	--config-json "$CFG_AUTO" \
	--ubus-file "$TMPDIR/ubus_ra64.json" \
	--run-dir "$TMPDIR/auto_run" \
	--etc-dir "$TMPDIR/auto_etc")"
echo "$CHK_IFUPD" | grep -q '"rule_source": "cached_fresh"'
echo "  OK: auto-mode ifupdate with unchanged prefix hits cached_fresh without polling"

echo "=== ALL TESTS PASSED ==="
