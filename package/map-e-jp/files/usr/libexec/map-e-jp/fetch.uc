'use strict';

// Rule fetcher, JSONP parser, ≥20-min cooldown rate-limiter, and flash-friendly
// rule cache manager for map-e-jp (OpenWrt 25.12+).

import * as fs from 'fs';
import {
	MIN_POLL_FLOOR,
	parse_int_strict,
	parse_bool,
	expand_api_url,
	unwrap_jsonp,
	validate_rules_payload,
	canonical_rules_json
} from './lib.uc';

const MIN_SANE_EPOCH = 1700000000; // Nov 2023; below this, clock is likely unsynced

function ensure_dir(path) {
	if (!path || !length(path))
		return false;
	if (fs.stat(path))
		return true;
	let parts = split(path, '/');
	let cur = (substr(path, 0, 1) == '/') ? '' : '.';
	for (let p in parts) {
		if (!length(p))
			continue;
		cur = `${cur}/${p}`;
		if (!fs.stat(cur))
			fs.mkdir(cur, 0755);
	}
	return fs.stat(path) != null;
}

function tmp_suffix() {
	let c = clock(true);
	return c ? `${c[0]}_${c[1]}` : `${time()}`;
}

function atomic_write(path, content) {
	let idx = rindex(path, '/');
	if (idx > 0)
		ensure_dir(substr(path, 0, idx));
	let tmp = `${path}.tmp.${tmp_suffix()}`;
	let n = fs.writefile(tmp, content);
	if (n == null)
		return false;
	if (!fs.rename(tmp, path)) {
		fs.unlink(tmp);
		return false;
	}
	return true;
}

function load_rules_file(path, api_format) {
	if (!path || !fs.stat(path))
		return { ok: false, error: 'CACHE_MISSING' };
	let raw = fs.readfile(path);
	if (raw == null)
		return { ok: false, error: 'CACHE_READ_ERROR' };
	let unwrapped = unwrap_jsonp(raw);
	if (!unwrapped.ok)
		return unwrapped;
	return validate_rules_payload(unwrapped.data, api_format || 'auto');
}

function default_now() {
	let mc = clock(true);
	return {
		mono: mc ? mc[0] : time(),
		epoch: time()
	};
}

function shell_quote(arg) {
	return "'" + replace('' + arg, /'/g, "'\\''") + "'";
}

function default_http_fetch(url, timeout, tls_verify) {
	let argv = [
		'curl',
		'-6',
		'-sS',
		'--max-time', `${timeout}`,
		'--connect-timeout', `${timeout > 10 ? 10 : timeout}`,
		'-w', '\n%{http_code}'
	];
	if (!tls_verify)
		push(argv, '-k');
	push(argv, '--', url);

	// ucode's fs.popen() only accepts a shell command string (arrays fail with EINVAL)
	let cmd = join(' ', map(argv, shell_quote));

	// On boot/network-restart, netifd may start map_e_jp before dnsmasq finishes
	// loading resolv.conf.auto from wan6. Retry briefly on local DNS failure
	// (curl exit 6: could not resolve host — zero packets sent to remote API).
	let dns_waits = [ 2000, 3000 ];
	let out = '';
	let rc = 0;

	for (let attempt = 0; attempt <= length(dns_waits); attempt++) {
		let proc = fs.popen(cmd, 'r');
		if (!proc)
			return { ok: false, http_code: 0, error: 'CURL_EXEC_FAILED', body: '' };

		out = proc.read('all') || '';
		rc = proc.close();

		if (rc == 6 && attempt < length(dns_waits)) {
			sleep(dns_waits[attempt]);
			continue;
		}
		break;
	}

	let nl = rindex(out, '\n');
	if (nl < 0)
		return { ok: false, http_code: 0, error: `CURL_EXIT_${rc}`, body: out };

	let body = substr(out, 0, nl);
	let code_str = trim(substr(out, nl + 1));
	let code = parse_int_strict(code_str);
	if (code == null)
		code = 0;

	if (rc != 0 || code == 0)
		return { ok: false, http_code: code, error: `CURL_EXIT_${rc}`, body: body };

	return { ok: true, http_code: code, body: body };
}

function read_poll_state(path) {
	let raw = fs.readfile(path);
	if (!raw)
		return {};
	try {
		let d = json(raw);
		return (type(d) == 'object') ? d : {};
	} catch (e) {
		return {};
	}
}

function write_poll_state(path, state) {
	return atomic_write(path, sprintf('%J\n', state));
}

// Fetch rules with strict >=20-min cooldown, advisory locking, and flash-friendly caching.
function fetch_rules(opts) {
	opts = opts || {};
	let iface = opts.iface || 'default';
	let api_url_raw = opts.api_url ? trim('' + opts.api_url) : '';
	let api_url = expand_api_url(api_url_raw, opts.prefix_info);
	let api_format = opts.api_format ? lc(trim('' + opts.api_format)) : 'auto';
	let run_dir = opts.run_dir || '/var/run/map-e-jp';
	let cache_file = opts.cache_file || `/etc/map-e-jp/${iface}.rules.json`;
	let reason = opts.reason || 'boot';

	let min_poll = parse_int_strict(opts.min_poll_interval);
	if (min_poll == null || min_poll < MIN_POLL_FLOOR)
		min_poll = MIN_POLL_FLOOR;

	let refresh_interval = parse_int_strict(opts.refresh_interval);
	if (refresh_interval == null || refresh_interval < min_poll)
		refresh_interval = 86400;
	if (refresh_interval < min_poll)
		refresh_interval = min_poll;

	let timeout = parse_int_strict(opts.fetch_timeout);
	if (timeout == null || timeout < 3 || timeout > 120)
		timeout = 15;

	let tls_verify = parse_bool(opts.tls_verify, true);
	let now_fn = opts.now_fn || default_now;
	let http_fn = opts.http_fetch_fn || default_http_fetch;

	ensure_dir(run_dir);
	let lock_path = `${run_dir}/${iface}.lock`;
	let poll_path = `${run_dir}/${iface}.poll.json`;

	let lockf = fs.open(lock_path, 'w');
	if (lockf)
		lockf.lock('x');

	function done(res) {
		if (lockf) {
			lockf.lock('u');
			lockf.close();
		}
		return res;
	}

	let now = now_fn();
	let poll = read_poll_state(poll_path);
	let cached_res = load_rules_file(cache_file);
	let cached_rules = cached_res.ok ? cached_res.rules : null;

	if (!length(api_url)) {
		return done({
			ok: cached_rules != null,
			action: cached_rules ? 'cached_no_url' : 'error',
			error: cached_rules ? null : 'NO_API_URL',
			rules: cached_rules,
			changed: false,
			poll: poll
		});
	}

	// 1. Hard minimum cooldown enforcement (never poll more often than min_poll >= 1200s)
	if (poll.last_attempt_mono != null) {
		let elapsed = now.mono - poll.last_attempt_mono;
		if (elapsed >= 0 && elapsed < min_poll) {
			let remaining = min_poll - elapsed;
			return done({
				ok: cached_rules != null,
				action: 'cooldown',
				error: cached_rules ? null : 'COOLDOWN_NO_CACHE',
				cooldown_remaining: remaining,
				rules: cached_rules,
				changed: false,
				poll: poll
			});
		}
	}

	// 2. If periodic refresh or normal boot and we already have a fresh successful fetch in this boot
	if (cached_rules && (reason == 'refresh' || reason == 'boot') && poll.last_success_mono != null) {
		let since_ok = now.mono - poll.last_success_mono;
		if (since_ok >= 0 && since_ok < refresh_interval) {
			return done({
				ok: true,
				action: 'cached_fresh',
				rules: cached_rules,
				changed: false,
				next_refresh_in: refresh_interval - since_ok,
				poll: poll
			});
		}
	}

	// 2b. Reboot-loop guard: poll.json lives in tmpfs (/var/run) and resets on reboot.
	// When no in-boot poll has happened yet, use the flash cache file's mtime (zero flash writes)
	// to enforce both the >=20-min cooldown across reboots and 24h freshness on boot/refresh.
	if (cached_rules && poll.last_attempt_mono == null && now.epoch >= MIN_SANE_EPOCH) {
		let cache_st = fs.stat(cache_file);
		let cache_mtime = (opts.cache_mtime != null) ? opts.cache_mtime : (cache_st ? cache_st.mtime : null);
		if (cache_mtime != null && cache_mtime >= MIN_SANE_EPOCH) {
			let cache_age = now.epoch - cache_mtime;
			if (cache_age >= 0 && cache_age < min_poll) {
				return done({
					ok: true,
					action: 'cooldown',
					cooldown_remaining: min_poll - cache_age,
					rules: cached_rules,
					changed: false,
					poll: poll
				});
			}
			if ((reason == 'boot' || reason == 'refresh') && cache_age >= 0 && cache_age < refresh_interval) {
				return done({
					ok: true,
					action: 'cached_fresh',
					rules: cached_rules,
					changed: false,
					next_refresh_in: refresh_interval - cache_age,
					poll: poll
				});
			}
		}
	}

	// 3. Guard against cold-boot unsynced clock when TLS verification is enabled and cache exists
	if (tls_verify && now.epoch < MIN_SANE_EPOCH && cached_rules) {
		return done({
			ok: true,
			action: 'cached_clock_unsynced',
			rules: cached_rules,
			changed: false,
			poll: poll
		});
	}

	// 4. Perform IPv6-only HTTP fetch and persist attempt timestamp to tmpfs BEFORE curling
	// so even SIGKILL mid-request cannot bypass the >=20-min cooldown.
	poll.last_attempt_mono = now.mono;
	poll.last_attempt_epoch = now.epoch;
	poll.last_reason = reason;
	write_poll_state(poll_path, poll);

	let http = http_fn(api_url, timeout, tls_verify);
	poll.last_http_code = http.http_code || 0;

	if (!http.ok || http.http_code != 200) {
		let err = (!http.ok) ? (http.error || 'FETCH_FAILED') : `HTTP_${http.http_code}`;
		poll.consecutive_errors = (poll.consecutive_errors || 0) + 1;
		poll.last_error = err;
		write_poll_state(poll_path, poll);
		return done({
			ok: cached_rules != null,
			action: cached_rules ? 'cache_fallback' : 'error',
			error: err,
			http_code: http.http_code || 0,
			rules: cached_rules,
			changed: false,
			used_cache_fallback: cached_rules != null,
			poll: poll
		});
	}

	let unwrapped = unwrap_jsonp(http.body);
	if (!unwrapped.ok) {
		poll.consecutive_errors = (poll.consecutive_errors || 0) + 1;
		poll.last_error = unwrapped.error;
		write_poll_state(poll_path, poll);
		return done({
			ok: cached_rules != null,
			action: cached_rules ? 'cache_fallback' : 'error',
			error: unwrapped.error,
			rules: cached_rules,
			changed: false,
			used_cache_fallback: cached_rules != null,
			poll: poll
		});
	}

	let validated = validate_rules_payload(unwrapped.data, api_format);
	if (!validated.ok) {
		poll.consecutive_errors = (poll.consecutive_errors || 0) + 1;
		poll.last_error = validated.error;
		write_poll_state(poll_path, poll);
		return done({
			ok: cached_rules != null,
			action: cached_rules ? 'cache_fallback' : 'error',
			error: validated.error,
			detail: validated.detail,
			rules: cached_rules,
			changed: false,
			used_cache_fallback: cached_rules != null,
			poll: poll
		});
	}

	let new_rules = validated.rules;
	let new_canonical = canonical_rules_json(new_rules) + '\n';
	let old_canonical = cached_rules ? (canonical_rules_json(cached_rules) + '\n') : null;
	let changed = (old_canonical != new_canonical);

	// Only write to flash cache when the normalized rule payload actually changed
	if (changed || !fs.stat(cache_file)) {
		atomic_write(cache_file, new_canonical);
	}

	poll.last_success_mono = now.mono;
	poll.last_success_epoch = now.epoch;
	poll.consecutive_errors = 0;
	poll.last_error = null;
	write_poll_state(poll_path, poll);

	return done({
		ok: true,
		action: 'fetched',
		rules: new_rules,
		changed: changed,
		poll: poll
	});
}

export {
	ensure_dir,
	atomic_write,
	load_rules_file,
	shell_quote,
	fetch_rules
};
