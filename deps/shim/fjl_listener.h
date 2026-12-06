#ifndef FJL_LISTENER_H
#define FJL_LISTENER_H

#include "fjl.h"

/* Listening sockets that no reactor owns yet, and the hand-over of one to
 * another process. Every function returns a negative errno on failure. */

/* A bound, listening, non-blocking, close-on-exec TCP socket. With
 * `reuse_port` it sets SO_REUSEPORT, so several processes can each bind the
 * same address. `backlog` <= 0 takes SOMAXCONN. */
int fjl_listener_open(const char *address, const char *port, int reuse_port,
                      int backlog);
/* The port `fd` is bound to; its numeric address goes to `host`. Fails with
 * EINVAL when `fd` is not a TCP socket, or (where the system can tell, so
 * not on macOS) does not listen. */
int fjl_listener_info(int fd, char *host, size_t host_len);
int fjl_listener_close(int fd);

/* Sends `fd` over the connected Unix socket `sock`. */
int fjl_fd_send(int sock, int fd);
/* Connects to the Unix socket at `path`, writes `msg`, and with `want_fd`
 * waits up to `timeout_ms` for a descriptor and returns it (close-on-exec).
 * Without `want_fd` it returns 0 once the message is written. */
int fjl_fd_request(const char *path, const char *msg, int want_fd,
                   int timeout_ms);

/* Counts deliveries of `signo` from now on instead of taking its default
 * action; fjl_signal_take returns the count since the last call. */
int fjl_signal_count(int signo);
int fjl_signal_take(void);

#endif
