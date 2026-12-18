//go:build !android

package core

import "github.com/metacubex/mihomo/component/resolver"

// updateSystemDNS points the Core's system resolver at addr and drops what it
// cached. Outside Android mihomo has no hook to redirect it, so only the
// caches are dropped; iOS sets the tunnel's DNS through NEDNSSettings instead.
func updateSystemDNS(addr []string) {
	resolver.ClearCache()
	resolver.ResetConnection()
}
