#ifndef FJL_H2_H
#define FJL_H2_H

#include "fjl.h"

/* HTTP/2 (RFC 9113) server connections, framed by nghttp2. Each stream gets
 * an `http_s` of its own and goes through the same request callbacks as an
 * HTTP/1.1 request; the handle's vtable sends the response as frames.
 *
 * The nghttp2 session is only used on reactor threads, under the
 * connection's lock. Other threads reach a stream through its handle
 * (fjl_mux.h): they queue bytes and leave the framing to a reactor task. */

typedef struct {
  uint32_t max_concurrent_streams; /* 0: 100 */
  uint32_t max_frame_size;         /* 0: 16384 */
  uint32_t initial_window_size;    /* per stream, 0: 1 MiB */
  uint32_t connection_window_size; /* 0: 4 MiB */
  uint32_t max_header_list_size;   /* 0: the server's max_header_size */
  uint32_t reset_burst;            /* RST_STREAM frames taken at once, 0: 1000 */
  uint32_t reset_rate;             /* and per second after that, 0: 33 */
  uint32_t control_burst;          /* PING, SETTINGS, PRIORITY, empty frames, 0: 1000 */
  uint32_t control_rate;           /* 0: 100 */
  uint32_t websockets;             /* accept WebSockets (RFC 8441) */
  /* Called for the uuid a WebSocket on a stream is given, so its owner can
   * count and close it like a connection. Non-zero refuses the WebSocket. */
  int (*adopt)(intptr_t uuid, http_settings_s *settings);
} fjl_h2_opts_s;

/* Attaches the HTTP/2 protocol to `uuid`. `data` is input already read from
 * the socket (the client preface, or part of it). NULL on failure. */
fio_protocol_s *fjl_h2_attach(intptr_t uuid, http_settings_s *settings,
                              const fjl_h2_opts_s *opts, const void *data,
                              size_t len);
/* Switches the connection of the HTTP/1.1 request `h1` (`Upgrade: h2c`) to
 * HTTP/2 and answers the request as stream 1. 0 when done; -1 leaves `h1`
 * untouched, to be served as HTTP/1.1. */
int fjl_h2_upgrade(http_s *h1, http_settings_s *settings,
                   const fjl_h2_opts_s *opts);
/* Any thread: sends GOAWAY; the connection closes when its streams are done. */
void fjl_h2_goaway(intptr_t uuid);
/* Response bytes held for the streams of `uuid` (0 when it is not HTTP/2). */
size_t fjl_h2_queued(intptr_t uuid);
/* out[0..8]: connections opened, open now, streams opened, requests
 * dispatched, streams reset by the client, connections ended for abuse,
 * GOAWAY frames sent, streams refused, WebSockets accepted on a stream. */
void fjl_h2_stats(uint64_t *out);
/* The nghttp2 version in use, as 0xMMmmpp. */
int fjl_h2_nghttp2_version(void);

#endif
