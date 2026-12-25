# `map-e-jp` — MAP-E Handler for Japanese Providers

[日本語](README.md) | **English**

A simple, straightforward, self-contained package to set up OpenWRT routers under Japanese MAP-E providers (v6plus, OCN Virtual Connect, etc.).

Please see the [installation guide](./INSTALL.en.md) for setup instructions.

<br/>

## Features

- **Standalone; never overwritten by `map` package updates:** Registers its own `netifd` protocol (`map_e_jp`) instead of patching `/lib/netifd/proto/map.sh`. Does not depend on `map` or `mapcalc`. No need to manually overwrite `map.sh` or similar.  
- **Native RA `/64` (1Gbps) and DHCPv6-PD `/56` (10Gbps/Hikari-Denwa) support:** Automatically detects DHCPv6-PD (`ipv6-prefix`) first and falls back to SLAAC/RA (`ipv6-address` `/64`), with explicit `prefix_source` overrides (`auto` | `pd` | `ra` | `static`).
- **Proper ports usage:** Uses all assigned port ranges, avoiding the unused ports bug of the stock `map` package (i.e. the "Nichiban problem").  
  Uses `/usr/share/nftables.d/` drop-ins and `numgen inc mod N vmap` across per-range SNAT chains (`fw4`-native multi-port-set SNAT) so `tcp`, `udp`, and `icmp` spread across all assigned port blocks. Supports `list exclude_port` (`4384` or `4384-4390`) for port-forwarded services, and cleans up rules on teardown. 
- **Manual and Auto Modes:**
	- **Manual mode:** The traditional method of calculating MAP-E parameters from the assigned IPv6 address outlined in various guides and tutorials online.  
		- Works with any Japanese draft-03 or RFC 7597 MAP-E provider (v6plus, OCN Virtual Connect, etc.) using UCI BMR parameters or a local `rules_file`.   
		- Automatically recalculates parameters if the allocated IPv6 address moves within the same BMR.
		- If the allocated address changes significantly and needs manual MAP-E setting recalculation, halts and fires `notify_cmd` / `/etc/hotplug.d/map-e-jp/` (or on *any* prefix change when `option strict_prefix '1'` or static overrides are used).
  - **Auto mode (`option api_url '...'`):** Automatic MAP-E configuration like commercial routers.  
	  Polls a user-supplied JSON/JSONP rule endpoint over IPv6 (`curl -6`), strictly enforcing a ≥20-minute minimum cooldown, refreshing every 24 hours (`refresh_interval`), reacting to `wan6` prefix changes, caching last-known-good rules on flash only when changed, and falling back to cache on transient errors or empty payloads.
    - Supports `option api_format 'auto'|'jpix'|'ocn'`: **JPIX/v6plus** (`dmr`/`fmr[]`) is the primary tested schema; **OCN Virtual Connect** (`basicMapRules[]` with `{prefix}`/`{prefixlen}` URL placeholders) is included as **experimental** (unit-tested against the documented schema, not yet verified on a live OCN line).
    > [!WARNING]
    > **Note:** This project does **not** ship or hardcode any proprietary ISP/VNE endpoint URLs or vendor keys.  
    > Automatic mode is for developers/professionals/etc.; users choosing automatic mode must provide their own rule-API URL in `/etc/config/network`.  
- **Sensible tunnel defaults:** MTU `1460` (`1500 - 40` IPv6 header), `legacymap '1'` (`draft-ietf-softwire-map-03`), and full kernel FMR loading for CE-to-CE mesh routing.
- **Architecture-independent (`PKGARCH:=all`):** Implemented in pure `ucode` + POSIX `sh` — works identically on `aarch64` (e.g. TP-Link Archer AX80 v1 / `mediatek/filogic`), `x86_64`, `arm`, and `mips`.

See [DESIGN.md](DESIGN.en.md) for the complete UCI schema, runtime files, and lifecycle specification.

<br/>
<br/>

## Installation
Please see the [installation and setup guide](./INSTALL.en.md).

<br/>
<br/>

## CLI & Troubleshooting

```sh
# Show active tunnel parameters, assigned ports, and last poll state
map-e-jp-ctl status
map-e-jp-ctl status wan6mape --json

# Check for prefix/rule changes (always respects the >=20-min cooldown)
map-e-jp-ctl check wan6mape

# Inspect generated fw4 nftables rules
nft list chain inet fw4 srcnat
```

* **MediaTek Filogic / `flow_offloading`:** If you enable `fw4` software/hardware flow offloading (`flow_offloading` / `flow_offloading_hw`) and observe IPv4 tunnel stalls or routing leaks, disable flow offloading to verify whether `nf_flow_table` is bypassing `ipip6` encapsulation.
* **Cold boot without RTC:** If `tls_verify '1'` is enabled and NTP has not yet synced over IPv6 on first boot, `fetch.uc` automatically uses any cached rule file until the system clock is valid, then refreshes on the next periodic check. Ensure your NTP servers in `/etc/config/system` are reachable over IPv6 (e.g. `2.openwrt.pool.ntp.org` / `ntp.nict.jp`).

## Running Tests

```sh
./tests/run_tests.sh
```

## Acknowledgements

This project builds on insights and patterns from the following repositories, issues/PRs, articles, and specifications:
* **[OpenWrt `package/network/ipv6/map`](https://github.com/openwrt/openwrt/tree/main/package/network/ipv6/map)** (Steven Barth, Hans Dedecker, and OpenWrt contributors) — Reference for `netifd` `ipip6` tunnel setup, kernel FMR registration, dynamic CE IPv6 interfaces (`add_dynamic`), and `draft-ietf-softwire-map-03` (`legacymap`) / RFC 7597 calculation semantics.
* **[OpenWrt Issue #11972](https://github.com/openwrt/openwrt/issues/11972) & [PR #26179](https://github.com/openwrt/openwrt/pull/26179)** (`ryo0223` and OpenWrt contributors) — Root-cause analysis of `fw4`/`nftables` first-match SNAT behavior and the `/usr/share/nftables.d/` (`chain-pre/srcnat` + `table-post`) `numgen inc mod N vmap` per-port-range chain pattern.
* **[OpenWrt Issues #16080](https://github.com/openwrt/openwrt/issues/16080) & [#16081](https://github.com/openwrt/openwrt/issues/16081)** — Documentation of the 64-bit `mapcalc` bit-shift overflow edge case (`offset + psidlen > 16`), informing our strict bounds validation.
* **[`codewiz/openwrt-map-e`](https://github.com/codewiz/openwrt-map-e)** (Bernie Innocenti) — Tunnel MTU `1460` default (resolving QUIC/VPN MTU issues over `ipip6`) and optional MediaTek `mtkhnat` `mape_toggle` compatibility hook.
* **[`fakemanhk/openwrt-jp-ipoe`](https://github.com/fakemanhk/openwrt-jp-ipoe)** & **[`cmspam/openwrt-jp-ipoe`](https://github.com/cmspam/openwrt-jp-ipoe)** — Japanese IPoE OpenWrt setup guides (RA `/64` relay vs. PD `/56`), `nftables` `numgen` multi-port-set SNAT, and the `DONT_SNAT_TO` port-exclusion concept (adapted into `list exclude_port`).
* **[RyotaK — ホームゲートウェイからUNI出しをしたらMAP-Eが動かなかった話](https://blog.ryotak.net/post/mape-over-uni-port-of-hgw/)** — Investigation of empty rule responses under HGW provisioning, informing non-destructive cache fallback and conservative polling cooldowns.
* **IETF Specifications** — [`draft-ietf-softwire-map-03`](https://datatracker.ietf.org/doc/html/draft-ietf-softwire-map-03) (`legacymap=1` IID format) and [RFC 7597](https://datatracker.ietf.org/doc/html/rfc7597) (`legacymap=0`).
* **[MAP-E Parameter Calculator](https://ipv4.web.fc2.com/map-e.html)** — Widely used Japanese community reference for manual MAP-E parameter calculation.


## License

Licensed under the [GNU General Public License v2.0 only (`GPL-2.0-only`)](LICENSE). See [LICENSE](LICENSE) for the full text.


## Disclosures
This package was written nearly entirely by AI, albeit with extensive manual research and spec beforehand.  
