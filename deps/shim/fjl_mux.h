#ifndef FJL_MUX_H
#define FJL_MUX_H

#include "fjl.h"
#include "fjl_http.h"
#include <http1_body.h>

/* Stream handles for protocols that carry many requests on one connection
 * (HTTP/2 and HTTP/3). Such a protocol gives every request an `http_s` with its
 * own vtable and registers the operations below; the rest of the shim then
 * reaches a response stream or a request body through a handle instead of
 * the connection's uuid. An HTTP/1.1 request has no backend: its handle is
 * the uuid itself.
 *
 * A handle has a high bit set that no socket uuid has (bit 62, or bit 30
 * where pointers have 32 bits) and names its backend in the three bits from
 * FJL_MUX_ID_SHIFT. The bits below are the backend's: here a slot number and
 * a generation. A handle whose stream is gone is ignored by every call. */

#if INTPTR_MAX > 0x7fffffff
#define FJL_MUX_BIT ((intptr_t)1 << 62)
#define FJL_MUX_ID_SHIFT 56
#define FJL_MUX_SLOT_BITS 24
#define FJL_MUX_GEN_BITS 30
#else
#define FJL_MUX_BIT ((intptr_t)1 << 30)
#define FJL_MUX_ID_SHIFT 27
#define FJL_MUX_SLOT_BITS 16
#define FJL_MUX_GEN_BITS 11
#endif
#define FJL_IS_MUX(x) ((x) > 0 && ((x) & FJL_MUX_BIT) != 0)

typedef struct {
  /* the vtable of this backend's request handles */
  const void *vtable;
  /* Reactor only, while `h` is unanswered. */
  intptr_t (*handle)(http_s *h);
  /* Sends the response head of `h` and leaves the body open for `write`.
   * Returns the handle or -1 (`h` then stays valid). */
  intptr_t (*begin)(http_s *h);
  int (*body_info)(http_s *h, http1_body_info_s *out);
  /* By handle, from any thread. `state`, `pending` and `body_resume` never
   * wait for a lock held while a handler runs. */
  int (*state)(intptr_t handle); /* 0 open, 2 reset or closed */
  int (*link)(intptr_t handle, void *udata, void (*on_gone)(void *));
  ssize_t (*write)(intptr_t handle, const char *data, size_t len,
                   void (*dealloc)(void *), int copy, int send_now);
  void (*end)(intptr_t handle, void *udata);
  void (*flush)(intptr_t handle);
  void (*abort)(intptr_t handle);
  size_t (*pending)(intptr_t handle);
  int (*drain_notify)(intptr_t handle, size_t lowat,
                      void (*cb)(intptr_t, void *), void *udata);
  void (*body_resume)(intptr_t handle);
  /* Optional, reactor only: the client of `h`, for a backend whose requests
   * do not arrive on a socket of their own. */
  int (*peer)(http_s *h, fjl_peer_s *out, int want_cert);
} fjl_mux_ops_s;

/* Registers a backend (`ops` must stay valid). Returns the id to put in its
 * handles, 1..7, or -1 when none is left. */
int fjl_mux_register(const fjl_mux_ops_s *ops);
/* The backend of a request handle, or NULL for HTTP/1.1. */
const fjl_mux_ops_s *fjl_mux_of(http_s *h);
/* The backend of a stream handle, or NULL. */
const fjl_mux_ops_s *fjl_mux_by_handle(intptr_t handle);

#endif
