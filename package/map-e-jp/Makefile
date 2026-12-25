#
# Copyright (C) 2026 map-e-jp contributors
# SPDX-License-Identifier: GPL-2.0-only
#

include $(TOPDIR)/rules.mk

PKG_NAME:=map-e-jp
PKG_VERSION:=0.2.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=guest72348989 <373274589+guest72348989@users.noreply.github.com>

include $(INCLUDE_DIR)/package.mk

define Package/map-e-jp
  SECTION:=net
  CATEGORY:=Network
  TITLE:=MAP-E (draft-03/RFC7597) netifd handler for Japanese IPoE
  URL:=https://github.com/guest72348989/map-e-jp
  PKGARCH:=all
  DEPENDS:=@IPV6 +kmod-ip6-tunnel +kmod-nft-nat +ucode +ucode-mod-fs +ucode-mod-ubus +ucode-mod-uci +curl +ca-bundle
endef

define Package/map-e-jp/description
 Standalone, upgrade-safe netifd protocol handler (proto 'map_e_jp') for
 Japanese MAP-E IPv4-over-IPv6 services on OpenWrt 25.12+ (fw4/nftables).
 Supports both DHCPv6-PD (/56) and RA (/64) prefixes, multi-port-set SNAT
 distribution, port exclusions, manual BMR/pinned modes, and optional
 rate-limited rule-API provisioning.
endef

define Package/map-e-jp/conffiles
/etc/map-e-jp/
endef

define Build/Compile
endef

define Package/map-e-jp/install
	$(INSTALL_DIR) $(1)/lib/netifd/proto
	$(INSTALL_BIN) ./files/lib/netifd/proto/map_e_jp.sh $(1)/lib/netifd/proto/map_e_jp.sh

	$(INSTALL_DIR) $(1)/usr/libexec/map-e-jp
	$(INSTALL_DATA) ./files/usr/libexec/map-e-jp/lib.uc $(1)/usr/libexec/map-e-jp/lib.uc
	$(INSTALL_DATA) ./files/usr/libexec/map-e-jp/fetch.uc $(1)/usr/libexec/map-e-jp/fetch.uc
	$(INSTALL_BIN) ./files/usr/libexec/map-e-jp/calc.uc $(1)/usr/libexec/map-e-jp/calc.uc
	$(INSTALL_BIN) ./files/usr/libexec/map-e-jp/daemon.sh $(1)/usr/libexec/map-e-jp/daemon.sh

	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) ./files/usr/sbin/map-e-jp-ctl $(1)/usr/sbin/map-e-jp-ctl

	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/map-e-jp $(1)/etc/init.d/map-e-jp

	$(INSTALL_DIR) $(1)/etc/hotplug.d/iface
	$(INSTALL_DATA) ./files/etc/hotplug.d/iface/90-map-e-jp $(1)/etc/hotplug.d/iface/90-map-e-jp

	$(INSTALL_DIR) $(1)/usr/share/nftables.d/chain-pre/srcnat
	$(INSTALL_DATA) ./files/usr/share/nftables.d/chain-pre/srcnat/50-map-e-jp.nft $(1)/usr/share/nftables.d/chain-pre/srcnat/50-map-e-jp.nft

	$(INSTALL_DIR) $(1)/usr/share/nftables.d/table-post
	$(INSTALL_DATA) ./files/usr/share/nftables.d/table-post/50-map-e-jp.nft $(1)/usr/share/nftables.d/table-post/50-map-e-jp.nft

	$(INSTALL_DIR) $(1)/etc/map-e-jp
endef

$(eval $(call BuildPackage,map-e-jp))
