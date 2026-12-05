#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "fjl_h2.h"
#include "fjl_mux.h"

#include <http_internal.h>
#include <nghttp2/nghttp2.h>
#include <websockets.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#define H2_READ_BUF (64 * 1024)
#define H2_OBUF (64 * 1024)
/* Frames are not taken from nghttp2 while this much waits for the socket. */
#define H2_SOCK_HIGH (512 * 1024)
/* A DATA frame whose first piece is at least this long leaves from the
 * response's own memory on a plain socket; smaller ones are copied together. */
#define H2_NOCOPY_MIN 4096
#define H2_MAX_CONTINUATIONS 16
#define H2_PREFACE_LEN 24
#define H2_RECENT 64
#define H2_RECENT_SECS 5
/* A WebSocket's frames wait here for the stream: its writes are refused at
 * HIGH and asked for again at LOW, as a full socket would do. */
#define H2_TUNNEL_HIGH (256 * 1024)
#define H2_TUNNEL_LOW (64 * 1024)

enum { H2_ABUSE = 1 };

typedef struct h2_conn_s h2_conn_s;
typedef struct h2_stream_s h2_stream_s;
typedef struct h2_tunnel_s h2_tunnel_s;

/* `refs`: the stream's queue, and every socket packet that points into it. */
typedef struct h2_chunk_s {
  struct h2_chunk_s *next;
  const uint8_t *data;
  size_t len;
  void (*dealloc)(void *);
  atomic_int refs;
} h2_chunk_s;

/* `holds` counts what keeps the memory: the nghttp2 stream, the handle given
 * to the application, and a place in the ready or touch list. */
struct h2_stream_s {
  http_s h; /* first: a request handle is its stream */
  h2_conn_s *c;
  h2_stream_s *prev, *next;
  h2_stream_s *ready_next, *touch_next;
  intptr_t handle;
  int32_t id;
  int32_t holds;
  uint8_t ng_open;   /* nghttp2 still has the stream */
  uint8_t app;       /* `h` is with the application, unanswered */
  uint8_t touched;
  uint8_t paused;
  uint8_t responded; /* response headers were submitted */
  uint8_t out_eof;
  uint8_t deferred;  /* the data provider waits for more bytes */
  uint8_t reset;
  uint8_t is_head;
  uint8_t head_done;
  uint8_t rx_done;   /* the request ended (END_STREAM received) */
  uint8_t rst_after; /* response ends before the request did */
  uint8_t hdr_over;
  uint8_t abort_req;
  uint8_t in_handler; /* its handler is being called right now */
  uint8_t ws_open;    /* the WebSocket of `tunnel` was accepted */
  uint16_t reject;
  uint32_t hdr_count;
  size_t hdr_bytes;
  int64_t clen;
  FIOBJ authority;
  FIOBJ protocol;      /* the :protocol of an extended CONNECT */
  h2_tunnel_s *tunnel; /* set while the stream may carry a WebSocket */
  struct {
    int32_t mode;
    uint8_t plain; /* no body planner: collected in h.body */
    uint8_t delivered;
    uint8_t paused;
    uint8_t discard;
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t unacked; /* received while paused, not yet credited */
    void *udata;
  } body;
  h2_chunk_s *out_head, **out_tail;
  size_t out_off;
  atomic_size_t out_bytes;
  int file_fd;
  uint64_t file_off;
  size_t file_left;
  void *gone_udata;
  void (*on_gone)(void *);
  size_t drain_low;
  void (*drain_cb)(intptr_t, void *);
  void *drain_udata;
};

typedef struct {
  double tokens, burst, rate;
  struct timespec last;
} h2_bucket_s;

/* Reads frame headers off the raw input, before nghttp2 sees it. */
typedef struct {
  uint8_t hdr[9];
  uint8_t nhdr;
  uint8_t preface_left;
  uint8_t cap_left; /* bytes of a PRIORITY payload still to look at */
  uint8_t recent_pos;
  uint8_t cap[4];
  uint32_t cap_sid;
  uint32_t skip;
  uint32_t conts;
  uint32_t max_sid; /* highest stream the client opened */
  uint32_t open_sid; /* a stream known to be open, 0 for none */
  size_t block_bytes;
  h2_bucket_s rst, ctl;
  /* streams reset from here: their frames may still be on the way */
  struct {
    uint32_t sid;
    time_t at;
  } recent[H2_RECENT];
  time_t lenient_until;
} h2_guard_s;

struct h2_conn_s {
  http_fio_protocol_s p; /* first */
  nghttp2_session *session;
  pthread_mutex_t mu;
  atomic_long refs;
  fjl_h2_opts_s o;
  h2_stream_s streams; /* list head */
  h2_stream_s *ready_head, **ready_tail;
  h2_stream_s *touch_head;
  size_t napp;
  size_t hdr_hard;
  uint8_t in_ng;
  uint8_t dispatching;
  uint8_t want_pump;
  atomic_uchar pump_due;
  uint8_t blocked;
  uint8_t nocopy; /* plain socket: large DATA frames are not copied */
  uint8_t closing;
  uint8_t dead;
  uint8_t goaway;
  uint8_t abuse;
  uint8_t in_err;
  const uint8_t *in_base; /* the input being scanned, and how much of it */
  size_t in_fed;          /* nghttp2 has taken */
  uint8_t *obuf;
  size_t olen, ocap;
  atomic_size_t queued;
  h2_guard_s guard;
};

#define LOCK(c) pthread_mutex_lock(&(c)->mu)
#define UNLOCK(c) pthread_mutex_unlock(&(c)->mu)
#define h2s(h) ((h2_stream_s *)(h))

static struct http_vtable_s H2_VTABLE;
static intptr_t h2_handle(http_s *h);
static void h2_on_close(intptr_t uuid, fio_protocol_s *pr);
static void h2_pump(h2_conn_s *c);
static void h2_kick(h2_conn_s *c, int now);
static void h2_maybe_close(h2_conn_s *c);
static void tunnel_detach(h2_stream_s *s);
static void stream_touch(h2_stream_s *s);
static int out_push(h2_stream_s *s, const void *data, size_t len,
                    void (*dealloc)(void *), int copy);
static inline int stream_live(h2_stream_s *s);

static atomic_ullong st_conns, st_open, st_streams, st_requests, st_resets,
    st_abuse, st_goaway, st_refused, st_websockets;

void fjl_h2_stats(uint64_t *out) {
  out[0] = atomic_load(&st_conns);
  out[1] = atomic_load(&st_open);
  out[2] = atomic_load(&st_streams);
  out[3] = atomic_load(&st_requests);
  out[4] = atomic_load(&st_resets);
  out[5] = atomic_load(&st_abuse);
  out[6] = atomic_load(&st_goaway);
  out[7] = atomic_load(&st_refused);
  out[8] = atomic_load(&st_websockets);
}

int fjl_h2_nghttp2_version(void) { return nghttp2_version(0)->version_num; }

static int h2_mux_id;

/* ---- stream handles ---- */

typedef struct {
  h2_stream_s *s;
  uint32_t gen;
  uint32_t next_free;
} h2_slot_s;

#define SLOT_BITS FJL_MUX_SLOT_BITS
#define SLOT_MASK (((intptr_t)1 << SLOT_BITS) - 1)
#define GEN_MASK ((1u << FJL_MUX_GEN_BITS) - 1)
#define SLOT_NONE UINT32_MAX
#define SLOTS_MIN 1024
/* Freed slots are reused oldest first, so a generation comes round again
 * only after every other slot had its turn. */
static h2_slot_s *slots;
static uint32_t slots_cap, slots_used, free_head = SLOT_NONE,
                                       free_tail = SLOT_NONE;
static fio_lock_i slots_lock = FIO_LOCK_INIT;

static intptr_t slot_alloc(h2_stream_s *s) {
  intptr_t v = -1;
  fio_lock(&slots_lock);
  uint32_t i = SLOT_NONE;
  if (slots_used < slots_cap) {
    i = slots_used++;
    slots[i].gen = 0;
  } else if (free_head != SLOT_NONE && slots_cap >= SLOTS_MIN) {
    i = free_head;
    free_head = slots[i].next_free;
    if (free_head == SLOT_NONE)
      free_tail = SLOT_NONE;
  } else {
    const uint32_t cap = slots_cap ? slots_cap * 2 : SLOTS_MIN;
    h2_slot_s *n =
        cap <= (1u << SLOT_BITS) ? realloc(slots, cap * sizeof(*n)) : NULL;
    if (n) {
      slots = n;
      slots_cap = cap;
      i = slots_used++;
      slots[i].gen = 0;
    } else if (free_head != SLOT_NONE) {
      i = free_head;
      free_head = slots[i].next_free;
      if (free_head == SLOT_NONE)
        free_tail = SLOT_NONE;
    }
  }
  if (i != SLOT_NONE) {
    slots[i].s = s;
    slots[i].gen = (slots[i].gen + 1) & GEN_MASK;
    if (!slots[i].gen)
      slots[i].gen = 1;
    v = FJL_MUX_BIT | ((intptr_t)h2_mux_id << FJL_MUX_ID_SHIFT) |
        ((intptr_t)slots[i].gen << SLOT_BITS) | (intptr_t)i;
  }
  fio_unlock(&slots_lock);
  return v;
}

/* slots_lock held */
static h2_stream_s *slot_get(intptr_t v) {
  const uint32_t i = (uint32_t)(v & SLOT_MASK);
  const uint32_t gen = (uint32_t)(v >> SLOT_BITS) & GEN_MASK;
  if (!FJL_IS_MUX(v) || i >= slots_used || slots[i].gen != gen)
    return NULL;
  return slots[i].s;
}

static void slot_release(h2_stream_s *s) {
  if (!s->handle)
    return;
  fio_lock(&slots_lock);
  if (slot_get(s->handle) == s) {
    const uint32_t i = (uint32_t)(s->handle & SLOT_MASK);
    slots[i].s = NULL;
    slots[i].next_free = SLOT_NONE;
    if (free_tail == SLOT_NONE)
      free_head = i;
    else
      slots[free_tail].next_free = i;
    free_tail = i;
  }
  fio_unlock(&slots_lock);
  s->handle = 0;
}

static void conn_unref(h2_conn_s *c) {
  if (atomic_fetch_sub(&c->refs, 1) != 1)
    return;
  pthread_mutex_destroy(&c->mu);
  free(c);
}

/* The stream of a handle with its connection locked, or NULL. Undo with
 * handle_unlock(s->c). */
static h2_stream_s *handle_lock(intptr_t v) {
  fio_lock(&slots_lock);
  h2_stream_s *s = slot_get(v);
  h2_conn_s *c = s ? s->c : NULL;
  if (c)
    atomic_fetch_add(&c->refs, 1);
  fio_unlock(&slots_lock);
  if (!c)
    return NULL;
  LOCK(c);
  fio_lock(&slots_lock);
  s = slot_get(v);
  fio_unlock(&slots_lock);
  if (!s) {
    UNLOCK(c);
    conn_unref(c);
  }
  return s;
}

static void handle_unlock(h2_conn_s *c) {
  UNLOCK(c);
  conn_unref(c);
}

/* ---- streams ---- */

static h2_stream_s *stream_new(h2_conn_s *c, int32_t id) {
  h2_stream_s *s = calloc(1, sizeof(*s));
  if (!s)
    return NULL;
  http_s_new(&s->h, &c->p, &H2_VTABLE);
  s->c = c;
  s->id = id;
  s->holds = 1;
  s->ng_open = 1;
  s->clen = -1;
  s->file_fd = -1;
  s->out_tail = &s->out_head;
  s->next = &c->streams;
  s->prev = c->streams.prev;
  c->streams.prev->next = s;
  c->streams.prev = s;
  atomic_fetch_add(&st_streams, 1);
  return s;
}

static void chunk_free(void *p) {
  h2_chunk_s *ch = p;
  if (atomic_fetch_sub(&ch->refs, 1) != 1)
    return;
  if (ch->dealloc)
    ch->dealloc((void *)ch->data);
  free(ch);
}

static void out_clear(h2_stream_s *s) {
  h2_chunk_s *ch = s->out_head;
  while (ch) {
    h2_chunk_s *next = ch->next;
    chunk_free(ch);
    ch = next;
  }
  s->out_head = NULL;
  s->out_tail = &s->out_head;
  s->out_off = 0;
  atomic_fetch_sub(&s->c->queued, atomic_exchange(&s->out_bytes, 0));
  if (s->file_fd >= 0)
    close(s->file_fd);
  s->file_fd = -1;
  s->file_left = 0;
}

static int out_push(h2_stream_s *s, const void *data, size_t len,
                    void (*dealloc)(void *), int copy) {
  h2_chunk_s *ch = malloc(sizeof(*ch) + (copy ? len : 0));
  if (!ch) {
    if (dealloc)
      dealloc((void *)data);
    return -1;
  }
  ch->next = NULL;
  ch->len = len;
  atomic_init(&ch->refs, 1);
  if (copy) {
    memcpy(ch + 1, data, len);
    ch->data = (const uint8_t *)(ch + 1);
    ch->dealloc = NULL;
    if (dealloc)
      dealloc((void *)data);
  } else {
    ch->data = data;
    ch->dealloc = dealloc;
  }
  *s->out_tail = ch;
  s->out_tail = &ch->next;
  atomic_fetch_add(&s->out_bytes, len);
  atomic_fetch_add(&s->c->queued, len);
  return 0;
}

static void body_abort(h2_stream_s *s) {
  if (s->body.delivered)
    return;
  s->body.delivered = 1;
  const http1_body_config_s *cfg = http1_body_config();
  if (cfg && cfg->on_abort &&
      (s->body.mode == HTTP1_BODY_EXTERN || s->body.mode == HTTP1_BODY_STREAM))
    cfg->on_abort(s->body.udata, s->body.mode);
}

/* ---- WebSockets (RFC 8441) ----
 *
 * A WebSocket on a stream is facil.io's own WebSocket protocol on a uuid of
 * its own, whose read and write hooks are the two ends of a tunnel instead of
 * a socket. The descriptor under that uuid is a placeholder that is never
 * polled: every event of the uuid is forced from here.
 *
 * Locks: the tunnel's lock is a leaf. The hooks run under the WebSocket's
 * socket lock and never take the connection's lock; the connection's side
 * never takes the socket lock. Work for the stream goes through a task of
 * the connection. */

typedef struct h2_tchunk_s {
  struct h2_tchunk_s *next;
  size_t len;
  uint8_t data[];
} h2_tchunk_s;

struct h2_tunnel_s {
  atomic_long refs;
  fio_lock_i lock;
  intptr_t ws_uuid; /* -1 until the WebSocket is accepted, and after it closed */
  intptr_t conn_uuid;
  intptr_t handle;
  /* from the client: DATA payloads the WebSocket has not read yet */
  uint8_t *in;
  size_t in_off, in_len, in_cap;
  size_t uncredited; /* read, and not yet given back to the stream's window */
  size_t credit_at;  /* a task gives it back once this much has been read */
  /* to the client: taken from the WebSocket, not yet framed */
  h2_tchunk_s *out_head, **out_tail;
  size_t out_bytes;
  uint8_t in_eof;     /* the client ended its side */
  uint8_t gone;       /* the stream was reset or its connection closed */
  uint8_t out_closed; /* the WebSocket closed */
  uint8_t want_ready; /* a write was refused: force on_ready at LOW */
  atomic_uchar task_due;
};

static h2_tunnel_s *tunnel_new(h2_conn_s *c) {
  h2_tunnel_s *t = calloc(1, sizeof(*t));
  if (!t)
    return NULL;
  t->credit_at = c->o.initial_window_size / 4 + 1;
  atomic_init(&t->refs, 1);
  t->lock = FIO_LOCK_INIT;
  t->ws_uuid = -1;
  t->conn_uuid = -1;
  t->out_tail = &t->out_head;
  return t;
}

static void tunnel_unref(h2_tunnel_s *t) {
  if (atomic_fetch_sub(&t->refs, 1) != 1)
    return;
  while (t->out_head) {
    h2_tchunk_s *ch = t->out_head;
    t->out_head = ch->next;
    free(ch);
  }
  free(t->in);
  free(t);
}

static void tchunk_free(void *data) {
  free((uint8_t *)data - offsetof(h2_tchunk_s, data));
}

static void tunnel_kill(void *uuid, void *ignr) {
  fio_force_close((intptr_t)uuid);
  (void)ignr;
}

/* The stream of `s` is over for its WebSocket. Unread input is still
 * delivered; the read after it reports the reset. Connection lock held. */
static void tunnel_detach(h2_stream_s *s) {
  h2_tunnel_s *t = s->tunnel;
  if (!t)
    return;
  s->tunnel = NULL;
  fio_lock(&t->lock);
  t->gone = 1;
  const intptr_t uuid = t->ws_uuid;
  const int unread = t->in_len != t->in_off;
  fio_unlock(&t->lock);
  if (uuid != -1) {
    if (unread)
      fio_force_event(uuid, FIO_EVENT_ON_DATA);
    else
      fio_defer(tunnel_kill, (void *)uuid, NULL);
  }
  tunnel_unref(t);
}

/* A DATA payload of the client. -1 when it cannot be kept. */
static int tunnel_input(h2_tunnel_s *t, const uint8_t *data, size_t len) {
  fio_lock(&t->lock);
  const int was_empty = t->in_len == t->in_off;
  if (t->in_len + len > t->in_cap) {
    if (t->in_off) {
      memmove(t->in, t->in + t->in_off, t->in_len - t->in_off);
      t->in_len -= t->in_off;
      t->in_off = 0;
    }
    if (t->in_len + len > t->in_cap) {
      size_t cap = t->in_cap ? t->in_cap * 2 : 16384;
      while (cap < t->in_len + len)
        cap *= 2;
      uint8_t *grown = realloc(t->in, cap);
      if (!grown) {
        fio_unlock(&t->lock);
        return -1;
      }
      t->in = grown;
      t->in_cap = cap;
    }
  }
  memcpy(t->in + t->in_len, data, len);
  t->in_len += len;
  const intptr_t uuid = t->ws_uuid;
  fio_unlock(&t->lock);
  /* a reader that found the buffer empty waits for this event */
  if (was_empty && uuid != -1)
    fio_force_event(uuid, FIO_EVENT_ON_DATA);
  return 0;
}

static void tunnel_eof(h2_tunnel_s *t) {
  fio_lock(&t->lock);
  t->in_eof = 1;
  const intptr_t uuid = t->ws_uuid;
  fio_unlock(&t->lock);
  if (uuid != -1)
    fio_force_event(uuid, FIO_EVENT_ON_DATA);
}

/* `len` bytes of the WebSocket's output left in DATA frames. */
static void tunnel_sent(h2_tunnel_s *t, size_t len) {
  fio_lock(&t->lock);
  t->out_bytes -= len < t->out_bytes ? len : t->out_bytes;
  const int fire = t->want_ready && t->out_bytes <= H2_TUNNEL_LOW;
  if (fire)
    t->want_ready = 0;
  const intptr_t uuid = t->ws_uuid;
  fio_unlock(&t->lock);
  if (fire && uuid != -1)
    fio_force_event(uuid, FIO_EVENT_ON_READY);
}

/* Moves what the hooks left for the stream: output into its queue, read
 * bytes back into its window, the end of the WebSocket into END_STREAM.
 * Reactor, connection lock held. */
static void tunnel_sync(h2_conn_s *c, h2_stream_s *s, h2_tunnel_s *t) {
  fio_lock(&t->lock);
  h2_tchunk_s *ch = t->out_head;
  t->out_head = NULL;
  t->out_tail = &t->out_head;
  const size_t credit = t->uncredited;
  t->uncredited = 0;
  const int closed = t->out_closed;
  fio_unlock(&t->lock);
  while (ch) {
    h2_tchunk_s *next = ch->next;
    if (!stream_live(s) || s->out_eof)
      free(ch);
    else
      out_push(s, ch->data, ch->len, tchunk_free, 0);
    ch = next;
  }
  if (!stream_live(s))
    return;
  if (credit)
    nghttp2_session_consume_stream(c->session, s->id, credit);
  if (closed)
    s->out_eof = 1;
  if (s->deferred && (s->out_eof || atomic_load(&s->out_bytes)))
    stream_touch(s);
  h2_kick(c, 1);
}

static void tunnel_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  h2_tunnel_s *t = udata;
  atomic_store(&t->task_due, 0);
  if (pr->on_close == h2_on_close) {
    h2_conn_s *c = (h2_conn_s *)pr;
    LOCK(c);
    fio_lock(&slots_lock);
    h2_stream_s *s = slot_get(t->handle);
    fio_unlock(&slots_lock);
    if (s && s->c == c && s->tunnel == t)
      tunnel_sync(c, s, t);
    UNLOCK(c);
  }
  tunnel_unref(t);
  (void)uuid;
}

static void tunnel_task_lost(intptr_t uuid, void *udata) {
  tunnel_unref(udata);
  (void)uuid;
}

/* Any thread, no lock of the connection or the stream held. */
static void tunnel_schedule(h2_tunnel_s *t) {
  if (atomic_exchange(&t->task_due, 1))
    return;
  atomic_fetch_add(&t->refs, 1);
  fio_defer_io_task(t->conn_uuid, .type = FIO_PR_LOCK_TASK,
                    .task = tunnel_task, .udata = t,
                    .fallback = tunnel_task_lost);
  if (!fjl_on_reactor())
    fjl_wake();
}

static ssize_t tunnel_read(intptr_t uuid, void *udata, void *buf,
                           size_t count) {
  h2_tunnel_s *t = udata;
  fio_lock(&t->lock);
  size_t n = t->in_len - t->in_off;
  if (!n) {
    const int gone = t->gone, eof = t->in_eof;
    fio_unlock(&t->lock);
    errno = gone ? ECONNRESET : eof ? 0 : EWOULDBLOCK;
    return (!gone && eof) ? 0 : -1;
  }
  if (n > count)
    n = count;
  memcpy(buf, t->in + t->in_off, n);
  t->in_off += n;
  if (t->in_off == t->in_len)
    t->in_off = t->in_len = 0;
  t->uncredited += n;
  /* the next DATA frame gives the window back; a client that has none left
   * to send one is helped by a task */
  const int due = !t->gone && t->uncredited >= t->credit_at;
  /* the last bytes of a stream that ended: a reader that stops after a short
   * read must come back to find the end */
  const int last = !t->in_len && (t->gone || t->in_eof);
  fio_unlock(&t->lock);
  if (due)
    tunnel_schedule(t);
  if (last)
    fio_force_event(uuid, FIO_EVENT_ON_DATA);
  return (ssize_t)n;
  (void)uuid;
}

static ssize_t tunnel_write(intptr_t uuid, void *udata, const void *buf,
                            size_t count) {
  h2_tunnel_s *t = udata;
  fio_lock(&t->lock);
  if (t->gone) {
    fio_unlock(&t->lock);
    errno = ECONNRESET;
    return -1;
  }
  if (t->out_bytes >= H2_TUNNEL_HIGH) {
    t->want_ready = 1;
    fio_unlock(&t->lock);
    errno = EWOULDBLOCK;
    return -1;
  }
  fio_unlock(&t->lock);
  /* whole or not at all: facil.io reads a partly taken packet behind a long
   * queue as a peer that stopped reading and drops it */
  const size_t n = count;
  h2_tchunk_s *ch = malloc(sizeof(*ch) + n);
  if (!ch) {
    errno = ENOMEM;
    return -1;
  }
  ch->next = NULL;
  ch->len = n;
  memcpy(ch->data, buf, n);
  fio_lock(&t->lock);
  *t->out_tail = ch;
  t->out_tail = &ch->next;
  t->out_bytes += n;
  fio_unlock(&t->lock);
  tunnel_schedule(t);
  return (ssize_t)n;
  (void)uuid;
}

static ssize_t tunnel_flush(intptr_t uuid, void *udata) {
  return 0;
  (void)uuid;
  (void)udata;
}

static ssize_t tunnel_before_close(intptr_t uuid, void *udata) {
  return 0;
  (void)uuid;
  (void)udata;
}

/* The WebSocket's uuid closed: what it wrote is sent, then the stream ends. */
static void tunnel_cleanup(void *udata) {
  h2_tunnel_s *t = udata;
  fio_lock(&t->lock);
  t->out_closed = 1;
  t->ws_uuid = -1;
  const int live = !t->gone;
  fio_unlock(&t->lock);
  if (live)
    tunnel_schedule(t);
  tunnel_unref(t);
}

static fio_rw_hook_s TUNNEL_HOOKS = {
    .read = tunnel_read,
    .write = tunnel_write,
    .flush = tunnel_flush,
    .before_close = tunnel_before_close,
    .cleanup = tunnel_cleanup,
};

/* The descriptor a WebSocket's uuid is numbered by. Nothing is sent to it
 * and facil.io never polls it (fio_unpolled_set). */
static int tunnel_fd(void) {
  const int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
  if (fd >= 0)
    fcntl(fd, F_SETFD, FD_CLOEXEC);
  return fd;
}

static void stream_unlink(h2_stream_s *s) {
  s->prev->next = s->next;
  s->next->prev = s->prev;
  s->next = s->prev = s;
}

static void stream_free(h2_stream_s *s) {
  slot_release(s);
  stream_unlink(s);
  out_clear(s);
  if (s->body.mode == HTTP1_BODY_MALLOC)
    free(s->body.data);
  tunnel_detach(s);
  fiobj_free(s->authority);
  fiobj_free(s->protocol);
  s->h.status = 0;
  http_s_destroy(&s->h, 0);
  free(s);
}

static void stream_drop(h2_stream_s *s) {
  if (--s->holds == 0)
    stream_free(s);
}

/* The peer can no longer be reached on this stream. */
static void stream_dead(h2_stream_s *s) {
  s->ng_open = 0;
  slot_release(s);
  body_abort(s);
  out_clear(s);
  tunnel_detach(s);
  if (s->on_gone) {
    void (*cb)(void *) = s->on_gone;
    s->on_gone = NULL;
    cb(s->gone_udata);
  }
  if (s->drain_cb) {
    void (*cb)(intptr_t, void *) = s->drain_cb;
    s->drain_cb = NULL;
    cb(-1, s->drain_udata);
  }
}

static inline int stream_live(h2_stream_s *s) {
  return s->ng_open && !s->c->dead;
}

static void stream_touch(h2_stream_s *s) {
  if (s->touched)
    return;
  s->touched = 1;
  s->holds++;
  s->touch_next = s->c->touch_head;
  s->c->touch_head = s;
}

static void stream_ready(h2_stream_s *s) {
  h2_conn_s *c = s->c;
  s->holds++;
  s->ready_next = NULL;
  *c->ready_tail = s;
  c->ready_tail = &s->ready_next;
}

/* ---- response headers ---- */

typedef struct {
  nghttp2_nv *nv;
  size_t n, cap;
  char arena[512];
  size_t alen;
  FIOBJ name;
} h2_nvbuf_s;

static _Thread_local h2_nvbuf_s nvb;

static char *arena_put(const char *p, size_t n) {
  if (nvb.alen + n > sizeof(nvb.arena))
    return NULL;
  char *d = nvb.arena + nvb.alen;
  memcpy(d, p, n);
  nvb.alen += n;
  return d;
}

static void nv_push(const char *name, size_t nlen, const char *val,
                    size_t vlen) {
  if (nvb.n == nvb.cap) {
    size_t cap = nvb.cap ? nvb.cap * 2 : 32;
    nghttp2_nv *n = realloc(nvb.nv, cap * sizeof(*n));
    if (!n)
      return;
    nvb.nv = n;
    nvb.cap = cap;
  }
  nvb.nv[nvb.n++] = (nghttp2_nv){.name = (uint8_t *)name,
                                 .value = (uint8_t *)val,
                                 .namelen = nlen,
                                 .valuelen = vlen,
                                 .flags = NGHTTP2_NV_FLAG_NONE};
}

/* Fields that describe an HTTP/1.1 connection have no place in HTTP/2. */
static int connection_field(const char *n, size_t len) {
  switch (len) {
  case 7:
    return !memcmp(n, "upgrade", 7);
  case 10:
    return !memcmp(n, "connection", 10) || !memcmp(n, "keep-alive", 10);
  case 16:
    return !memcmp(n, "proxy-connection", 16);
  case 17:
    return !memcmp(n, "transfer-encoding", 17);
  }
  return 0;
}

static int nv_each(FIOBJ o, void *arg) {
  if (!o)
    return 0;
  if (fiobj_hash_key_in_loop())
    nvb.name = fiobj_hash_key_in_loop();
  if (FIOBJ_TYPE_IS(o, FIOBJ_T_ARRAY)) {
    fiobj_each1(o, 0, nv_each, arg);
    return 0;
  }
  fio_str_info_s name = fiobj_obj2cstr(nvb.name);
  fio_str_info_s val = fiobj_obj2cstr(o);
  if (!name.len || !val.data)
    return 0;
  for (size_t i = 0; i < name.len; i++) {
    if (name.data[i] >= 'A' && name.data[i] <= 'Z') {
      char *low = arena_put(name.data, name.len);
      if (!low)
        return 0;
      for (size_t k = 0; k < name.len; k++)
        if (low[k] >= 'A' && low[k] <= 'Z')
          low[k] |= 32;
      name.data = low;
      break;
    }
  }
  if (connection_field(name.data, name.len))
    return 0;
  if (!FIOBJ_TYPE_IS(o, FIOBJ_T_STRING) &&
      !(val.data = arena_put(val.data, val.len)))
    return 0;
  nv_push(name.data, name.len, val.data, val.len);
  return 0;
}

static ssize_t h2_read_cb(nghttp2_session *session, int32_t stream_id,
                          uint8_t *buf, size_t length, uint32_t *data_flags,
                          nghttp2_data_source *source, void *user_data) {
  h2_stream_s *s = source->ptr;
  const size_t avail =
      s->file_fd >= 0 ? s->file_left : atomic_load(&s->out_bytes);
  if (!avail) {
    if (s->out_eof) {
      *data_flags |= NGHTTP2_DATA_FLAG_EOF;
      return 0;
    }
    s->deferred = 1;
    return NGHTTP2_ERR_DEFERRED;
  }
  const size_t n = avail < length ? avail : length;
  *data_flags |= NGHTTP2_DATA_FLAG_NO_COPY;
  if (n == avail && s->out_eof)
    *data_flags |= NGHTTP2_DATA_FLAG_EOF;
  return (ssize_t)n;
  (void)session;
  (void)stream_id;
  (void)buf;
  (void)user_data;
}

/* Submits the response head of `s` as it stands in its handle. */
static void h2_submit(h2_stream_s *s, int with_body) {
  h2_conn_s *c = s->c;
  s->responded = 1;
  if (s->tunnel && !s->ws_open) {
    /* answered as a plain request: what the client sends is dropped */
    tunnel_detach(s);
    s->body.discard = 1;
  }
  if (!stream_live(s))
    return;
  uintptr_t status = s->h.status;
  if (status < 200 || status > 999)
    status = 500;
  nvb.n = 0;
  nvb.alen = 0;
  char st[3] = {(char)('0' + status / 100), (char)('0' + status / 10 % 10),
                (char)('0' + status % 10)};
  nv_push(":status", 7, arena_put(st, 3), 3);
  fiobj_each1(s->h.private_data.out_headers, 0, nv_each, NULL);
  nghttp2_data_provider prd = {.source = {.ptr = s},
                               .read_callback = h2_read_cb};
  if (nghttp2_submit_response(c->session, s->id, nvb.nv, nvb.n,
                              with_body ? &prd : NULL))
    nghttp2_submit_rst_stream(c->session, NGHTTP2_FLAG_NONE, s->id,
                              NGHTTP2_INTERNAL_ERROR);
  if (!s->rx_done)
    s->rst_after = 1;
}

/* The application is done with the handle of `s`. */
static void h2_handle_done(h2_stream_s *s) {
  h2_conn_s *c = s->c;
  s->h.status = 0;
  http_s_destroy(&s->h, 0);
  s->h.status = 200; /* reads as an invalid handle from here on */
  if (s->app) {
    s->app = 0;
    s->paused = 0;
    c->napp--;
    stream_drop(s);
  }
  h2_kick(c, 0);
}

/* ---- the vtable: what http_send_body and friends do for a stream ---- */

static int h2_send_body_nocopy(http_s *h, void *data, uintptr_t length,
                               void (*dealloc)(void *), int gather) {
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  LOCK(c);
  int body = 0;
  if (stream_live(s) && !s->is_head && length)
    body = !out_push(s, data, length, dealloc, 0);
  else if (dealloc)
    dealloc(data);
  s->out_eof = 1;
  h2_submit(s, body);
  h2_handle_done(s);
  UNLOCK(c);
  return 0;
  (void)gather;
}

static int h2_send_body(http_s *h, void *data, uintptr_t length) {
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  LOCK(c);
  int body = 0;
  if (stream_live(s) && !s->is_head && length)
    body = !out_push(s, data, length, NULL, 1);
  s->out_eof = 1;
  h2_submit(s, body);
  h2_handle_done(s);
  UNLOCK(c);
  return 0;
}

static int h2_sendfile(http_s *h, int fd, uintptr_t length, uintptr_t offset) {
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  LOCK(c);
  int body = 0;
  if (stream_live(s) && !s->is_head && length) {
    s->file_fd = fd;
    s->file_off = offset;
    s->file_left = length;
    body = 1;
  } else {
    close(fd);
  }
  s->out_eof = 1;
  h2_submit(s, body);
  h2_handle_done(s);
  UNLOCK(c);
  return 0;
}

static void h2_finish(http_s *h) {
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  LOCK(c);
  s->out_eof = 1;
  h2_submit(s, 0);
  h2_handle_done(s);
  UNLOCK(c);
}

static int h2_push_data(http_s *h, void *data, uintptr_t length,
                        FIOBJ mime_type) {
  return -1;
  (void)h;
  (void)data;
  (void)length;
  (void)mime_type;
}

static int h2_push_file(http_s *h, FIOBJ filename, FIOBJ mime_type) {
  return -1;
  (void)h;
  (void)filename;
  (void)mime_type;
}

static void h2_on_pause(http_s *h, http_fio_protocol_s *pr) {
  h2s(h)->paused = 1;
  (void)pr;
}

/* `h` may already be gone here: the resumed task answered it. */
static void h2_on_resume(http_s *h, http_fio_protocol_s *pr) {
  (void)h;
  (void)pr;
}

static intptr_t h2_hijack(http_s *h, fio_str_info_s *leftover) {
  return -1;
  (void)h;
  (void)leftover;
}

/* Accepts the WebSocket of an extended CONNECT (RFC 8441): a 200 response,
 * then the stream carries WebSocket frames in both directions. */
static int h2_http2websocket(http_s *h, websocket_settings_s *args) {
  static uint64_t sec_version, sec_ext;
  if (!sec_version) {
    sec_ext = fiobj_hash_string("sec-websocket-extensions", 24);
    sec_version = fiobj_hash_string("sec-websocket-version", 21);
  }
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  size_t status = 400;
  intptr_t uuid = -1;
  LOCK(c);
  h2_tunnel_s *t = s->tunnel;
  if (!t || s->ws_open || !stream_live(s))
    goto refuse;
  FIOBJ v = fiobj_hash_get2(h->headers, sec_version);
  if (!v)
    goto refuse;
  fio_str_info_s ver = fiobj_obj2cstr(v);
  if (ver.len != 2 || ver.data[0] != '1' || ver.data[1] != '3')
    goto refuse;
  status = 503;
  const intptr_t handle = h2_handle(h);
  const int fd = handle < 0 ? -1 : tunnel_fd();
  if (fd < 0)
    goto refuse;
  uuid = fio_fd2uuid(fd);
  if (uuid == -1) {
    close(fd);
    goto refuse;
  }
  fio_unpolled_set(uuid);
  http_settings_s *settings = c->p.settings;
  t->handle = handle;
  t->conn_uuid = c->p.uuid;
  t->ws_uuid = uuid;
  atomic_fetch_add(&t->refs, 1);
  if (fio_rw_hook_set(uuid, &TUNNEL_HOOKS, t)) {
    t->ws_uuid = -1;
    tunnel_unref(t);
    goto refuse;
  }
  if (c->o.adopt && c->o.adopt(uuid, settings))
    goto refuse;
  /* the same choice as for an HTTP/1.1 upgrade: no context takeover */
  int deflate = 0;
  if (websocket_deflate_enabled()) {
    FIOBJ offer = fiobj_hash_get2(h->headers, sec_ext);
    if (offer && FIOBJ_TYPE_IS(offer, FIOBJ_T_ARRAY))
      offer = fiobj_ary_index(offer, 0);
    if (offer) {
      fio_str_info_s o = fiobj_obj2cstr(offer);
      for (size_t i = 0; !deflate && i + 18 <= o.len; ++i)
        deflate = !strncasecmp(o.data + i, "permessage-deflate", 18);
    }
    if (deflate)
      http_set_header2(
          h, (fio_str_info_s){.data = "sec-websocket-extensions", .len = 24},
          (fio_str_info_s){.data = "permessage-deflate; "
                                   "server_no_context_takeover; "
                                   "client_no_context_takeover",
                           .len = 74});
  }
  s->ws_open = 1;
  h->status = 200;
  h2_submit(s, 1);
  h2_handle_done(s);
  atomic_fetch_add(&st_websockets, 1);
  UNLOCK(c);
  websocket_attach2(uuid, settings, args, NULL, 0, deflate);
  return 0;
refuse:
  UNLOCK(c);
  if (uuid != -1)
    fio_force_close(uuid);
  http_send_error(h, status);
  if (args->on_close)
    args->on_close(0, args->udata);
  return -1;
}

static int h2_upgrade2sse(http_s *h, http_sse_s *sse) {
  http_send_error(h, 400);
  if (sse->on_close)
    sse->on_close(sse);
  return -1;
}

static int h2_sse_write(http_sse_s *sse, FIOBJ str) {
  fiobj_free(str);
  return -1;
  (void)sse;
}

static int h2_sse_close(http_sse_s *sse) {
  return -1;
  (void)sse;
}

static struct http_vtable_s H2_VTABLE = {
    .http_send_body = h2_send_body,
    .http_sendfile = h2_sendfile,
    .http_finish = h2_finish,
    .http_push_data = h2_push_data,
    .http_push_file = h2_push_file,
    .http_on_pause = h2_on_pause,
    .http_on_resume = h2_on_resume,
    .http_hijack = h2_hijack,
    .http2websocket = h2_http2websocket,
    .http_upgrade2sse = h2_upgrade2sse,
    .http_sse_write = h2_sse_write,
    .http_sse_close = h2_sse_close,
    .http_send_body_nocopy = h2_send_body_nocopy,
};

/* ---- output ---- */

/* Queues the collected frames; h2_pump flushes the socket once at its end. */
static void obuf_flush(h2_conn_s *c) {
  if (!c->olen)
    return;
  void *b = c->obuf;
  const size_t n = c->olen;
  c->obuf = NULL;
  c->olen = c->ocap = 0;
  fio_write_framed(c->p.uuid,
                   (fio_write_framed_args_s){.buffer = b,
                                             .length = n,
                                             .dealloc = free,
                                             .mode = FIO_WRITE_CORK},
                   NULL);
}

static int obuf_room(h2_conn_s *c, size_t need) {
  if (c->obuf && c->ocap - c->olen >= need)
    return 0;
  obuf_flush(c);
  free(c->obuf);
  c->ocap = need > H2_OBUF ? need : H2_OBUF;
  c->olen = 0;
  c->obuf = malloc(c->ocap);
  return c->obuf ? 0 : -1;
}

static int h2_send_data_cb(nghttp2_session *session, nghttp2_frame *frame,
                           const uint8_t *framehd, size_t length,
                           nghttp2_data_source *source, void *user_data) {
  h2_conn_s *c = user_data;
  h2_stream_s *s = source->ptr;
  if (fio_pending_bytes(c->p.uuid) + c->olen > H2_SOCK_HIGH) {
    c->blocked = 1;
    return NGHTTP2_ERR_WOULDBLOCK;
  }
  if (frame->data.padlen)
    return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
  if (c->nocopy && s->file_fd < 0 && s->out_head &&
      s->out_head->len - s->out_off >= H2_NOCOPY_MIN &&
      length >= H2_NOCOPY_MIN) {
    /* the frame header, then pieces of the queued buffers themselves */
    obuf_flush(c);
    const char *hd = (const char *)framehd;
    size_t left = length;
    while (left) {
      h2_chunk_s *ch = s->out_head;
      if (!ch)
        return NGHTTP2_ERR_CALLBACK_FAILURE;
      size_t k = ch->len - s->out_off;
      if (k > left)
        k = left;
      atomic_fetch_add(&ch->refs, 1);
      fio_write_framed(
          c->p.uuid,
          (fio_write_framed_args_s){
              .buffer = ch,
              .offset = (uintptr_t)(ch->data + s->out_off) - (uintptr_t)ch,
              .length = k,
              .dealloc = chunk_free,
              .pre = hd,
              .pre_len = hd ? 9 : 0,
              .mode = FIO_WRITE_CORK},
          NULL);
      hd = NULL;
      left -= k;
      s->out_off += k;
      if (s->out_off == ch->len) {
        s->out_head = ch->next;
        if (!s->out_head)
          s->out_tail = &s->out_head;
        s->out_off = 0;
        chunk_free(ch);
      }
    }
    atomic_fetch_sub(&c->queued, length);
    const size_t now = atomic_fetch_sub(&s->out_bytes, length) - length;
    if (s->drain_cb && now <= s->drain_low) {
      void (*cb)(intptr_t, void *) = s->drain_cb;
      s->drain_cb = NULL;
      cb(s->handle, s->drain_udata);
    }
    if (s->tunnel)
      tunnel_sent(s->tunnel, length);
    return 0;
  }
  if (obuf_room(c, 9 + length))
    return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
  uint8_t *d = c->obuf + c->olen;
  memcpy(d, framehd, 9);
  d += 9;
  if (s->file_fd >= 0) {
    size_t got = 0;
    while (got < length) {
      ssize_t r = pread(s->file_fd, d + got, length - got,
                        (off_t)(s->file_off + got));
      if (r < 0 && errno == EINTR)
        continue;
      if (r <= 0)
        return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
      got += (size_t)r;
    }
    s->file_off += length;
    s->file_left -= length;
  } else {
    size_t left = length;
    while (left) {
      h2_chunk_s *ch = s->out_head;
      if (!ch)
        return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
      size_t k = ch->len - s->out_off;
      if (k > left)
        k = left;
      memcpy(d, ch->data + s->out_off, k);
      d += k;
      left -= k;
      s->out_off += k;
      if (s->out_off == ch->len) {
        s->out_head = ch->next;
        if (!s->out_head)
          s->out_tail = &s->out_head;
        s->out_off = 0;
        chunk_free(ch);
      }
    }
    atomic_fetch_sub(&c->queued, length);
    const size_t now = atomic_fetch_sub(&s->out_bytes, length) - length;
    if (s->drain_cb && now <= s->drain_low) {
      void (*cb)(intptr_t, void *) = s->drain_cb;
      s->drain_cb = NULL;
      cb(s->handle, s->drain_udata);
    }
    if (s->tunnel)
      tunnel_sent(s->tunnel, length);
  }
  c->olen += 9 + length;
  return 0;
  (void)session;
}

static void touch_run(h2_conn_s *c) {
  h2_stream_s *s;
  while ((s = c->touch_head)) {
    c->touch_head = s->touch_next;
    s->touched = 0;
    if (s->ng_open && s->abort_req) {
      s->abort_req = 0;
      nghttp2_submit_rst_stream(c->session, NGHTTP2_FLAG_NONE, s->id,
                                NGHTTP2_INTERNAL_ERROR);
    } else if (s->ng_open && s->deferred &&
               (s->out_eof || atomic_load(&s->out_bytes))) {
      s->deferred = 0;
      nghttp2_session_resume_data(c->session, s->id);
    }
    stream_drop(s);
  }
}

static void h2_pump(h2_conn_s *c) {
  if (c->in_ng || c->dead) {
    c->want_pump = 1;
    return;
  }
  c->want_pump = 0;
  touch_run(c);
  for (;;) {
    c->in_ng = 1;
    for (;;) {
      if (fio_pending_bytes(c->p.uuid) + c->olen > H2_SOCK_HIGH) {
        c->blocked = 1;
        break;
      }
      const uint8_t *data;
      const ssize_t n = nghttp2_session_mem_send(c->session, &data);
      if (n <= 0)
        break;
      if (obuf_room(c, (size_t)n))
        break;
      memcpy(c->obuf + c->olen, data, (size_t)n);
      c->olen += (size_t)n;
    }
    c->in_ng = 0;
    obuf_flush(c);
    fio_flush_or_schedule(c->p.uuid);
    /* held back by the queue, and the socket has taken it meanwhile: go on */
    if (!c->blocked || fio_pending_bytes(c->p.uuid) > H2_SOCK_HIGH / 4)
      break;
    c->blocked = 0;
  }
}

static void pump_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h2_on_close)
    return;
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  atomic_store(&c->pump_due, 0);
  h2_pump(c);
  h2_maybe_close(c);
  UNLOCK(c);
  (void)uuid;
  (void)udata;
}

static void task_lost(intptr_t uuid, void *udata) {
  (void)uuid;
  (void)udata;
}

/* Gets queued frames written: at the end of the running callback, in a task
 * of its own, or (`now`, on the reactor) at once. Connection lock held. */
static void h2_kick(h2_conn_s *c, int now) {
  if (c->dead)
    return;
  const int reactor = fjl_on_reactor();
  if (reactor && (c->in_ng || c->dispatching)) {
    c->want_pump = 1;
    return;
  }
  if (reactor && now) {
    h2_pump(c);
    h2_maybe_close(c);
    return;
  }
  if (!atomic_exchange(&c->pump_due, 1))
    fio_defer_io_task(c->p.uuid, .type = FIO_PR_LOCK_TASK, .task = pump_task,
                      .fallback = task_lost);
  if (!reactor)
    fjl_wake();
}

static void h2_maybe_close(h2_conn_s *c) {
  if (c->dead || c->closing || nghttp2_session_want_read(c->session) ||
      nghttp2_session_want_write(c->session))
    return;
  c->closing = 1;
  fio_close(c->p.uuid);
}

/* Ends the connection with a GOAWAY built here, for when the session cannot
 * be trusted to write one. */
static void h2_abort(h2_conn_s *c, uint32_t code) {
  if (c->closing || c->dead)
    return;
  c->closing = 1;
  if (code == NGHTTP2_ENHANCE_YOUR_CALM)
    atomic_fetch_add(&st_abuse, 1);
  obuf_flush(c);
  const uint32_t last =
      (uint32_t)nghttp2_session_get_last_proc_stream_id(c->session);
  uint8_t f[17] = {0, 0, 8, NGHTTP2_GOAWAY, 0, 0, 0, 0, 0,
                   (uint8_t)(last >> 24), (uint8_t)(last >> 16),
                   (uint8_t)(last >> 8), (uint8_t)last,
                   (uint8_t)(code >> 24), (uint8_t)(code >> 16),
                   (uint8_t)(code >> 8), (uint8_t)code};
  fio_write(c->p.uuid, f, sizeof(f));
  atomic_fetch_add(&st_goaway, 1);
  fio_close(c->p.uuid);
}

/* ---- input guard ---- */

static int bucket_take(h2_bucket_s *b) {
  const struct timespec now = fio_last_tick();
  const double dt = (double)(now.tv_sec - b->last.tv_sec) +
                    (double)(now.tv_nsec - b->last.tv_nsec) * 1e-9;
  if (dt > 0) {
    b->tokens += dt * b->rate;
    if (b->tokens > b->burst)
      b->tokens = b->burst;
    b->last = now;
  }
  if (b->tokens < 1)
    return -1;
  b->tokens -= 1;
  return 0;
}

/* Hands nghttp2 the scanned input up to `upto`, so its stream table is
 * current for the frame the guard looks at next. */
static void h2_sync(h2_conn_s *c, size_t upto) {
  if (upto <= c->in_fed || c->in_err || c->abuse)
    return;
  c->in_ng = 1;
  const ssize_t rv =
      nghttp2_session_mem_recv(c->session, c->in_base + c->in_fed,
                               upto - c->in_fed);
  c->in_ng = 0;
  c->in_fed = upto;
  if (rv == NGHTTP2_ERR_FLOODED)
    c->abuse = H2_ABUSE;
  else if (rv < 0)
    c->in_err = 1;
}

static void guard_sent_reset(h2_conn_s *c, uint32_t sid) {
  h2_guard_s *g = &c->guard;
  const time_t now = fio_last_tick().tv_sec;
  const uint8_t i = g->recent_pos++ % H2_RECENT;
  if (g->recent[i].sid && now - g->recent[i].at < H2_RECENT_SECS)
    g->lenient_until = now + H2_RECENT_SECS;
  g->recent[i].sid = sid;
  g->recent[i].at = now;
  if (g->open_sid == sid)
    g->open_sid = 0;
}

/* True when the client itself ended stream `sid` (or skipped it) and so may
 * not send on it any more. nghttp2 forgets closed streams. */
static int guard_closed(h2_conn_s *c, uint32_t sid, size_t frame_start) {
  h2_guard_s *g = &c->guard;
  if (sid == g->open_sid)
    return 0;
  h2_sync(c, frame_start);
  if (c->in_err || c->abuse)
    return 0;
  if (nghttp2_session_find_stream(c->session, (int32_t)sid)) {
    g->open_sid = sid;
    return 0;
  }
  if (fio_last_tick().tv_sec < g->lenient_until)
    return 0;
  for (int i = 0; i < H2_RECENT; i++)
    if (g->recent[i].sid == sid)
      return 0;
  return 1;
}

/* Reads every frame header before nghttp2 does. It counts the frames that
 * cost a server more than they cost the sender (resets, pings, settings,
 * priorities, empty frames, header continuations) and refuses frames on
 * streams the client closed. Returns 0 or the error to end the connection with. */
static uint32_t guard_scan(h2_conn_s *c, const uint8_t *p0, size_t n0) {
  h2_guard_s *g = &c->guard;
  const uint8_t *p = p0;
  size_t n = n0;
  size_t start = 0;
  while (n) {
    if (g->preface_left) {
      const size_t k = n < g->preface_left ? n : g->preface_left;
      g->preface_left -= (uint8_t)k;
      p += k;
      n -= k;
      continue;
    }
    if (g->cap_left) {
      g->cap[4 - g->cap_left] = *p;
      g->cap_left--;
      g->skip--;
      p++;
      n--;
      if (!g->cap_left &&
          (((uint32_t)g->cap[0] << 24 | (uint32_t)g->cap[1] << 16 |
            (uint32_t)g->cap[2] << 8 | g->cap[3]) &
           0x7fffffff) == g->cap_sid)
        return NGHTTP2_PROTOCOL_ERROR;
      continue;
    }
    if (g->skip) {
      const size_t k = n < g->skip ? n : g->skip;
      g->skip -= (uint32_t)k;
      p += k;
      n -= k;
      continue;
    }
    if (!g->nhdr)
      start = (size_t)(p - p0);
    const size_t k = n < (size_t)(9 - g->nhdr) ? n : (size_t)(9 - g->nhdr);
    memcpy(g->hdr + g->nhdr, p, k);
    g->nhdr += (uint8_t)k;
    p += k;
    n -= k;
    if (g->nhdr < 9)
      break;
    g->nhdr = 0;
    const uint32_t len = ((uint32_t)g->hdr[0] << 16) |
                         ((uint32_t)g->hdr[1] << 8) | g->hdr[2];
    const uint8_t type = g->hdr[3], flags = g->hdr[4];
    const uint32_t sid = ((uint32_t)g->hdr[5] << 24 | (uint32_t)g->hdr[6] << 16 |
                          (uint32_t)g->hdr[7] << 8 | g->hdr[8]) &
                         0x7fffffff;
    g->skip = len;
    int spent = 0;
    switch (type) {
    case NGHTTP2_DATA:
      if (!len && !(flags & NGHTTP2_FLAG_END_STREAM))
        spent = bucket_take(&g->ctl);
      if ((sid & 1) && sid <= g->max_sid && guard_closed(c, sid, start))
        return NGHTTP2_STREAM_CLOSED;
      break;
    case NGHTTP2_HEADERS:
      g->conts = 0;
      g->block_bytes = len;
      if (g->block_bytes > c->hdr_hard)
        return NGHTTP2_ENHANCE_YOUR_CALM;
      if (!(sid & 1))
        break;
      if (sid > g->max_sid)
        g->max_sid = sid;
      else if (guard_closed(c, sid, start))
        return sid == g->max_sid ? NGHTTP2_STREAM_CLOSED
                                 : NGHTTP2_PROTOCOL_ERROR;
      break;
    case NGHTTP2_CONTINUATION:
      g->block_bytes += len;
      if (++g->conts > H2_MAX_CONTINUATIONS || g->block_bytes > c->hdr_hard)
        return NGHTTP2_ENHANCE_YOUR_CALM;
      break;
    case NGHTTP2_RST_STREAM:
      spent = bucket_take(&g->rst);
      if (sid == g->open_sid)
        g->open_sid = 0;
      break;
    case NGHTTP2_PING:
    case NGHTTP2_SETTINGS:
      if (!(flags & NGHTTP2_FLAG_ACK))
        spent = bucket_take(&g->ctl);
      break;
    case NGHTTP2_PRIORITY:
      spent = bucket_take(&g->ctl);
      if (!sid)
        return NGHTTP2_PROTOCOL_ERROR;
      if (len == 5) {
        g->cap_left = 4;
        g->cap_sid = sid;
      }
      break;
    case NGHTTP2_WINDOW_UPDATE:
    case NGHTTP2_GOAWAY:
    case NGHTTP2_PUSH_PROMISE:
      break;
    default:
      spent = bucket_take(&g->ctl);
    }
    if (spent)
      return NGHTTP2_ENHANCE_YOUR_CALM;
  }
  return 0;
}

/* ---- requests ---- */

static FIOBJ h2_version_str;
static uint64_t hash_host, hash_cookie, hash_expect;

static void h2_statics(void) {
  if (h2_version_str)
    return;
  hash_host = fiobj_hash_string("host", 4);
  hash_cookie = fiobj_hash_string("cookie", 6);
  hash_expect = fiobj_hash_string("expect", 6);
  h2_version_str = fiobj_str_new("HTTP/2", 6);
}

/* Answers a request that will not reach the handler. */
static void h2_reject(h2_stream_s *s, size_t status) {
  h2_conn_s *c = s->c;
  if (s->responded || s->app)
    return;
  body_abort(s);
  s->body.discard = 1;
  s->app = 1;
  s->holds++;
  c->napp++;
  if (!s->h.method)
    s->h.method = fiobj_str_new("GET", 3);
  http_send_error(&s->h, status);
}

static int h2_on_begin_headers_cb(nghttp2_session *session,
                                  const nghttp2_frame *frame, void *user_data) {
  h2_conn_s *c = user_data;
  if (frame->hd.type != NGHTTP2_HEADERS ||
      frame->headers.cat != NGHTTP2_HCAT_REQUEST)
    return 0;
  /* requests whose client reset them still run: they count here too */
  if (c->napp >= (size_t)c->o.max_concurrent_streams * 2 || c->goaway) {
    atomic_fetch_add(&st_refused, 1);
    nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, frame->hd.stream_id,
                              NGHTTP2_REFUSED_STREAM);
    return 0;
  }
  h2_stream_s *s = stream_new(c, frame->hd.stream_id);
  if (!s)
    return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE;
  nghttp2_session_set_stream_user_data(session, frame->hd.stream_id, s);
  return 0;
}

static int h2_on_header_cb(nghttp2_session *session, const nghttp2_frame *frame,
                           const uint8_t *name, size_t namelen,
                           const uint8_t *value, size_t valuelen,
                           uint8_t flags, void *user_data) {
  h2_conn_s *c = user_data;
  if (frame->hd.type != NGHTTP2_HEADERS)
    return 0;
  h2_stream_s *s =
      nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
  if (!s || s->head_done)
    return 0;
  s->hdr_bytes += namelen + valuelen + 32;
  s->hdr_count++;
  if (s->hdr_bytes > c->hdr_hard) {
    c->abuse = H2_ABUSE;
    return NGHTTP2_ERR_CALLBACK_FAILURE;
  }
  if (s->hdr_over)
    return 0;
  if (s->hdr_bytes > c->o.max_header_list_size ||
      s->hdr_count > HTTP_MAX_HEADER_COUNT) {
    s->hdr_over = 1;
    return 0;
  }
  http_s *h = &s->h;
  if (name[0] == ':') {
    if (namelen == 7 && !memcmp(name, ":method", 7)) {
      h->method = fiobj_str_new((const char *)value, valuelen);
    } else if (namelen == 5 && !memcmp(name, ":path", 5)) {
      const uint8_t *q = memchr(value, '?', valuelen);
      const size_t plen = q ? (size_t)(q - value) : valuelen;
      h->path = fiobj_str_new((const char *)value, plen);
      if (q)
        h->query = fiobj_str_new((const char *)q + 1, valuelen - plen - 1);
    } else if (namelen == 10 && !memcmp(name, ":authority", 10)) {
      s->authority = fiobj_str_new((const char *)value, valuelen);
    } else if (namelen == 9 && !memcmp(name, ":protocol", 9)) {
      s->protocol = fiobj_str_new((const char *)value, valuelen);
    }
    return 0;
  }
  if (namelen == 6 && !memcmp(name, "cookie", 6)) {
    /* cookie fields may be split in HTTP/2; handlers get one */
    FIOBJ old = fiobj_hash_get2(h->headers, hash_cookie);
    if (old && FIOBJ_TYPE_IS(old, FIOBJ_T_STRING)) {
      fiobj_str_write(old, "; ", 2);
      fiobj_str_write(old, (const char *)value, valuelen);
      return 0;
    }
  } else if (namelen == 14 && !memcmp(name, "content-length", 14) &&
             s->clen < 0) {
    int64_t v = 0;
    for (size_t i = 0; i < valuelen && v < (INT64_MAX - 9) / 10; i++)
      v = v * 10 + (value[i] - '0');
    s->clen = v;
  }
  FIOBJ sym = fiobj_str_new((const char *)name, namelen);
  set_header_add(h->headers, sym,
                 fiobj_str_new((const char *)value, valuelen));
  fiobj_free(sym);
  return 0;
  (void)flags;
}

static void h2_plan_body(h2_stream_s *s) {
  h2_conn_s *c = s->c;
  const http1_body_config_s *cfg = http1_body_config();
  if (!cfg) {
    s->body.plain = 1;
    s->body.delivered = 1;
    s->h.body = fiobj_data_newstr();
    return;
  }
  http1_body_plan_s plan = {.mode = HTTP1_BODY_MALLOC,
                            .mem_limit = cfg->mem_limit};
  if (cfg->on_headers)
    cfg->on_headers(&s->h, s->clen, &plan);
  if (plan.status) {
    s->body.delivered = 1;
    h2_reject(s, (size_t)plan.status);
    return;
  }
  s->body.udata = plan.udata;
  switch (plan.mode) {
  case HTTP1_BODY_EXTERN:
    s->body.mode = HTTP1_BODY_EXTERN;
    s->body.data = plan.dest;
    s->body.cap = s->clen > 0 ? (size_t)s->clen : 0;
    if (s->clen < 0 || !plan.dest) {
      h2_reject(s, 500);
      return;
    }
    break;
  case HTTP1_BODY_STREAM:
    s->body.mode = HTTP1_BODY_STREAM;
    if (!cfg->on_data) {
      h2_reject(s, 500);
      return;
    }
    break;
  default:
    s->body.mode = HTTP1_BODY_MALLOC;
  }
  FIOBJ expect = fiobj_hash_get2(s->h.headers, hash_expect);
  if (expect) {
    fio_str_info_s v = fiobj_obj2cstr(expect);
    if (v.len == 12 && !strncasecmp(v.data, "100-continue", 12)) {
      nghttp2_nv nv = {.name = (uint8_t *)":status",
                       .value = (uint8_t *)"100",
                       .namelen = 7,
                       .valuelen = 3};
      nghttp2_submit_headers(c->session, NGHTTP2_FLAG_NONE, s->id, NULL, &nv,
                             1, NULL);
    }
  }
}

static void h2_head_complete(h2_stream_s *s, int end) {
  h2_conn_s *c = s->c;
  http_s *h = &s->h;
  s->head_done = 1;
  if (s->authority) {
    FIOBJ host = fiobj_hash_get2(h->headers, hash_host);
    if (!host) {
      fiobj_hash_set(h->headers, HTTP_HEADER_HOST, s->authority);
      s->authority = FIOBJ_INVALID;
    } else {
      fio_str_info_s a = fiobj_obj2cstr(s->authority);
      fio_str_info_s b = fiobj_obj2cstr(host);
      if (FIOBJ_TYPE_IS(host, FIOBJ_T_ARRAY) || a.len != b.len ||
          strncasecmp(a.data, b.data, a.len))
        s->reject = 400;
    }
  }
  h->version = fiobj_dup(h2_version_str);
  if (!h->path)
    h->path = fiobj_str_new("/", 1);
  if (h->method) {
    fio_str_info_s m = fiobj_obj2cstr(h->method);
    s->is_head = m.len == 4 && !memcmp(m.data, "HEAD", 4);
  }
  s->rx_done = end != 0;
  int websocket = 0;
  if (s->hdr_over) {
    s->reject = 431;
  } else if (!h->method) {
    s->reject = 400;
  } else if (s->protocol) {
    /* an extended CONNECT: nghttp2 let it through because the server
     * announced SETTINGS_ENABLE_CONNECT_PROTOCOL */
    fio_str_info_s p = fiobj_obj2cstr(s->protocol);
    websocket = p.len == 9 && !strncasecmp(p.data, "websocket", 9);
    if (!websocket)
      s->reject = 501;
    else if (end)
      s->reject = 400;
  } else if (!end && s->clen > 0 &&
             (uint64_t)s->clen > c->p.settings->max_body_size) {
    s->reject = 413;
  }
  if (websocket && !s->reject && !(s->tunnel = tunnel_new(c)))
    s->reject = 503;
  if (s->reject) {
    s->body.delivered = 1;
    h2_reject(s, s->reject);
  } else if (websocket) {
    /* handlers see what an HTTP/1.1 client would have sent: a GET that
     * asks for an upgrade. The stream stays open for the frames. */
    fiobj_free(h->method);
    h->method = fiobj_str_new("GET", 3);
    fiobj_hash_set(h->headers, HTTP_HEADER_UPGRADE,
                   fiobj_dup(HTTP_HVALUE_WEBSOCKET));
    fiobj_hash_set(h->headers, HTTP_HEADER_CONNECTION,
                   fiobj_dup(HTTP_HVALUE_WS_UPGRADE));
    s->is_head = 0;
    s->body.delivered = 1;
    stream_ready(s);
  } else if (end) {
    s->body.delivered = 1;
    stream_ready(s);
  } else if (!s->clen) {
    s->body.delivered = 1;
  } else {
    h2_plan_body(s);
  }
}

static int h2_on_data_chunk_cb(nghttp2_session *session, uint8_t flags,
                               int32_t stream_id, const uint8_t *data,
                               size_t len, void *user_data) {
  h2_conn_s *c = user_data;
  nghttp2_session_consume_connection(session, len);
  h2_stream_s *s = nghttp2_session_get_stream_user_data(session, stream_id);
  if (s && s->tunnel) {
    /* the window opens again as the WebSocket reads */
    h2_tunnel_s *t = s->tunnel;
    if (tunnel_input(t, data, len)) {
      nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, stream_id,
                                NGHTTP2_INTERNAL_ERROR);
      return 0;
    }
    fio_lock(&t->lock);
    const size_t credit = t->uncredited;
    t->uncredited = 0;
    fio_unlock(&t->lock);
    if (credit)
      nghttp2_session_consume_stream(session, stream_id, credit);
    return 0;
  }
  if (!s || s->body.discard || s->responded) {
    nghttp2_session_consume_stream(session, stream_id, len);
    return 0;
  }
  if (s->body.len + len > c->p.settings->max_body_size) {
    nghttp2_session_consume_stream(session, stream_id, len);
    h2_reject(s, 413);
    return 0;
  }
  size_t credit = len;
  if (s->body.mode == HTTP1_BODY_NONE && !s->body.plain) {
    /* no body was planned (content-length: 0); nghttp2 refuses any byte */
  } else if (s->body.plain) {
    fiobj_data_write(s->h.body, (void *)data, len);
  } else if (s->body.mode == HTTP1_BODY_EXTERN) {
    if (s->body.len + len > s->body.cap) {
      nghttp2_session_consume_stream(session, stream_id, len);
      h2_reject(s, 400);
      return 0;
    }
    memcpy(s->body.data + s->body.len, data, len);
  } else if (s->body.mode == HTTP1_BODY_STREAM) {
    if (http1_body_config()->on_data(&s->h, s->body.udata, data, len))
      s->body.paused = 1;
    if (s->body.paused) {
      s->body.unacked += len;
      credit = 0;
    }
  } else {
    if (s->body.len + len > s->body.cap) {
      size_t cap = s->body.cap ? s->body.cap * 2 : 16384;
      while (cap < s->body.len + len)
        cap *= 2;
      uint8_t *grown = realloc(s->body.data, cap);
      if (!grown) {
        nghttp2_session_consume_stream(session, stream_id, len);
        h2_reject(s, 500);
        return 0;
      }
      s->body.data = grown;
      s->body.cap = cap;
    }
    memcpy(s->body.data + s->body.len, data, len);
  }
  s->body.len += len;
  if (credit)
    nghttp2_session_consume_stream(session, stream_id, credit);
  return 0;
  (void)flags;
}

static void h2_request_complete(h2_stream_s *s) {
  s->rx_done = 1;
  if (s->tunnel)
    tunnel_eof(s->tunnel);
  if (s->body.discard || s->responded || s->app)
    return;
  stream_ready(s);
}

static int h2_on_frame_recv_cb(nghttp2_session *session,
                               const nghttp2_frame *frame, void *user_data) {
  h2_stream_s *s;
  switch (frame->hd.type) {
  case NGHTTP2_HEADERS:
    s = nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
    if (!s)
      break;
    if (!s->head_done)
      h2_head_complete(s, frame->hd.flags & NGHTTP2_FLAG_END_STREAM);
    else if (frame->hd.flags & NGHTTP2_FLAG_END_STREAM)
      h2_request_complete(s);
    break;
  case NGHTTP2_DATA:
    if (!(frame->hd.flags & NGHTTP2_FLAG_END_STREAM))
      break;
    s = nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
    if (s)
      h2_request_complete(s);
    break;
  case NGHTTP2_RST_STREAM:
    atomic_fetch_add(&st_resets, 1);
    break;
  }
  return 0;
  (void)user_data;
}

static int h2_on_frame_send_cb(nghttp2_session *session,
                               const nghttp2_frame *frame, void *user_data) {
  if (frame->hd.type == NGHTTP2_GOAWAY) {
    atomic_fetch_add(&st_goaway, 1);
    return 0;
  }
  if (frame->hd.type == NGHTTP2_RST_STREAM) {
    guard_sent_reset(user_data, (uint32_t)frame->hd.stream_id);
    return 0;
  }
  if (!(frame->hd.flags & NGHTTP2_FLAG_END_STREAM) ||
      (frame->hd.type != NGHTTP2_DATA && frame->hd.type != NGHTTP2_HEADERS))
    return 0;
  h2_stream_s *s =
      nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
  /* the response is complete and the client is still sending: tell it to stop */
  if (s && s->rst_after && !s->rx_done)
    nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, frame->hd.stream_id,
                              NGHTTP2_NO_ERROR);
  return 0;
  (void)user_data;
}

static int h2_on_invalid_frame_cb(nghttp2_session *session,
                                  const nghttp2_frame *frame,
                                  int lib_error_code, void *user_data) {
  h2_conn_s *c = user_data;
  if (bucket_take(&c->guard.ctl))
    c->abuse = H2_ABUSE;
  return 0;
  (void)session;
  (void)frame;
  (void)lib_error_code;
}

static int h2_on_stream_close_cb(nghttp2_session *session, int32_t stream_id,
                                 uint32_t error_code, void *user_data) {
  h2_stream_s *s = nghttp2_session_get_stream_user_data(session, stream_id);
  if (!s)
    return 0;
  nghttp2_session_set_stream_user_data(session, stream_id, NULL);
  if (error_code)
    s->reset = 1;
  if (s->c->guard.open_sid == (uint32_t)stream_id)
    s->c->guard.open_sid = 0;
  stream_dead(s);
  stream_drop(s);
  return 0;
  (void)user_data;
}

/* Runs the handlers of the requests that became complete. The connection's
 * lock is held once on entry and released around each handler, so a handler
 * never waits on, or is waited on through, another connection's lock. */
static void h2_dispatch(h2_conn_s *c) {
  if (c->dispatching)
    return;
  c->dispatching = 1;
  h2_stream_s *s;
  while ((s = c->ready_head)) {
    c->ready_head = s->ready_next;
    if (!c->ready_head)
      c->ready_tail = &c->ready_head;
    if (stream_live(s) && !s->responded && !s->app) {
      s->app = 1;
      s->holds++;
      c->napp++;
      s->body.delivered = 1;
      atomic_fetch_add(&st_requests, 1);
      s->in_handler = 1;
      UNLOCK(c);
      http_on_request_handler______internal(&s->h, c->p.settings);
      LOCK(c);
      s->in_handler = 0;
      if (s->app && !s->paused)
        http_finish(&s->h);
      if (c->dead && s->app) {
        /* closed under the handler: a paused request is never resumed */
        s->app = 0;
        s->holds--;
      }
    }
    stream_drop(s);
  }
  c->dispatching = 0;
}

/* ---- the protocol ---- */

static void h2_input(h2_conn_s *c, const uint8_t *data, size_t len) {
  if (c->closing || c->dead)
    return;
  c->in_base = data;
  c->in_fed = 0;
  const uint32_t code = guard_scan(c, data, len);
  if (!code)
    h2_sync(c, len);
  c->in_base = NULL;
  if (c->abuse)
    h2_abort(c, NGHTTP2_ENHANCE_YOUR_CALM);
  else if (code)
    h2_abort(c, code);
  else if (c->in_err)
    h2_abort(c, NGHTTP2_PROTOCOL_ERROR);
}

static _Thread_local uint8_t *h2_scratch;

static void h2_on_data(intptr_t uuid, fio_protocol_s *pr) {
  h2_conn_s *c = (h2_conn_s *)pr;
  if (!h2_scratch && !(h2_scratch = malloc(H2_READ_BUF))) {
    fio_force_close(uuid);
    return;
  }
  LOCK(c);
  ssize_t n = 0;
  int rounds = 4;
  while (rounds-- && !c->closing &&
         (n = fio_read(uuid, h2_scratch, H2_READ_BUF)) > 0) {
    h2_input(c, h2_scratch, (size_t)n);
    if (n < H2_READ_BUF)
      break;
  }
  if (n == H2_READ_BUF && !c->closing)
    fio_force_event(uuid, FIO_EVENT_ON_DATA);
  h2_dispatch(c);
  h2_pump(c);
  h2_maybe_close(c);
  UNLOCK(c);
}

static void h2_on_ready(intptr_t uuid, fio_protocol_s *pr) {
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  c->blocked = 0;
  if (!c->in_ng && !c->dispatching) {
    h2_pump(c);
    h2_maybe_close(c);
  }
  UNLOCK(c);
  (void)uuid;
}

/* Runs after `timeout` seconds without bytes in either direction. */
static void h2_ping(intptr_t uuid, fio_protocol_s *pr) {
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  int busy = 0;
  for (h2_stream_s *s = c->streams.next; s != &c->streams && !busy; s = s->next)
    busy = s->app || (s->responded && s->ng_open && !s->out_eof);
  if (c->closing || c->dead) {
  } else if (busy && !c->blocked) {
    /* quiet because the handlers are: ask the client whether it is there */
    nghttp2_submit_ping(c->session, NGHTTP2_FLAG_NONE, NULL);
    fio_touch(uuid);
    h2_kick(c, 0);
  } else if (c->blocked) {
    fio_force_close(uuid);
  } else {
    nghttp2_session_terminate_session(c->session, NGHTTP2_NO_ERROR);
    h2_kick(c, 0);
  }
  UNLOCK(c);
}

static void h2_send_goaway(h2_conn_s *c) {
  if (c->goaway || c->dead || c->closing)
    return;
  c->goaway = 1;
  nghttp2_submit_goaway(c->session, NGHTTP2_FLAG_NONE,
                        nghttp2_session_get_last_proc_stream_id(c->session),
                        NGHTTP2_NO_ERROR, NULL, 0);
}

static uint8_t h2_on_shutdown(intptr_t uuid, fio_protocol_s *pr) {
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  h2_send_goaway(c);
  if (!c->in_ng && !c->dispatching)
    h2_pump(c);
  UNLOCK(c);
  return 0;
  (void)uuid;
}

static void h2_on_close(intptr_t uuid, fio_protocol_s *pr) {
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  c->dead = 1;
  c->ready_head = NULL;
  c->touch_head = NULL;
  while (c->streams.next != &c->streams) {
    h2_stream_s *s = c->streams.next;
    stream_dead(s);
    if (s->in_handler) {
      /* the dispatching thread frees it when the handler returns */
      stream_unlink(s);
      s->touched = 0;
      s->holds = 1 + (s->app != 0);
    } else {
      stream_free(s);
    }
  }
  nghttp2_session_del(c->session);
  c->session = NULL;
  free(c->obuf);
  c->obuf = NULL;
  UNLOCK(c);
  atomic_fetch_sub(&st_open, 1);
  conn_unref(c);
  (void)uuid;
}

static void goaway_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h2_on_close)
    return;
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  h2_send_goaway(c);
  h2_pump(c);
  h2_maybe_close(c);
  UNLOCK(c);
  (void)uuid;
  (void)udata;
}

void fjl_h2_goaway(intptr_t uuid) {
  fio_defer_io_task(uuid, .type = FIO_PR_LOCK_TASK, .task = goaway_task,
                    .fallback = task_lost);
}

size_t fjl_h2_queued(intptr_t uuid) {
  fio_protocol_s *pr = fio_protocol_try_lock(uuid, FIO_PR_LOCK_STATE);
  if (!pr)
    return 0;
  size_t q = 0;
  if (pr->on_close == h2_on_close)
    q = atomic_load(&((h2_conn_s *)pr)->queued);
  fio_protocol_unlock(pr, FIO_PR_LOCK_STATE);
  return q;
}

/* ---- sessions ---- */

/* Options that newer nghttp2 releases have, found in the loaded library. */
static void (*opt_reset_rate)(nghttp2_option *, uint64_t, uint64_t);
static void (*opt_max_continuations)(nghttp2_option *, size_t);
static nghttp2_session_callbacks *h2_callbacks;
static pthread_once_t h2_once = PTHREAD_ONCE_INIT;

static void h2_register(void);
static void h2_setup(void) {
  h2_statics();
  h2_register();
  Dl_info info;
  void *lib = NULL;
  if (dladdr((void *)nghttp2_version, &info) && info.dli_fname)
    lib = dlopen(info.dli_fname, RTLD_LAZY | RTLD_NOLOAD);
  if (lib) {
    opt_reset_rate = (void (*)(nghttp2_option *, uint64_t, uint64_t))dlsym(
        lib, "nghttp2_option_set_stream_reset_rate_limit");
    opt_max_continuations = (void (*)(nghttp2_option *, size_t))dlsym(
        lib, "nghttp2_option_set_max_continuations");
  }
  nghttp2_session_callbacks_new(&h2_callbacks);
  nghttp2_session_callbacks_set_on_begin_headers_callback(
      h2_callbacks, h2_on_begin_headers_cb);
  nghttp2_session_callbacks_set_on_header_callback(h2_callbacks,
                                                   h2_on_header_cb);
  nghttp2_session_callbacks_set_on_frame_recv_callback(h2_callbacks,
                                                       h2_on_frame_recv_cb);
  nghttp2_session_callbacks_set_on_frame_send_callback(h2_callbacks,
                                                       h2_on_frame_send_cb);
  nghttp2_session_callbacks_set_on_invalid_frame_recv_callback(
      h2_callbacks, h2_on_invalid_frame_cb);
  nghttp2_session_callbacks_set_on_data_chunk_recv_callback(
      h2_callbacks, h2_on_data_chunk_cb);
  nghttp2_session_callbacks_set_on_stream_close_callback(
      h2_callbacks, h2_on_stream_close_cb);
  nghttp2_session_callbacks_set_send_data_callback(h2_callbacks,
                                                   h2_send_data_cb);
}

static h2_conn_s *conn_new(intptr_t uuid, http_settings_s *settings,
                           const fjl_h2_opts_s *o) {
  pthread_once(&h2_once, h2_setup);
  h2_conn_s *c = calloc(1, sizeof(*c));
  if (!c)
    return NULL;
  c->p.protocol = (fio_protocol_s){.on_data = h2_on_data,
                                   .on_ready = h2_on_ready,
                                   .on_shutdown = h2_on_shutdown,
                                   .on_close = h2_on_close,
                                   .ping = h2_ping};
  c->p.uuid = uuid;
  c->p.settings = settings;
  c->nocopy = settings->tls == NULL;
  if (o)
    c->o = *o;
  if (!c->o.max_concurrent_streams)
    c->o.max_concurrent_streams = 100;
  if (c->o.max_frame_size < 16384 || c->o.max_frame_size > 16777215)
    c->o.max_frame_size = 16384;
  if (!c->o.initial_window_size || c->o.initial_window_size > 0x7fffffff)
    c->o.initial_window_size = 1 << 20;
  if (c->o.connection_window_size < 65535 ||
      c->o.connection_window_size > 0x7fffffff)
    c->o.connection_window_size = 4 << 20;
  if (!c->o.max_header_list_size)
    c->o.max_header_list_size = (uint32_t)settings->max_header_size;
  if (!c->o.reset_burst)
    c->o.reset_burst = 1000;
  if (!c->o.reset_rate)
    c->o.reset_rate = 33;
  if (!c->o.control_burst)
    c->o.control_burst = 1000;
  if (!c->o.control_rate)
    c->o.control_rate = 100;
  c->hdr_hard = (size_t)c->o.max_header_list_size * 4;
  if (c->hdr_hard < 65536)
    c->hdr_hard = 65536;
  pthread_mutexattr_t attr;
  pthread_mutexattr_init(&attr);
  pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
  pthread_mutex_init(&c->mu, &attr);
  pthread_mutexattr_destroy(&attr);
  atomic_store(&c->refs, 1);
  c->streams.next = c->streams.prev = &c->streams;
  c->ready_tail = &c->ready_head;
  const struct timespec now = fio_last_tick();
  c->guard.preface_left = H2_PREFACE_LEN;
  c->guard.rst = (h2_bucket_s){.tokens = c->o.reset_burst,
                               .burst = c->o.reset_burst,
                               .rate = c->o.reset_rate,
                               .last = now};
  c->guard.ctl = (h2_bucket_s){.tokens = c->o.control_burst,
                               .burst = c->o.control_burst,
                               .rate = c->o.control_rate,
                               .last = now};
  nghttp2_option *opt = NULL;
  nghttp2_option_new(&opt);
  if (opt) {
    nghttp2_option_set_no_auto_window_update(opt, 1);
    nghttp2_option_set_max_outbound_ack(opt, 256);
    if (opt_reset_rate)
      opt_reset_rate(opt, c->o.reset_burst, c->o.reset_rate);
    if (opt_max_continuations)
      opt_max_continuations(opt, H2_MAX_CONTINUATIONS);
  }
  const int rv = nghttp2_session_server_new2(&c->session, h2_callbacks, c, opt);
  nghttp2_option_del(opt);
  if (rv) {
    pthread_mutex_destroy(&c->mu);
    free(c);
    return NULL;
  }
  return c;
}

static void conn_settings(h2_conn_s *c) {
  nghttp2_settings_entry iv[] = {
      {NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, c->o.max_concurrent_streams},
      {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, c->o.initial_window_size},
      {NGHTTP2_SETTINGS_MAX_FRAME_SIZE, c->o.max_frame_size},
      {NGHTTP2_SETTINGS_MAX_HEADER_LIST_SIZE, c->o.max_header_list_size},
      {NGHTTP2_SETTINGS_ENABLE_CONNECT_PROTOCOL, 1},
  };
  /* the last entry is announced only when WebSockets are served */
  nghttp2_submit_settings(c->session, NGHTTP2_FLAG_NONE, iv,
                          sizeof(iv) / sizeof(iv[0]) - !c->o.websockets);
  nghttp2_session_set_local_window_size(c->session, NGHTTP2_FLAG_NONE, 0,
                                        (int32_t)c->o.connection_window_size);
}

/* Runs under the lock of the protocol being replaced, not this one's: the
 * new connection may close on another thread meanwhile, hence the reference. */
static void conn_start(h2_conn_s *c, const void *data, size_t len) {
  atomic_fetch_add(&st_conns, 1);
  atomic_fetch_add(&st_open, 1);
  atomic_fetch_add(&c->refs, 1);
  fio_attach(c->p.uuid, &c->p.protocol);
  fio_timeout_set(c->p.uuid, c->p.settings->timeout);
  LOCK(c);
  if (data && len)
    h2_input(c, data, len);
  h2_dispatch(c);
  h2_pump(c);
  h2_maybe_close(c);
  UNLOCK(c);
  conn_unref(c);
}

fio_protocol_s *fjl_h2_attach(intptr_t uuid, http_settings_s *settings,
                              const fjl_h2_opts_s *opts, const void *data,
                              size_t len) {
  h2_conn_s *c = conn_new(uuid, settings, opts);
  if (!c)
    return NULL;
  conn_settings(c);
  conn_start(c, data, len);
  return &c->p.protocol;
}

int fjl_h2_upgrade(http_s *h1, http_settings_s *settings,
                   const fjl_h2_opts_s *opts) {
  static uint64_t h_settings, h_upgrade, h_connection, h_clen, h_te;
  if (!h_settings) {
    h_upgrade = fiobj_hash_string("upgrade", 7);
    h_connection = fiobj_hash_string("connection", 10);
    h_clen = fiobj_hash_string("content-length", 14);
    h_te = fiobj_hash_string("transfer-encoding", 17);
    h_settings = fiobj_hash_string("http2-settings", 14);
  }
  FIOBJ enc = fiobj_hash_get2(h1->headers, h_settings);
  if (!enc || !FIOBJ_TYPE_IS(enc, FIOBJ_T_STRING) || !h1->method)
    return -1;
  /* a request with a body stays on HTTP/1.1 */
  http1_body_info_s bi;
  if ((h1->body && !FIOBJ_IS_NULL(h1->body)) || http1_body_info(h1, &bi) ||
      fiobj_hash_get2(h1->headers, h_te))
    return -1;
  FIOBJ cl = fiobj_hash_get2(h1->headers, h_clen);
  if (cl) {
    fio_str_info_s v = fiobj_obj2cstr(cl);
    if (v.len != 1 || v.data[0] != '0')
      return -1;
  }
  fio_str_info_s e = fiobj_obj2cstr(enc);
  uint8_t payload[768];
  if (e.len > 1000)
    return -1;
  const int plen = fio_base64_decode((char *)payload, e.data, (int)e.len);
  if (plen < 0 || plen % 6)
    return -1;
  const intptr_t uuid = http2protocol(h1)->uuid;
  h2_conn_s *c = conn_new(uuid, settings, opts);
  if (!c)
    return -1;
  fio_str_info_s m = fiobj_obj2cstr(h1->method);
  const int head = m.len == 4 && !memcmp(m.data, "HEAD", 4);
  h2_stream_s *s = NULL;
  if (nghttp2_session_upgrade2(c->session, payload, (size_t)plen, head, NULL) ||
      !(s = stream_new(c, 1))) {
    nghttp2_session_del(c->session);
    pthread_mutex_destroy(&c->mu);
    free(c);
    return -1;
  }
  nghttp2_session_set_stream_user_data(c->session, 1, s);
  c->guard.max_sid = 1;
  conn_settings(c);
  s->h.method = fiobj_dup(h1->method);
  s->h.path = h1->path ? fiobj_dup(h1->path) : fiobj_str_new("/", 1);
  s->h.query = h1->query ? fiobj_dup(h1->query) : FIOBJ_INVALID;
  FIOBJ mine = s->h.headers;
  s->h.headers = h1->headers;
  h1->headers = mine;
  fiobj_hash_delete2(s->h.headers, h_settings);
  fiobj_hash_delete2(s->h.headers, h_upgrade);
  fiobj_hash_delete2(s->h.headers, h_connection);
  s->h.version = fiobj_dup(h2_version_str);
  s->is_head = (uint8_t)head;
  s->head_done = s->rx_done = 1;
  s->body.delivered = 1;
  static const char switching[] = "HTTP/1.1 101 Switching Protocols\r\n"
                                  "connection: Upgrade\r\nupgrade: h2c\r\n\r\n";
  fio_write2(uuid, .data.buffer = (void *)switching,
             .length = sizeof(switching) - 1,
             .after.dealloc = FIO_DEALLOC_NOOP);
  fio_str_info_s left = {0};
  http_hijack(h1, &left);
  stream_ready(s);
  conn_start(c, left.data, left.len);
  return 0;
}

/* ---- streamed responses ---- */

static intptr_t h2_handle(http_s *h) {
  h2_stream_s *s = h2s(h);
  if (!stream_live(s))
    return -1;
  if (!s->handle) {
    const intptr_t v = slot_alloc(s);
    if (v < 0)
      return -1;
    s->handle = v;
  }
  return s->handle;
}

static int h2_stream_state(intptr_t handle) {
  fio_lock(&slots_lock);
  h2_stream_s *s = slot_get(handle);
  const int gone = !s || !s->ng_open || s->c->dead;
  fio_unlock(&slots_lock);
  return gone ? 2 : 0;
}

static intptr_t h2_stream_begin(http_s *h) {
  h2_stream_s *s = h2s(h);
  h2_conn_s *c = s->c;
  LOCK(c);
  const intptr_t v = h2_handle(h);
  if (v >= 0) {
    h2_submit(s, !s->is_head);
    h2_handle_done(s);
  }
  UNLOCK(c);
  return v;
}

static int h2_stream_link(intptr_t handle, void *udata, void (*on_gone)(void *)) {
  h2_stream_s *s = handle_lock(handle);
  if (!s) {
    on_gone(udata);
    return -1;
  }
  s->gone_udata = udata;
  s->on_gone = on_gone;
  handle_unlock(s->c);
  return 0;
}

static ssize_t h2_stream_write(intptr_t handle, const char *data, size_t len,
                            void (*dealloc)(void *), int copy, int send_now) {
  h2_stream_s *s = handle_lock(handle);
  if (!s || s->out_eof) {
    if (s)
      handle_unlock(s->c);
    if (dealloc)
      dealloc((void *)data);
    return -1;
  }
  h2_conn_s *c = s->c;
  ssize_t r = -1;
  if (!len || !out_push(s, data, len, dealloc, copy)) {
    r = (ssize_t)atomic_load(&s->out_bytes);
    if (s->deferred)
      stream_touch(s);
    if (send_now)
      h2_kick(c, 0);
  }
  handle_unlock(c);
  return r;
}

static void h2_stream_end(intptr_t handle, void *udata) {
  h2_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h2_conn_s *c = s->c;
  if (!udata || s->gone_udata == udata)
    s->on_gone = NULL;
  s->out_eof = 1;
  stream_touch(s);
  h2_kick(c, 0);
  handle_unlock(c);
}

static void h2_stream_flush(intptr_t handle) {
  h2_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h2_conn_s *c = s->c;
  stream_touch(s);
  h2_kick(c, 1);
  handle_unlock(c);
}

static void h2_stream_abort(intptr_t handle) {
  h2_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h2_conn_s *c = s->c;
  s->on_gone = NULL;
  s->abort_req = 1;
  stream_touch(s);
  h2_kick(c, 0);
  handle_unlock(c);
}

static size_t h2_stream_pending(intptr_t handle) {
  fio_lock(&slots_lock);
  h2_stream_s *s = slot_get(handle);
  const size_t n = s ? atomic_load(&s->out_bytes) : 0;
  fio_unlock(&slots_lock);
  return n;
}

static int h2_stream_drain_notify(intptr_t handle, size_t lowat,
                               void (*cb)(intptr_t, void *), void *udata) {
  h2_stream_s *s = handle_lock(handle);
  if (!s)
    return -1;
  int r = 0;
  if (atomic_load(&s->out_bytes) > lowat) {
    s->drain_low = lowat;
    s->drain_udata = udata;
    s->drain_cb = cb;
    r = 1;
    if (s->deferred) {
      stream_touch(s);
      h2_kick(s->c, 0);
    }
  }
  handle_unlock(s->c);
  return r;
}

/* ---- request bodies ---- */

static int h2_body_info(http_s *h, http1_body_info_s *out) {
  h2_stream_s *s = h2s(h);
  *out = (http1_body_info_s){.fd = -1};
  out->mode = s->body.mode;
  out->data = s->body.data;
  out->len = s->body.len;
  out->udata = s->body.udata;
  return out->mode;
}

static void body_resume_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h2_on_close)
    return;
  h2_conn_s *c = (h2_conn_s *)pr;
  LOCK(c);
  fio_lock(&slots_lock);
  h2_stream_s *s = slot_get((intptr_t)udata);
  fio_unlock(&slots_lock);
  if (s && s->c == c && s->body.paused) {
    s->body.paused = 0;
    if (s->ng_open && s->body.unacked)
      nghttp2_session_consume_stream(c->session, s->id, s->body.unacked);
    s->body.unacked = 0;
    fio_touch(uuid);
    h2_pump(c);
  }
  UNLOCK(c);
}

static void h2_body_resume(intptr_t handle) {
  fio_lock(&slots_lock);
  h2_stream_s *s = slot_get(handle);
  const intptr_t uuid = s ? s->c->p.uuid : -1;
  fio_unlock(&slots_lock);
  if (uuid == -1)
    return;
  fio_defer_io_task(uuid, .type = FIO_PR_LOCK_TASK, .task = body_resume_task,
                    .udata = (void *)handle, .fallback = task_lost);
  fjl_wake();
}

static const fjl_mux_ops_s H2_MUX = {
    .vtable = &H2_VTABLE,
    .handle = h2_handle,
    .begin = h2_stream_begin,
    .body_info = h2_body_info,
    .state = h2_stream_state,
    .link = h2_stream_link,
    .write = h2_stream_write,
    .end = h2_stream_end,
    .flush = h2_stream_flush,
    .abort = h2_stream_abort,
    .pending = h2_stream_pending,
    .drain_notify = h2_stream_drain_notify,
    .body_resume = h2_body_resume,
};

static void h2_register(void) { h2_mux_id = fjl_mux_register(&H2_MUX); }
