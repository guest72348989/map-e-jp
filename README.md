# `map-e-jp` — 国内用MAP-Eハンドラー

**日本語** | [English](README.en.md)

OpenWRTを日本国内のMAP-E通信（v6プラスやOCNバーチャルコネクトなど）で簡単に利用するためのパッケージです。  
外部の`map`パッケージや手動の`map.sh`の上書きなどには頼らず、全ての機能がこのパッケージ内で完結するようにできています。  

インストール・設定手順は[インストール手順セクション](#インストール手順)をご参照ください。　

<br/>

## 主な機能・特徴

- **`map` パッケージに頼らない・`map.sh`を上書きしない**  
  既存の `map` パッケージや `mapcalc` に依存しません。`/lib/netifd/proto/map.sh` などは直接書き換えず、独自の `netifd` プロトコル（`map_e_jp`）を登録します。
- **割当ポートを全て利用**  
  MAP-Eにて割り当てられた全てのポートを利用するので、OpenWRTの`map`パッケージのポート割り当て問題（いわゆる「ニチバン問題」）が起きません。
  - `/usr/share/nftables.d/` と `numgen inc mod N vmap` を用いて、割り当てられた全ポート範囲に `tcp` / `udp` / `icmp` の SNATを均等分散します。
  - ポート開放用途の `list exclude_port`（単一ポート `4384` または範囲 `4384-4390`）に対応し、インターフェース停止時にはルールをクリーンアップします。  
- **RA `/64` （1ギガ、HGWなし）および DHCPv6-PD `/56`（10ギガまたはHGWあり）に自動対応**  
  `ubus` から DHCPv6-PD（`ipv6-prefix`）を取得し、存在しない場合は SLAAC/RA（`ipv6-address` `/64`）へ自動フォールバックします。  
  `prefix_source`（`auto` | `pd` | `ra` | `static`）による明示指定も可能です。
- **MAP-E設定の手動モード・自動モードに対応**
  - **手動モード:** 割り当てられたIPv6アドレスから必要な設定を計算する一般的な方式です。
	計算用のツールや設定手順などが様々なガイドで紹介されている一般的な方式です。  
    - **再設定が必要かの確認:** 割り当てられたIPv6アドレスが変化した場合、可能な場合（`wan6`のプレフィックスが同一BMR内で変化した場合）は設定値を自動的に再計算しますので、再設定なしで利用しつづけられます。  
		アドレスが大きく変化しMAP-E設定の再計算が必要な場合（BMR外へ移動した場合、`option strict_prefix '1'`の場合、または静的オーバーライド使用でプレフィックスが変化した場合）はトンネルを停止し、`notify_cmd` / `/etc/hotplug.d/map-e-jp/`経由で通知します。
  - **自動モード:** MAP-Eの設定値を計算ツールに頼らず、市販のルーターのように自動的にMAP-E設定を取得します。  
	  20分のクールダウンを維持しつつ、24時間ごとの定期更新（`refresh_interval`）および`wan6`のプレフィックス変化時に再取得を行います。  
		正常に取得できたルールは変化があった場合のみキャッシュし、通信エラーや空レスポンス時にはキャッシュへフォールバックします。  
    - `option api_format 'auto'|'jpix'|'ocn'`でIXを指定できます。
    - **JPIX / v6プラス形式**（`dmr` / `fmr[]`）を主対象として実装・検証済みです。  
    - **OCN バーチャルコネクト形式**（`basicMapRules[]` および `{prefix}` / `{prefixlen}` URL テンプレート）は**実験的対応**として実装しています（スキーマに基づくユニットテスト済・OCN実回線では未検証）。
    > [!WARNING]
    > **注意:** 自動取得にはAPIエンドポイントの指定が必要です。  
    > 自動モードは玄人・開発者向けです。本プロジェクトには、特定事業者・VNEの非公開API URLやベンダー固有のキーなどは一切同梱されません。また、そのような情報の取得の支持・奨励などは一切行いません。  
    > 自動取得モードを利用する場合は `/etc/config/network`（`option api_url '...'`）にてルール取得APIのURLを設定してください。  
- **アーキテクチャ非依存**  
  `ucode`とPOSIX`sh`のみで実装されているので、`aarch64`、`x86_64`、`arm`、`mips` などアーキテクチャを問わず動作します。
- **トンネルの初期設定**  
  MTU `1460`（IPv6 MTU `1500` - ヘッダー`40`バイト）、`legacymap '1'`（`draft-ietf-softwire-map-03`）、およびカーネル`ip6_tunnel`へのFMR登録を初期設定します。

UCIスキーマの詳細、ランタイムファイル、ライフサイクル仕様などについては [DESIGN.ja.md](DESIGN.ja.md)（英語版: [DESIGN.md](DESIGN.en.md)）をご参照ください。

<br/>
<br/>

## インストール手順

### 1. 動作要件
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

動作要件を確認後、以下の3つからインストール方法を選んでください。

### 2a. インストール方法A: 署名済みAPKリポジトリから導入（推奨）

署名用公開鍵とカスタムフィードを登録し、`apk`コマンド（またはLuCIのSystem → Software）から`map-e-jp`を直接インストール・更新できます。  

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://guest72348989.github.io/map-e-jp/map-e-jp.pem
echo "https://guest72348989.github.io/map-e-jp/25.12/packages.adb" >> /etc/apk/repositories.d/customfeeds.list
echo "/etc/apk/keys/map-e-jp.pem" >> /etc/sysupgrade.conf

apk update
apk add map-e-jp
```

以降のアップデートは `apk update && apk upgrade` で適用できます。

### 2b. インストール方法B: GitHub Releasesから署名済みAPKを直接ダウンロードして導入

[Releases](https://github.com/guest72348989/map-e-jp/releases)ページから署名済み`.apk`と公開鍵（`map-e-jp.pem`）をダウンロードしてインストールします。

```sh
wget -O /etc/apk/keys/map-e-jp.pem https://github.com/guest72348989/map-e-jp/releases/latest/download/map-e-jp.pem
apk add /tmp/map-e-jp-*.apk
```

### 2c. インストール方法方法C: ソースからのビルド、またはファイル直接配置（`sysupgrade` 後も保持）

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

### 3. インターフェースの設定
以下の例を確認しながら設定してください。

<br/>
<br/>

## 必要な設定と記入例

### 1. 下位 IPv6 WAN インターフェース（`wan6`）

`/etc/config/network`:

```uci
config interface 'wan6'
	option device 'wan'
	option proto 'dhcpv6'
	option reqaddress 'try'
	option reqprefix 'auto'
```

**RA `/64` 回線（1ギガ・ひかり電話なし / ホームゲートウェイなし）** の場合、LAN クライアントへ IPv6 アドレスを配布するために `/etc/config/dhcp` で `odhcpd` のリレーモードを設定します。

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
	option ra 'relay'
	option dhcpv6 'relay'
	option ndp 'relay'
```

*（10ギガプランやひかり電話契約プランなど **DHCPv6-PD `/56`** が利用できる回線では、`lan` は `relay` ではなく通常の `server` モードのままで問題ありません。）*

### 2a. MAP-E インターフェース - 手動モードの場合
`wan6`に割り当てられたIPv6アドレスをネット上の計算ツールなどにコピペし、必要な設定値を計算し、以下の数値を書き換えてください。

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
`/etc/config/firewall` で `wan6mape`（および `wan6`）を `wan` ゾーンに追加してください。

### 2b. MAP-E インターフェース — 自動モード

**JPIX / v6プラス形式（`api_format 'jpix'` または `'auto'`）:**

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
`/etc/config/firewall` で `wan6mape`（および `wan6`）を `wan` ゾーンに追加してください。

**OCN バーチャルコネクト形式（`api_format 'ocn'` または `'auto'`・*実験的対応*）:**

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

`/etc/config/firewall` で `wan6mape`（および `wan6`）を `wan` ゾーンに追加してください。

<br/>
<br/>

## CLI 操作とトラブルシューティング

```sh
# アクティブなトンネル情報・割り当てポート・最終ポーリング状態を表示
map-e-jp-ctl status
map-e-jp-ctl status wan6mape --json

# プレフィックス・ルール変更チェック（最低20分のクールダウンは常に遵守されます）
map-e-jp-ctl check wan6mape

# fw4により生成されたnftablesルールの確認
nft list chain inet fw4 srcnat
```

* **MediaTek Filogicと`flow_offloading`:** `fw4`のソフトウェア／ハードウェア・フローオフロード（`flow_offloading` / `flow_offloading_hw`）を有効化した環境でIPv4トンネル通信の停止やルーティング問題が発生する場合、フローオフロードを無効化して`nf_flow_table`が`ipip6`のカプセル化をバイパスしていないかを確認してください。
* **RTC非搭載ルーターでのコールドブート:** `tls_verify '1'`が有効で、起動直後にIPv6経由のNTP時刻同期がまだ完了していない場合、`fetch.uc`はキャッシュ済みのルールファイルを参照し、時刻同期後のみ最新ルールを取得します。`/etc/config/system`のNTPサーバーはIPv6で到達可能なもの（`2.openwrt.pool.ntp.org`や`ntp.nict.jp`など）を指定してください。

## テストの実行

```sh
./tests/run_tests.sh
```

## 謝辞

本プロジェクトの設計および実装にあたって、以下のリポジトリ・Issue/PR・記事・仕様書を参考にしています。

* **[OpenWrt `package/network/ipv6/map`](https://github.com/openwrt/openwrt/tree/main/package/network/ipv6/map)**（Steven Barth / Hans Dedecker / OpenWrt コントリビュータ）— `netifd`による`ipip6`トンネル構成、カーネルFMR登録、動的CE IPv6インターフェース（`add_dynamic`）、および`draft-ietf-softwire-map-03`（`legacymap`）/ RFC 7597計算ロジックの参考。
* **[OpenWrt Issue #11972](https://github.com/openwrt/openwrt/issues/11972) / [PR #26179](https://github.com/openwrt/openwrt/pull/26179)**（`ryo0223` および OpenWrt コントリビュータ）— `fw4` / `nftables`環境でのファーストマッチSNAT問題の原因分析、および`/usr/share/nftables.d/`（`chain-pre/srcnat` + `table-post`）と`numgen inc mod N vmap`によるポート範囲別SNATチェーン構成の参考。
* **[OpenWrt Issue #16080](https://github.com/openwrt/openwrt/issues/16080) / [#16081](https://github.com/openwrt/openwrt/issues/16081)** — 64bit環境の`mapcalc`におけるビットシフト境界問題（`offset + psidlen > 16`）の知見と境界チェック設計の参考。
* **[`codewiz/openwrt-map-e`](https://github.com/codewiz/openwrt-map-e)**（Bernie Innocenti）— トンネルMTU`1460`の既定値（`ipip6`上でのQUIC/VPN問題対策）およびMediaTek`mtkhnat`と`mape_toggle`互換処理の参考。
* **[`fakemanhk/openwrt-jp-ipoe`](https://github.com/fakemanhk/openwrt-jp-ipoe)** / **[`cmspam/openwrt-jp-ipoe`](https://github.com/cmspam/openwrt-jp-ipoe)** — 日本のIPoE向けOpenWrt設定手順（RA`/64`リレー構成とPD`/56`の違い）、`nftables`と`numgen`による全ポートセットSNAT、およびポート除外機能（`DONT_SNAT_TO` → `list exclude_port`）の着想。
* **[RyotaK — ホームゲートウェイからUNI出しをしたらMAP-Eが動かなかった話](https://blog.ryotak.net/post/mape-over-uni-port-of-hgw/)** — HGW配信設定に伴う空レスポンスの挙動把握、および既存キャッシュを保護するクールダウン付きフェッチ設計の参考。
* **IETF 仕様書** — [`draft-ietf-softwire-map-03`](https://datatracker.ietf.org/doc/html/draft-ietf-softwire-map-03)（`legacymap=1` IID形式）および[RFC 7597](https://datatracker.ietf.org/doc/html/rfc7597)（`legacymap=0`）。
* **[MAP-E パラメータ計算ツール](https://ipv4.web.fc2.com/map-e.html)** — 手動設定時のパラメータ確認リファレンスとして広く利用されているコミュニティツール。

---

## ライセンス
[GNU General Public License v2.0 only (`GPL-2.0-only`)](LICENSE) の下で提供されます。詳細は [LICENSE](LICENSE) を参照してください。

## 開示事項
本パッケージは、事前の手動の綿密な調査および仕様策定を経ているものの、ほぼ全てのコードがAIによって作成されています。