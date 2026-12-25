# インストール手順

**日本語** | [English](INSTALL.en.md)

## 1. 動作要件
インストール前に必ず確認してください。

- OpenWrt **`25.12`以上**が必須です。（`fw4` / `nftables`、`ucode`、`apk`を利用しているため）
- 事前に複数の**パッケージのインストールが必要です**。  
  以下のコマンドで入手できます。
```sh
apk update
apk add kmod-ip6-tunnel kmod-nft-nat ucode ucode-mod-fs ucode-mod-ubus ucode-mod-uci curl ca-bundle
```
- ハードウェア面では以下が必要です。
  - 最小（非推奨）：フラッシュ16MB、メモリ128MB程度
  - 推奨（1ギガ）：フラッシュ32MB、メモリ256MB以上
  - 推奨（10ギガ）：フラッシュ32MB、メモリ512MB以上

## 2. パッケージをインストールする

動作要件を確認後、以下の3つからインストール方法を選んでください。

- ### インストール方法A: 署名済みAPKリポジトリから導入（推奨）

署名用公開鍵とカスタムフィードを登録し、`apk`コマンド（またはLuCIのSystem → Software）から`map-e-jp`を直接インストール・更新できます。  
GitHub PagesおよびOpenWrt公式ミラーはIPv6に対応しているため、MAP-E未設定（IPv6のみ疎通）の初期状態のルーターからでも直接導入できます。

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://guest72348989.github.io/map-e-jp/map-e-jp.pem
echo "https://guest72348989.github.io/map-e-jp/25.12/packages.adb" >> /etc/apk/repositories.d/customfeeds.list
echo "/etc/apk/keys/map-e-jp.pem" >> /etc/sysupgrade.conf

apk update
apk add map-e-jp
```

以降のアップデートは`apk update && apk upgrade`で適用できます。  
OpenWrt本体のアップグレード（Attended Sysupgrade / `owut`）手順については、[README.md のアップグレード手順](./README.md#openwrtのアップグレードattended-sysupgrade--owut)をご参照ください。

- ### インストール方法B: GitHub Releasesから署名済みAPKを直接ダウンロードして導入

[Releases](https://github.com/guest72348989/map-e-jp/releases)ページから署名済み`.apk`と公開鍵（`map-e-jp.pem`）をダウンロードしてインストールします。  
*（`github.com` はIPv4専用のため、MAP-E未設定でIPv6のみ疎通するルーターではPC等でダウンロードして `scp` で `/tmp/` へ転送するか、方法Aをご利用ください。）*

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://github.com/guest72348989/map-e-jp/releases/latest/download/map-e-jp.pem
apk add /tmp/map-e-jp-*.apk
```

- ### インストール方法C: ソースからのビルド、またはファイル直接配置（`sysupgrade` 後も保持）

ローカルでビルドする場合は、`package/map-e-jp`をOpenWrt SDKまたはビルドツリーの`package/`配下へコピーし、`Network -> map-e-jp`を選択してビルド後、生成された `map-e-jp-*.apk`を`apk add --allow-untrusted`でインストールしてください。

パッケージを使わず直接配置する場合、`package/map-e-jp/files/*`をルーターの`/`配下へコピーし、実行権限の付与とサービス有効化を行ってください。

```sh
chmod +x /lib/netifd/proto/map_e_jp.sh \
         /usr/libexec/map-e-jp/calc.uc \
         /usr/libexec/map-e-jp/daemon.sh \
         /usr/sbin/map-e-jp-ctl \
         /etc/init.d/map-e-jp

/etc/init.d/map-e-jp enable
/etc/init.d/map-e-jp start
```

ファームウェア更新（`sysupgrade`）後も構成を維持するため、以下のパスを`/etc/sysupgrade.conf`に追記してください。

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

## 3. 下位IPv6 WANインターフェース（`wan6`）とIPv6 LANの設定

これから`/etc/config/network`、`/etc/config/dhcp`、`/etc/config/firewall` の3ファイルを編集していき、最後にまとめてサービスを再起動して反映します。

### 3.1 - `wan6`の設定

`/etc/config/network`を書き換えます。
> `nano`（`apk add nano`）をインストールしておくと楽に書き換えられます。

```uci
config interface 'wan6'
	# 機種により 'wan' または 'eth1' 等が異なります。既存のwan/wan6のdevice名をそのまま残してください
	option device 'wan'
	option proto 'dhcpv6'
	option reqaddress 'try'
	option reqprefix 'auto'
```

*（既存の IPv4 用 `config interface 'wan'`（`proto 'dhcp'`）をそのまま残しても動作に影響ありません。IPoE専用回線で不要なDHCPv4要求を止めたい場合は `option auto '0'` を追記してください。）*

### 3.2 - 回線種別の確認と追加設定

次に回線種別（RA `/64`かDHCPv6-PD`/56`か）および割り当て済みのIPv6アドレスを以下のコマンドで確認します。

```sh
ubus call network.interface.wan6 status
```

以下のどちらに該当するかを確認してください。
- `ipv6-prefix` に `/56` 等のプレフィックスがある場合、**DHCPv6-PD回線**（10ギガ、ひかり電話ありなど）を利用しているはずです。  
  → **追加の変更は特に必要ありません。**（`/etc/config/dhcp` の `lan` は標準の `server` モードのままで問題ありません）
- `ipv6-prefix` が空 `[]` で、`ipv6-address` に `/64` のグローバルアドレスがある場合、 **RA`/64`回線**（1ギガ＋ひかり電話なし＋ホームゲートウェイなし）を利用しているはずです。  
  → **追加の変更が必要です。**（LAN クライアントへ IPv6 アドレスを配布するために `/etc/config/dhcp` で `odhcpd` のリレーモードを設定します）

**RA `/64` 回線の場合**、**`/etc/config/dhcp`** を開き、`config dhcp 'wan6'` を追加するとともに、既存の `config dhcp 'lan'` を以下のように変更してください。
`start`/`limit`/`leasetime`/`dhcpv4 'server'`などのIPv4 DHCP用の設定はそのまま残し、既存の`option ra_slaac '1'`や`list ra_flags ...`は削除またはコメントアウトしてください。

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
	# start / limit / leasetime / dhcpv4 'server' などの既存設定はそのまま残す
	option ra 'relay'
	option dhcpv6 'relay'
	option ndp 'relay'
	# 既存の option ra_slaac '1' や list ra_flags '...' は削除
```

## 4. MAP-Eインターフェースの設定
手動モード、自動モードの選択によってどちらの設定を利用するかを選んでください。

### 4a ー 手動モードの場合
一般的な計算ツールを利用する方法です。  
上記の `ubus call network.interface.wan6 status` で確認した `wan6` のグローバル IPv6 アドレスをネット上の計算ツール（[例](https://ipv4.web.fc2.com/map-e.html)）などにコピペし、出力された設定値を`/etc/config/network`に追記してください。

`/etc/config/network`:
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
	# strict_prefix '1' を有効にすると、wan6のプレフィックス変化時は必ず停止してnotify_cmdを実行します
	# option strict_prefix '1'
	# option expected_prefix '2001:db8:10:1200::/64'
	# option notify_cmd '/etc/map-e-jp/notify.sh'
```

### 4b ー 自動モードの場合

**JPIX / v6プラス形式（`api_format 'jpix'` または `'auto'`）:**

`/etc/config/network`:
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
	# 任意: ポート開放で使うポートを送信 SNAT 対象から除外
	# list exclude_port '4384'
	# list exclude_port '4390-4392'
```

**OCN バーチャルコネクト形式（`api_format 'ocn'` または `'auto'`・*実験的対応*）:**

`/etc/config/network`:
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
*（利用可能なURLプレースホルダ: `{prefix}`、`{prefix_encoded}`、`{prefixlen}`）*

> [!WARNING]
> **注意:** 自動取得にはAPIエンドポイントの指定が必要です。  
> 自動モードは玄人・開発者向けです。本プロジェクトには、特定事業者・VNEの非公開API URLやベンダー固有のキーなどは一切同梱されません。また、そのような情報の取得の支持・奨励などは一切行いません。  

## 5. ファイアウォールゾーンの追加

`/etc/config/firewall`の`wan`ゾーンに`wan6mape`（および未登録の場合は`wan6`）を追加してください。  
既存の `input` / `output` / `forward` / `masq` / `mtu_fix` 等はそのまま残します。  
  
- `/etc/config/firewall`を手動で書き換える場合の例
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

- コマンドで追加する場合の例  
（`uci show firewall | grep "name='wan'"` で `@zone[1]` が `wan` であることを確認のうえ実行してください）
  ```sh
  uci add_list firewall.@zone[1].network='wan6mape'
  uci commit firewall
  ```

## 6. 設定の反映と動作確認

上記3ファイルの編集がすべて完了したら、各サービスを再起動します（または `reboot` でルーターを再起動します）。

```sh
/etc/init.d/odhcpd restart
/etc/init.d/firewall restart
/etc/init.d/network restart
```

> [!IMPORTANT]
> **初回導入時は `network reload` ではなく必ず `/etc/init.d/network restart`（または `reboot`）を実行してください。**  
> `netifd` は起動時に `/lib/netifd/proto/` を読み込むため、再起動しないと新しいプロトコルハンドラー`map_e_jp`が認識されません。  
> ※ `/etc/init.d/network restart`を実行するとLAN/SSH接続が数秒間切断されます。

数秒待ってから、トンネルの状態とIPv4/IPv6の疎通を確認してください。

```sh
map-e-jp-ctl status
ping -4 -c 3 1.1.1.1
ping -6 -c 3 2606:4700:4700::1111
```


# OpenWRT本体のアップデート手順（Attended Sysupgrade / `owut`）

OpenWrt公式のAttended Sysupgradeサーバー（`sysupgrade.openwrt.org`）はセキュリティ上、サードパーティリポジトリを許可していません。そのため、手順AまたはBで `map-e-jp` を導入した状態でそのままAttended Sysupgradeを実行すると、`missing (map-e-jp)`エラーでイメージ生成に失敗します。

ただし、通常の `sysupgrade` 時には `/etc/apk/keys/map-e-jp.pem`（`/etc/sysupgrade.conf` 登録時）、`/etc/apk/repositories.d/customfeeds.list`、`/etc/map-e-jp/`、および `/etc/config/*` が保持され、`map-e-jp` の依存パッケージ（`kmod-ip6-tunnel`、`kmod-nft-nat`、`ucode*`、`curl`、`ca-bundle`）も公式パッケージとして新ファームウェアに組み込まれており、GitHub Pagesからの`map-e-jp`再ダウンロードはIPv6から行えるため、アップグレード直後（MAP-E復旧前）でも`wan6`経由で`map-e-jp`をそのまま再導入できます。

### 方法1: LuCI Attended Sysupgrade（公式 `sysupgrade.openwrt.org` 利用時）

1. LuCI の **System → Attended Sysupgrade → Configuration** を開き、**Advanced Mode** を有効にして保存します。
2. アップグレードを検索し、パッケージ一覧から **`map-e-jp`** を削除してファームウェアを生成・適用します。
3. 再起動後、ルーターへ SSH 接続して `map-e-jp` を再インストールします（IPv6 のみで動作します）:
   ```sh
   apk update && apk add map-e-jp
   /etc/init.d/network restart
   ```

### 方法2: `owut` CLI（公式 `sysupgrade.openwrt.org` 利用時）

1. 事前に `owut` を最新化して `--repositories-mode disable` に対応させておきます。  
  `disable`未対応の古い`owut`では、上記の方法1でLuCIを利用するか、ビルド時のみ `/etc/apk/repositories.d/customfeeds.list` のURL行をコメントアウトして再起動後に戻してください。
   ```sh
   apk update && apk upgrade owut
   ```
2. 外部リポジトリの送信を無効化し、`map-e-jp`を除外してアップグレードを実行します。
   ```sh
   owut upgrade --repositories-mode disable --remove map-e-jp
   ```
   *（毎回指定を省きたい場合は `uci set attendedsysupgrade.owut.repositories_mode='disable' && uci commit attendedsysupgrade` を設定できます。）*
3. 再起動後、`map-e-jp` を再インストールします。
   ```sh
   apk update && apk add map-e-jp
   /etc/init.d/network restart
   ```

### 方法3: セルフホストのASUサーバー（`openwrt/asu`）で自動組み込み

GitHub Pages上の本プロジェクトのAPKフィードでは `packages.adb`とあわせてOpenWrt v2形式の`index.json`も配信しています。独自にホストする`openwrt/asu`サーバーの`asu.toml`（または`REPOSITORY_ALLOW_LIST`）に本フィードを許可登録すると、`owut upgrade`（既定の`repositories_mode = 'append'`）で`map-e-jp`をファームウェアに直接組み込んだままアップグレードできます。

```toml
repository_allow_list = [
  "https://guest72348989.github.io/map-e-jp/",
]
```