'use strict';

// Core pure-ucode library for map-e-jp (OpenWrt 25.12+).
// Contains IPv4/IPv6 bit arithmetic, JSONP/rule validation, prefix selection,
// MAP-E (draft-ietf-softwire-map-03 & RFC 7597) calculation, port-set exclusion,
// and fw4 nftables ruleset rendering.

const MIN_POLL_FLOOR = 1200; // 20 minutes hard floor

function parse_int_strict(val) {
	if (type(val) == 'int')
		return val;
	if (type(val) == 'string') {
		let s = trim(val);
		if (!match(s, /^-?[0-9]+$/))
			return null;
		let n = int(s);
		return (n == n) ? n : null;
	}
	return null;
}

function parse_bool(val, fallback) {
	if (val == null || val === '')
		return fallback;
	if (type(val) == 'bool')
		return val;
	if (type(val) == 'int')
		return val != 0;
	let s = lc(trim('' + val));
	if (s == '1' || s == 'true' || s == 'yes' || s == 'on')
		return true;
	if (s == '0' || s == 'false' || s == 'no' || s == 'off')
		return false;
	return fallback;
}

function mask_bytes(bytes, bits) {
	let out = [];
	let total = length(bytes);
	for (let i = 0; i < total; i++) {
		let rem = bits - (i * 8);
		if (rem >= 8) {
			push(out, bytes[i] & 0xff);
		} else if (rem > 0) {
			let m = (0xff << (8 - rem)) & 0xff;
			push(out, bytes[i] & m);
		} else {
			push(out, 0);
		}
	}
	return out;
}

function parse_cidr(cidr, expected_len) {
	if (type(cidr) != 'string')
		return null;
	let parts = split(trim(cidr), '/');
	if (length(parts) != 2)
		return null;
	let bytes = iptoarr(parts[0]);
	if (!bytes || length(bytes) != expected_len)
		return null;
	let mask = parse_int_strict(parts[1]);
	let max_bits = expected_len * 8;
	if (mask == null || mask < 0 || mask > max_bits)
		return null;
	let masked = mask_bytes(bytes, mask);
	return {
		addr: arrtoip(masked),
		cidr: `${arrtoip(masked)}/${mask}`,
		bytes: masked,
		mask: mask
	};
}

function bits_equal(a, b, nbits) {
	if (!a || !b)
		return false;
	let full_bytes = nbits >> 3;
	let rem_bits = nbits & 7;
	for (let i = 0; i < full_bytes; i++) {
		if ((a[i] & 0xff) != (b[i] & 0xff))
			return false;
	}
	if (rem_bits > 0) {
		let shift = 8 - rem_bits;
		if (((a[full_bytes] & 0xff) >> shift) != ((b[full_bytes] & 0xff) >> shift))
			return false;
	}
	return true;
}

// Extract nbits (0..32) starting at network bit index from_bit (MSB-first).
function extract_bits(bytes, from_bit, nbits) {
	if (nbits <= 0)
		return 0;
	let val = 0;
	for (let i = 0; i < nbits; i++) {
		let pos = from_bit + i;
		let byte_idx = pos >> 3;
		let bit_idx = 7 - (pos & 7);
		let bit = (byte_idx < length(bytes)) ? ((bytes[byte_idx] >> bit_idx) & 1) : 0;
		val = (val << 1) | bit;
	}
	return val;
}

// Overlay nbits from unsigned integer val into bytes starting at from_bit.
function write_bits(bytes, from_bit, nbits, val) {
	for (let i = 0; i < nbits; i++) {
		let pos = from_bit + i;
		let byte_idx = pos >> 3;
		let bit_idx = 7 - (pos & 7);
		let bit = (val >> (nbits - 1 - i)) & 1;
		if (bit)
			bytes[byte_idx] |= (1 << bit_idx);
		else
			bytes[byte_idx] &= ~(1 << bit_idx);
	}
}

function is_global_ipv6(bytes) {
	if (!bytes || length(bytes) != 16)
		return false;
	// Exclude :: (unspecified), ::1 (loopback), fe80::/10 (link-local), ff00::/8 (multicast), fc00::/7 (ULA)
	let b0 = bytes[0];
	if (b0 == 0xff)
		return false;
	if (b0 == 0xfe && (bytes[1] & 0xc0) == 0x80)
		return false;
	if ((b0 & 0xfe) == 0xfc)
		return false;
	// Prefer 2000::/3 global unicast
	return (b0 & 0xe0) == 0x20;
}

// Strip optional JSONP callback wrapper and parse JSON.
function unwrap_jsonp(raw) {
	if (type(raw) != 'string')
		return { ok: false, error: 'EMPTY_PAYLOAD' };
	let s = trim(raw);
	if (!length(s))
		return { ok: false, error: 'EMPTY_PAYLOAD' };

	// Optional JSONP wrapper: callbackName( ... );
	if (match(s, /^[A-Za-z_$][A-Za-z0-9_$.]*[ \t\r\n]*\(/)) {
		let open_idx = index(s, '(');
		let close_idx = rindex(s, ')');
		let tail = (close_idx > open_idx) ? trim(substr(s, close_idx + 1)) : null;
		if (open_idx >= 0 && close_idx > open_idx && (tail == '' || tail == ';'))
			s = trim(substr(s, open_idx + 1, close_idx - open_idx - 1));
	}

	if (!length(s) || substr(s, 0, 1) != '{')
		return { ok: false, error: 'INVALID_JSON' };

	let parsed;
	try {
		parsed = json(s);
	} catch (e) {
		return { ok: false, error: 'INVALID_JSON', detail: '' + e };
	}

	if (type(parsed) != 'object')
		return { ok: false, error: 'INVALID_JSON' };

	return { ok: true, data: parsed };
}

function url_encode_ipv6(addr) {
	return replace('' + addr, /:/g, '%3A');
}

// Expand optional URL placeholders: {prefix}, {prefix_encoded}, {prefixlen}.
function expand_api_url(url, prefix_info) {
	if (type(url) != 'string')
		return '';
	let out = trim(url);
	if (!prefix_info)
		return out;
	if (prefix_info.addr != null) {
		out = replace(out, /\{prefix\}/g, prefix_info.addr);
		out = replace(out, /\{prefix_encoded\}/g, url_encode_ipv6(prefix_info.addr));
	}
	if (prefix_info.mask != null)
		out = replace(out, /\{prefixlen\}/g, `${prefix_info.mask}`);
	return out;
}

// Strictly validate and normalize a rule payload.
// Supports:
//   - JPIX / v6plus format: { dmr, ipv6_fixlen?, id?, fmr: [{ ipv6, ipv4, ea_length, psid_offset }] }
//   - OCN Virtual Connect format: { basicMapRules: [{ ipv6Prefix, ipv6PrefixLength, ipv4Prefix, ipv4PrefixLength, eaBitLength, psIdOffset, brIpv6Address }] }
// api_format: 'auto' (default) | 'jpix' | 'ocn'
function validate_rules_payload(obj, api_format) {
	if (type(obj) != 'object')
		return { ok: false, error: 'INVALID_SCHEMA', detail: 'root must be object' };

	let fmt = lc(trim(api_format || 'auto'));
	let has_ocn = (type(obj.basicMapRules) == 'array');
	let has_jpix = (obj.dmr != null || type(obj.fmr) == 'array');

	if (fmt == 'auto') {
		if (has_ocn && !has_jpix)
			fmt = 'ocn';
		else
			fmt = 'jpix';
	}

	if (fmt == 'ocn') {
		if (!has_ocn || length(obj.basicMapRules) == 0)
			return { ok: false, error: 'EMPTY_RULES', detail: 'basicMapRules array is empty or missing' };

		let fmrs = [];
		let first_br = null;
		for (let i = 0; i < length(obj.basicMapRules); i++) {
			let r = obj.basicMapRules[i];
			if (type(r) != 'object')
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] not object` };

			let br_str = (type(r.brIpv6Address) == 'string') ? trim(r.brIpv6Address) : null;
			let br_bytes = br_str ? iptoarr(br_str) : null;
			if (!br_bytes || length(br_bytes) != 16)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] invalid brIpv6Address` };
			let br_norm = arrtoip(br_bytes);
			if (!first_br)
				first_br = br_norm;

			let ip6_len = parse_int_strict(r.ipv6PrefixLength);
			let ip4_len = parse_int_strict(r.ipv4PrefixLength);
			if (type(r.ipv6Prefix) != 'string' || ip6_len == null || type(r.ipv4Prefix) != 'string' || ip4_len == null)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] missing prefix/length` };

			let v6 = parse_cidr(`${trim(r.ipv6Prefix)}/${ip6_len}`, 16);
			let v4 = parse_cidr(`${trim(r.ipv4Prefix)}/${ip4_len}`, 4);
			if (!v6 || !v4)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] invalid ipv6/ipv4 prefix` };

			let ealen = parse_int_strict(r.eaBitLength);
			let offset = parse_int_strict(r.psIdOffset != null ? r.psIdOffset : r.psidOffset);
			if (ealen == null || ealen < 0 || ealen > 48)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] invalid eaBitLength` };
			if (offset == null || offset < 0 || offset > 16)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] invalid psIdOffset` };
			if (v6.mask + ealen > 64)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] prefix6len+ealen > 64` };

			let psidlen = ealen - (32 - v4.mask);
			if (psidlen < 0)
				psidlen = 0;
			if (psidlen > 16 || psidlen > ealen || (offset + psidlen) > 16)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `basicMapRules[${i}] invalid psidlen/offset bounds` };

			push(fmrs, {
				ipv6: v6.cidr,
				ipv6_addr: v6.addr,
				ipv6_bytes: v6.bytes,
				prefix6len: v6.mask,
				ipv4: v4.cidr,
				ipv4_addr: v4.addr,
				ipv4_bytes: v4.bytes,
				prefix4len: v4.mask,
				ea_length: ealen,
				psid_offset: offset,
				psidlen: psidlen,
				br: br_norm,
				install_fmr: false
			});
		}

		return {
			ok: true,
			rules: {
				format: 'ocn',
				dmr: first_br,
				id: null,
				ipv6_fixlen: null,
				fmr: fmrs
			}
		};
	}

	if (fmt != 'jpix')
		return { ok: false, error: 'INVALID_API_FORMAT', detail: `unsupported api_format '${fmt}'` };

	if (type(obj.dmr) != 'string')
		return { ok: false, error: 'INVALID_SCHEMA', detail: 'missing dmr' };
	let dmr_bytes = iptoarr(trim(obj.dmr));
	if (!dmr_bytes || length(dmr_bytes) != 16)
		return { ok: false, error: 'INVALID_SCHEMA', detail: 'invalid dmr ipv6' };

	let fixlen = null;
	if (obj.ipv6_fixlen != null) {
		fixlen = parse_int_strict(obj.ipv6_fixlen);
		if (fixlen == null || fixlen < 1 || fixlen > 128)
			return { ok: false, error: 'INVALID_SCHEMA', detail: 'invalid ipv6_fixlen' };
	}

	if (type(obj.fmr) != 'array' || length(obj.fmr) == 0)
		return { ok: false, error: 'EMPTY_RULES', detail: 'fmr array is empty or missing' };

	let fmrs = [];
	for (let i = 0; i < length(obj.fmr); i++) {
		let r = obj.fmr[i];
		if (type(r) != 'object')
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] not object` };

		let v6 = parse_cidr(r.ipv6, 16);
		let v4 = parse_cidr(r.ipv4, 4);
		if (!v6 || !v4)
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] invalid ipv6/ipv4 cidr` };

		let ealen = parse_int_strict(r.ea_length != null ? r.ea_length : r.ealen);
		let offset = parse_int_strict(r.psid_offset != null ? r.psid_offset : r.offset);
		if (ealen == null || ealen < 0 || ealen > 48)
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] invalid ea_length` };
		if (offset == null || offset < 0 || offset > 16)
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] invalid psid_offset` };
		if (v6.mask + ealen > 64)
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] prefix6len+ealen > 64` };

		let psidlen = parse_int_strict(r.psid_length != null ? r.psid_length : r.psidlen);
		if (psidlen == null) {
			psidlen = ealen - (32 - v4.mask);
			if (psidlen < 0)
				psidlen = 0;
		}
		if (psidlen < 0 || psidlen > 16 || psidlen > ealen || (offset + psidlen) > 16)
			return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] invalid psidlen/offset bounds` };

		let br_norm = null;
		if (type(r.br) == 'string') {
			let brb = iptoarr(trim(r.br));
			if (!brb || length(brb) != 16)
				return { ok: false, error: 'INVALID_SCHEMA', detail: `fmr[${i}] invalid br` };
			br_norm = arrtoip(brb);
		}
		let install_fmr = (r.install_fmr != null) ? parse_bool(r.install_fmr, true) : true;

		push(fmrs, {
			ipv6: v6.cidr,
			ipv6_addr: v6.addr,
			ipv6_bytes: v6.bytes,
			prefix6len: v6.mask,
			ipv4: v4.cidr,
			ipv4_addr: v4.addr,
			ipv4_bytes: v4.bytes,
			prefix4len: v4.mask,
			ea_length: ealen,
			psid_offset: offset,
			psidlen: psidlen,
			br: br_norm,
			install_fmr: install_fmr
		});
	}

	return {
		ok: true,
		rules: {
			format: (type(obj.format) == 'string') ? obj.format : 'jpix',
			dmr: arrtoip(dmr_bytes),
			id: (type(obj.id) == 'string') ? obj.id : null,
			ipv6_fixlen: fixlen,
			fmr: fmrs
		}
	};
}

// Serialize normalized rules to deterministic canonical JSON for flash-write deduplication.
function canonical_rules_json(rules) {
	let out_fmr = [];
	for (let r in rules.fmr) {
		let entry = {
			ipv6: r.ipv6,
			ipv4: r.ipv4,
			psid_offset: r.psid_offset,
			ea_length: r.ea_length
		};
		if (r.br && r.br != rules.dmr)
			entry.br = r.br;
		if (r.install_fmr === false)
			entry.install_fmr = false;
		push(out_fmr, entry);
	}
	let out = {
		dmr: rules.dmr,
		fmr: out_fmr
	};
	if (rules.format && rules.format != 'jpix')
		out.format = rules.format;
	if (rules.id != null)
		out.id = rules.id;
	if (rules.ipv6_fixlen != null)
		out.ipv6_fixlen = rules.ipv6_fixlen;
	return sprintf('%J', out);
}

// Build a rules object from manual UCI BMR options.
function build_manual_rules(cfg) {
	let dmr = cfg.peeraddr || cfg.dmr;
	let ip6 = cfg.ip6prefix;
	let ip6len = parse_int_strict(cfg.ip6prefixlen);
	let ip4 = cfg.ipaddr;
	let ip4len = parse_int_strict(cfg.ip4prefixlen != null ? cfg.ip4prefixlen : 32);
	let ealen = parse_int_strict(cfg.ealen);
	let legacymap = parse_bool(cfg.legacymap, true);
	let offset = parse_int_strict(cfg.offset);
	if (offset == null)
		offset = legacymap ? 4 : 6;

	if (!dmr || !ip6 || ip6len == null || !ip4 || ip4len == null || ealen == null)
		return { ok: false, error: 'INCOMPLETE_MANUAL_CONFIG' };

	let fmr_entry = {
		ipv6: `${ip6}/${ip6len}`,
		ipv4: `${ip4}/${ip4len}`,
		ea_length: ealen,
		psid_offset: offset
	};
	let psidlen = parse_int_strict(cfg.psidlen);
	if (psidlen != null)
		fmr_entry.psidlen = psidlen;

	return validate_rules_payload({
		dmr: dmr,
		fmr: [ fmr_entry ]
	});
}

// Select subscriber IPv6 prefix from ubus interface status (PD /56 or RA /64) or static override.
function select_prefix(iface_status, prefix_source, user_prefix) {
	let src = lc(trim(prefix_source || 'auto'));

	function pick_pd() {
		if (!iface_status || type(iface_status['ipv6-prefix']) != 'array')
			return null;
		let best = null;
		for (let entry in iface_status['ipv6-prefix']) {
			if (type(entry) != 'object' || type(entry.address) != 'string')
				continue;
			let mask = parse_int_strict(entry.mask);
			if (mask == null || mask < 1 || mask > 128)
				continue;
			let bytes = iptoarr(entry.address);
			if (!bytes || length(bytes) != 16 || !is_global_ipv6(bytes))
				continue;
			let masked = mask_bytes(bytes, mask);
			// Prefer shortest (most general) delegated prefix, e.g. /56 over /64
			if (!best || mask < best.mask) {
				best = {
					addr: arrtoip(masked),
					cidr: `${arrtoip(masked)}/${mask}`,
					bytes: masked,
					mask: mask,
					source: 'pd'
				};
			}
		}
		return best;
	}

	function pick_ra() {
		if (!iface_status || type(iface_status['ipv6-address']) != 'array')
			return null;
		for (let entry in iface_status['ipv6-address']) {
			if (type(entry) != 'object' || type(entry.address) != 'string')
				continue;
			let raw_mask = parse_int_strict(entry.mask);
			if (raw_mask == null)
				raw_mask = 64;
			let bytes = iptoarr(entry.address);
			if (!bytes || length(bytes) != 16 || !is_global_ipv6(bytes))
				continue;
			// On SLAAC/RA, an interface may have /64 or /128 address; subscriber prefix is /64 (or shorter if advertised)
			let mask = (raw_mask > 64) ? 64 : raw_mask;
			let masked = mask_bytes(bytes, mask);
			return {
				addr: arrtoip(masked),
				cidr: `${arrtoip(masked)}/${mask}`,
				bytes: masked,
				mask: mask,
				source: 'ra'
			};
		}
		return null;
	}

	function pick_static() {
		if (!user_prefix || !length(trim('' + user_prefix)))
			return null;
		let p = parse_cidr(user_prefix, 16);
		if (!p)
			return null;
		p.source = 'static';
		return p;
	}

	if (src == 'static')
		return pick_static();
	if (src == 'pd')
		return pick_pd();
	if (src == 'ra')
		return pick_ra();
	// 'auto': PD first, then RA, then static user_prefix fallback
	return pick_pd() || pick_ra() || pick_static();
}

// Longest-prefix match of subscriber prefix against rules.fmr[].
function match_bmr(user_bytes, user_mask, rules) {
	let best = null;
	for (let r in rules.fmr) {
		if (user_mask < r.prefix6len)
			continue;
		if (!bits_equal(user_bytes, r.ipv6_bytes, r.prefix6len))
			continue;
		if (!best || r.prefix6len > best.prefix6len)
			best = r;
	}
	return best;
}

// Parse exclude_port list (array of strings/ints like "4384" or "4384-4390") into sorted merged ranges.
function parse_exclude_ports(list) {
	if (!list)
		return [];
	let items = (type(list) == 'array') ? list : split(trim('' + list), /[ \t\r\n]+/);
	let ranges = [];
	for (let raw in items) {
		let s = trim('' + raw);
		if (!length(s) || s == '0')
			continue;
		let m = match(s, /^([0-9]+)(-([0-9]+))?$/);
		if (!m)
			continue;
		let a = parse_int_strict(m[1]);
		let b = (m[3] != null && length(m[3])) ? parse_int_strict(m[3]) : a;
		if (a == null || b == null || a < 1 || b > 65535 || a > b)
			continue;
		push(ranges, { start: a, end: b });
	}
	sort(ranges, (x, y) => (x.start != y.start) ? (x.start - y.start) : (x.end - y.end));
	let merged = [];
	for (let r in ranges) {
		let last = length(merged) ? merged[length(merged) - 1] : null;
		if (last && r.start <= last.end + 1) {
			if (r.end > last.end)
				last.end = r.end;
		} else {
			push(merged, { start: r.start, end: r.end });
		}
	}
	return merged;
}

// Subtract excluded port ranges from assigned port-sets, splitting ranges as needed.
function apply_port_exclusions(portsets, excludes) {
	if (!length(excludes))
		return portsets;
	let out = [];
	for (let ps in portsets) {
		let cur = ps.start;
		for (let ex in excludes) {
			if (ex.end < cur)
				continue;
			if (ex.start > ps.end)
				break;
			if (ex.start > cur)
				push(out, { start: cur, end: ex.start - 1 });
			cur = ex.end + 1;
			if (cur > ps.end)
				break;
		}
		if (cur <= ps.end)
			push(out, { start: cur, end: ps.end });
	}
	return out;
}

// Generate RFC 7597 / draft-03 port-set ranges.
function compute_portsets(psid, psidlen, offset) {
	if (psidlen <= 0)
		return [];
	if (offset < 0 || psidlen > 16 || (offset + psidlen) > 16)
		return null;

	let psid_shifted = psid << (16 - psidlen);
	let block_size = 1 << (16 - offset - psidlen);
	let k_start = (offset > 0) ? 1 : 0;
	let k_end = 1 << offset;
	let sets = [];

	for (let k = k_start; k < k_end; k++) {
		let start = (k << (16 - offset)) | (psid_shifted >> offset);
		let end = start + block_size - 1;
		if (start == 0)
			start = 1;
		if (start <= end && end <= 65535)
			push(sets, { start: start, end: end });
	}
	return sets;
}

// Full MAP-E parameter computation.
function compute_mape(prefix_info, rules, opts) {
	opts = opts || {};
	if (!prefix_info || !prefix_info.bytes)
		return { ok: false, error: 'NO_IPV6_PREFIX' };

	let bmr = match_bmr(prefix_info.bytes, prefix_info.mask, rules);
	if (!bmr)
		return { ok: false, error: 'NO_MATCHING_RULE', prefix: prefix_info.cidr };

	let needed_bits = bmr.prefix6len + bmr.ea_length;
	if (prefix_info.mask < needed_bits)
		return { ok: false, error: 'PREFIX_TOO_SHORT', prefix: prefix_info.cidr, needed: needed_bits };

	let legacymap = parse_bool(opts.legacymap, true);
	let suffix4_len = 32 - bmr.prefix4len;
	let v4_ea_bits = (bmr.ea_length < suffix4_len) ? bmr.ea_length : suffix4_len;
	let psidlen = bmr.psidlen;

	// Compute IPv4 address
	let ipv4_bytes = [
		bmr.ipv4_bytes[0],
		bmr.ipv4_bytes[1],
		bmr.ipv4_bytes[2],
		bmr.ipv4_bytes[3]
	];
	if (v4_ea_bits > 0) {
		let v4_suffix = extract_bits(prefix_info.bytes, bmr.prefix6len, v4_ea_bits);
		write_bits(ipv4_bytes, bmr.prefix4len, v4_ea_bits, v4_suffix);
	}
	let addr4len = (bmr.prefix4len + bmr.ea_length < 32) ? (bmr.prefix4len + bmr.ea_length) : 32;

	if (opts.static_ipv4) {
		let sb = iptoarr(trim('' + opts.static_ipv4));
		if (!sb || length(sb) != 4)
			return { ok: false, error: 'INVALID_STATIC_IPV4' };
		ipv4_bytes = sb;
	}

	// Compute PSID
	let psid = 0;
	if (opts.static_psid != null && opts.static_psid !== '') {
		let sp = parse_int_strict(opts.static_psid);
		if (sp == null || sp < 0 || sp > 65535)
			return { ok: false, error: 'INVALID_STATIC_PSID' };
		psid = sp;
	} else if (psidlen > 0) {
		psid = extract_bits(prefix_info.bytes, bmr.prefix6len + bmr.ea_length - psidlen, psidlen);
	}

	// Compute CE IPv6 address (draft-03 v4offset=9, RFC7597 v4offset=10)
	let ce_bytes = [ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 ];
	let copy_bits = (prefix_info.mask > 64) ? 64 : prefix_info.mask;
	let masked_user = mask_bytes(prefix_info.bytes, copy_bits);
	for (let i = 0; i < 8; i++)
		ce_bytes[i] = masked_user[i];

	let v4offset = legacymap ? 9 : 10;
	for (let i = 0; i < 4; i++)
		ce_bytes[v4offset + i] = ipv4_bytes[i];
	ce_bytes[v4offset + 4] = (psid >> 8) & 0xff;
	ce_bytes[v4offset + 5] = psid & 0xff;

	if (opts.static_ipv6) {
		let sv6 = iptoarr(trim('' + opts.static_ipv6));
		if (!sv6 || length(sv6) != 16)
			return { ok: false, error: 'INVALID_STATIC_IPV6' };
		ce_bytes = sv6;
	}

	let portsets = compute_portsets(psid, psidlen, bmr.psid_offset);
	if (portsets == null)
		return { ok: false, error: 'INVALID_PORTSET_PARAMS' };

	let excludes = parse_exclude_ports(opts.exclude_ports);
	let snat_portsets = apply_port_exclusions(portsets, excludes);
	if (psidlen > 0 && length(snat_portsets) == 0)
		return { ok: false, error: 'ALL_PORTS_EXCLUDED' };

	let out_fmrs = [];
	for (let r in rules.fmr) {
		if (r.install_fmr === false)
			continue;
		push(out_fmrs, {
			prefix6: r.ipv6,
			prefix4: r.ipv4,
			ealen: r.ea_length,
			offset: r.psid_offset
		});
	}

	return {
		ok: true,
		prefix: prefix_info.cidr,
		prefix_source: prefix_info.source,
		dmr: bmr.br || rules.dmr,
		ce_ipv6: arrtoip(ce_bytes),
		ipv4: arrtoip(ipv4_bytes),
		addr4len: addr4len,
		psid: psid,
		psidlen: psidlen,
		offset: bmr.psid_offset,
		ealen: bmr.ea_length,
		legacymap: legacymap,
		bmr: {
			ipv6: bmr.ipv6,
			ipv4: bmr.ipv4,
			ea_length: bmr.ea_length,
			psid_offset: bmr.psid_offset
		},
		portsets: portsets,
		snat_portsets: snat_portsets,
		fmrs: out_fmrs
	};
}

// Render fw4 nftables snippets (chain-pre/srcnat dispatch + table-post chains).
function render_nft(cfg_name, link_name, ipv4, snat_portsets) {
	let safe_cfg = replace(cfg_name, /[^a-zA-Z0-9_]/g, '_');
	let dispatch_lines = [
		`# Generated by map-e-jp for interface '${cfg_name}'`
	];
	let chain_lines = [
		`# Generated by map-e-jp for interface '${cfg_name}'`
	];

	if (!snat_portsets || length(snat_portsets) == 0) {
		// Full IPv4 address (no port sharing)
		push(dispatch_lines, `meta nfproto ipv4 oifname "${link_name}" counter snat ip to ${ipv4}`);
		return {
			dispatch: join('\n', dispatch_lines) + '\n',
			chains: join('\n', chain_lines) + '\n'
		};
	}

	let n = length(snat_portsets);
	let vmap_entries = [];
	for (let i = 0; i < n; i++) {
		let ps = snat_portsets[i];
		let port_spec = (ps.start == ps.end) ? `${ps.start}` : `${ps.start}-${ps.end}`;
		let cname = `map_e_jp_${safe_cfg}_ps${i}`;
		push(chain_lines, `chain ${cname} {`);
		for (let proto in [ 'icmp', 'tcp', 'udp' ])
			push(chain_lines, `\tmeta l4proto ${proto} counter snat ip to ${ipv4} : ${port_spec}`);
		push(chain_lines, `}`);
		push(vmap_entries, `${i} : goto ${cname}`);
	}

	if (n == 1) {
		for (let proto in [ 'icmp', 'tcp', 'udp' ])
			push(dispatch_lines, `meta nfproto ipv4 oifname "${link_name}" meta l4proto ${proto} goto map_e_jp_${safe_cfg}_ps0`);
	} else {
		let vmap = join(', ', vmap_entries);
		for (let proto in [ 'icmp', 'tcp', 'udp' ])
			push(dispatch_lines, `meta nfproto ipv4 oifname "${link_name}" meta l4proto ${proto} numgen inc mod ${n} vmap { ${vmap} }`);
	}

	return {
		dispatch: join('\n', dispatch_lines) + '\n',
		chains: join('\n', chain_lines) + '\n'
	};
}

export {
	MIN_POLL_FLOOR,
	parse_int_strict,
	parse_bool,
	mask_bytes,
	parse_cidr,
	bits_equal,
	extract_bits,
	write_bits,
	is_global_ipv6,
	unwrap_jsonp,
	url_encode_ipv6,
	expand_api_url,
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
};
