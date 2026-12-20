include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for Nokia 5G32-A (AOD311NK) 5G ODU status
LUCI_DEPENDS:=+ucode
LUCI_PKGARCH:=all

PKG_NAME:=luci-app-AOD311NK-status
PKG_VERSION:=6.0
PKG_RELEASE:=1

define Package/luci-app-AOD311NK-status/postinst
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || {
	chmod 0600 /etc/config/AOD311NK 2>/dev/null || true
	rm -f /tmp/luci-indexcache /tmp/luci-modulecache/* 2>/dev/null
	/etc/init.d/rpcd restart >/dev/null 2>&1
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
