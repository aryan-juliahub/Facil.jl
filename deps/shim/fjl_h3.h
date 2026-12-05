#ifndef FJL_H3_H
#define FJL_H3_H

#include "fjl.h"

/* HTTP/3 (RFC 9114) over QUIC: ngtcp2 for the transport, nghttp3 for the
 * framing, OpenSSL 3.5 for the handshake. One UDP socket per server carries
 * every connection. Each request stream gets an `http_s` of its own and goes
 * through the same request callbacks as an HTTP/1.1 request.
 *
 * All QUIC state of an endpoint is used on reactor threads only, under the
 * endpoint's lock. Other threads reach a stream through its handle
 * (fjl_mux.h): they queue bytes and leave the packets to a reactor task.
 *
 * Built without HTTP/3 (FJL_NO_H3, an OpenSSL older than 3.5) every call
 * below fails or does nothing and fjl_h3_available returns 0. */

typedef struct {
  uint32_t max_concurrent_streams; /* 0: 100 */
  uint32_t initial_window_size;    /* per stream, 0: 1 MiB */
  uint32_t connection_window_size; /* 0: 4 MiB */
  uint32_t max_header_list_size;   /* 0: the server's max_header_size */
  uint32_t idle_timeout;           /* seconds, 0: the server's timeout */
  uint32_t retry;           /* address validation: 0 under load, 1 always, 2 never */
  uint32_t max_connections; /* 0: 10000 */
  uint32_t reset_burst;     /* streams the client may cancel at once, 0: 1000 */
  uint32_t reset_rate;      /* and per second after that, 0: 33 */
} fjl_h3_opts_s;

typedef struct fjl_h3_s fjl_h3_s;

int fjl_h3_available(void);
/* Reactor only. Binds UDP `address`:`port` and serves `settings` (whose `tls`
 * supplies the certificates) on it. `on_finish(udata)` runs once the socket
 * is closed. NULL on failure, with errno set. The caller owns one reference
 * and drops it with fjl_h3_release. */
fjl_h3_s *fjl_h3_listen(const char *address, const char *port,
                        http_settings_s *settings, const fjl_h3_opts_s *opts,
                        void (*on_finish)(void *udata), void *udata);
/* Any thread. Sends GOAWAY on every connection, refuses new ones and closes
 * each connection once its requests are answered. */
void fjl_h3_drain(fjl_h3_s *e);
/* Any thread. Ends every connection (GOAWAY, CONNECTION_CLOSE) and closes
 * the socket. */
void fjl_h3_close(fjl_h3_s *e);
/* Reactor only: ends an endpoint whose server never started. Its on_finish
 * does not run. */
void fjl_h3_abort(fjl_h3_s *e);
void fjl_h3_release(fjl_h3_s *e);
size_t fjl_h3_connections(fjl_h3_s *e);
/* out[0..15]: connections accepted, open now, handshakes completed, streams
 * opened, requests dispatched, streams reset by the client, connections
 * ended for abuse, GOAWAY frames sent, Retry packets sent, stateless resets
 * sent, version negotiations sent, datagrams received, datagrams sent, bytes
 * received, bytes sent, sends the socket refused for now. */
void fjl_h3_stats(uint64_t *out);
/* out[0] ngtcp2, out[1] nghttp3, as 0xMMmmpp; zeros without HTTP/3. */
void fjl_h3_versions(int *out);

#endif
