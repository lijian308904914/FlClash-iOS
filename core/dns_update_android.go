//go:build android

package core

import "github.com/metacubex/mihomo/dns"

// updateSystemDNS points the Core's system resolver at addr and drops what it
// cached. Only the Android patch of mihomo carries that hook.
func updateSystemDNS(addr []string) {
	dns.UpdateSystemDNS(addr)
	dns.FlushCacheWithDefaultResolver()
}
