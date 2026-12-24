# `map-e-jp` アーキテクチャおよび UCI スキーマ設計

[English](DESIGN.en.md) | **日本語**

> [!WARNING]
> **注意:** このファイルはAIによって英語版から翻訳されたものです。  
  手動で手直しする気力も時間も無いので、英語版を参照することを強くおすすめします。

`map-e-jp` は、OpenWrt `25.12+` 向けに設計された独立型・アーキテクチャ非依存（`PKGARCH:=all`）パッケージであり、日本の MAP-E 方式 IPv4 over IPv6 サービス（v6プラス、OCN バーチャルコネクト等）向けの専用 `netifd` プロトコル（`map_e_jp`）を提供します。

標準の `/lib/netifd/proto/map.sh` は一切上書きせず、上流の `map` パッケージや `mapcalc` にも依存しません。

---

## 設計目標

1. **アップグレード耐性:** 独自の `netifd` プロトコル（`map_e_jp`）および `/usr/share/nftables.d/` 配下の `fw4` ドロップインフックとして実装することで、上流 `map` パッケージの更新と競合せず上書きもされません。
2. **自動モード・手動モードの統合:** 単一パッケージ・単一プロトコルハンドラで、API による自動ルール取得と手動 BMR / 固定値設定の両方を扱います。特定事業者の非公開 URL やベンダーシークレットは一切同梱しません。
3. **RA `/64` および DHCPv6-PD `/56` へのネイティブ対応:** `ubus` から加入者 IPv6 プレフィックスを自動取得します（DHCPv6-PD の `ipv6-prefix` を優先し、無い場合は RA の `ipv6-address` `/64` へフォールバック）。明示的な上書き指定も可能です。
4. **全ポートセットの有効活用（`fw4` / `nftables`）:** `numgen inc mod N vmap` とポート範囲別チェーンにより、送信 `tcp` / `udp` / `icmp` の SNAT を割り当てられた全ポート範囲へ分散します。インバウンドのポート開放用に任意ポート・範囲を SNAT 対象から除外できます。
5. **サーバー負荷に配慮した堅牢な API ポーリング:**
   - API リクエスト間隔の下限として **1200 秒（20 分）のハードクールダウン**を常に強制します。
   - 起動時の初回接続（有効なキャッシュがない場合等）、`wan6` の IPv6 プレフィックス変化時、および `refresh_interval`（既定 **86400 秒 / 24 時間**）経過時にポーリングします。
   - 一時エラーや空レスポンス時は `min_poll_interval` を下回らない間隔で再試行し、既存キャッシュは上書きしません。
   - 正常検証済みのルール JSON は**内容が変化した場合のみ**フラッシュへ書き込み、フラッシュ摩耗を抑えつつ再起動直後の即時復旧を実現します。

---

## リポジトリおよびパッケージ構成

```text
package/map-e-jp/
├── Makefile                                  # OpenWrt 25.12+ apk パッケージ定義 (PKGARCH:=all)
└── files/
    ├── etc/
    │   ├── hotplug.d/
    │   │   └── iface/
    │   │       └── 90-map-e-jp                # tunlink (wan6) の ifup/ifupdate によるプレフィックス変化検知
    │   └── init.d/
    │       └── map-e-jp                       # procd 起動スクリプト: /var/run/map-e-jp/nft 初期化と定期監視
    ├── lib/
    │   └── netifd/
    │       └── proto/
    │           └── map_e_jp.sh                # netifd プロトコルハンドラ (`option proto 'map_e_jp'`)
    └── usr/
        ├── libexec/
        │   └── map-e-jp/
        │       ├── lib.uc                    # 純粋 ucode ライブラリ (ビット計算, 検証, ポート除外, nft 生成)
        │       ├── fetch.uc                  # ルール取得, JSONP 解析, 20 分クールダウン, キャッシュ管理
        │       ├── calc.uc                   # setup/teardown/check/status 統合 CLI オーケストレータ
        │       └── daemon.sh                 # procd 管理下の軽量定期チェックループ
        ├── sbin/
        │   └── map-e-jp-ctl                   # 管理用 CLI (`status`, `refresh`, `check`, `check-all`)
        └── share/
            └── nftables.d/
                ├── chain-pre/
                │   └── srcnat/
                │       └── 50-map-e-jp.nft    # fw4 masquerade より前で /var/run/map-e-jp/nft/*.nft を読み込み
                └── table-post/
                    └── 50-map-e-jp.nft        # /var/run/map-e-jp/nft/chains/*.nft を読み込み
tests/
├── test_map_e_jp.uc                           # ucode ユニットテスト
└── run_tests.sh                              # テストランナー (sh -n 構文チェック + ユニット & CLI 結合テスト)
```

---

## UCI スキーマ（`/etc/config/network`）

すべての設定は `/etc/config/network` 内の標準的な `config interface` セクション（`option proto 'map_e_jp'`）に記述します。

### 共通オプション

| オプション | 型 | 既定値 | 説明 |
|---|---|---|---|
| `proto` | string | *(必須)* | `'map_e_jp'` を指定します。 |
| `tunlink` | string | `'wan6'` | 下位の IPv6 WAN インターフェース名（`/etc/config/network` 上のセクション名）。 |
| `mode` | string | *自動判定* | `'auto'` または `'manual'`。未指定時は `api_url` が設定されていれば `'auto'`、空であれば `'manual'` になります。 |
| `prefix_source` | string | `'auto'` | `tunlink` からの加入者 IPv6 プレフィックス取得方法: `'auto'`（DHCPv6-PD の `ipv6-prefix` を優先し、無ければ RA `ipv6-address` `/64` へフォールバック）、`'pd'`（DHCPv6-PD のみ）、`'ra'`（RA/SLAAC `/64` のみ）、`'static'`（`user_prefix` を使用）。 |
| `user_prefix` | string | *(空)* | CIDR 形式の明示的な加入者 IPv6 プレフィックス（例: `'2001:db8:10:1200::/64'`）。`prefix_source='static'` 時、または動的プレフィックス未取得時のフォールバックとして使用されます。 |
| `legacymap` | boolean | `'1'` | `'1'` で `draft-ietf-softwire-map-03`（v6プラス、OCN バーチャルコネクト等）、`'0'` で RFC 7597 形式の CE IPv6 IID を生成します。 |
| `mtu` | integer | `'1460'` | IPv4-in-IPv6 トンネルの MTU（`1500 - 40` IPv6 ヘッダ）。 |
| `ttl` | integer | `'64'` | 外側 IPv6 トンネルのホップリミット。 |
| `encaplimit` | string | `'ignore'` | トンネルカプセル化上限（`'ignore'` または `0..255` の整数）。 |
| `zone` | string | `'wan'` | ファイアウォールゾーン指定（`'-'` で省略）。 |
| `exclude_port` | list | *(空)* | 送信 SNAT の対象から除外するポートまたは `start-end` 範囲（ポート開放するサービス向け）。 |
| `strict_prefix` | boolean | `'0'` | `'1'` の場合、`expected_prefix`（または `/etc/map-e-jp/<iface>.prefix` の前回記録値）から少しでもプレフィックスが変化すると自動再計算を行わず、トンネルを停止して通知を発火します。 |
| `expected_prefix` | string | *(空)* | `strict_prefix='1'` 時に照合対象とする CIDR プレフィックス（例: `'2001:db8:10:1200::/64'`）。 |
| `notify_cmd` | string | *(空)* | イベント発生時（`PREFIX_CHANGED`, `NO_MATCHING_RULE`, `FETCH_FAILED`, `RULE_UPDATED`）に実行される任意のコマンド／スクリプト。環境変数 `MAPE_IFACE`, `MAPE_EVENT`, `MAPE_OLD_PREFIX`, `MAPE_NEW_PREFIX`, `MAPE_REASON` が渡されます。 |

### 自動モード用オプション（`mode='auto'` / `api_url` 指定時）

| オプション | 型 | 既定値 | 説明 |
|---|---|---|---|
| `api_url` | string | *(空)* | JSON または JSONP（`callback({...})`）を返すユーザー指定の MAP-E ルール取得 API URL。`{prefix}`、`{prefix_encoded}`、`{prefixlen}` プレースホルダに対応します（OCN バーチャルコネクトのようなプレフィックス引数付き API 向け）。 |
| `api_format` | string | `'auto'` | ルールレスポンスのパーサー指定: `'auto'`（JPIX `dmr`/`fmr` と OCN `basicMapRules` を自動判別）、`'jpix'`（v6プラス / JPNE 形式）、`'ocn'`（OCN バーチャルコネクト `basicMapRules` 形式・実験的対応）。 |
| `min_poll_interval` | integer | `'1200'` | API リクエスト間の最小間隔（秒）。`1200`（20 分）未満の値を指定しても内部で `1200` に切り上げられます。 |
| `refresh_interval` | integer | `'86400'` | ルールの定期更新間隔（秒、既定 24 時間）。 |
| `fetch_timeout` | integer | `'15'` | IPv6 専用 HTTP 取得のタイムアウト（秒）。 |
| `tls_verify` | boolean | `'1'` | `ca-bundle` による TLS 証明書検証。MAP-E 確立前に IPv6 経由の NTP 同期がどうしても行えない環境のみ `'0'` を指定してください。 |
| `cache_file` | string | `'/etc/map-e-jp/<iface>.rules.json'` | 正常取得した最新ルールの永続キャッシュ先。検証済みルール内容が変化した場合にのみ書き込まれます。 |
| `fallback_manual` | boolean | `'0'` | `'1'` の場合、API からもキャッシュからも一致ルールが得られない際に手動 UCI BMR / `rules_file` へフォールバックします。 |

### 手動モード用オプション（`mode='manual'` / `api_url` 未指定時）

ルールは以下のいずれかの方法で指定できます。

1. **`rules_file`**: 標準の JPIX 形式または OCN 形式の JSON（/JSONP）を保存したローカルファイルパス。
2. **インライン BMR オプション**（標準 OpenWrt `map` パッケージの用語に準拠）:
   - `peeraddr`: Border Relay（BR / DMR）の IPv6 アドレス。
   - `ip6prefix` & `ip6prefixlen`: ルールの IPv6 プレフィックスとプレフィックス長（例: `2001:db8:10::` / `32`）。
   - `ipaddr` & `ip4prefixlen`: ルールの IPv4 プレフィックスとプレフィックス長（例: `198.51.100.0` / `24`）。
   - `ealen`: EA（Embedded Address）ビット長（例: `16` または `24`）。
   - `psidlen`: PSID ビット長（省略時は `ealen - (32 - ip4prefixlen)` から自動算出）。
   - `offset`: PSID オフセット（`a`-bits。既定は `legacymap=1` 時 `4`、`legacymap=0` 時 `6`）。
3. **任意の固定値オーバーライド**（計算ツールの出力をそのまま貼り付けて運用したいユーザー向け）:
   - `static_ipv4`: 明示的な共有 IPv4 アドレス。
   - `static_ipv6`: 明示的な CE IPv6 アドレス。
   - `static_psid`: 明示的な整数 PSID（`0..65535`）。
   - これらのいずれかが指定された場合、`strict_prefix` の既定値は自動的に `'1'` となり、`wan6` のプレフィックス変化時に誤ったアドレス／ポートで通信を継続せず安全に停止・通知します。

---

## ルールペイロードスキーマ（API / `rules_file` / キャッシュ）

生 JSON または JSONP（`<identifier>(<json>)`、末尾セミコロン任意）の 2 形式（`option api_format 'auto'|'jpix'|'ocn'`）に対応します。

### 1. JPIX / v6プラス形式（`api_format='jpix'` または自動判別）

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

### 2. OCN バーチャルコネクト形式（`api_format='ocn'` または自動判別 — *実験的対応*）

> **ステータス:** 公開スキーマ情報に基づき実装しユニットテスト済みですが、OCN 実回線での実機検証は未実施です。

`api_url` 内で `{prefix}`（または `{prefix_encoded}`）と `{prefixlen}` を展開し（例: `https://rules.example.invalid/?ipv6Prefix={prefix}&ipv6PrefixLength={prefixlen}&code=<key>`）、`basicMapRules` レスポンスを正規化します（ルールごとの `brIpv6Address` を採用し、カーネルへの FMR メッシュルール登録は省略します）。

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

バリデーション規則（両形式共通）:
- Border Relay / DMR が有効な IPv6 アドレスであること。
- ルール配列（`fmr` または `basicMapRules`）が空でなく、有効な IPv6/IPv4 プレフィックスおよび `psid_offset + psidlen <= 16` を満たすこと。
- 空レスポンス、HTTP 200 以外、またはスキーマ不正の場合、既存のキャッシュファイルは**絶対に上書きしません**。

---

## ランタイム状態とライフサイクル

* **揮発性ランタイム状態（tmpfs 上の `/var/run/map-e-jp/`）:**
  * `/var/run/map-e-jp/<iface>.state.json` — 現在の計算結果（プレフィックス、IPv4、CE IPv6、PSID、ポート範囲、FMR 一覧、取得元）。
  * `/var/run/map-e-jp/<iface>.poll.json` — 最終試行・最終成功の単調クロック／エポック時刻、連続エラー回数、HTTP ステータス（フラッシュへ書き込まずに 20 分クールダウンを管理）。
  * `/var/run/map-e-jp/<iface>.lock` — hotplug・デーモン・CLI 間の同時ポーリングを防ぐアドバイザリ `flock` ロック。
  * `/var/run/map-e-jp/nft/mape-<iface>.nft` および `/var/run/map-e-jp/nft/chains/mape-<iface>.nft` — 生成された `fw4` 用 SNAT ルール。停止時に削除されます。
* **永続状態（フラッシュ上の `/etc/map-e-jp/`、`/etc/sysupgrade.conf` に登録推奨）:**
  * `/etc/map-e-jp/<iface>.rules.json` — 最後に正常検証されたルールペイロード（内容変化時のみ書き込み）。
  * `/etc/map-e-jp/<iface>.prefix` — 前回アクティブだった加入者プレフィックス（再起動を跨いだプレフィックス変化検知および `strict_prefix` 検証に使用）。

---

## 設定例

### 例 1: 自動モード（RA `/64`、1G・HGW なし）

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

*（RA `/64` 環境で LAN へ IPv6 を配布するには、`/etc/config/dhcp` で `wan6` および `lan` の `odhcpd` リレーモードも併せて設定してください。）*

### 例 2: 手動 BMR モード（API エンドポイントなし）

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

### 例 3: 手動・厳格プレフィックス固定モード（プレフィックス変化時に即停止・通知）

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
