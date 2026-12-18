#ifndef CONCORD_IOS_H
#define CONCORD_IOS_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Starts the core inside this process, once; later calls only report whether
/// it runs. Returns 0 when it runs, -1 when it could not start.
int32_t concord_ios_start(void);

/// Serves the app's JSON-RPC sessions on `path`, one frame a line. Returns 0
/// once the socket is bound, -1 when the core is not up or it cannot bind.
int32_t concord_ios_listen(const char *path);

/// Adopts `fd`, the tunnel's `utun` descriptor, and starts the tun on it.
/// `address` and `dns` are comma-separated, each address a CIDR prefix.
/// The descriptor belongs to the core whatever this returns.
int32_t concord_ios_tun_start(int32_t fd, uint32_t mtu, const char *address,
                              const char *dns, const char *congestion);

int32_t concord_ios_tun_stop(void);

int32_t concord_ios_engine_start(void);

int32_t concord_ios_engine_stop(void);

/// Undoes the engine and the tun, for a tunnel that is being torn down.
int32_t concord_ios_shutdown(void);

#ifdef __cplusplus
}
#endif

#endif
