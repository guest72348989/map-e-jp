'use strict';

import * as fs from 'fs';
import {
	MIN_POLL_FLOOR,
	parse_cidr,
	extract_bits,
	expand_api_url,
	unwrap_jsonp,
	validate_rules_payload,
	canonical_rules_json,
	build_manual_rules,
	select_prefix,
	match_bmr,
	parse_exclude_ports,
	apply_port_exclusions,
	compute_portsets,
	compute_mape,
	render_nft
} from '../package/map-e-jp/files/usr/libexec/map-e-jp/lib.uc';
import {
	shell_quote,
	fetch_rules
} from '../package/map-e-jp/files/usr/libexec/map-e-jp/fetch.uc';

let passed = 0;
let failed = 0;

function assert(cond, msg) {
	if (cond) {
		passed++;
	} else {
		failed++;
		warn(`FAIL: ${msg}\n`);
	}
}

function assert_eq(actual, expected, msg) {
	if (actual === expected) {
		passed++;
	} else {
		failed++;
		warn(`FAIL: ${msg}\n  expected: ${sprintf('%J', expected)}\n  actual:   ${sprintf('%J', actual)}\n`);
	}
}

// ---------------------------------------------------------------------------
// 1. JSONP unwrapping & schema validation (realistic v6plus-shaped fixture)
// ---------------------------------------------------------------------------
let sample_jsonp = 'cb_mape({"dmr":"2001:db8:225:100::64","id":"fixture-id-01","ipv6_fixlen":56,"fmr":[{"ipv6":"2001:db8:10::/32","ipv4":"198.51.0.0/16","psid_offset":4,"ea_length":24},{"ipv6":"2001:db8:11::/32","ipv4":"198.52.0.0/16","psid_offset":4,"ea_length":24},{"ipv6":"2001:db8:250::/32","ipv4":"203.0.0.0/16","psid_offset":4,"ea_length":24}]});';

let unwrapped = unwrap_jsonp(sample_jsonp);
assert(unwrapped.ok, 'unwrap_jsonp handles callback + trailing semicolon');
let validated = validate_rules_payload(unwrapped.data);
assert(validated.ok, 'validate_rules_payload accepts realistic multi-FMR payload');
assert_eq(validated.rules.dmr, '2001:db8:225:100::64', 'dmr normalized');
assert_eq(length(validated.rules.fmr), 3, 'fmr count = 3');
assert_eq(validated.rules.fmr[0].psidlen, 8, 'derived psidlen = 24 - (32 - 16) = 8');

// Empty & invalid payloads must be rejected
assert(!unwrap_jsonp('').ok, 'empty string rejected');
assert(!unwrap_jsonp('   ').ok, 'whitespace rejected');
assert(!unwrap_jsonp('cb_mape()').ok, 'empty JSONP callback rejected');
assert(!validate_rules_payload({ dmr: '2001:db8::1', fmr: [] }).ok, 'empty fmr array rejected');
assert(!validate_rules_payload({ dmr: 'not-an-ip', fmr: [{ ipv6: '2001:db8::/32', ipv4: '198.51.0.0/16', ea_length: 24, psid_offset: 4 }] }).ok, 'invalid dmr rejected');
// Issue #16080 negative shift guard: offset + psidlen > 16 must be rejected
assert(!validate_rules_payload({
	dmr: '2001:db8::1',
	fmr: [{ ipv6: '2001:db8::/32', ipv4: '198.51.100.1/32', ea_length: 2, psid_offset: 16 }]
}).ok, 'offset + psidlen > 16 rejected (prevents #16080 UB)');

// ---------------------------------------------------------------------------
// 2. Prefix selection: PD (/56) vs RA (/64) vs static
// ---------------------------------------------------------------------------
let ubus_ra_only = {
	'ipv6-prefix': [],
	'ipv6-address': [
		{ address: 'fe80::1234', mask: 64 },
		{ address: '2001:db8:10:1234:5600:aaaa:bbbb:cccc', mask: 64 }
	]
};
let ubus_pd_and_ra = {
	'ipv6-prefix': [
		{ address: '2001:db8:11:ab00::', mask: 56 }
	],
	'ipv6-address': [
		{ address: '2001:db8:10:1234::1', mask: 64 }
	]
};

// Note: 2001:db8:10:1234:5600:... is 16 bytes: 20 01 0d b8 00 10 12 34 ...
// Wait: let's use exact /32 + 24 EA bits address: 2001:0db8:1234:5600::/64 for 2001:db8::/32!
let ra_sel = select_prefix(ubus_ra_only, 'auto', null);
assert(ra_sel != null, 'auto selects RA /64 when PD is empty');
assert_eq(ra_sel.source, 'ra', 'source is ra');
assert_eq(ra_sel.mask, 64, 'RA mask is 64');
assert_eq(ra_sel.cidr, '2001:db8:10:1234::/64', 'RA address masked to /64');

let pd_sel = select_prefix(ubus_pd_and_ra, 'auto', null);
assert(pd_sel != null, 'auto selects PD /56 when present');
assert_eq(pd_sel.source, 'pd', 'source is pd');
assert_eq(pd_sel.cidr, '2001:db8:11:ab00::/56', 'PD prefix preserved');

let ra_forced = select_prefix(ubus_pd_and_ra, 'ra', null);
assert_eq(ra_forced.source, 'ra', 'prefix_source=ra forces RA');
assert_eq(select_prefix(ubus_ra_only, 'pd', null), null, 'prefix_source=pd returns null when no PD');
let static_sel = select_prefix(ubus_ra_only, 'static', '2001:db8:250:cafe::/56');
assert_eq(static_sel.source, 'static', 'prefix_source=static uses user_prefix');
assert_eq(static_sel.cidr, '2001:db8:250:ca00::/56', 'static prefix masked to /56');

// ---------------------------------------------------------------------------
// 3. MAP-E draft-03 & RFC7597 math verification
// ---------------------------------------------------------------------------
// Rule: 2001:0db8::/32 (first 32 bits = 2001:0db8)
// Actually let's test realistic /32 rule matching 240b:10::/32 style (using 2001:db8::/32):
//   ipv6: 2001:db8::/32, ipv4: 198.51.0.0/16, ea_length: 24, psid_offset: 4
//   User prefix: 2001:0db8:1234:5600::/64
//   - bits 32..47 (16 bits) = 0x1234 -> IPv4 suffix = 18.52 -> IPv4 = 198.51.18.52 (c6 33 12 34)
//   - bits 48..55 (8 bits)  = 0x56 (86) -> PSID = 86 (0x56)
//   - draft-03 (legacy=1) CE IPv6 IID:
//       byte 8 = 00, bytes 9..12 = c6 33 12 34, bytes 13..14 = 00 56, byte 15 = 00
//       -> 00c6:3312:3400:5600 -> 2001:db8:1234:5600:c6:3312:3400:5600
//   - RFC7597 (legacy=0) CE IPv6 IID:
//       bytes 8..9 = 00 00, bytes 10..13 = c6 33 12 34, bytes 14..15 = 00 56
//       -> 0000:c633:1234:0056 -> 2001:db8:1234:5600:0:c633:1234:56
let math_rules = validate_rules_payload({
	dmr: '2001:db8:ffff::64',
	ipv6_fixlen: 56,
	fmr: [
		{ ipv6: '2001:db8::/32', ipv4: '198.51.0.0/16', ea_length: 24, psid_offset: 4 }
	]
}).rules;

let p_ra64 = parse_cidr('2001:0db8:1234:5600::/64', 16);
p_ra64.source = 'ra';
let c_draft03 = compute_mape(p_ra64, math_rules, { legacymap: true });
assert(c_draft03.ok, 'compute_mape draft-03 succeeds on RA /64');
assert_eq(c_draft03.ipv4, '198.51.18.52', 'draft-03 IPv4 = 198.51.18.52');
assert_eq(c_draft03.psid, 0x56, 'draft-03 PSID = 0x56');
assert_eq(c_draft03.ce_ipv6, '2001:db8:1234:5600:c6:3312:3400:5600', 'draft-03 CE IPv6 IID exact match');
assert_eq(length(c_draft03.portsets), 15, 'v6plus offset=4 psidlen=8 yields 15 port blocks');
// k=1: (1 << 12) | (0x5600 >> 4) = 0x1000 | 0x0560 = 0x1560 = 5472..5487
assert_eq(c_draft03.portsets[0].start, 5472, 'first port block start = 5472');
assert_eq(c_draft03.portsets[0].end, 5487, 'first port block end = 5487');
// k=15: 0xf560 = 62816..62831
assert_eq(c_draft03.portsets[14].start, 62816, 'last port block start = 62816');
assert_eq(c_draft03.portsets[14].end, 62831, 'last port block end = 62831');

// Verify RA /64 with non-zero subnet byte (byte 7 = 0xab) preserves byte 7 in CE IPv6
let p_ra64_sub = parse_cidr('2001:0db8:1234:56ab::/64', 16);
p_ra64_sub.source = 'ra';
let c_sub = compute_mape(p_ra64_sub, math_rules, { legacymap: true });
assert_eq(c_sub.ce_ipv6, '2001:db8:1234:56ab:c6:3312:3400:5600', 'RA /64 subnet byte preserved in CE IPv6');
assert_eq(c_sub.psid, 0x56, 'RA /64 PSID still extracted from bits 48..55');

// Verify PD /56 produces identical IPv4/PSID/CE IPv6 (byte 7 = 0x00)
let p_pd56 = parse_cidr('2001:0db8:1234:5600::/56', 16);
p_pd56.source = 'pd';
let c_pd56 = compute_mape(p_pd56, math_rules, { legacymap: true });
assert_eq(c_pd56.ce_ipv6, '2001:db8:1234:5600:c6:3312:3400:5600', 'PD /56 CE IPv6 matches');
assert_eq(c_pd56.ipv4, '198.51.18.52', 'PD /56 IPv4 matches');

// Verify RFC 7597 (legacymap = false)
let c_rfc = compute_mape(p_pd56, math_rules, { legacymap: false });
assert_eq(c_rfc.ce_ipv6, '2001:db8:1234:5600:0:c633:1234:56', 'RFC 7597 CE IPv6 IID exact match');

// Verify OCN-style 63 port-sets (offset=6, psidlen=6)
let ocn_ps = compute_portsets(5, 6, 6);
assert_eq(length(ocn_ps), 63, 'OCN offset=6 psidlen=6 yields 63 port blocks');
assert_eq(ocn_ps[0].start, 1104, 'OCN first block start = 1104');
assert_eq(ocn_ps[0].end, 1119, 'OCN first block end = 1119');

// ---------------------------------------------------------------------------
// 4. Port exclusions & nftables rendering
// ---------------------------------------------------------------------------
let c_excl = compute_mape(p_ra64, math_rules, {
	legacymap: true,
	exclude_ports: [ '5472', '5475-5480', '62816-62831' ]
});
assert(c_excl.ok, 'compute_mape with exclude_ports succeeds');
// Block 0 (5472-5487) minus 5472 and 5475-5480 -> 5473-5474 and 5481-5487 (2 ranges)
// Block 14 (62816-62831) completely removed
// Total: 15 - 2 + 2 = 15 ranges
assert_eq(length(c_excl.snat_portsets), 15, 'excluded block split & dropped properly');
assert_eq(c_excl.snat_portsets[0].start, 5473, 'first split range start');
assert_eq(c_excl.snat_portsets[0].end, 5474, 'first split range end');
assert_eq(c_excl.snat_portsets[1].start, 5481, 'second split range start');
assert_eq(c_excl.snat_portsets[1].end, 5487, 'second split range end');

let nft = render_nft('wan6mape', 'mape-wan6mape', c_excl.ipv4, c_excl.snat_portsets);
assert(index(nft.dispatch, 'numgen inc mod 15 vmap') >= 0, 'nft dispatch uses numgen inc mod 15 vmap');
assert(index(nft.dispatch, 'meta l4proto icmp') >= 0, 'nft dispatch includes icmp');
assert(index(nft.dispatch, 'meta l4proto tcp') >= 0, 'nft dispatch includes tcp');
assert(index(nft.dispatch, 'meta l4proto udp') >= 0, 'nft dispatch includes udp');
assert(index(nft.chains, 'snat ip to 198.51.18.52 : 5473-5474') >= 0, 'nft chain has split port range');
assert(index(nft.chains, '62816-62831') < 0, 'fully excluded port block absent from nft chains');

// ---------------------------------------------------------------------------
// 5. Fetcher: >=20-min cooldown, empty/5xx/4xx handling, flash-write dedup
// ---------------------------------------------------------------------------
let tmp_base = `/tmp/map_e_jp_test_${time()}`;
let run_dir = `${tmp_base}/run`;
let etc_dir = `${tmp_base}/etc`;
let cache_file = `${etc_dir}/wan6mape.rules.json`;

let fake_mono = 10000;
let fake_epoch = 1750000000;
let http_calls = 0;
let next_http = { ok: true, http_code: 200, body: sample_jsonp };

function fake_now() {
	return { mono: fake_mono, epoch: fake_epoch };
}
function fake_http(url, timeout, tls_verify) {
	http_calls++;
	return next_http;
}

// Initial fetch succeeds and writes cache
let f1 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	min_poll_interval: 60, // MUST be clamped up to 1200s!
	refresh_interval: 86400,
	reason: 'boot',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert(f1.ok, 'initial fetch succeeds');
assert_eq(f1.action, 'fetched', 'initial fetch action is fetched');
assert_eq(f1.changed, true, 'initial fetch marks changed=true');
assert_eq(http_calls, 1, 'http called once');
assert(fs.stat(cache_file) != null, 'cache file written');

// Immediate second call (even on prefix_change!) MUST be blocked by 1200s floor
fake_mono += 600; // only 10 minutes later
let f2 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	min_poll_interval: 60, // still clamped to 1200
	refresh_interval: 86400,
	reason: 'prefix_change',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert(f2.ok, 'cooldown returns cached rules');
assert_eq(f2.action, 'cooldown', '10 min later blocked by 20-min floor');
assert_eq(f2.cooldown_remaining, 600, '600s remaining in cooldown');
assert_eq(http_calls, 1, 'http NOT called during cooldown');

// 25 minutes later with reason=refresh -> still within 24h refresh_interval, uses cached_fresh
fake_mono += 900; // total +1500s (25 min)
let f3 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	refresh_interval: 86400,
	reason: 'refresh',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert_eq(f3.action, 'cached_fresh', 'within 24h refresh interval uses cached_fresh');
assert_eq(http_calls, 1, 'http NOT called when fresh');

// 25 minutes later with reason=prefix_change -> allowed! Same payload -> changed=false (no rewrite)
let mtime_before = fs.stat(cache_file).mtime;
let f4 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	refresh_interval: 86400,
	reason: 'prefix_change',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert_eq(f4.action, 'fetched', 'prefix_change after 25 min polls API');
assert_eq(f4.changed, false, 'identical payload reports changed=false');
assert_eq(http_calls, 2, 'http called second time');
assert_eq(fs.stat(cache_file).mtime, mtime_before, 'cache file mtime unchanged on identical payload');

// Empty body / HTTP 503 after another 25h -> falls back to cache, never corrupts cache!
fake_mono += 90000;
next_http = { ok: true, http_code: 200, body: '' };
let f5 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	refresh_interval: 86400,
	reason: 'refresh',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert(f5.ok, 'empty response falls back to cached rules');
assert_eq(f5.action, 'cache_fallback', 'action is cache_fallback');
assert_eq(f5.error, 'EMPTY_PAYLOAD', 'error recorded as EMPTY_PAYLOAD');
assert_eq(http_calls, 3, 'http called third time');

// Retry 5 minutes after failed attempt -> MUST STILL obey 20-min cooldown!
fake_mono += 300;
let f6 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir,
	refresh_interval: 86400,
	reason: 'refresh',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert_eq(f6.action, 'cooldown', 'failed attempt still enforces 20-min cooldown');
assert_eq(http_calls, 3, 'no retry during cooldown after failure');

// Unsynced cold-boot clock with TLS verify + existing cache -> avoids burning failed TLS call
let run_dir2 = `${tmp_base}/run_cold`;
fake_epoch = 1000000; // unsynced 1970 clock
let f7 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	run_dir: run_dir2,
	tls_verify: true,
	reason: 'boot',
	now_fn: fake_now,
	http_fetch_fn: fake_http
});
assert(f7.ok, 'unsynced clock uses cached rules');
assert_eq(f7.action, 'cached_clock_unsynced', 'action is cached_clock_unsynced');
assert_eq(http_calls, 3, 'did not attempt TLS call with unsynced clock');

// ---------------------------------------------------------------------------
// 6. OCN Virtual Connect (basicMapRules) schema, URL templating & cache round-trip
// ---------------------------------------------------------------------------
let ocn_prefix = parse_cidr('2001:0db8:1234:1400::/64', 16);
ocn_prefix.source = 'ra';

let expanded_ocn_url = expand_api_url(
	'https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}&enc={prefix_encoded}',
	ocn_prefix
);
assert_eq(
	expanded_ocn_url,
	'https://rules.example.invalid/?ipv6Prefix=2001:db8:1234:1400::&ipv6PrefixLength=64&enc=2001%3Adb8%3A1234%3A1400%3A%3A',
	'expand_api_url expands {prefix}, {prefixlen}, and {prefix_encoded}'
);

let ocn_payload = sprintf('%J', {
	basicMapRules: [
		{
			ipv6Prefix: '2001:db9::',
			ipv6PrefixLength: 32,
			ipv4Prefix: '203.0.0.0',
			ipv4PrefixLength: 16,
			eaBitLength: 22,
			psIdOffset: 6,
			brIpv6Address: '2001:db8:ffff::1'
		},
		{
			ipv6Prefix: '2001:db8::',
			ipv6PrefixLength: 32,
			ipv4Prefix: '198.51.0.0',
			ipv4PrefixLength: 16,
			eaBitLength: 22,
			psIdOffset: 6,
			brIpv6Address: '2001:db8:ffff::2'
		}
	]
});

let ocn_unwrapped = unwrap_jsonp(ocn_payload);
assert(ocn_unwrapped.ok, 'OCN plain JSON parses cleanly');
let ocn_auto = validate_rules_payload(ocn_unwrapped.data, 'auto');
assert(ocn_auto.ok, 'api_format=auto detects OCN basicMapRules');
assert_eq(ocn_auto.rules.format, 'ocn', 'detected format is ocn');
assert(!validate_rules_payload(ocn_unwrapped.data, 'jpix').ok, 'api_format=jpix rejects OCN payload');
assert(!validate_rules_payload(unwrapped.data, 'ocn').ok, 'api_format=ocn rejects JPIX payload');

// bits 32..47 = 0x1234 -> 198.51.18.52; bits 48..53 (6 bits of 0x14 = 0b000101_00) -> PSID = 5
let ocn_calc = compute_mape(ocn_prefix, ocn_auto.rules, { legacymap: true });
assert(ocn_calc.ok, 'compute_mape succeeds on OCN basicMapRules');
assert_eq(ocn_calc.dmr, '2001:db8:ffff::2', 'OCN uses per-rule brIpv6Address of matched BMR');
assert_eq(ocn_calc.ipv4, '198.51.18.52', 'OCN IPv4 calculated accurately');
assert_eq(ocn_calc.psid, 5, 'OCN 6-bit PSID = 5');
assert_eq(length(ocn_calc.portsets), 63, 'OCN yields 63 port blocks');
assert_eq(length(ocn_calc.fmrs), 0, 'OCN suppresses kernel FMR mesh rules');

// Test fetch_rules with OCN URL templating + cache round-trip preserving per-rule BR and install_fmr=false
let ocn_seen_url = null;
let ocn_cache = `${etc_dir}/ocn.rules.json`;
let ocn_run = `${tmp_base}/run_ocn`;
let f_ocn1 = fetch_rules({
	iface: 'wan6ocn',
	api_url: 'https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}',
	api_format: 'ocn',
	prefix_info: ocn_prefix,
	cache_file: ocn_cache,
	run_dir: ocn_run,
	now_fn: () => ({ mono: 50000, epoch: 1750000000 }),
	http_fetch_fn: (u) => { ocn_seen_url = u; return { ok: true, http_code: 200, body: ocn_payload }; }
});
assert(f_ocn1.ok, 'OCN fetch_rules succeeds');
assert_eq(ocn_seen_url, 'https://rules.example.invalid/?ipv6Prefix=2001:db8:1234:1400::&ipv6PrefixLength=64', 'OCN fetch expanded URL placeholders');

// Reload from cache during cooldown and verify per-rule BR & install_fmr=false survive cache round-trip
let f_ocn2 = fetch_rules({
	iface: 'wan6ocn',
	api_url: 'https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}',
	api_format: 'ocn',
	prefix_info: ocn_prefix,
	cache_file: ocn_cache,
	run_dir: ocn_run,
	now_fn: () => ({ mono: 50100, epoch: 1750000100 }),
	http_fetch_fn: () => { assert(false, 'should not fetch during cooldown'); return { ok: false }; }
});
assert_eq(f_ocn2.action, 'cooldown', 'OCN cooldown honored');
let ocn_cached_calc = compute_mape(ocn_prefix, f_ocn2.rules, { legacymap: true });
assert(ocn_cached_calc.ok, 'OCN cached rules compute cleanly');
assert_eq(ocn_cached_calc.dmr, '2001:db8:ffff::2', 'OCN per-rule BR preserved across cache round-trip');
assert_eq(length(ocn_cached_calc.fmrs), 0, 'OCN install_fmr=false preserved across cache round-trip');

// 7. shell_quote safety & fs.popen() string execution check
// ---------------------------------------------------------------------------
let tricky_url = "https://rules.example.invalid/get?a=1&b=$(id)`echo x`&q='hi'";
let quoted_cmd = `printf '%s' ${shell_quote(tricky_url)}`;
let qp = fs.popen(quoted_cmd, 'r');
assert(qp != null, 'fs.popen succeeds with shell-quoted command string');
let qout = qp ? qp.read('all') : null;
let qrc = qp ? qp.close() : -1;
assert_eq(qrc, 0, 'fs.popen close returns 0');
assert_eq(qout, tricky_url, 'shell_quote preserves special chars verbatim without shell expansion');

// ---------------------------------------------------------------------------
// 8. Reboot-loop guard (cache_mtime) & pre-fetch poll.json persistence
// ---------------------------------------------------------------------------
let reboot_run = `${tmp_base}/run_reboot`;
let reboot_calls = 0;
let reboot_http = () => { reboot_calls++; return { ok: true, http_code: 200, body: sample_jsonp }; };

// Simulate fresh boot (no poll.json) 5 minutes after cache_file was written -> cooldown even on prefix_change
let f_rb1 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	cache_mtime: 1750000000,
	run_dir: reboot_run,
	reason: 'prefix_change',
	now_fn: () => ({ mono: 100, epoch: 1750000300 }),
	http_fetch_fn: reboot_http
});
assert(f_rb1.ok, 'reboot <20min after cache returns cached rules');
assert_eq(f_rb1.action, 'cooldown', 'reboot <20min after cache enforces cooldown');
assert_eq(reboot_calls, 0, 'reboot <20min does NOT call API');

// Simulate fresh boot 2 hours after cache_file was written -> cached_fresh on boot/refresh
let f_rb2 = fetch_rules({
	iface: 'wan6mape',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: cache_file,
	cache_mtime: 1750000000,
	run_dir: reboot_run,
	reason: 'boot',
	refresh_interval: 86400,
	now_fn: () => ({ mono: 100, epoch: 1750007200 }),
	http_fetch_fn: reboot_http
});
assert(f_rb2.ok, 'reboot <24h after cache returns cached rules');
assert_eq(f_rb2.action, 'cached_fresh', 'reboot <24h after cache uses cached_fresh');
assert_eq(reboot_calls, 0, 'reboot <24h does NOT call API');

// Verify poll.json is written BEFORE http_fetch_fn runs (SIGKILL-safe cooldown)
let kill_run = `${tmp_base}/run_preflight`;
let poll_written_before_http = false;
fetch_rules({
	iface: 'wan6kill',
	api_url: 'https://rules.example.invalid/get_rules?callback=cb_mape',
	cache_file: `${etc_dir}/wan6kill.rules.json`,
	run_dir: kill_run,
	reason: 'boot',
	now_fn: () => ({ mono: 7777, epoch: 1750000000 }),
	http_fetch_fn: () => {
		let raw = fs.readfile(`${kill_run}/wan6kill.poll.json`);
		if (raw) {
			let p = json(raw);
			poll_written_before_http = (p && p.last_attempt_mono === 7777);
		}
		return { ok: true, http_code: 200, body: sample_jsonp };
	}
});
assert(poll_written_before_http, 'poll.json persists last_attempt_mono before HTTP call begins');

// Cleanup temp dir
system([ 'rm', '-rf', tmp_base ]);

print(`ucode unit tests: ${passed} passed, ${failed} failed\n`);
exit(failed > 0 ? 1 : 0);
