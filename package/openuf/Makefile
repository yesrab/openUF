#
# Copyright (C) 2026 Yesrab Ali <yesrab.ali111@gmail.com>
#
# This is free software, licensed under the GNU General Public License v3.0 or later.
# See /LICENSE for more information.
#

include $(TOPDIR)/rules.mk

PKG_NAME:=openuf
PKG_VERSION:=0.9.0
PKG_RELEASE:=1

# The release archive tools/release-archive.sh produces from a tag: the
# comment-stripped tree tools/dist.sh --verify proved bytecode-identical to the
# source, under a single openuf-<version>/ directory. The release workflow
# substitutes PKG_VERSION and PKG_HASH from the tag it is building; a feed
# submission carries the real hash.
PKG_SOURCE:=openuf-$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://github.com/beimeowbei/openUF-mt7531/releases/download/v$(PKG_VERSION)/
PKG_HASH:=skip

PKG_MAINTAINER:=Yesrab Ali <yesrab.ali111@gmail.com>
# NOTICE lists the copyright holders, and carries the MIT notice for the parts
# from the original openUF.
PKG_LICENSE:=GPL-3.0-or-later
PKG_LICENSE_FILES:=LICENSE NOTICE

include $(INCLUDE_DIR)/package.mk

define Package/openuf
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Wireless
  TITLE:=UniFi access point emulation
  URL:=https://github.com/beimeowbei/openUF-mt7531
  DEPENDS:=+lua +luabitop +lua-cjson +luasocket +lua-openssl +libuci-lua +iw \
	+lldpd +ip-bridge +hostapd-utils +usteer +nftables +kmod-nft-bridge \
	+tc-tiny +kmod-ifb +kmod-sched-act-police
  PKGARCH:=all
endef

define Package/openuf/description
  Makes an OpenWrt access point appear to a UniFi Network Application as a
  Ubiquiti AP (a U6-InWall by default): L2 and L3 adoption, controller-pushed
  SSID and radio settings, client, radio and port statistics.

  Configuration is /etc/config/openuf (a hardware profile from the shipped
  presets or a custom one, the identity to present, the inform URL). The web
  front end is luci-app-openuf.

  Third-party plugins (/etc/openuf/plugins/<name>.lua, api 1, the same hook
  as upstream openUF's) extend the WLAN options; 802.11r fast roaming with
  genuine UniFi APs is one, d-malinowski's rrb-unifi, which setup.sh offers
  to install. The postinst links /opt/openuf to /usr/lib/openuf (unless that
  path exists already) so that plugin installers written against upstream's
  documented detection path find the hook; the postrm removes that link.

  Needs a FULL wpad build (wpad-openssl, wpad-wolfssl or wpad-mbedtls; a
  wpad-basic-* build rejects the 802.11v option every controller WLAN
  carries and takes the radio down). No dependency can say "any full
  build", so `openuf deps --install` -- also a button on the LuCI
  overview -- replaces the basic build with the full one of the same
  crypto library; the service refuses to start until then.
endef

define Package/openuf/conffiles
/etc/config/openuf
endef

# Sourced by default_postinst on the device (never at image build time):
# the one dependency the package cannot pull in is named, with the fix.
define Package/openuf/postinst-pkg
if [ -z "$${IPKG_INSTROOT}" ] && ! grep -q wnm_sleep_mode /usr/sbin/hostapd 2>/dev/null; then
	echo "openuf: hostapd is a basic build (no 802.11v): openUF will not start until a full wpad is installed." >&2
	echo "openuf: run 'openuf deps --install', or use the button on LuCI's openUF overview." >&2
fi
# upstream's plugin contract (PLUGINS.md) names /opt/openuf/plugins.lua as the
# hook's detection path, and every third-party installer looks there. A link,
# made here rather than shipped as a package file, so a link setup.sh (or a
# hand) made earlier is simply kept and never a file conflict.
if [ -z "$${IPKG_INSTROOT}" ] && [ ! -e /opt/openuf ] && [ ! -L /opt/openuf ]; then
	mkdir -p /opt && ln -s /usr/lib/openuf /opt/openuf
fi
if [ -z "$${IPKG_INSTROOT}" ] && [ ! -L /opt/openuf ] && [ -f /opt/openuf/inform.lua ]; then
	echo "openuf: a file install of openUF is also present under /opt/openuf. The service now" >&2
	echo "openuf: runs this package's copy and reads /etc/config/openuf, not /opt/openuf/conf.lua:" >&2
	echo "openuf: carry that configuration over (LuCI: Services > openUF > Settings), then" >&2
	echo "openuf: 'rm -rf /opt/openuf'. Two copies have shown up in a controller as two devices." >&2
fi
# Before 2026-11-02 the package carried its own 802.11r translator (the
# openuf-rrb service). Its init script is gone with this upgrade; its daemon
# and rc links are not, so they go here. Its veth sections in
# /etc/config/network stay until the daemon's next push has rewritten the
# WLANs without ft_iface (inform._migrate_legacy_rrb): a BSS whose ft_iface
# vanishes under it fails.
if [ -z "$${IPKG_INSTROOT}" ] && ls /etc/rc.d/*openuf-rrb >/dev/null 2>&1; then
	rm -f /etc/rc.d/*openuf-rrb
	for p in $$(pidof ucode 2>/dev/null); do
		tr '\0' ' ' < /proc/$$p/cmdline 2>/dev/null | grep -q 'rrb/rrb-unifi.uc' && kill $$p
	done
	echo "openuf: the former built-in 802.11r translator (openuf-rrb) was removed; its veth goes" >&2
	echo "openuf: after the controller's next push. For fast roaming with genuine UniFi APs" >&2
	echo "openuf: install the rrb-unifi plugin (USAGE.md section 6)." >&2
fi
endef

# The compatibility link above, when it is ours (points at this package).
define Package/openuf/postrm
#!/bin/sh
if [ -z "$${IPKG_INSTROOT}" ] && [ -L /opt/openuf ] \
		&& [ "$$(readlink /opt/openuf)" = /usr/lib/openuf ]; then
	rm -f /opt/openuf
fi
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/openuf/install
	$(INSTALL_DIR) $(1)/usr/lib/openuf
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/*.lua $(1)/usr/lib/openuf/
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/BUILD $(1)/usr/lib/openuf/
	echo "$(PKG_VERSION)" > $(1)/usr/lib/openuf/VERSION
	$(INSTALL_DIR) $(1)/usr/lib/openuf/lib
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/lib/*.lua $(1)/usr/lib/openuf/lib/
	$(INSTALL_DIR) $(1)/usr/lib/openuf/modelmap
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/modelmap/*.lua $(1)/usr/lib/openuf/modelmap/
	$(INSTALL_DIR) $(1)/usr/lib/openuf/ufmodel
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/ufmodel/*.lua $(1)/usr/lib/openuf/ufmodel/
	$(INSTALL_DIR) $(1)/usr/lib/openuf/hook
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/openuf/hook/*.lua $(1)/usr/lib/openuf/hook/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/openuf/hook/*.sh $(1)/usr/lib/openuf/hook/
	$(INSTALL_DIR) $(1)/usr/bin
	$(LN) ../lib/openuf/hook/syswrapper.sh $(1)/usr/bin/syswrapper.sh
	$(LN) ../lib/openuf/hook/openuf-cli.sh $(1)/usr/bin/openuf
	$(INSTALL_DIR) $(1)/usr/sbin
	$(LN) ../lib/openuf/hook/openuf-convert.sh $(1)/usr/sbin/openuf-convert
	$(LN) ../lib/openuf/hook/openuf-deps.sh $(1)/usr/sbin/openuf-deps
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/openuf/etc/init.d/openuf $(1)/etc/init.d/openuf
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/openuf.config $(1)/etc/config/openuf
	$(INSTALL_DIR) $(1)/etc/openuf
	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/openuf.upgrade $(1)/lib/upgrade/keep.d/openuf
endef

$(eval $(call BuildPackage,openuf))
