# `map-e-jp` Architecture & UCI Schema Design

**English** | [日本語](DESIGN.ja.md)

`map-e-jp` is a standalone, architecture-independent (`PKGARCH:=all`) OpenWrt `25.12+` package providing a dedicated `netifd` protocol (`map_e_jp`) for Japanese MAP-E IPv4-over-IPv6 services (such as v6plus and OCN Virtual Connect).

It does **not** overwrite `/lib/netifd/proto/map.sh` and does **not** depend on the upstream `map` package or `mapcalc`.

---

## Design Goals

1. **Upgrade-safe:** Registers its own `netifd` protocol (`map_e_jp`) and `fw4` drop-in hooks under `/usr/share/nftables.d/`. Upstream `map` package updates never conflict with or overwrite it.
2. **Unified Auto & Manual Modes:** A single package and protocol handler handles both automated rule-API provisioning and manual BMR / static configurations. No proprietary URLs or vendor secrets are shipped.
3. **RA `/64` and DHCPv6-PD `/56` Native Support:** Automatically discovers the subscriber IPv6 prefix from `ubus` (`ipv6-prefix` PD first, falling back to `ipv6-address` RA `/64`), with explicit overrides available.
4. **Full Port-Set Utilization (`fw4` / `nftables`):** Distributes outbound `tcp`, `udp`, and `icmp` SNAT across all assigned MAP-E port ranges using `numgen inc mod N vmap` into per-range SNAT chains, with support for excluding specific ports/ranges (for inbound port forwarding).
5. **Respectful, Resilient API Polling:**
   - Enforces a hard minimum cooldown floor of **1200 seconds (20 minutes)** between API requests.
   - Polls on initial startup (if no cached matching rule exists), on `wan6` IPv6 prefix change, and after `refresh_interval` (default **86400 seconds / 24 hours**).
   - Retries on transient errors / empty payloads with backoff (never faster than `min_poll_interval`).
   - Caches the last known-good rule JSON on flash **only when the payload actually changes**, avoiding flash wear and enabling immediate bring-up after reboots.

---

## Repository & Package Layout

```text
package/map-e-jp/
├── Makefile                                  # OpenWrt 25.12+ apk package (PKGARCH:=all)
└── files/
    ├── etc/
    │   ├── hotplug.d/
    │   │   └── iface/
    │   │       └── 90-map-e-jp                # Reacts to tunlink (wan6) ifup/ifupdate prefix changes
    │   └── init.d/
    │       └── map-e-jp                       # procd init: prepares /var/run/map-e-jp/nft & periodic refresh loop
    ├── lib/
    │   └── netifd/
    │       └── proto/
    │           └── map_e_jp.sh                # netifd protocol handler (`option proto 'map_e_jp'`)
    └── usr/
        ├── libexec/
        │   └── map-e-jp/
        │       ├── lib.uc                    # Pure ucode library (bit math, validation, port exclusions, nft gen)
        │       ├── fetch.uc                  # Rule fetcher, JSONP parser, 20-min cooldown, cache manager
        │       ├── calc.uc                   # Unified setup/teardown/check/status CLI orchestrator
        │       └── daemon.sh                 # Lightweight procd periodic check loop
        ├── sbin/
        │   └── map-e-jp-ctl                   # CLI helper (`status`, `refresh`, `check`, `check-all`)
        └── share/
            └── nftables.d/
                ├── chain-pre/
                │   └── srcnat/
                │       └── 50-map-e-jp.nft    # Includes /var/run/map-e-jp/nft/*.nft before fw4 masquerade
                └── table-post/
                    └── 50-map-e-jp.nft        # Includes /var/run/map-e-jp/nft/chains/*.nft
tests/
├── test_map_e_jp.uc                           # ucode unit test suite
└── run_tests.sh                              # Automated test runner (sh -n + ucode unit & CLI tests)
```

---

## UCI Schema (`/etc/config/network`)

All configuration lives on a standard OpenWrt network interface section using `option proto 'map_e_jp'`.

### Common Options

| Option | Type | Default | Description |
|---|---|---|---|
| `proto` | string | *(required)* | Must be `'map_e_jp'`. |
| `tunlink` | string | `'wan6'` | Underlying IPv6 WAN interface name in `/etc/config/network`. |
| `mode` | string | *auto-inferred* | `'auto'` or `'manual'`. Defaults to `'auto'` when `api_url` is non-empty, `'manual'` otherwise. |
| `prefix_source` | string | `'auto'` | How to read the subscriber IPv6 prefix from `tunlink`: `'auto'` (prefer DHCPv6-PD `ipv6-prefix`, fallback to RA `ipv6-address` `/64`), `'pd'` (DHCPv6-PD only), `'ra'` (RA/SLAAC `/64` only), or `'static'` (use `user_prefix`). |
| `user_prefix` | string | *(empty)* | Explicit subscriber IPv6 prefix in CIDR form (e.g. `'2001:db8:10:1200::/64'`). Used when `prefix_source` is `'static'`, or as fallback if `tunlink` has no dynamic prefix. |
| `legacymap` | boolean | `'1'` | `'1'` for `draft-ietf-softwire-map-03` (v6plus, OCN Virtual Connect, etc.), `'0'` for RFC 7597. |
| `mtu` | integer | `'1460'` | IPv4-in-IPv6 tunnel MTU (`1500 - 40` IPv6 header). |
| `ttl` | integer | `'64'` | Outer IPv6 tunnel hop limit. |
| `encaplimit` | string | `'ignore'` | Tunnel encapsulation limit (`'ignore'` or integer `0..255`). |
| `zone` | string | `'wan'` | Firewall zone hint (`'-'` to omit). |
| `exclude_port` | list | *(empty)* | Ports or `start-end` ranges excluded from outbound SNAT (e.g. for port-forwarded services). |
| `strict_prefix` | boolean | `'0'` | When `'1'`, any change from `expected_prefix` (or previously recorded prefix in `/etc/map-e-jp/<iface>.prefix`) tears down the tunnel and triggers notification instead of recalculating automatically. |
| `expected_prefix` | string | *(empty)* | Optional CIDR prefix to validate against when `strict_prefix='1'` (e.g. `'2001:db8:10:1200::/64'`). |
| `notify_cmd` | string | *(empty)* | Optional executable/script invoked on notable events (`PREFIX_CHANGED`, `NO_MATCHING_RULE`, `FETCH_FAILED`, `RULE_UPDATED`). Receives environment variables `MAPE_IFACE`, `MAPE_EVENT`, `MAPE_OLD_PREFIX`, `MAPE_NEW_PREFIX`, `MAPE_REASON`. |

### Auto Mode Options (`mode='auto'` / `api_url` set)

| Option | Type | Default | Description |
|---|---|---|---|
| `api_url` | string | *(empty)* | User-configured MAP-E rule API endpoint returning JSON or JSONP (`callback({...})`). Supports optional template placeholders `{prefix}`, `{prefix_encoded}`, and `{prefixlen}` (e.g. for prefix-parameterized APIs such as OCN Virtual Connect). |
| `api_format` | string | `'auto'` | Rule payload schema parser: `'auto'` (detects JPIX `dmr`/`fmr` vs. OCN `basicMapRules`), `'jpix'` (v6plus/JPNE schema), or `'ocn'` (OCN Virtual Connect `basicMapRules` schema, experimental). |
| `min_poll_interval` | integer | `'1200'` | Minimum seconds between API requests. Values below `1200` (20 minutes) are clamped up to `1200`. |
| `refresh_interval` | integer | `'86400'` | Periodic rule refresh interval in seconds (default 24 hours). |
| `fetch_timeout` | integer | `'15'` | HTTP timeout in seconds for IPv6-only API requests. |
| `tls_verify` | boolean | `'1'` | Verify TLS certificates with `ca-bundle`. Set `'0'` only if your router cannot sync NTP over IPv6 before MAP-E comes up. |
| `cache_file` | string | `'/etc/map-e-jp/<iface>.rules.json'` | Persistent last-known-good rule cache. Written **only** when the validated rule payload changes. |
| `fallback_manual` | boolean | `'0'` | If `'1'`, falls back to manual UCI BMR / `rules_file` when neither API nor cache has a matching rule. |

### Manual Mode Options (`mode='manual'` / `api_url` unset)

You may specify rules in **either** of two ways:
1. **`rules_file`**: Path to a local JSON (or JSONP) file with the standard `{ "dmr": "...", "ipv6_fixlen": 56, "fmr": [...] }` schema.
2. **Inline BMR options** (matching standard OpenWrt `map` terminology):
   - `peeraddr`: Border Relay (BR / DMR) IPv6 address.
   - `ip6prefix` & `ip6prefixlen`: Rule IPv6 prefix and length (e.g. `2001:db8:10::` / `32`).
   - `ipaddr` & `ip4prefixlen`: Rule IPv4 prefix and length (e.g. `198.51.100.0` / `24`).
   - `ealen`: Embedded Address bit length (e.g. `16` or `24`).
   - `psidlen`: PSID bit length (optional; derived as `ealen - (32 - ip4prefixlen)` when omitted).
   - `offset`: PSID offset (`a`-bits, default `4` when `legacymap=1`, `6` when `legacymap=0`).
3. **Optional pinned overrides** (for users pasting pre-calculated values from a calculator):
   - `static_ipv4`: Explicit shared IPv4 address.
   - `static_ipv6`: Explicit CE IPv6 address.
   - `static_psid`: Explicit integer PSID (`0..65535`).
   - When any static override is set, `strict_prefix` defaults to `'1'` so a `wan6` prefix change disables the interface and notifies the user instead of silently transmitting with mismatched addresses/ports.

---

## Rule Payload Schemas (API / `rules_file` / Cache)

`map-e-jp` accepts either raw JSON or JSONP (`<identifier>(<json>)`, optional trailing semicolon) in two formats (`option api_format 'auto'|'jpix'|'ocn'`):

### 1. JPIX / v6plus Schema (`api_format='jpix'`, or auto-detected)

```json
{
  "dmr": "2001:db8:ffff::64",
  "id": "optional-rule-set-id",
  "ipv6_fixlen": 56,
  "fmr": [
    {
      "ipv6": "2001:db8:10::/32",
      "ipv4": "198.51.100.0/24",
      "psid_offset": 4,
      "ea_length": 16
    }
  ]
}
```

### 2. OCN Virtual Connect Schema (`api_format='ocn'`, or auto-detected — *experimental*)

> **Status:** Implemented from public schema documentation and unit-tested, but not yet verified against a live OCN line.

Uses URL placeholders `{prefix}` (or `{prefix_encoded}`) and `{prefixlen}` in `api_url` (e.g. `https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}&code=<key>`), and normalizes the `basicMapRules` response (using per-rule `brIpv6Address` and omitting kernel FMR mesh rules):

```json
{
  "basicMapRules": [
    {
      "ipv6Prefix": "2001:db8::",
      "ipv6PrefixLength": 32,
      "ipv4Prefix": "198.51.0.0",
      "ipv4PrefixLength": 16,
      "eaBitLength": 22,
      "psIdOffset": 6,
      "brIpv6Address": "2001:db8:ffff::1"
    }
  ]
}
```

Validation rules (both schemas):
- Border Relay / DMR must be a valid IPv6 address.
- Rule array (`fmr` or `basicMapRules`) must be non-empty, with valid IPv6/IPv4 prefixes and `psid_offset + psidlen <= 16`.
- Empty/blank responses, HTTP non-200 responses, or schema failures **never** overwrite an existing cached rule file.

---

## Runtime State & Lifecycle

* **Volatile runtime state (`/var/run/map-e-jp/` on tmpfs):**
  * `/var/run/map-e-jp/<iface>.state.json` — active computed parameters (prefix, IPv4, CE IPv6, PSID, port ranges, FMRs, source).
  * `/var/run/map-e-jp/<iface>.poll.json` — monotonic & epoch timestamps of last attempt, last success, consecutive error count, and HTTP status (enforces the ≥20-min cooldown without touching flash).
  * `/var/run/map-e-jp/<iface>.lock` — advisory `flock` lock preventing concurrent polls from hotplug + daemon + CLI.
  * `/var/run/map-e-jp/nft/mape-<iface>.nft` & `/var/run/map-e-jp/nft/chains/mape-<iface>.nft` — generated `fw4` SNAT rules, cleanly removed on teardown.
* **Persistent state (`/etc/map-e-jp/` on flash, registered in `/etc/sysupgrade.conf`):**
  * `/etc/map-e-jp/<iface>.rules.json` — last known-good validated rule payload (written only when changed).
  * `/etc/map-e-jp/<iface>.prefix` — last active subscriber prefix (used for prefix-change detection and `strict_prefix` checks across reboots).

---

## Example Configurations

### Example 1: Auto Mode (RA `/64`, 1G without HGW)

```uci
# /etc/config/network
config interface 'wan6'
	option device 'wan'
	option proto 'dhcpv6'
	option reqaddress 'try'
	option reqprefix 'auto'

config interface 'wan6mape'
	option proto 'map_e_jp'
	option tunlink 'wan6'
	option mode 'auto'
	option api_url 'https://rules.example.invalid/get_rules?callback=mape'
	option prefix_source 'auto'
	option legacymap '1'
	option mtu '1460'
	option zone 'wan'
	# list exclude_port '4384'
```

*(For RA `/64` LAN distribution, also configure `odhcpd` relay mode on `wan6` and `lan` in `/etc/config/dhcp`.)*

### Example 2: Manual BMR Mode (No API Endpoint)

```uci
# /etc/config/network
config interface 'wan6mape'
	option proto 'map_e_jp'
	option tunlink 'wan6'
	option mode 'manual'
	option prefix_source 'auto'
	option peeraddr '2001:db8:ffff::64'
	option ip6prefix '2001:db8:10::'
	option ip6prefixlen '32'
	option ipaddr '198.51.100.0'
	option ip4prefixlen '24'
	option ealen '16'
	option offset '4'
	option legacymap '1'
	option mtu '1460'
	option zone 'wan'
	option notify_cmd '/etc/map-e-jp/notify.sh'
```

### Example 3: Manual Strict / Pinned Mode (Halt & Notify on Any Prefix Change)

```uci
config interface 'wan6mape'
	option proto 'map_e_jp'
	option tunlink 'wan6'
	option mode 'manual'
	option strict_prefix '1'
	option expected_prefix '2001:db8:10:1200::/64'
	option peeraddr '2001:db8:ffff::64'
	option ip6prefix '2001:db8:10::'
	option ip6prefixlen '32'
	option ipaddr '198.51.100.0'
	option ip4prefixlen '24'
	option ealen '16'
	option offset '4'
	option legacymap '1'
	option notify_cmd '/etc/map-e-jp/notify.sh'
```
