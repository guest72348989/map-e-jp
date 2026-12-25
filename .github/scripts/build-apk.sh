#!/usr/bin/env bash
# Build, sign, and verify the noarch map-e-jp OpenWrt 25.12+ APK package and feed index.
# Designed to run inside ghcr.io/openwrt/sdk:x86_64-25.12.x (WORKDIR /builder).
#
# Environment inputs:
#   SRC_DIR         Path to mounted repository root (default: /src)
#   OUT_DIR         Path to output directory for .apk, packages.adb, sha256sums (default: /out)
#   SIGN_KEY_FILE   Path to ECDSA prime256v1 private key PEM (if omitted, generates ephemeral CI key)
#   PUB_KEY_FILE    Path to expected public key PEM (used for apk verify; derived if ephemeral)

set -euo pipefail

SRC_DIR="${SRC_DIR:-/src}"
OUT_DIR="${OUT_DIR:-/out}"
SIGN_KEY_FILE="${SIGN_KEY_FILE:-}"
PUB_KEY_FILE="${PUB_KEY_FILE:-}"

cd /builder

# Snapshot SDK images ship with setup.sh instead of pre-extracted SDK files.
if [ -f ./setup.sh ] && [ ! -d ./scripts ]; then
	./setup.sh
fi

APK_BIN="/builder/staging_dir/host/bin/apk"
OPENSSL_BIN="/builder/staging_dir/host/bin/openssl"
[ -x "$OPENSSL_BIN" ] || OPENSSL_BIN="openssl"

TMP_KEY_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_KEY_DIR"' EXIT

if [ -n "$SIGN_KEY_FILE" ]; then
	cp "$SIGN_KEY_FILE" "$TMP_KEY_DIR/private-key.pem"
	chmod 600 "$TMP_KEY_DIR/private-key.pem"
	if [ -n "$PUB_KEY_FILE" ]; then
		cp "$PUB_KEY_FILE" "$TMP_KEY_DIR/map-e-jp.pem"
	else
		"$OPENSSL_BIN" ec -in "$TMP_KEY_DIR/private-key.pem" -pubout -out "$TMP_KEY_DIR/map-e-jp.pem" 2>/dev/null
	fi
else
	echo "::notice::No SIGN_KEY_FILE provided; generating ephemeral ECDSA key for CI verification"
	"$OPENSSL_BIN" ecparam -name prime256v1 -genkey -noout -out "$TMP_KEY_DIR/private-key.pem"
	chmod 600 "$TMP_KEY_DIR/private-key.pem"
	"$OPENSSL_BIN" ec -in "$TMP_KEY_DIR/private-key.pem" -pubout -out "$TMP_KEY_DIR/map-e-jp.pem" 2>/dev/null
fi

# Sanity check that private and public keys match.
DERIVED_PUB="$("$OPENSSL_BIN" ec -in "$TMP_KEY_DIR/private-key.pem" -pubout 2>/dev/null)"
EXPECTED_PUB="$(cat "$TMP_KEY_DIR/map-e-jp.pem")"
if [ "$DERIVED_PUB" != "$EXPECTED_PUB" ]; then
	echo "ERROR: Signing private key does not match public key ($PUB_KEY_FILE)!" >&2
	exit 1
fi

echo "=== 1. Stage package/map-e-jp into SDK ==="
rm -rf /builder/package/map-e-jp
cp -a "$SRC_DIR/package/map-e-jp" /builder/package/map-e-jp

echo "=== 2. Configure and build map-e-jp ==="
make defconfig
if ! grep -q '^CONFIG_PACKAGE_map-e-jp=' .config; then
	echo 'CONFIG_PACKAGE_map-e-jp=m' >> .config
	make defconfig
else
	sed -i 's/^# CONFIG_PACKAGE_map-e-jp is not set/CONFIG_PACKAGE_map-e-jp=m/' .config
	make defconfig
fi
make -j"$(nproc)" package/map-e-jp/compile V=s

APK_PATH="$(find /builder/bin/packages -type f -name 'map-e-jp-*.apk' | head -n 1)"
if [ -z "$APK_PATH" ] || [ ! -f "$APK_PATH" ]; then
	echo "ERROR: Built map-e-jp-*.apk not found under /builder/bin/packages" >&2
	find /builder/bin -maxdepth 5 -ls || true
	exit 1
fi

APK_NAME="$(basename "$APK_PATH")"
echo "Built package: $APK_NAME"

mkdir -p "$OUT_DIR"
rm -f "$OUT_DIR"/*.apk "$OUT_DIR/packages.adb" "$OUT_DIR/index.json" "$OUT_DIR/sha256sums"
cp "$APK_PATH" "$OUT_DIR/$APK_NAME"

echo "=== 3. Sign standalone .apk with apk adbsign ==="
"$APK_BIN" adbsign \
	--allow-untrusted \
	--reset-signatures \
	--sign-key "$TMP_KEY_DIR/private-key.pem" \
	"$OUT_DIR/$APK_NAME"

echo "=== 4. Build and sign packages.adb index with apk mkndx ==="
mkdir -p "$TMP_KEY_DIR/verify-keys"
cp "$TMP_KEY_DIR/map-e-jp.pem" "$TMP_KEY_DIR/verify-keys/map-e-jp.pem"

(
	cd "$OUT_DIR"
	"$APK_BIN" mkndx \
		--root /builder \
		--keys-dir "$TMP_KEY_DIR/verify-keys" \
		--sign "$TMP_KEY_DIR/private-key.pem" \
		--output packages.adb \
		"$APK_NAME"
)

echo "=== 5. Verify signatures (standalone .apk and packages.adb) ==="
"$APK_BIN" verify --keys-dir "$TMP_KEY_DIR/verify-keys" \
	"$OUT_DIR/$APK_NAME" \
	"$OUT_DIR/packages.adb"

echo "=== 6. Inspect package metadata (noarch & dependencies) ==="
META_JSON="$("$APK_BIN" adbdump --format json "$OUT_DIR/packages.adb")"
echo "$META_JSON"
echo "$META_JSON" | grep -Eq '"arch"[[:space:]]*:[[:space:]]*"noarch"'
for dep in kmod-ip6-tunnel kmod-nft-nat ucode ucode-mod-fs ucode-mod-ubus ucode-mod-uci curl ca-bundle; do
	echo "$META_JSON" | grep -q "\"$dep\"" || {
		echo "ERROR: Missing expected dependency '$dep' in packages.adb metadata" >&2
		exit 1
	}
done

echo "=== 6b. Generate OpenWrt index.json (for owut / ASU clients) ==="
if [ -x /builder/scripts/make-index-json.py ]; then
	printf '%s\n' "$META_JSON" | /builder/scripts/make-index-json.py -f apk -a noarch - > "$OUT_DIR/index.json"
else
	printf '%s\n' "$META_JSON" | python3 -c '
import json, sys
data = json.load(sys.stdin)
pkgs = data.get("packages", data) if isinstance(data, dict) else data
out = {
    "version": 2,
    "architecture": "noarch",
    "packages": {p["name"]: p["version"] for p in pkgs},
}
print(json.dumps(out, indent=2))
' > "$OUT_DIR/index.json"
fi
cat "$OUT_DIR/index.json"
python3 -c '
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    idx = json.load(fh)
assert idx.get("version") == 2, "unexpected index.json version: %r" % (idx.get("version"),)
assert idx.get("architecture") == "noarch", "unexpected architecture: %r" % (idx.get("architecture"),)
pkgs = idx.get("packages", {})
assert "map-e-jp" in pkgs and pkgs["map-e-jp"], "map-e-jp missing from index.json"
' "$OUT_DIR/index.json"

echo "=== 7. Verify multi-arch feed resolution (x86_64, aarch64, 32-bit arm) ==="
for arch in x86_64 aarch64_cortex-a53 arm_cortex-a7_neon-vfpv4; do
	TEST_ROOT="$(mktemp -d)"
	mkdir -p "$TEST_ROOT/etc/apk/keys" "$TEST_ROOT/lib/apk/db"
	cp "$TMP_KEY_DIR/map-e-jp.pem" "$TEST_ROOT/etc/apk/keys/map-e-jp.pem"
	"$APK_BIN" \
		--root "$TEST_ROOT" \
		--keys-dir "$TMP_KEY_DIR/verify-keys" \
		--no-logfile \
		--arch "$arch" \
		--no-cache \
		--repositories-file /dev/null \
		add --initdb --usermode >/dev/null
	FOUND="$("$APK_BIN" \
		--root "$TEST_ROOT" \
		--keys-dir "$TMP_KEY_DIR/verify-keys" \
		--no-logfile \
		--arch "$arch" \
		--no-cache \
		--repositories-file /dev/null \
		--repository "file://$OUT_DIR/packages.adb" \
		list --available)"
	rm -rf "$TEST_ROOT"
	echo "  [$arch] $FOUND"
	echo "$FOUND" | grep -q '^map-e-jp-' || {
		echo "ERROR: map-e-jp not visible for architecture $arch" >&2
		exit 1
	}
done

echo "=== 8. Generate sha256sums ==="
(
	cd "$OUT_DIR"
	sha256sum "$APK_NAME" packages.adb index.json > sha256sums
	cat sha256sums
)

echo "=== DONE: $APK_NAME built, signed, and verified ==="
