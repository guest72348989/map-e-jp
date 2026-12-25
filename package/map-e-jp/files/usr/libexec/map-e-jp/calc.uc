#!/usr/bin/ucode
'use strict';

// CLI & orchestrator for map-e-jp (OpenWrt 25.12+).
// Subcommands:
//   setup <iface> [--config-json <json>] [--ubus-file <file>] [--run-dir <dir>] [--etc-dir <dir>]
//   teardown <iface> [--run-dir <dir>]
//   check <iface> [--reason <refresh|prefix_change|manual>] [--config-json <json>] [--ubus-file <file>] [--run-dir <dir>] [--etc-dir <dir>]
//   status [iface] [--run-dir <dir>] [--etc-dir <dir>] [--json]

import * as fs from 'fs';
import {
	parse_bool,
	parse_cidr,
	build_manual_rules,
	select_prefix,
	compute_mape,
	render_nft
} from './lib.uc';
import {
	ensure_dir,
	atomic_write,
	load_rules_file,
	fetch_rules
} from './fetch.uc';

function log_msg(level, iface, msg) {
	// Best-effort syslog via logger when available; silent if absent in host tests
	system([ 'logger', '-t', `map-e-jp[${iface}]`, '-p', `daemon.${level}`, msg ]);
}

function get_opt(args, flag, fallback) {
	for (let i = 0; i < length(args); i++) {
		if (args[i] == flag && i + 1 < length(args))
			return args[i + 1];
	}
	return fallback;
}

function has_flag(args, flag) {
	for (let i = 0; i < length(args); i++) {
		if (args[i] == flag)
			return true;
	}
	return false;
}

function load_uci_iface(iface) {
	let uci_mod;
	try {
		uci_mod = require('uci');
	} catch (e) {
		return null;
	}
	let cur = uci_mod.cursor();
	let sec = cur.get_all('network', iface);
	return (type(sec) == 'object') ? sec : null;
}

function list_uci_mape_ifaces() {
	let uci_mod;
	try {
		uci_mod = require('uci');
	} catch (e) {
		return [];
	}
	let cur = uci_mod.cursor();
	let out = [];
	cur.foreach('network', 'interface', (s) => {
		if (s.proto == 'map_e_jp' && s['.name'])
			push(out, s['.name']);
	});
	return out;
}

function load_ubus_status(tunlink, ubus_file) {
	if (ubus_file) {
		let raw = fs.readfile(ubus_file);
		if (!raw)
			return null;
		try {
			return json(raw);
		} catch (e) {
			return null;
		}
	}
	let ubus_mod;
	try {
		ubus_mod = require('ubus');
	} catch (e) {
		return null;
	}
	let conn = ubus_mod.connect();
	if (!conn)
		return null;
	let res = conn.call(`network.interface.${tunlink}`, 'status', {});
	conn.disconnect();
	return res;
}

function read_json_file(path) {
	let raw = fs.readfile(path);
	if (!raw)
		return null;
	try {
		return json(raw);
	} catch (e) {
		return null;
	}
}

function fire_notify(cfg, iface, event, old_prefix, new_prefix, reason) {
	log_msg('warning', iface, `event=${event} old_prefix=${old_prefix || '-'} new_prefix=${new_prefix || '-'} reason=${reason || '-'}`);

	// Fire optional user-defined notify command with environment passed via env(1)
	if (cfg.notify_cmd && length(trim('' + cfg.notify_cmd))) {
		let cmd = trim('' + cfg.notify_cmd);
		system([
			'env',
			`MAPE_IFACE=${iface}`,
			`MAPE_EVENT=${event}`,
			`MAPE_OLD_PREFIX=${old_prefix || ''}`,
			`MAPE_NEW_PREFIX=${new_prefix || ''}`,
			`MAPE_REASON=${reason || ''}`,
			cmd
		]);
	}

	// Also invoke any executable drop-ins in /etc/hotplug.d/map-e-jp/ if present
	let hp_dir = '/etc/hotplug.d/map-e-jp';
	let entries = fs.glob(`${hp_dir}/*`);
	if (entries && length(entries)) {
		sort(entries);
		for (let script in entries) {
			let st = fs.stat(script);
			if (!st || st.type != 'file')
				continue;
			system([
				'env',
				`MAPE_IFACE=${iface}`,
				`MAPE_EVENT=${event}`,
				`MAPE_OLD_PREFIX=${old_prefix || ''}`,
				`MAPE_NEW_PREFIX=${new_prefix || ''}`,
				`MAPE_REASON=${reason || ''}`,
				'/bin/sh', script
			]);
		}
	}
}

function ensure_nft_dirs(run_dir) {
	let nft_dir = `${run_dir}/nft`;
	let chains_dir = `${nft_dir}/chains`;
	ensure_dir(chains_dir);
	if (!fs.stat(`${nft_dir}/00-empty.nft`))
		fs.writefile(`${nft_dir}/00-empty.nft`, '# map-e-jp runtime dispatch rules\n');
	if (!fs.stat(`${chains_dir}/00-empty.nft`))
		fs.writefile(`${chains_dir}/00-empty.nft`, '# map-e-jp runtime port-set chains\n');
}

function write_nft_files(run_dir, iface, link, computed) {
	ensure_nft_dirs(run_dir);
	let rendered = render_nft(iface, link, computed.ipv4, computed.snat_portsets);
	atomic_write(`${run_dir}/nft/mape-${iface}.nft`, rendered.dispatch);
	atomic_write(`${run_dir}/nft/chains/mape-${iface}.nft`, rendered.chains);
}

function cleanup_runtime(run_dir, iface) {
	ensure_nft_dirs(run_dir);
	fs.unlink(`${run_dir}/nft/mape-${iface}.nft`);
	fs.unlink(`${run_dir}/nft/chains/mape-${iface}.nft`);
	fs.unlink(`${run_dir}/${iface}.state.json`);
}

function resolve_mode(cfg) {
	let m = cfg.mode ? lc(trim('' + cfg.mode)) : '';
	if (m == 'auto' || m == 'manual')
		return m;
	return (cfg.api_url && length(trim('' + cfg.api_url))) ? 'auto' : 'manual';
}

function has_static_overrides(cfg) {
	return !!(
		(cfg.static_ipv4 && length(trim('' + cfg.static_ipv4))) ||
		(cfg.static_ipv6 && length(trim('' + cfg.static_ipv6))) ||
		(cfg.static_psid != null && length(trim('' + cfg.static_psid)))
	);
}

function load_manual_rules(cfg) {
	if (cfg.rules_file && length(trim('' + cfg.rules_file)))
		return load_rules_file(trim('' + cfg.rules_file), cfg.api_format || 'auto');
	return build_manual_rules(cfg);
}

function state_signature(computed) {
	return sprintf('%J', {
		dmr: computed.dmr,
		ce_ipv6: computed.ce_ipv6,
		ipv4: computed.ipv4,
		addr4len: computed.addr4len,
		psid: computed.psid,
		psidlen: computed.psidlen,
		offset: computed.offset,
		snat_portsets: computed.snat_portsets,
		fmrs: computed.fmrs
	});
}

// Core resolution logic shared by `setup` and `check`.
function evaluate_iface(iface, cfg, opts) {
	let run_dir = opts.run_dir || '/var/run/map-e-jp';
	let etc_dir = opts.etc_dir || '/etc/map-e-jp';
	let reason = opts.reason || 'boot';
	let tunlink = cfg.tunlink || 'wan6';
	let mode = resolve_mode(cfg);
	let cache_file = cfg.cache_file || `${etc_dir}/${iface}.rules.json`;
	let prefix_file = `${etc_dir}/${iface}.prefix`;

	let ubus_status = load_ubus_status(tunlink, opts.ubus_file);
	let prefix_info = select_prefix(ubus_status, cfg.prefix_source || 'auto', cfg.user_prefix);
	if (!prefix_info) {
		return {
			ok: false,
			error: 'NO_IPV6_PREFIX',
			mode: mode,
			tunlink: tunlink
		};
	}

	let prev_prefix = fs.readfile(prefix_file);
	prev_prefix = prev_prefix ? trim(prev_prefix) : null;

	// Normalize expected_prefix if configured
	let expected_prefix = null;
	if (cfg.expected_prefix && length(trim('' + cfg.expected_prefix))) {
		let ep = parse_cidr(cfg.expected_prefix, 16);
		expected_prefix = ep ? ep.cidr : trim('' + cfg.expected_prefix);
	}

	// Default strict_prefix to true when user explicitly pinned static overrides
	let strict_default = has_static_overrides(cfg);
	let strict_prefix = parse_bool(cfg.strict_prefix, strict_default);

	let baseline_prefix = expected_prefix || prev_prefix;
	let prefix_changed = (baseline_prefix != null && baseline_prefix != prefix_info.cidr);

	if (strict_prefix && prefix_changed) {
		fire_notify(cfg, iface, 'PREFIX_CHANGED', baseline_prefix, prefix_info.cidr,
			'strict_prefix enabled; manual recalculation or expected_prefix update required');
		return {
			ok: false,
			error: 'PREFIX_CHANGED',
			mode: mode,
			old_prefix: baseline_prefix,
			new_prefix: prefix_info.cidr
		};
	}

	let rules = null;
	let rule_source = null;
	let fetch_meta = null;

	if (mode == 'auto') {
		// Only bypass refresh_interval on hotplug ifupdate when the prefix actually changed.
		let effective_reason = prefix_changed ? 'prefix_change' : ((reason == 'ifupdate') ? 'refresh' : reason);
		fetch_meta = fetch_rules({
			iface: iface,
			api_url: cfg.api_url,
			api_format: cfg.api_format,
			prefix_info: prefix_info,
			cache_file: cache_file,
			run_dir: run_dir,
			min_poll_interval: cfg.min_poll_interval,
			refresh_interval: cfg.refresh_interval,
			fetch_timeout: cfg.fetch_timeout,
			tls_verify: cfg.tls_verify,
			reason: effective_reason
		});

		if (fetch_meta.ok && fetch_meta.rules) {
			rules = fetch_meta.rules;
			rule_source = fetch_meta.action;
		} else if (parse_bool(cfg.fallback_manual, false)) {
			let mr = load_manual_rules(cfg);
			if (mr.ok) {
				rules = mr.rules;
				rule_source = 'manual_fallback';
			}
		}

		if (!rules) {
			fire_notify(cfg, iface, 'FETCH_FAILED', prev_prefix, prefix_info.cidr, fetch_meta.error || 'FETCH_FAILED');
			return {
				ok: false,
				error: fetch_meta.error || 'FETCH_FAILED',
				mode: mode,
				prefix: prefix_info.cidr,
				fetch: fetch_meta
			};
		}
	} else {
		let mr = load_manual_rules(cfg);
		if (!mr.ok) {
			return {
				ok: false,
				error: mr.error || 'INVALID_MANUAL_RULES',
				detail: mr.detail,
				mode: mode,
				prefix: prefix_info.cidr
			};
		}
		rules = mr.rules;
		rule_source = (cfg.rules_file && length(trim('' + cfg.rules_file))) ? 'rules_file' : 'manual_uci';
	}

	let calc_opts = {
		legacymap: cfg.legacymap,
		exclude_ports: cfg.exclude_port,
		static_ipv4: cfg.static_ipv4,
		static_ipv6: cfg.static_ipv6,
		static_psid: cfg.static_psid
	};

	let computed = compute_mape(prefix_info, rules, calc_opts);

	// In auto mode, if cached rules did not match the current prefix, try one missing_match fetch (respecting cooldown)
	if (!computed.ok && computed.error == 'NO_MATCHING_RULE' && mode == 'auto' &&
		fetch_meta && fetch_meta.action != 'fetched' && fetch_meta.action != 'cooldown') {
		fetch_meta = fetch_rules({
			iface: iface,
			api_url: cfg.api_url,
			api_format: cfg.api_format,
			prefix_info: prefix_info,
			cache_file: cache_file,
			run_dir: run_dir,
			min_poll_interval: cfg.min_poll_interval,
			refresh_interval: cfg.refresh_interval,
			fetch_timeout: cfg.fetch_timeout,
			tls_verify: cfg.tls_verify,
			reason: 'missing_match'
		});
		if (fetch_meta.ok && fetch_meta.rules) {
			rules = fetch_meta.rules;
			rule_source = fetch_meta.action;
			computed = compute_mape(prefix_info, rules, calc_opts);
		}
	}

	if (!computed.ok) {
		if (computed.error == 'NO_MATCHING_RULE') {
			fire_notify(cfg, iface, 'NO_MATCHING_RULE', prev_prefix, prefix_info.cidr,
				`no BMR matched prefix ${prefix_info.cidr} in ${mode} mode`);
		}
		return {
			ok: false,
			error: computed.error,
			mode: mode,
			prefix: prefix_info.cidr,
			rule_source: rule_source
		};
	}

	computed.mode = mode;
	computed.tunlink = tunlink;
	computed.rule_source = rule_source;
	computed.prefix_changed = prefix_changed;
	computed.prev_prefix = prev_prefix;
	if (fetch_meta) {
		computed.fetch_action = fetch_meta.action;
		computed.rules_changed = !!fetch_meta.changed;
	}
	return computed;
}

function cmd_setup(args) {
	let iface = args[0];
	if (!iface) {
		printf('%J\n', { ok: false, error: 'MISSING_IFACE' });
		exit(1);
	}
	let run_dir = get_opt(args, '--run-dir', '/var/run/map-e-jp');
	let etc_dir = get_opt(args, '--etc-dir', '/etc/map-e-jp');
	let ubus_file = get_opt(args, '--ubus-file', null);
	let cfg_json = get_opt(args, '--config-json', null);
	let cfg = cfg_json ? json(cfg_json) : load_uci_iface(iface);
	if (!cfg) {
		printf('%J\n', { ok: false, error: 'MISSING_CONFIG' });
		exit(1);
	}

	let res = evaluate_iface(iface, cfg, {
		run_dir: run_dir,
		etc_dir: etc_dir,
		ubus_file: ubus_file,
		reason: 'boot'
	});

	if (!res.ok) {
		cleanup_runtime(run_dir, iface);
		printf('%J\n', res);
		exit(1);
	}

	let link = `mape-${iface}`;
	write_nft_files(run_dir, iface, link, res);

	// Persist active prefix to flash only when changed
	let prefix_file = `${etc_dir}/${iface}.prefix`;
	if (res.prev_prefix != res.prefix)
		atomic_write(prefix_file, res.prefix + '\n');

	// Save volatile runtime state for status & check comparisons
	ensure_dir(run_dir);
	let state_record = {
		iface: iface,
		link: link,
		mode: res.mode,
		tunlink: res.tunlink,
		prefix: res.prefix,
		prefix_source: res.prefix_source,
		rule_source: res.rule_source,
		dmr: res.dmr,
		ce_ipv6: res.ce_ipv6,
		ipv4: res.ipv4,
		addr4len: res.addr4len,
		psid: res.psid,
		psidlen: res.psidlen,
		offset: res.offset,
		ealen: res.ealen,
		legacymap: res.legacymap,
		portsets: res.portsets,
		snat_portsets: res.snat_portsets,
		fmrs: res.fmrs,
		signature: state_signature(res),
		updated_epoch: time()
	};
	atomic_write(`${run_dir}/${iface}.state.json`, sprintf('%J\n', state_record));

	if (res.rules_changed)
		fire_notify(cfg, iface, 'RULE_UPDATED', res.prev_prefix, res.prefix, 'updated MAP-E rules applied');

	printf('%J\n', res);
	exit(0);
}

function cmd_teardown(args) {
	let iface = args[0];
	if (!iface) {
		printf('%J\n', { ok: false, error: 'MISSING_IFACE' });
		exit(1);
	}
	let run_dir = get_opt(args, '--run-dir', '/var/run/map-e-jp');
	cleanup_runtime(run_dir, iface);
	printf('%J\n', { ok: true, iface: iface });
	exit(0);
}

function cmd_check(args) {
	let iface = args[0];
	if (!iface) {
		printf('%J\n', { ok: false, error: 'MISSING_IFACE' });
		exit(1);
	}
	let run_dir = get_opt(args, '--run-dir', '/var/run/map-e-jp');
	let etc_dir = get_opt(args, '--etc-dir', '/etc/map-e-jp');
	let reason = get_opt(args, '--reason', 'refresh');
	let ubus_file = get_opt(args, '--ubus-file', null);
	let cfg_json = get_opt(args, '--config-json', null);
	let cfg = cfg_json ? json(cfg_json) : load_uci_iface(iface);
	if (!cfg) {
		printf('%J\n', { ok: false, action: 'noop', error: 'MISSING_CONFIG' });
		exit(1);
	}

	let prev_state = read_json_file(`${run_dir}/${iface}.state.json`);
	let res = evaluate_iface(iface, cfg, {
		run_dir: run_dir,
		etc_dir: etc_dir,
		ubus_file: ubus_file,
		reason: reason
	});

	if (!res.ok) {
		let should_teardown = (
			res.error == 'PREFIX_CHANGED' ||
			res.error == 'NO_MATCHING_RULE' ||
			res.error == 'PREFIX_TOO_SHORT'
		);
		if (should_teardown) {
			cleanup_runtime(run_dir, iface);
			printf('%J\n', { ok: false, action: 'teardown', error: res.error, detail: res });
			exit(0);
		}
		// Transient failure (e.g. cooldown/network hiccup while existing tunnel is working): keep running
		printf('%J\n', { ok: false, action: 'keep', error: res.error, detail: res });
		exit(0);
	}

	let new_sig = state_signature(res);
	if (!prev_state || prev_state.signature != new_sig) {
		printf('%J\n', {
			ok: true,
			action: 'reload',
			prefix: res.prefix,
			ipv4: res.ipv4,
			ce_ipv6: res.ce_ipv6,
			rule_source: res.rule_source
		});
		exit(0);
	}

	printf('%J\n', {
		ok: true,
		action: 'noop',
		prefix: res.prefix,
		ipv4: res.ipv4,
		rule_source: res.rule_source
	});
	exit(0);
}

function cmd_status(args) {
	let run_dir = get_opt(args, '--run-dir', '/var/run/map-e-jp');
	let etc_dir = get_opt(args, '--etc-dir', '/etc/map-e-jp');
	let as_json = has_flag(args, '--json');
	let target = (length(args) > 0 && substr(args[0], 0, 2) != '--') ? args[0] : null;
	let ifaces = target ? [ target ] : list_uci_mape_ifaces();

	let report = [];
	for (let iface in ifaces) {
		let state = read_json_file(`${run_dir}/${iface}.state.json`);
		let poll = read_json_file(`${run_dir}/${iface}.poll.json`);
		let cache_stat = fs.stat(`${etc_dir}/${iface}.rules.json`);
		push(report, {
			iface: iface,
			active: state != null,
			state: state,
			poll: poll,
			cache_present: cache_stat != null
		});
	}

	if (as_json) {
		printf('%J\n', report);
		exit(0);
	}

	if (!length(report)) {
		print('No map_e_jp interfaces configured.\n');
		exit(0);
	}

	for (let item in report) {
		print(`Interface: ${item.iface}\n`);
		if (item.state) {
			let s = item.state;
			let ps_strs = map(s.snat_portsets || [], (p) => `${p.start}-${p.end}`);
			print(`  Status:        UP (${s.link})\n`);
			print(`  Mode:          ${s.mode} (rule source: ${s.rule_source})\n`);
			print(`  IPv6 Prefix:   ${s.prefix} (${s.prefix_source} via ${s.tunlink})\n`);
			print(`  DMR (BR):      ${s.dmr}\n`);
			print(`  CE IPv6:       ${s.ce_ipv6}\n`);
			print(`  Shared IPv4:   ${s.ipv4}/${s.addr4len} (PSID: ${s.psid}, offset: ${s.offset})\n`);
			print(`  SNAT Ports:    ${length(ps_strs) ? join(' ', ps_strs) : 'full (no port sharing)'}\n`);
			print(`  FMR Count:     ${length(s.fmrs || [])}\n`);
		} else {
			print(`  Status:        DOWN\n`);
		}
		if (item.poll) {
			let p = item.poll;
			print(`  Last Poll:     epoch=${p.last_attempt_epoch || '-'} http=${p.last_http_code || '-'} errors=${p.consecutive_errors || 0} err=${p.last_error || 'none'}\n`);
		}
		print(`  Rule Cache:    ${item.cache_present ? 'present' : 'absent'}\n`);
	}
	exit(0);
}

let cmd = ARGV[0];
let rest = slice(ARGV, 1);

if (cmd == 'setup')
	cmd_setup(rest);
else if (cmd == 'teardown')
	cmd_teardown(rest);
else if (cmd == 'check')
	cmd_check(rest);
else if (cmd == 'status')
	cmd_status(rest);
else {
	warn('Usage: calc.uc <setup|teardown|check|status> ...\n');
	exit(2);
}
