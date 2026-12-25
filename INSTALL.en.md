# Installation

[日本語](INSTALL.ja.md) | **English**

## 1. Prerequisites
- Ensure that your OpenWRT version is `25.12` or higher.
- Install dependencies as shown below.
```sh
apk update
apk add kmod-ip6-tunnel kmod-nft-nat ucode ucode-mod-fs ucode-mod-ubus ucode-mod-uci curl ca-bundle
```
- Ensure that your hardware meets minimum requirements.
  - Absolute bare minimum (not recommended): 16MB flash, 128MB RAM
  - Recommended for 1Gbe: 32MB flash, 256MB+ RAM
  - Recommended for 10Gbe: 32MB flash, 512MB+ RAM

Once prerequisites are met, choose the installation method from one of the three below.  

## 2. Install prerequisites

After confirming prerequisites, please select the installation method from the three choices below.

- ### Method A: Install from the Signed APK Feed (Recommended)

Add the signing public key and custom feed once, then install `map-e-jp` directly via `apk` (or LuCI **System → Software**). Because the package is architecture-independent (`noarch`), the same feed works across `aarch64`, `x86_64`, `arm`, and other OpenWrt `25.12+` targets.  
Both GitHub Pages and the official OpenWrt package mirrors support IPv6, so this option works directly even on a fresh IPoE router before MAP-E (IPv4) is configured.

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://guest72348989.github.io/map-e-jp/map-e-jp.pem
echo "https://guest72348989.github.io/map-e-jp/25.12/packages.adb" >> /etc/apk/repositories.d/customfeeds.list
echo "/etc/apk/keys/map-e-jp.pem" >> /etc/sysupgrade.conf

apk update
apk add map-e-jp
```

Future updates can be installed via `apk update && apk upgrade`.  
For OpenWrt firmware upgrades (Attended Sysupgrade / `owut`), see [Upgrading OpenWrt in README.en.md](./README.en.md#upgrading-openwrt-attended-sysupgrade--owut).

- ### Method B: Direct Signed `.apk` Download from GitHub Releases

Download the signed `.apk` and public key (`map-e-jp.pem`) from the [Releases](https://github.com/guest72348989/map-e-jp/releases) page:  
*(Note: `github.com` is IPv4-only. On a fresh IPv6-only IPoE router, download the files on another device and copy them to `/tmp/` via `scp`, or use Option A.)*

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://github.com/guest72348989/map-e-jp/releases/latest/download/map-e-jp.pem
apk add /tmp/map-e-jp-*.apk
```

- ### Method C: Build from Source or Direct File Installation (Surviving `sysupgrade`)

To build locally, copy `package/map-e-jp` into your OpenWrt SDK or buildroot `package/` directory, select `Network -> map-e-jp`, build, and install the resulting `map-e-jp-*.apk` with `apk add --allow-untrusted`.

Or copy `package/map-e-jp/files/*` directly onto the router (`/`), set executable bits, enable the init service, and register the files in `/etc/sysupgrade.conf`:

```sh
chmod +x /lib/netifd/proto/map_e_jp.sh \
         /usr/libexec/map-e-jp/calc.uc \
         /usr/libexec/map-e-jp/daemon.sh \
         /usr/sbin/map-e-jp-ctl \
         /etc/init.d/map-e-jp

/etc/init.d/map-e-jp enable
/etc/init.d/map-e-jp start
```

Add the following paths to `/etc/sysupgrade.conf` so they persist across firmware upgrades:

```text
/etc/map-e-jp/
/etc/init.d/map-e-jp
/etc/hotplug.d/iface/90-map-e-jp
/lib/netifd/proto/map_e_jp.sh
/usr/libexec/map-e-jp/
/usr/sbin/map-e-jp-ctl
/usr/share/nftables.d/chain-pre/srcnat/50-map-e-jp.nft
/usr/share/nftables.d/table-post/50-map-e-jp.nft
```

## 3. Underlying IPv6 WAN (`wan6`) & LAN IPv6 Setup

In the next several sections, the files `/etc/config/network`, `/etc/config/dhcp`, and `/etc/config/firewall` will be edited; at the very end, the services will be restarted together.

### 3.1 - Configure `wan6`

In `/etc/config/network`:

```uci
config interface 'wan6'
	# Keep your router's existing WAN device name (e.g. 'wan' or 'eth1') from the stock config
	option device 'wan'
	option proto 'dhcpv6'
	option reqaddress 'try'
	option reqprefix 'auto'
```

*(The stock IPv4 `config interface 'wan'` (`proto 'dhcp'`) can be left as-is; optionally add `option auto '0'` to stop unused DHCPv4 broadcasts on IPoE-only lines.)*

### 3.2 - Check connection line type

Check your line type (RA `/64` vs. DHCPv6-PD `/56`) and your assigned IPv6 address with:

```sh
ubus call network.interface.wan6 status
```

Check the output and determine which situation applies.  
- If `ipv6-prefix` contains a `/56` (or similar) prefix, you are on a **DHCPv6-PD line** (e.g. 10G plans or Hikari Denwa).  
  → No additional edits are necessary - leave `config dhcp 'lan'` in standard `server` mode in `/etc/config/dhcp`.
- If `ipv6-prefix` is empty `[]` and `ipv6-address` has a global `/64` address, you are on a **RA `/64` line** (1G without Hikari Denwa / HGW).  
  → **Additional configuration is necessary** (configuring `odhcpd` relay mode in `/etc/config/dhcp` so LAN clients receive IPv6 addresses).

For **RA `/64` lines**, open **`/etc/config/dhcp`**, add `config dhcp 'wan6'`, and update the existing `config dhcp 'lan'` section as shown below (keep existing IPv4 DHCP options such as `start`, `limit`, `leasetime`, and `dhcpv4 'server'`, and remove leftover `option ra_slaac '1'` / `list ra_flags ...` lines):

```uci
config dhcp 'wan6'
	option interface 'wan6'
	option ignore '1'
	option master '1'
	option ra 'relay'
	option dhcpv6 'relay'
	option ndp 'relay'

config dhcp 'lan'
	option interface 'lan'
	# Keep existing start / limit / leasetime / dhcpv4 'server' options
	option ra 'relay'
	option dhcpv6 'relay'
	option ndp 'relay'
	# Remove leftover option ra_slaac '1' and list ra_flags '...' lines
```

## 4. MAP-E Interface Configuration
Choose between the two below choices depending on whether you are using manual mode or automatic mode.  

### 4a - Manual Mode 
This is the typical tried-and-tested method covered in various online guides and tutorials.  
Take the global IPv6 address shown by `ubus call network.interface.wan6 status`, calculate your MAP-E parameters by pasting the IPv6 address into a calculator ([example](https://ipv4.web.fc2.com/map-e.html)), and add the generated settings to `/etc/config/network`.

In `/etc/config/network`:
```uci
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
	# Set strict_prefix '1' to halt and call notify_cmd on ANY wan6 prefix change:
	# option strict_prefix '1'
	# option expected_prefix '2001:db8:10:1200::/64'
	# option notify_cmd '/etc/map-e-jp/notify.sh'
```

### 4b - Automatic Mode

**JPIX / v6plus schema (`api_format 'jpix'` or `'auto'`):**

In `/etc/config/network`:
```uci
config interface 'wan6mape'
	option proto 'map_e_jp'
	option tunlink 'wan6'
	option mode 'auto'
	option api_format 'jpix'
	option api_url 'https://rules.example.invalid/get_rules?callback=mape'
	option prefix_source 'auto'
	option legacymap '1'
	option mtu '1460'
	option zone 'wan'
	# Optional: exclude ports used by inbound port forwards from outbound SNAT
	# list exclude_port '4384'
	# list exclude_port '4390-4392'
```

**OCN Virtual Connect schema (`api_format 'ocn'` or `'auto'`, *experimental*):**

In `/etc/config/network`:
```uci
config interface 'wan6mape'
	option proto 'map_e_jp'
	option tunlink 'wan6'
	option mode 'auto'
	option api_format 'ocn'
	option api_url 'https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}&code=<your_code>'
	option prefix_source 'auto'
	option legacymap '1'
	option mtu '1460'
	option zone 'wan'
```

*(Supported URL placeholders: `{prefix}`, `{prefix_encoded}`, and `{prefixlen}`.)*

> [!WARNING]
> **Note:** This project does **not** ship or hardcode any proprietary ISP/VNE endpoint URLs or vendor keys.  
> Automatic mode is for developers/professionals/etc.; users choosing automatic mode must provide their own rule-API URL.  

## 5. Add Interfaces to the Firewall Zone

Add `wan6mape` (and `wan6` if not already listed) to the `wan` zone in `/etc/config/firewall`, keeping its existing options.

- If editing manually, modify `/etc/config/firewall`:
  ```uci
  config zone
    option name		wan
    list   network		'wan'
    list   network		'wan6'
    list   network		'wan6mape'
    option input		REJECT
    option output		ACCEPT
    option forward		DROP
    option masq		1
    option mtu_fix		1
  ```

- If automating via `uci` (confirm `@zone[1]` is `wan` first with `uci show firewall | grep "name='wan'"`):
  ```sh
  uci add_list firewall.@zone[1].network='wan6mape'
  uci commit firewall
  ```

## 6. Apply Configuration & Verify

Once all three config files are updated, restart the services together (or simply run `reboot`):

```sh
/etc/init.d/odhcpd restart
/etc/init.d/firewall restart
/etc/init.d/network restart
```

> [!IMPORTANT]
> **On first installation, you must run `/etc/init.d/network restart` (or `reboot`) rather than `network reload`.**  
> `netifd` only discovers new protocol handlers under `/lib/netifd/proto/` on restart, so `map_e_jp` will not be recognized until `network` restarts.  
> *Note: `/etc/init.d/network restart` will briefly disconnect LAN/SSH for a few seconds.*

After a few seconds, verify the tunnel status and IPv4/IPv6 connectivity:

```sh
map-e-jp-ctl status
ping -4 -c 3 1.1.1.1
ping -6 -c 3 2606:4700:4700::1111
```


# Instructions for Upgrading OpenWrt Itself (Attended Sysupgrade / `owut`)

The public OpenWrt Attended Sysupgrade server (`sysupgrade.openwrt.org`) does not allow third-party repositories (`repository_allow_list: []`). If `map-e-jp` was installed via APK (Method A or B), running Attended Sysupgrade directly against the public server will fail with `missing (map-e-jp)`.

During a `sysupgrade`, OpenWrt already preserves `/etc/apk/keys/map-e-jp.pem` (when added to `/etc/sysupgrade.conf`), `/etc/apk/repositories.d/customfeeds.list`, `/etc/map-e-jp/`, and `/etc/config/*`. All of `map-e-jp`'s dependencies (`kmod-ip6-tunnel`, `kmod-nft-nat`, `ucode*`, `curl`, `ca-bundle`) are official packages and remain baked into the upgraded image. Because GitHub Pages supports IPv6, `map-e-jp` can be reinstalled immediately over `wan6` after reboot, even before MAP-E (IPv4) comes back up.

### Workflow 1: LuCI Attended Sysupgrade (with `sysupgrade.openwrt.org`)

1. In LuCI, open **System → Attended Sysupgrade → Configuration**, enable **Advanced Mode**, and save.
2. Search for the firmware upgrade, remove **`map-e-jp`** from the package list, and build & flash the image.
3. After the router reboots, SSH in and reinstall `map-e-jp` (works over IPv6):
   ```sh
   apk update && apk add map-e-jp
   /etc/init.d/network restart
   ```

### Workflow 2: `owut` CLI (with `sysupgrade.openwrt.org`)

1. Ensure `owut` is up to date so `--repositories-mode disable` is supported (on older `owut` versions without `disable`, either use LuCI Workflow 1 above or temporarily comment out the feed URL in `/etc/apk/repositories.d/customfeeds.list` during the upgrade and restore it after reboot):
   ```sh
   apk update && apk upgrade owut
   ```
2. Run the upgrade with external repository forwarding disabled and `map-e-jp` excluded:
   ```sh
   owut upgrade --repositories-mode disable --remove map-e-jp
   ```
   *(You can also persist the mode via `uci set attendedsysupgrade.owut.repositories_mode='disable' && uci commit attendedsysupgrade`.)*
3. After reboot, reinstall `map-e-jp`:
   ```sh
   apk update && apk add map-e-jp
   /etc/init.d/network restart
   ```

### Workflow 3: Self-Hosted ASU Server (`openwrt/asu`) with `map-e-jp` Baked In

The GitHub Pages APK feed publishes both `packages.adb` and an OpenWrt v2 `index.json`. If you run your own `openwrt/asu` server, allowlist the feed prefix in `asu.toml` (or `REPOSITORY_ALLOW_LIST`):

```toml
repository_allow_list = [
  "https://guest72348989.github.io/map-e-jp/",
]
```

With `attendedsysupgrade.server.url` pointed to your private ASU server and the default `repositories_mode = 'append'`, `owut upgrade` will automatically bake `map-e-jp` into the generated firmware image.
