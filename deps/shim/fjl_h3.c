#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "fjl_h3.h"

#include <stdatomic.h>

#ifdef FJL_NO_H3

int fjl_h3_available(void) { return 0; }
fjl_h3_s *fjl_h3_listen(const char *address, const char *port,
                        http_settings_s *settings, const fjl_h3_opts_s *opts,
                        void (*on_finish)(void *udata), void *udata) {
  errno = ENOTSUP;
  return NULL;
}
void fjl_h3_drain(fjl_h3_s *e) {}
void fjl_h3_close(fjl_h3_s *e) {}
void fjl_h3_abort(fjl_h3_s *e) {}
void fjl_h3_release(fjl_h3_s *e) {}
size_t fjl_h3_connections(fjl_h3_s *e) { return 0; }
void fjl_h3_stats(uint64_t *out) {
  for (int i = 0; i < 16; i++)
    out[i] = 0;
}
void fjl_h3_versions(int *out) { out[0] = out[1] = 0; }

#else

#include "fjl_http.h"
#include "fjl_mux.h"

#include <fio_tls.h>
#include <http_internal.h>

#include <nghttp3/nghttp3.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>
#include <openssl/bio.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/udp.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#define H3_SCIDLEN 16
#define H3_MAP_BUCKETS 8192
#define H3_RX_BATCH 256
#define H3_TXBUF (64 * 1024)
/* What one read of a response hands to nghttp3; the rest stays counted as
 * pending until the stream's flow control lets it out. */
#define H3_READ_SLICE (64 * 1024)
#define H3_SOCKBUF (4 << 20)
/* Connections still in their handshake above which a client must first prove
 * its address with a Retry (when the option is left at 0). */
#define H3_RETRY_PENDING 64
#define H3_RETRY_TOKEN_SECS 10
#define H3_SETTLE_ROUNDS 4

typedef struct h3_ep_s h3_ep_s;
typedef struct h3_conn_s h3_conn_s;
typedef struct h3_stream_s h3_stream_s;

/* A piece of a response body. It leaves the queue when the client has
 * acknowledged it: QUIC may have to send it again until then. */
typedef struct h3_chunk_s {
  struct h3_chunk_s *next;
  const uint8_t *data;
  size_t len;
  void (*dealloc)(void *);
} h3_chunk_s;

/* `holds` counts what keeps the memory: the nghttp3 stream, the handle given
 * to the application, and a place in the ready or touch list. */
struct h3_stream_s {
  http_s h; /* first: a request handle is its stream */
  h3_conn_s *c;
  h3_stream_s *prev, *next;
  h3_stream_s *ready_next, *touch_next;
  intptr_t handle;
  int64_t id;
  int32_t holds;
  uint8_t ng_open; /* nghttp3 still has the stream */
  uint8_t app;     /* `h` is with the application, unanswered */
  uint8_t touched;
  uint8_t paused;
  uint8_t responded;
  uint8_t out_eof;
  uint8_t deferred; /* the data reader waits for more bytes */
  uint8_t is_head;
  uint8_t head_done;
  uint8_t rx_done;
  uint8_t hdr_over;
  uint8_t abort_req;
  uint8_t in_handler;
  uint8_t credit; /* closed while with the application: a stream is owed */
  uint16_t reject;
  uint32_t hdr_count;
  size_t hdr_bytes;
  int64_t clen;
  FIOBJ authority;
  struct {
    int32_t mode;
    uint8_t plain;
    uint8_t delivered;
    uint8_t paused;
    uint8_t discard;
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t unacked; /* received while paused, not yet credited */
    void *udata;
  } body;
  h3_chunk_s *out_head, **out_tail;
  h3_chunk_s *rd; /* next chunk nghttp3 has not read */
  size_t rd_off, ack_off;
  atomic_size_t out_bytes; /* queued and not yet read by nghttp3 */
  int file_fd;
  uint64_t file_off;
  size_t file_left;
  void *gone_udata;
  void (*on_gone)(void *);
  size_t drain_low;
  void (*drain_cb)(intptr_t, void *);
  void *drain_udata;
};

typedef struct h3_cid_s {
  struct h3_cid_s *next;  /* in the bucket */
  struct h3_cid_s *cnext; /* in the connection */
  h3_conn_s *c;
  uint8_t len;
  uint8_t data[NGTCP2_MAX_CIDLEN];
} h3_cid_s;

typedef struct {
  double tokens, burst, rate;
  uint64_t last;
} h3_bucket_s;

/* A connection is in the endpoint's `conns` list while it is served and in
 * `zombies` once it ended with streams the application still holds. */
struct h3_conn_s {
  h3_ep_s *e;
  h3_conn_s *prev, *next;
  h3_conn_s *dirty_next;
  ngtcp2_conn *qc;
  nghttp3_conn *h3;
  SSL *ssl;
  ngtcp2_crypto_ossl_ctx *octx;
  ngtcp2_crypto_conn_ref ref;
  ngtcp2_ccerr err;
  struct sockaddr_storage peer;
  socklen_t peer_len;
  h3_stream_s streams; /* list head */
  h3_cid_s *cids;
  size_t napp;
  size_t hidx; /* place in the timer heap, 0 for none */
  uint64_t wake;
  long refs;
  uint8_t dead;
  uint8_t dirty;
  uint8_t kill;      /* end it at the next flush, with `err` */
  uint8_t goaway;
  uint8_t handshook;
  uint8_t keepalive;
  uint8_t abuse;
  h3_bucket_s rst;
  /* packets the socket did not take */
  uint8_t *pend;
  size_t pend_len, pend_gso;
  struct sockaddr_storage pend_to;
  socklen_t pend_tolen;
};

struct h3_ep_s {
  http_fio_protocol_s p; /* first: the protocol of the UDP socket */
  pthread_mutex_t mu;
  atomic_long refs;
  int fd;
  fio_tls_s *tls;
  fjl_h3_opts_s o;
  size_t hdr_hard;
  struct sockaddr_storage local;
  socklen_t local_len;
  uint8_t secret[32];
  h3_cid_s *map[H3_MAP_BUCKETS];
  h3_conn_s conns, zombies; /* list heads */
  atomic_size_t nconns;
  size_t nhandshake;
  h3_conn_s **heap;
  size_t heap_n, heap_cap;
  uint64_t armed_at;
  h3_conn_s *dirty_head;
  h3_stream_s *ready_head, **ready_tail;
  h3_stream_s *touch_head;
  atomic_uchar pump_due;
  uint8_t dispatching;
  uint8_t draining;
  uint8_t closing; /* the socket was asked to close */
  uint8_t closed;
  uint8_t no_gso;
  h3_bucket_s stateless;
  uint8_t *rxbuf, *txbuf;
  void (*on_finish)(void *);
  void *udata;
};

#define LOCK(e) pthread_mutex_lock(&(e)->mu)
#define UNLOCK(e) pthread_mutex_unlock(&(e)->mu)
#define h3s(h) ((h3_stream_s *)(h))

static struct http_vtable_s H3_VTABLE;
static void h3_on_close(intptr_t uuid, fio_protocol_s *pr);
static void ep_settle(h3_ep_s *e, int dispatch);
static void ep_kick(h3_ep_s *e);
static void conn_dirty(h3_conn_s *c);

static atomic_ullong st_conns, st_open, st_handshakes, st_streams, st_requests,
    st_resets, st_abuse, st_goaway, st_retry, st_stateless, st_vneg, st_rx,
    st_tx, st_rx_bytes, st_tx_bytes, st_blocked;

void fjl_h3_stats(uint64_t *out) {
  out[0] = atomic_load(&st_conns);
  out[1] = atomic_load(&st_open);
  out[2] = atomic_load(&st_handshakes);
  out[3] = atomic_load(&st_streams);
  out[4] = atomic_load(&st_requests);
  out[5] = atomic_load(&st_resets);
  out[6] = atomic_load(&st_abuse);
  out[7] = atomic_load(&st_goaway);
  out[8] = atomic_load(&st_retry);
  out[9] = atomic_load(&st_stateless);
  out[10] = atomic_load(&st_vneg);
  out[11] = atomic_load(&st_rx);
  out[12] = atomic_load(&st_tx);
  out[13] = atomic_load(&st_rx_bytes);
  out[14] = atomic_load(&st_tx_bytes);
  out[15] = atomic_load(&st_blocked);
}

void fjl_h3_versions(int *out) {
  out[0] = ngtcp2_version(0)->version_num;
  out[1] = nghttp3_version(0)->version_num;
}

int fjl_h3_available(void) { return 1; }

static uint64_t now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * NGTCP2_SECONDS + (uint64_t)ts.tv_nsec;
}

static int bucket_take(h3_bucket_s *b) {
  const uint64_t now = now_ns();
  if (now > b->last) {
    b->tokens += (double)(now - b->last) * 1e-9 * b->rate;
    if (b->tokens > b->burst)
      b->tokens = b->burst;
    b->last = now;
  }
  if (b->tokens < 1)
    return -1;
  b->tokens -= 1;
  return 0;
}

static int h3_mux_id;

/* ---- stream handles ---- */

typedef struct {
  h3_stream_s *s;
  uint32_t gen;
  uint32_t next_free;
} h3_slot_s;

#define SLOT_BITS FJL_MUX_SLOT_BITS
#define SLOT_MASK (((intptr_t)1 << SLOT_BITS) - 1)
#define GEN_MASK ((1u << FJL_MUX_GEN_BITS) - 1)
#define SLOT_NONE UINT32_MAX
#define SLOTS_MIN 1024
/* Freed slots are reused oldest first, so a generation comes round again
 * only after every other slot had its turn. */
static h3_slot_s *slots;
static uint32_t slots_cap, slots_used, free_head = SLOT_NONE,
                                       free_tail = SLOT_NONE;
static fio_lock_i slots_lock = FIO_LOCK_INIT;

static intptr_t slot_alloc(h3_stream_s *s) {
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
    h3_slot_s *n =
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
    v = FJL_MUX_BIT | ((intptr_t)h3_mux_id << FJL_MUX_ID_SHIFT) |
        ((intptr_t)slots[i].gen << SLOT_BITS) | (intptr_t)i;
  }
  fio_unlock(&slots_lock);
  return v;
}

/* slots_lock held */
static h3_stream_s *slot_get(intptr_t v) {
  const uint32_t i = (uint32_t)(v & SLOT_MASK);
  const uint32_t gen = (uint32_t)(v >> SLOT_BITS) & GEN_MASK;
  if (!FJL_IS_MUX(v) || i >= slots_used || slots[i].gen != gen)
    return NULL;
  return slots[i].s;
}

static void slot_release(h3_stream_s *s) {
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

static void ep_unref(h3_ep_s *e) {
  if (atomic_fetch_sub(&e->refs, 1) != 1)
    return;
  pthread_mutex_destroy(&e->mu);
  free(e->heap);
  free(e->rxbuf);
  free(e->txbuf);
  free(e);
}

/* The stream of a handle with its endpoint locked, or NULL. Undo with
 * handle_unlock(endpoint). */
static h3_stream_s *handle_lock(intptr_t v) {
  fio_lock(&slots_lock);
  h3_stream_s *s = slot_get(v);
  h3_ep_s *e = s ? s->c->e : NULL;
  if (e)
    atomic_fetch_add(&e->refs, 1);
  fio_unlock(&slots_lock);
  if (!e)
    return NULL;
  LOCK(e);
  fio_lock(&slots_lock);
  s = slot_get(v);
  fio_unlock(&slots_lock);
  if (!s) {
    UNLOCK(e);
    ep_unref(e);
  }
  return s;
}

static void handle_unlock(h3_ep_s *e) {
  UNLOCK(e);
  ep_unref(e);
}

/* ---- connection ids ---- */

static unsigned cid_hash(const uint8_t *d, size_t n) {
  uint32_t h = 2166136261u;
  for (size_t i = 0; i < n; i++)
    h = (h ^ d[i]) * 16777619u;
  return h % H3_MAP_BUCKETS;
}

static h3_conn_s *map_find(h3_ep_s *e, const uint8_t *d, size_t n) {
  for (h3_cid_s *x = e->map[cid_hash(d, n)]; x; x = x->next)
    if (x->len == n && !memcmp(x->data, d, n))
      return x->c;
  return NULL;
}

static int map_add(h3_conn_s *c, const uint8_t *d, size_t n) {
  h3_ep_s *e = c->e;
  if (n > NGTCP2_MAX_CIDLEN || map_find(e, d, n))
    return -1;
  h3_cid_s *x = malloc(sizeof(*x));
  if (!x)
    return -1;
  const unsigned b = cid_hash(d, n);
  x->c = c;
  x->len = (uint8_t)n;
  memcpy(x->data, d, n);
  x->next = e->map[b];
  e->map[b] = x;
  x->cnext = c->cids;
  c->cids = x;
  return 0;
}

static void map_unbucket(h3_ep_s *e, h3_cid_s *x) {
  for (h3_cid_s **p = &e->map[cid_hash(x->data, x->len)]; *p; p = &(*p)->next)
    if (*p == x) {
      *p = x->next;
      return;
    }
}

static void map_del(h3_conn_s *c, const uint8_t *d, size_t n) {
  for (h3_cid_s **p = &c->cids; *p; p = &(*p)->cnext) {
    h3_cid_s *x = *p;
    if (x->len == n && !memcmp(x->data, d, n)) {
      *p = x->cnext;
      map_unbucket(c->e, x);
      free(x);
      return;
    }
  }
}

static void map_del_conn(h3_conn_s *c) {
  h3_cid_s *x;
  while ((x = c->cids)) {
    c->cids = x->cnext;
    map_unbucket(c->e, x);
    free(x);
  }
}

/* ---- timers: a heap of connections by the time each next needs a call ---- */

static void heap_set(h3_ep_s *e, size_t i, h3_conn_s *c) {
  e->heap[i] = c;
  c->hidx = i;
}

static void heap_up(h3_ep_s *e, size_t i) {
  h3_conn_s *c = e->heap[i];
  while (i > 1 && e->heap[i / 2]->wake > c->wake) {
    heap_set(e, i, e->heap[i / 2]);
    i /= 2;
  }
  heap_set(e, i, c);
}

static void heap_down(h3_ep_s *e, size_t i) {
  h3_conn_s *c = e->heap[i];
  for (;;) {
    size_t k = i * 2;
    if (k > e->heap_n)
      break;
    if (k < e->heap_n && e->heap[k + 1]->wake < e->heap[k]->wake)
      k++;
    if (e->heap[k]->wake >= c->wake)
      break;
    heap_set(e, i, e->heap[k]);
    i = k;
  }
  heap_set(e, i, c);
}

static void heap_remove(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  const size_t i = c->hidx;
  if (!i)
    return;
  c->hidx = 0;
  h3_conn_s *last = e->heap[e->heap_n--];
  if (last == c)
    return;
  heap_set(e, i, last);
  heap_up(e, i);
  heap_down(e, last->hidx);
}

static void heap_update(h3_conn_s *c, uint64_t wake) {
  h3_ep_s *e = c->e;
  if (wake == UINT64_MAX) {
    heap_remove(c);
    return;
  }
  c->wake = wake;
  if (c->hidx) {
    heap_up(e, c->hidx);
    heap_down(e, c->hidx);
    return;
  }
  if (e->heap_n + 2 > e->heap_cap) {
    const size_t cap = e->heap_cap ? e->heap_cap * 2 : 64;
    h3_conn_s **n = realloc(e->heap, cap * sizeof(*n));
    if (!n)
      return;
    e->heap = n;
    e->heap_cap = cap;
  }
  e->heap[++e->heap_n] = c;
  c->hidx = e->heap_n;
  heap_up(e, e->heap_n);
}

/* ---- streams ---- */

static h3_stream_s *stream_new(h3_conn_s *c, int64_t id) {
  h3_stream_s *s = calloc(1, sizeof(*s));
  if (!s)
    return NULL;
  http_s_new(&s->h, &c->e->p, &H3_VTABLE);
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

static void out_clear(h3_stream_s *s) {
  h3_chunk_s *ch = s->out_head;
  while (ch) {
    h3_chunk_s *next = ch->next;
    if (ch->dealloc)
      ch->dealloc((void *)ch->data);
    free(ch);
    ch = next;
  }
  s->out_head = s->rd = NULL;
  s->out_tail = &s->out_head;
  s->rd_off = s->ack_off = 0;
  atomic_store(&s->out_bytes, 0);
  if (s->file_fd >= 0)
    close(s->file_fd);
  s->file_fd = -1;
  s->file_left = 0;
}

static int out_push(h3_stream_s *s, const void *data, size_t len,
                    void (*dealloc)(void *), int copy) {
  h3_chunk_s *ch = malloc(sizeof(*ch) + (copy ? len : 0));
  if (!ch) {
    if (dealloc)
      dealloc((void *)data);
    return -1;
  }
  ch->next = NULL;
  ch->len = len;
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
  if (!s->rd)
    s->rd = ch;
  atomic_fetch_add(&s->out_bytes, len);
  return 0;
}

static void body_abort(h3_stream_s *s) {
  if (s->body.delivered)
    return;
  s->body.delivered = 1;
  const http1_body_config_s *cfg = http1_body_config();
  if (cfg && cfg->on_abort &&
      (s->body.mode == HTTP1_BODY_EXTERN || s->body.mode == HTTP1_BODY_STREAM))
    cfg->on_abort(s->body.udata, s->body.mode);
}

static void conn_unref(h3_conn_s *c) {
  if (--c->refs == 0)
    free(c);
}

static void stream_free(h3_stream_s *s) {
  h3_conn_s *c = s->c;
  slot_release(s);
  s->prev->next = s->next;
  s->next->prev = s->prev;
  out_clear(s);
  if (s->body.mode == HTTP1_BODY_MALLOC)
    free(s->body.data);
  fiobj_free(s->authority);
  s->h.status = 0;
  http_s_destroy(&s->h, 0);
  free(s);
  if (c->dead && c->streams.next == &c->streams && c->next) {
    c->prev->next = c->next;
    c->next->prev = c->prev;
    c->next = c->prev = NULL;
    conn_unref(c);
  }
}

static void stream_drop(h3_stream_s *s) {
  if (--s->holds == 0)
    stream_free(s);
}

/* The peer can no longer be reached on this stream. */
static void stream_dead(h3_stream_s *s) {
  s->ng_open = 0;
  slot_release(s);
  body_abort(s);
  out_clear(s);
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

static inline int stream_live(h3_stream_s *s) {
  return s->ng_open && !s->c->dead;
}

static void stream_touch(h3_stream_s *s) {
  if (s->touched)
    return;
  h3_ep_s *e = s->c->e;
  s->touched = 1;
  s->holds++;
  s->touch_next = e->touch_head;
  e->touch_head = s;
}

static void stream_ready(h3_stream_s *s) {
  h3_ep_s *e = s->c->e;
  s->holds++;
  s->ready_next = NULL;
  *e->ready_tail = s;
  e->ready_tail = &s->ready_next;
}

/* Lets the client open another stream once one of its streams is both
 * closed and out of the application's hands. */
static void stream_credit(h3_conn_s *c) {
  if (c->dead)
    return;
  ngtcp2_conn_extend_max_streams_bidi(c->qc, 1);
  conn_dirty(c);
}

/* ---- response headers ---- */

typedef struct {
  nghttp3_nv *nv;
  size_t n, cap;
  char arena[512];
  size_t alen;
  FIOBJ name;
} h3_nvbuf_s;

static _Thread_local h3_nvbuf_s nvb;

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
    nghttp3_nv *n = realloc(nvb.nv, cap * sizeof(*n));
    if (!n)
      return;
    nvb.nv = n;
    nvb.cap = cap;
  }
  nvb.nv[nvb.n++] = (nghttp3_nv){.name = (uint8_t *)name,
                                 .value = (uint8_t *)val,
                                 .namelen = nlen,
                                 .valuelen = vlen,
                                 .flags = NGHTTP3_NV_FLAG_NONE};
}

/* Fields that describe an HTTP/1.1 connection have no place in HTTP/3. */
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

/* Reads the next piece of a file response into a chunk of its own. */
static void file_fill(h3_stream_s *s) {
  const size_t want = s->file_left < H3_READ_SLICE ? s->file_left : H3_READ_SLICE;
  uint8_t *buf = malloc(want);
  size_t got = 0;
  while (buf && got < want) {
    ssize_t r = pread(s->file_fd, buf + got, want - got,
                      (off_t)(s->file_off + got));
    if (r < 0 && errno == EINTR)
      continue;
    if (r <= 0)
      break;
    got += (size_t)r;
  }
  if (!buf || got < want || out_push(s, buf, want, free, 0)) {
    if (buf && got < want)
      free(buf);
    s->file_left = 0;
    s->abort_req = 1;
    stream_touch(s);
    return;
  }
  s->file_off += want;
  s->file_left -= want;
}

static nghttp3_ssize h3_read_data(nghttp3_conn *conn, int64_t stream_id,
                                  nghttp3_vec *vec, size_t veccnt,
                                  uint32_t *pflags, void *conn_user_data,
                                  void *stream_user_data) {
  h3_stream_s *s = stream_user_data;
  if (!s)
    return NGHTTP3_ERR_CALLBACK_FAILURE;
  if (!s->rd && s->file_fd >= 0 && s->file_left)
    file_fill(s);
  size_t n = 0, total = 0;
  while (n < veccnt && s->rd && total < H3_READ_SLICE) {
    h3_chunk_s *ch = s->rd;
    size_t k = ch->len - s->rd_off;
    if (k > H3_READ_SLICE - total)
      k = H3_READ_SLICE - total;
    vec[n].base = (uint8_t *)ch->data + s->rd_off;
    vec[n].len = k;
    n++;
    total += k;
    s->rd_off += k;
    if (s->rd_off == ch->len) {
      s->rd = ch->next;
      s->rd_off = 0;
    }
  }
  if (total) {
    const size_t now = atomic_fetch_sub(&s->out_bytes, total) - total;
    if (s->drain_cb && now <= s->drain_low) {
      void (*cb)(intptr_t, void *) = s->drain_cb;
      s->drain_cb = NULL;
      cb(s->handle, s->drain_udata);
    }
  }
  if (!s->rd && s->out_eof && !s->file_left) {
    *pflags |= NGHTTP3_DATA_FLAG_EOF;
  } else if (!n) {
    s->deferred = 1;
    return NGHTTP3_ERR_WOULDBLOCK;
  }
  return (nghttp3_ssize)n;
  (void)conn;
  (void)stream_id;
  (void)conn_user_data;
}

/* Submits the response head of `s` as it stands in its handle. */
static void h3_submit(h3_stream_s *s, int with_body) {
  h3_conn_s *c = s->c;
  s->responded = 1;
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
  const nghttp3_data_reader dr = {.read_data = h3_read_data};
  if (nghttp3_conn_submit_response(c->h3, s->id, nvb.nv, nvb.n,
                                   with_body ? &dr : NULL)) {
    ngtcp2_conn_shutdown_stream(c->qc, 0, s->id, NGHTTP3_H3_INTERNAL_ERROR);
  } else if (!s->rx_done) {
    /* answered before the request ended: the rest of it is not wanted */
    ngtcp2_conn_shutdown_stream_read(c->qc, 0, s->id, NGHTTP3_H3_NO_ERROR);
    nghttp3_conn_shutdown_stream_read(c->h3, s->id);
    s->body.discard = 1;
  }
  conn_dirty(c);
}

/* The application is done with the handle of `s`. */
static void h3_handle_done(h3_stream_s *s) {
  h3_conn_s *c = s->c;
  h3_ep_s *e = c->e;
  s->h.status = 0;
  http_s_destroy(&s->h, 0);
  s->h.status = 200; /* reads as an invalid handle from here on */
  if (s->app) {
    s->app = 0;
    s->paused = 0;
    c->napp--;
    if (s->credit) {
      s->credit = 0;
      stream_credit(c);
    }
    stream_drop(s);
  }
  ep_kick(e);
}

/* ---- the vtable: what http_send_body and friends do for a stream ---- */

static int h3_send_body_nocopy(http_s *h, void *data, uintptr_t length,
                               void (*dealloc)(void *), int gather) {
  h3_stream_s *s = h3s(h);
  h3_ep_s *e = s->c->e;
  LOCK(e);
  int body = 0;
  if (stream_live(s) && !s->is_head && length)
    body = !out_push(s, data, length, dealloc, 0);
  else if (dealloc)
    dealloc(data);
  s->out_eof = 1;
  h3_submit(s, body);
  h3_handle_done(s);
  UNLOCK(e);
  return 0;
  (void)gather;
}

static int h3_send_body(http_s *h, void *data, uintptr_t length) {
  h3_stream_s *s = h3s(h);
  h3_ep_s *e = s->c->e;
  LOCK(e);
  int body = 0;
  if (stream_live(s) && !s->is_head && length)
    body = !out_push(s, data, length, NULL, 1);
  s->out_eof = 1;
  h3_submit(s, body);
  h3_handle_done(s);
  UNLOCK(e);
  return 0;
}

static int h3_sendfile(http_s *h, int fd, uintptr_t length, uintptr_t offset) {
  h3_stream_s *s = h3s(h);
  h3_ep_s *e = s->c->e;
  LOCK(e);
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
  h3_submit(s, body);
  h3_handle_done(s);
  UNLOCK(e);
  return 0;
}

static void h3_finish(http_s *h) {
  h3_stream_s *s = h3s(h);
  h3_ep_s *e = s->c->e;
  LOCK(e);
  s->out_eof = 1;
  h3_submit(s, 0);
  h3_handle_done(s);
  UNLOCK(e);
}

static int h3_push_data(http_s *h, void *data, uintptr_t length,
                        FIOBJ mime_type) {
  return -1;
}

static int h3_push_file(http_s *h, FIOBJ filename, FIOBJ mime_type) {
  return -1;
}

static void h3_on_pause(http_s *h, http_fio_protocol_s *pr) {
  h3s(h)->paused = 1;
}

/* `h` may already be gone here: the resumed task answered it. */
static void h3_on_resume(http_s *h, http_fio_protocol_s *pr) {}

static intptr_t h3_hijack(http_s *h, fio_str_info_s *leftover) { return -1; }

static int h3_http2websocket(http_s *h, websocket_settings_s *args) {
  http_send_error(h, 400);
  if (args->on_close)
    args->on_close(0, args->udata);
  return -1;
}

static int h3_upgrade2sse(http_s *h, http_sse_s *sse) {
  http_send_error(h, 400);
  if (sse->on_close)
    sse->on_close(sse);
  return -1;
}

static int h3_sse_write(http_sse_s *sse, FIOBJ str) {
  fiobj_free(str);
  return -1;
}

static int h3_sse_close(http_sse_s *sse) { return -1; }

static struct http_vtable_s H3_VTABLE = {
    .http_send_body = h3_send_body,
    .http_sendfile = h3_sendfile,
    .http_finish = h3_finish,
    .http_push_data = h3_push_data,
    .http_push_file = h3_push_file,
    .http_on_pause = h3_on_pause,
    .http_on_resume = h3_on_resume,
    .http_hijack = h3_hijack,
    .http2websocket = h3_http2websocket,
    .http_upgrade2sse = h3_upgrade2sse,
    .http_sse_write = h3_sse_write,
    .http_sse_close = h3_sse_close,
    .http_send_body_nocopy = h3_send_body_nocopy,
};

/* ---- requests ---- */

static FIOBJ h3_version_str;
static uint64_t hash_host, hash_cookie, hash_expect;

/* Answers a request that will not reach the handler. */
static void h3_reject(h3_stream_s *s, size_t status) {
  h3_conn_s *c = s->c;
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

static int h3_begin_headers_cb(nghttp3_conn *conn, int64_t stream_id,
                               void *conn_user_data, void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  if (stream_user_data)
    return 0;
  h3_stream_s *s = stream_new(c, stream_id);
  if (!s)
    return NGHTTP3_ERR_CALLBACK_FAILURE;
  nghttp3_conn_set_stream_user_data(conn, stream_id, s);
  return 0;
}

static int h3_recv_header_cb(nghttp3_conn *conn, int64_t stream_id,
                             int32_t token, nghttp3_rcbuf *name_buf,
                             nghttp3_rcbuf *value_buf, uint8_t flags,
                             void *conn_user_data, void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  h3_ep_s *e = c->e;
  h3_stream_s *s = stream_user_data;
  if (!s || s->head_done)
    return 0;
  const nghttp3_vec nv = nghttp3_rcbuf_get_buf(name_buf);
  const nghttp3_vec vv = nghttp3_rcbuf_get_buf(value_buf);
  const uint8_t *name = nv.base, *value = vv.base;
  const size_t namelen = nv.len, valuelen = vv.len;
  s->hdr_bytes += namelen + valuelen + 32;
  s->hdr_count++;
  if (s->hdr_bytes > e->hdr_hard) {
    c->abuse = 1;
    return NGHTTP3_ERR_CALLBACK_FAILURE;
  }
  if (s->hdr_over)
    return 0;
  if (s->hdr_bytes > e->o.max_header_list_size ||
      s->hdr_count > HTTP_MAX_HEADER_COUNT) {
    s->hdr_over = 1;
    return 0;
  }
  http_s *h = &s->h;
  switch (token) {
  case NGHTTP3_QPACK_TOKEN__METHOD:
    h->method = fiobj_str_new((const char *)value, valuelen);
    return 0;
  case NGHTTP3_QPACK_TOKEN__PATH: {
    const uint8_t *q = memchr(value, '?', valuelen);
    const size_t plen = q ? (size_t)(q - value) : valuelen;
    h->path = fiobj_str_new((const char *)value, plen);
    if (q)
      h->query = fiobj_str_new((const char *)q + 1, valuelen - plen - 1);
    return 0;
  }
  case NGHTTP3_QPACK_TOKEN__AUTHORITY:
    s->authority = fiobj_str_new((const char *)value, valuelen);
    return 0;
  case NGHTTP3_QPACK_TOKEN_COOKIE: {
    /* cookie fields may be split in HTTP/3; handlers get one */
    FIOBJ old = fiobj_hash_get2(h->headers, hash_cookie);
    if (old && FIOBJ_TYPE_IS(old, FIOBJ_T_STRING)) {
      fiobj_str_write(old, "; ", 2);
      fiobj_str_write(old, (const char *)value, valuelen);
      return 0;
    }
    break;
  }
  case NGHTTP3_QPACK_TOKEN_CONTENT_LENGTH:
    if (s->clen < 0) {
      int64_t v = 0;
      for (size_t i = 0; i < valuelen && v < (INT64_MAX - 9) / 10; i++)
        v = v * 10 + (value[i] - '0');
      s->clen = v;
    }
    break;
  }
  if (namelen && name[0] == ':')
    return 0;
  FIOBJ sym = fiobj_str_new((const char *)name, namelen);
  set_header_add(h->headers, sym,
                 fiobj_str_new((const char *)value, valuelen));
  fiobj_free(sym);
  return 0;
  (void)conn;
  (void)stream_id;
  (void)flags;
}

static void h3_plan_body(h3_stream_s *s) {
  h3_conn_s *c = s->c;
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
    h3_reject(s, (size_t)plan.status);
    return;
  }
  s->body.udata = plan.udata;
  switch (plan.mode) {
  case HTTP1_BODY_EXTERN:
    s->body.mode = HTTP1_BODY_EXTERN;
    s->body.data = plan.dest;
    s->body.cap = s->clen > 0 ? (size_t)s->clen : 0;
    if (s->clen < 0 || !plan.dest) {
      h3_reject(s, 500);
      return;
    }
    break;
  case HTTP1_BODY_STREAM:
    s->body.mode = HTTP1_BODY_STREAM;
    if (!cfg->on_data) {
      h3_reject(s, 500);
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
      const nghttp3_nv nv = {.name = (uint8_t *)":status",
                             .value = (uint8_t *)"100",
                             .namelen = 7,
                             .valuelen = 3};
      nghttp3_conn_submit_info(c->h3, s->id, &nv, 1);
    }
  }
}

static int h3_end_headers_cb(nghttp3_conn *conn, int64_t stream_id, int fin,
                             void *conn_user_data, void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  h3_ep_s *e = c->e;
  h3_stream_s *s = stream_user_data;
  if (!s || s->head_done)
    return 0;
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
  h->version = fiobj_dup(h3_version_str);
  if (!h->path)
    h->path = fiobj_str_new("/", 1);
  if (h->method) {
    fio_str_info_s m = fiobj_obj2cstr(h->method);
    s->is_head = m.len == 4 && !memcmp(m.data, "HEAD", 4);
  }
  if (s->hdr_over)
    s->reject = 431;
  else if (!h->method)
    s->reject = 400;
  else if (!fin && s->clen > 0 &&
           (uint64_t)s->clen > e->p.settings->max_body_size)
    s->reject = 413;
  if (s->reject) {
    s->body.delivered = 1;
    h3_reject(s, s->reject);
  } else if (fin || !s->clen) {
    s->body.delivered = 1;
  } else {
    h3_plan_body(s);
  }
  return 0;
  (void)conn;
  (void)stream_id;
}

static void h3_credit(h3_conn_s *c, int64_t stream_id, size_t n) {
  ngtcp2_conn_extend_max_stream_offset(c->qc, stream_id, n);
  ngtcp2_conn_extend_max_offset(c->qc, n);
}

static int h3_recv_data_cb(nghttp3_conn *conn, int64_t stream_id,
                           const uint8_t *data, size_t len,
                           void *conn_user_data, void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  h3_ep_s *e = c->e;
  h3_stream_s *s = stream_user_data;
  if (!s || s->body.discard || s->responded) {
    h3_credit(c, stream_id, len);
    return 0;
  }
  if (s->body.len + len > e->p.settings->max_body_size) {
    h3_credit(c, stream_id, len);
    h3_reject(s, 413);
    return 0;
  }
  size_t credit = len;
  if (s->body.mode == HTTP1_BODY_NONE && !s->body.plain) {
    /* no body was planned (content-length: 0) */
  } else if (s->body.plain) {
    fiobj_data_write(s->h.body, (void *)data, len);
  } else if (s->body.mode == HTTP1_BODY_EXTERN) {
    if (s->body.len + len > s->body.cap) {
      h3_credit(c, stream_id, len);
      h3_reject(s, 400);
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
        h3_credit(c, stream_id, len);
        h3_reject(s, 500);
        return 0;
      }
      s->body.data = grown;
      s->body.cap = cap;
    }
    memcpy(s->body.data + s->body.len, data, len);
  }
  s->body.len += len;
  if (credit)
    h3_credit(c, stream_id, credit);
  return 0;
  (void)conn;
}

static int h3_deferred_consume_cb(nghttp3_conn *conn, int64_t stream_id,
                                  size_t consumed, void *conn_user_data,
                                  void *stream_user_data) {
  h3_credit(conn_user_data, stream_id, consumed);
  return 0;
  (void)conn;
  (void)stream_user_data;
}

static int h3_end_stream_cb(nghttp3_conn *conn, int64_t stream_id,
                            void *conn_user_data, void *stream_user_data) {
  h3_stream_s *s = stream_user_data;
  if (!s)
    return 0;
  s->rx_done = 1;
  if (!s->head_done || s->body.discard || s->responded || s->app)
    return 0;
  stream_ready(s);
  return 0;
  (void)conn;
  (void)stream_id;
  (void)conn_user_data;
}

static int h3_stream_close_cb(nghttp3_conn *conn, int64_t stream_id,
                              uint64_t app_error_code, void *conn_user_data,
                              void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  h3_stream_s *s = stream_user_data;
  /* streams that end in an error before they were answered are counted */
  if (app_error_code != NGHTTP3_H3_NO_ERROR && (!s || !s->out_eof) &&
      ngtcp2_is_bidi_stream(stream_id)) {
    atomic_fetch_add(&st_resets, 1);
    if (bucket_take(&c->rst))
      c->abuse = 1;
  }
  if (!s) {
    if (ngtcp2_is_bidi_stream(stream_id))
      stream_credit(c);
    return 0;
  }
  nghttp3_conn_set_stream_user_data(conn, stream_id, NULL);
  stream_dead(s);
  if (s->app)
    s->credit = 1;
  else
    stream_credit(c);
  stream_drop(s);
  conn_dirty(c);
  return 0;
}

static int h3_acked_cb(nghttp3_conn *conn, int64_t stream_id, uint64_t datalen,
                       void *conn_user_data, void *stream_user_data) {
  h3_stream_s *s = stream_user_data;
  if (!s)
    return 0;
  while (datalen && s->out_head) {
    h3_chunk_s *ch = s->out_head;
    const size_t avail = ch->len - s->ack_off;
    if (datalen < avail) {
      s->ack_off += (size_t)datalen;
      break;
    }
    if (ch == s->rd)
      break;
    datalen -= avail;
    s->ack_off = 0;
    s->out_head = ch->next;
    if (!s->out_head)
      s->out_tail = &s->out_head;
    if (ch->dealloc)
      ch->dealloc((void *)ch->data);
    free(ch);
  }
  return 0;
  (void)conn;
  (void)stream_id;
  (void)conn_user_data;
}

static int h3_stop_sending_cb(nghttp3_conn *conn, int64_t stream_id,
                              uint64_t app_error_code, void *conn_user_data,
                              void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  ngtcp2_conn_shutdown_stream_read(c->qc, 0, stream_id, app_error_code);
  return 0;
  (void)conn;
  (void)stream_user_data;
}

static int h3_reset_stream_cb(nghttp3_conn *conn, int64_t stream_id,
                              uint64_t app_error_code, void *conn_user_data,
                              void *stream_user_data) {
  h3_conn_s *c = conn_user_data;
  ngtcp2_conn_shutdown_stream_write(c->qc, 0, stream_id, app_error_code);
  return 0;
  (void)conn;
  (void)stream_user_data;
}

static void h3_rand_cb(uint8_t *dest, size_t destlen) {
  RAND_bytes(dest, (int)destlen);
}

static const nghttp3_callbacks H3_CBS = {
    .acked_stream_data = h3_acked_cb,
    .stream_close = h3_stream_close_cb,
    .recv_data = h3_recv_data_cb,
    .deferred_consume = h3_deferred_consume_cb,
    .begin_headers = h3_begin_headers_cb,
    .recv_header = h3_recv_header_cb,
    .end_headers = h3_end_headers_cb,
    .stop_sending = h3_stop_sending_cb,
    .end_stream = h3_end_stream_cb,
    .reset_stream = h3_reset_stream_cb,
    .rand = h3_rand_cb,
};

static int conn_setup_h3(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  if (c->h3)
    return 0;
  if (ngtcp2_conn_get_streams_uni_left(c->qc) < 3)
    return -1;
  nghttp3_settings settings;
  nghttp3_settings_default(&settings);
  settings.max_field_section_size = e->o.max_header_list_size;
  settings.qpack_max_dtable_capacity = 4096;
  settings.qpack_blocked_streams = 100;
  if (nghttp3_conn_server_new(&c->h3, &H3_CBS, &settings, nghttp3_mem_default(),
                              c))
    return -1;
  const ngtcp2_transport_params *p =
      ngtcp2_conn_get_local_transport_params(c->qc);
  nghttp3_conn_set_max_client_streams_bidi(c->h3, p->initial_max_streams_bidi);
  int64_t ctrl, enc, dec;
  if (ngtcp2_conn_open_uni_stream(c->qc, &ctrl, NULL) ||
      nghttp3_conn_bind_control_stream(c->h3, ctrl) ||
      ngtcp2_conn_open_uni_stream(c->qc, &enc, NULL) ||
      ngtcp2_conn_open_uni_stream(c->qc, &dec, NULL) ||
      nghttp3_conn_bind_qpack_streams(c->h3, enc, dec))
    return -1;
  return 0;
}

/* ---- ngtcp2 callbacks ---- */

static void conn_app_error(h3_conn_s *c, int nghttp3_rv) {
  ngtcp2_ccerr_set_application_error(
      &c->err, nghttp3_err_infer_quic_app_error_code(nghttp3_rv), NULL, 0);
}

static int q_recv_tx_key(ngtcp2_conn *qc, ngtcp2_encryption_level level,
                         void *user_data) {
  if (level != NGTCP2_ENCRYPTION_LEVEL_1RTT)
    return 0;
  return conn_setup_h3(user_data) ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
  (void)qc;
}

static int q_handshake_completed(ngtcp2_conn *qc, void *user_data) {
  h3_conn_s *c = user_data;
  if (!c->handshook) {
    c->handshook = 1;
    c->e->nhandshake--;
    atomic_fetch_add(&st_handshakes, 1);
  }
  return 0;
  (void)qc;
}

static int q_recv_stream_data(ngtcp2_conn *qc, uint32_t flags,
                              int64_t stream_id, uint64_t offset,
                              const uint8_t *data, size_t datalen,
                              void *user_data, void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (!c->h3)
    return NGTCP2_ERR_CALLBACK_FAILURE;
  const nghttp3_ssize n = nghttp3_conn_read_stream(
      c->h3, stream_id, data, datalen, flags & NGTCP2_STREAM_DATA_FLAG_FIN);
  if (n == NGHTTP3_ERR_MALFORMED_HTTP_HEADER ||
      n == NGHTTP3_ERR_MALFORMED_HTTP_MESSAGING) {
    /* a malformed request ends its stream, not the connection */
    ngtcp2_conn_shutdown_stream(qc, 0, stream_id, NGHTTP3_H3_MESSAGE_ERROR);
    nghttp3_conn_shutdown_stream_read(c->h3, stream_id);
    return 0;
  }
  if (n < 0) {
    conn_app_error(c, (int)n);
    return NGTCP2_ERR_CALLBACK_FAILURE;
  }
  h3_credit(c, stream_id, (size_t)n);
  return 0;
  (void)qc;
  (void)offset;
  (void)stream_user_data;
}

static int q_acked_stream_data(ngtcp2_conn *qc, int64_t stream_id,
                               uint64_t offset, uint64_t datalen,
                               void *user_data, void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (c->h3 && nghttp3_conn_add_ack_offset(c->h3, stream_id, datalen))
    return NGTCP2_ERR_CALLBACK_FAILURE;
  return 0;
  (void)qc;
  (void)offset;
  (void)stream_user_data;
}

static int q_stream_close(ngtcp2_conn *qc, uint32_t flags, int64_t stream_id,
                          uint64_t rx_app_error_code,
                          uint64_t tx_app_error_code, void *user_data,
                          void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (!(flags & NGTCP2_STREAM_CLOSE_FLAG_APP_ERROR_CODE_SET))
    rx_app_error_code = NGHTTP3_H3_NO_ERROR;
  if (c->h3) {
    const int rv = nghttp3_conn_close_stream(c->h3, stream_id, rx_app_error_code);
    if (rv == NGHTTP3_ERR_STREAM_NOT_FOUND) {
      /* opened and cancelled before a byte of a request arrived */
      if (ngtcp2_is_bidi_stream(stream_id)) {
        ngtcp2_conn_extend_max_streams_bidi(qc, 1);
        if (rx_app_error_code != NGHTTP3_H3_NO_ERROR) {
          atomic_fetch_add(&st_resets, 1);
          if (bucket_take(&c->rst))
            c->abuse = 1;
        }
      }
    } else if (rv) {
      conn_app_error(c, rv);
      return NGTCP2_ERR_CALLBACK_FAILURE;
    }
  }
  return 0;
  (void)tx_app_error_code;
  (void)stream_user_data;
}

static int q_stream_reset(ngtcp2_conn *qc, int64_t stream_id,
                          uint64_t final_size, uint64_t app_error_code,
                          void *user_data, void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (!c->h3)
    return 0;
  if (nghttp3_conn_shutdown_stream_read(c->h3, stream_id))
    return NGTCP2_ERR_CALLBACK_FAILURE;
  /* a request that will never be complete gets no response */
  h3_stream_s *s = nghttp3_conn_get_stream_user_data(c->h3, stream_id);
  if (ngtcp2_is_bidi_stream(stream_id) && (!s || (!s->rx_done && !s->responded)))
    ngtcp2_conn_shutdown_stream_write(qc, 0, stream_id,
                                      NGHTTP3_H3_REQUEST_INCOMPLETE);
  return 0;
  (void)final_size;
  (void)app_error_code;
  (void)stream_user_data;
}

static int q_stream_stop_sending(ngtcp2_conn *qc, int64_t stream_id,
                                 uint64_t app_error_code, void *user_data,
                                 void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (c->h3 && nghttp3_conn_shutdown_stream_read(c->h3, stream_id))
    return NGTCP2_ERR_CALLBACK_FAILURE;
  return 0;
  (void)qc;
  (void)app_error_code;
  (void)stream_user_data;
}

static int q_extend_max_stream_data(ngtcp2_conn *qc, int64_t stream_id,
                                    uint64_t max_data, void *user_data,
                                    void *stream_user_data) {
  h3_conn_s *c = user_data;
  if (c->h3 && nghttp3_conn_unblock_stream(c->h3, stream_id))
    return NGTCP2_ERR_CALLBACK_FAILURE;
  return 0;
  (void)qc;
  (void)max_data;
  (void)stream_user_data;
}

static int q_extend_max_remote_streams_bidi(ngtcp2_conn *qc,
                                            uint64_t max_streams,
                                            void *user_data) {
  h3_conn_s *c = user_data;
  if (c->h3)
    nghttp3_conn_set_max_client_streams_bidi(c->h3, max_streams);
  return 0;
  (void)qc;
}

static void q_rand(uint8_t *dest, size_t destlen,
                   const ngtcp2_rand_ctx *rand_ctx) {
  RAND_bytes(dest, (int)destlen);
  (void)rand_ctx;
}

static int q_new_cid(ngtcp2_conn *qc, ngtcp2_cid *cid,
                     ngtcp2_stateless_reset_token *token, size_t cidlen,
                     void *user_data) {
  h3_conn_s *c = user_data;
  RAND_bytes(cid->data, (int)cidlen);
  cid->datalen = cidlen;
  if (ngtcp2_crypto_generate_stateless_reset_token(
          token->data, c->e->secret, sizeof(c->e->secret), cid) ||
      map_add(c, cid->data, cid->datalen))
    return NGTCP2_ERR_CALLBACK_FAILURE;
  return 0;
  (void)qc;
}

static int q_remove_cid(ngtcp2_conn *qc, const ngtcp2_cid *cid,
                        void *user_data) {
  map_del(user_data, cid->data, cid->datalen);
  return 0;
  (void)qc;
}

static int q_path_validation(ngtcp2_conn *qc, uint32_t flags,
                             const ngtcp2_path *path,
                             const ngtcp2_path *fallback_path,
                             ngtcp2_path_validation_result res,
                             void *user_data) {
  h3_conn_s *c = user_data;
  if (res == NGTCP2_PATH_VALIDATION_RESULT_SUCCESS &&
      path->remote.addrlen <= sizeof(c->peer)) {
    memcpy(&c->peer, path->remote.addr, path->remote.addrlen);
    c->peer_len = (socklen_t)path->remote.addrlen;
  }
  return 0;
  (void)qc;
  (void)flags;
  (void)fallback_path;
}

static ngtcp2_conn *ref_get_conn(ngtcp2_crypto_conn_ref *ref) {
  return ((h3_conn_s *)ref->user_data)->qc;
}

static const ngtcp2_callbacks Q_CBS = {
    .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb,
    .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
    .handshake_completed = q_handshake_completed,
    .encrypt = ngtcp2_crypto_encrypt_cb,
    .decrypt = ngtcp2_crypto_decrypt_cb,
    .hp_mask = ngtcp2_crypto_hp_mask_cb,
    .recv_stream_data = q_recv_stream_data,
    .acked_stream_data_offset = q_acked_stream_data,
    .rand = q_rand,
    .remove_connection_id = q_remove_cid,
    .update_key = ngtcp2_crypto_update_key_cb,
    .path_validation = q_path_validation,
    .stream_reset = q_stream_reset,
    .extend_max_remote_streams_bidi = q_extend_max_remote_streams_bidi,
    .extend_max_stream_data = q_extend_max_stream_data,
    .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
    .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
    .stream_stop_sending = q_stream_stop_sending,
    .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
    .recv_tx_key = q_recv_tx_key,
    .get_new_connection_id2 = q_new_cid,
    .get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb,
    .stream_close2 = q_stream_close,
};

/* ---- sending ---- */

/* Sends `len` bytes as datagrams of `gso` bytes (the last may be shorter).
 * Returns how many bytes the socket did not take, to be sent later. */
static size_t ep_send(h3_ep_s *e, const struct sockaddr *to, socklen_t tolen,
                      const uint8_t *buf, size_t len, size_t gso) {
  if (!gso || gso > len)
    gso = len;
#ifdef UDP_SEGMENT
  if (!e->no_gso && len > gso) {
    struct iovec iov = {.iov_base = (void *)buf, .iov_len = len};
    char ctl[CMSG_SPACE(sizeof(uint16_t))] = {0};
    struct msghdr msg = {.msg_name = (void *)to,
                         .msg_namelen = tolen,
                         .msg_iov = &iov,
                         .msg_iovlen = 1,
                         .msg_control = ctl,
                         .msg_controllen = sizeof(ctl)};
    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_UDP;
    cm->cmsg_type = UDP_SEGMENT;
    cm->cmsg_len = CMSG_LEN(sizeof(uint16_t));
    const uint16_t seg = (uint16_t)gso;
    memcpy(CMSG_DATA(cm), &seg, sizeof(seg));
    ssize_t r;
    do {
      r = sendmsg(e->fd, &msg, 0);
    } while (r < 0 && errno == EINTR);
    if (r >= 0) {
      atomic_fetch_add(&st_tx, (len + gso - 1) / gso);
      atomic_fetch_add(&st_tx_bytes, len);
      return 0;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS) {
      atomic_fetch_add(&st_blocked, 1);
      return len;
    }
    e->no_gso = 1;
  }
#endif
  size_t off = 0;
  while (off < len) {
    const size_t k = len - off > gso ? gso : len - off;
    const ssize_t r = sendto(e->fd, buf + off, k, 0, to, tolen);
    if (r < 0) {
      if (errno == EINTR)
        continue;
      if (errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS) {
        atomic_fetch_add(&st_blocked, 1);
        return len - off;
      }
    } else {
      atomic_fetch_add(&st_tx, 1);
      atomic_fetch_add(&st_tx_bytes, k);
    }
    off += k;
  }
  return 0;
}

static void conn_dirty(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  if (c->dirty || c->dead)
    return;
  c->dirty = 1;
  c->refs++;
  c->dirty_next = e->dirty_head;
  e->dirty_head = c;
}

/* Forgets the connection: nothing more is sent or read for it. Streams the
 * application still holds stay, unreachable, until it lets go of them. */
static void conn_drop(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  if (c->dead)
    return;
  c->dead = 1;
  c->refs++;
  heap_remove(c);
  map_del_conn(c);
  atomic_fetch_sub(&e->nconns, 1);
  atomic_fetch_sub(&st_open, 1);
  if (!c->handshook)
    e->nhandshake--;
  for (h3_stream_s *s = c->streams.next, *next; s != &c->streams; s = next) {
    next = s->next;
    if (!s->ng_open)
      continue;
    stream_dead(s);
    stream_drop(s);
  }
  if (c->h3)
    nghttp3_conn_del(c->h3);
  if (c->ssl) {
    SSL_set_app_data(c->ssl, NULL);
    SSL_free(c->ssl);
  }
  if (c->octx)
    ngtcp2_crypto_ossl_ctx_del(c->octx);
  if (c->qc)
    ngtcp2_conn_del(c->qc);
  c->h3 = NULL;
  c->ssl = NULL;
  c->octx = NULL;
  c->qc = NULL;
  free(c->pend);
  c->pend = NULL;
  c->pend_len = 0;
  if (c->next) {
    c->prev->next = c->next;
    c->next->prev = c->prev;
    if (c->streams.next != &c->streams) {
      c->next = &e->zombies;
      c->prev = e->zombies.prev;
      e->zombies.prev->next = c;
      e->zombies.prev = c;
    } else {
      c->next = c->prev = NULL;
      conn_unref(c);
    }
  }
  conn_unref(c);
}

/* Tells the peer why (`c->err`) and forgets the connection. */
static void conn_close(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  if (c->dead)
    return;
  if (!ngtcp2_conn_in_closing_period(c->qc) &&
      !ngtcp2_conn_in_draining_period(c->qc)) {
    ngtcp2_path_storage ps;
    ngtcp2_pkt_info pi;
    ngtcp2_path_storage_zero(&ps);
    const ngtcp2_ssize n = ngtcp2_conn_write_connection_close(
        c->qc, &ps.path, &pi, e->txbuf, H3_TXBUF, &c->err, now_ns());
    if (n > 0)
      ep_send(e, (struct sockaddr *)&c->peer, c->peer_len, e->txbuf, (size_t)n,
              0);
  }
  conn_drop(c);
}

static ngtcp2_ssize write_pkt_cb(ngtcp2_conn *qc, ngtcp2_path *path,
                                 ngtcp2_pkt_info *pi, uint8_t *dest,
                                 size_t destlen, ngtcp2_tstamp ts,
                                 void *user_data) {
  h3_conn_s *c = user_data;
  nghttp3_vec vec[16];
  for (;;) {
    int64_t sid = -1;
    int fin = 0;
    nghttp3_ssize cnt = 0;
    if (c->h3 && ngtcp2_conn_get_max_data_left(qc)) {
      cnt = nghttp3_conn_writev_stream(c->h3, &sid, &fin, vec, 16);
      if (cnt < 0) {
        conn_app_error(c, (int)cnt);
        return NGTCP2_ERR_CALLBACK_FAILURE;
      }
    }
    ngtcp2_ssize ndata = -1;
    uint32_t flags = NGTCP2_WRITE_STREAM_FLAG_MORE;
    if (fin)
      flags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
    const ngtcp2_ssize n =
        ngtcp2_conn_writev_stream(qc, path, pi, dest, destlen, &ndata, flags,
                                  sid, (const ngtcp2_vec *)vec, (size_t)cnt, ts);
    if (n < 0) {
      switch (n) {
      case NGTCP2_ERR_STREAM_DATA_BLOCKED:
        nghttp3_conn_block_stream(c->h3, sid);
        continue;
      case NGTCP2_ERR_STREAM_SHUT_WR:
        nghttp3_conn_shutdown_stream_write(c->h3, sid);
        continue;
      case NGTCP2_ERR_WRITE_MORE:
        if (nghttp3_conn_add_write_offset(c->h3, sid, (size_t)ndata))
          return NGTCP2_ERR_CALLBACK_FAILURE;
        continue;
      }
      ngtcp2_ccerr_set_liberr(&c->err, (int)n, NULL, 0);
      return n;
    }
    if (ndata >= 0 && nghttp3_conn_add_write_offset(c->h3, sid, (size_t)ndata))
      return NGTCP2_ERR_CALLBACK_FAILURE;
    return n;
  }
}

static void conn_stash(h3_conn_s *c, const struct sockaddr *to,
                       socklen_t tolen, const uint8_t *buf, size_t len,
                       size_t gso) {
  uint8_t *p = malloc(len);
  if (!p)
    return;
  memcpy(p, buf, len);
  free(c->pend);
  c->pend = p;
  c->pend_len = len;
  c->pend_gso = gso;
  memcpy(&c->pend_to, to, tolen);
  c->pend_tolen = tolen;
}

static void conn_write(h3_conn_s *c) {
  h3_ep_s *e = c->e;
  uint64_t retry_at = UINT64_MAX;
  if (c->pend_len) {
    const size_t left =
        ep_send(e, (struct sockaddr *)&c->pend_to, c->pend_tolen, c->pend,
                c->pend_len, c->pend_gso);
    if (left) {
      memmove(c->pend, c->pend + c->pend_len - left, left);
      c->pend_len = left;
      heap_update(c, now_ns() + NGTCP2_MILLISECONDS);
      return;
    }
    c->pend_len = 0;
  }
  const ngtcp2_tstamp ts = now_ns();
  ngtcp2_path_storage ps;
  ngtcp2_pkt_info pi;
  size_t gso = 0;
  ngtcp2_path_storage_zero(&ps);
  const ngtcp2_ssize n = ngtcp2_conn_write_aggregate_pkt(
      c->qc, &ps.path, &pi, e->txbuf, H3_TXBUF, &gso, write_pkt_cb, ts);
  if (n < 0) {
    if (c->err.error_code == NGTCP2_NO_ERROR &&
        c->err.type == NGTCP2_CCERR_TYPE_TRANSPORT)
      ngtcp2_ccerr_set_liberr(&c->err, (int)n, NULL, 0);
    conn_close(c);
    return;
  }
  if (n > 0) {
    const size_t left =
        ep_send(e, (const struct sockaddr *)ps.path.remote.addr,
                (socklen_t)ps.path.remote.addrlen, e->txbuf, (size_t)n, gso);
    if (left) {
      conn_stash(c, (const struct sockaddr *)ps.path.remote.addr,
                 (socklen_t)ps.path.remote.addrlen, e->txbuf + (size_t)n - left,
                 left, gso);
      retry_at = ts + NGTCP2_MILLISECONDS;
    }
  }
  const uint64_t exp = ngtcp2_conn_get_expiry(c->qc);
  heap_update(c, exp < retry_at ? exp : retry_at);
}

/* PINGs keep a connection open while a request of it is being answered. */
static void conn_keepalive(h3_conn_s *c) {
  const uint8_t busy = c->napp || c->streams.next != &c->streams;
  if (busy == c->keepalive)
    return;
  c->keepalive = busy;
  ngtcp2_conn_set_keep_alive_timeout(
      c->qc, busy ? (ngtcp2_duration)c->e->o.idle_timeout * NGTCP2_SECONDS / 3
                  : UINT64_MAX);
}

static void conn_goaway(h3_conn_s *c) {
  if (c->goaway || c->dead)
    return;
  c->goaway = 1;
  if (c->h3 && !nghttp3_conn_shutdown(c->h3))
    atomic_fetch_add(&st_goaway, 1);
  conn_dirty(c);
}

static void ep_flush(h3_ep_s *e) {
  h3_conn_s *c;
  while ((c = e->dirty_head)) {
    e->dirty_head = c->dirty_next;
    c->dirty = 0;
    if (!c->dead) {
      if (c->abuse) {
        ngtcp2_ccerr_set_application_error(&c->err, NGHTTP3_H3_EXCESSIVE_LOAD,
                                           NULL, 0);
        atomic_fetch_add(&st_abuse, 1);
        c->kill = 1;
      }
      if (c->kill) {
        conn_close(c);
      } else {
        conn_keepalive(c);
        conn_write(c);
        if (!c->dead && c->goaway && !c->napp &&
            c->streams.next == &c->streams) {
          ngtcp2_ccerr_set_application_error(&c->err, NGHTTP3_H3_NO_ERROR, NULL,
                                             0);
          conn_close(c);
        }
      }
    }
    conn_unref(c);
  }
}

/* Applies what other threads asked of streams since the last run. */
static void touch_run(h3_ep_s *e) {
  h3_stream_s *s;
  while ((s = e->touch_head)) {
    e->touch_head = s->touch_next;
    s->touched = 0;
    h3_conn_s *c = s->c;
    if (stream_live(s) && c->h3) {
      if (s->abort_req) {
        s->abort_req = 0;
        ngtcp2_conn_shutdown_stream(c->qc, 0, s->id, NGHTTP3_H3_INTERNAL_ERROR);
      } else if (s->deferred && (s->out_eof || s->rd || s->file_left)) {
        s->deferred = 0;
        nghttp3_conn_resume_stream(c->h3, s->id);
      }
      conn_dirty(c);
    }
    stream_drop(s);
  }
}

/* Runs the handlers of the requests that became complete. The lock is
 * released around each handler. */
static void ep_dispatch(h3_ep_s *e) {
  if (e->dispatching)
    return;
  e->dispatching = 1;
  h3_stream_s *s;
  while ((s = e->ready_head)) {
    e->ready_head = s->ready_next;
    if (!e->ready_head)
      e->ready_tail = &e->ready_head;
    if (stream_live(s) && !s->responded && !s->app) {
      s->app = 1;
      s->holds++;
      s->c->napp++;
      s->body.delivered = 1;
      atomic_fetch_add(&st_requests, 1);
      s->in_handler = 1;
      UNLOCK(e);
      http_on_request_handler______internal(&s->h, e->p.settings);
      LOCK(e);
      s->in_handler = 0;
      if (s->app && !s->paused)
        http_finish(&s->h);
      if (e->closed && s->app) {
        /* closed under the handler: a paused request is never resumed */
        s->app = 0;
        s->holds--;
      }
    }
    stream_drop(s);
  }
  e->dispatching = 0;
}

static void ep_run_due(h3_ep_s *e) {
  const uint64_t now = now_ns();
  while (e->heap_n && e->heap[1]->wake <= now) {
    h3_conn_s *c = e->heap[1];
    heap_remove(c);
    const int rv = ngtcp2_conn_handle_expiry(c->qc, now);
    if (rv == NGTCP2_ERR_IDLE_CLOSE || rv == NGTCP2_ERR_HANDSHAKE_TIMEOUT) {
      conn_drop(c);
      continue;
    }
    if (rv) {
      ngtcp2_ccerr_set_liberr(&c->err, rv, NULL, 0);
      c->kill = 1;
    }
    conn_dirty(c);
  }
}

typedef struct {
  h3_ep_s *e;
  uint64_t at;
} h3_timer_s;

static void task_lost(intptr_t uuid, void *udata) {}

static void timer_io_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h3_on_close)
    return;
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  if (e->armed_at == (uint64_t)(uintptr_t)udata) {
    e->armed_at = 0;
    ep_settle(e, 1);
  }
  UNLOCK(e);
}

/* Timers fire on any reactor thread; the work is done under the socket's
 * protocol lock like everything else. */
static void timer_task(void *arg) {
  h3_timer_s *t = arg;
  fio_defer_io_task(t->e->p.uuid, .type = FIO_PR_LOCK_TASK,
                    .task = timer_io_task, .udata = (void *)(uintptr_t)t->at,
                    .fallback = task_lost);
}

static void timer_done(void *arg) {
  h3_timer_s *t = arg;
  ep_unref(t->e);
  free(t);
}

/* Keeps one timer armed for the connection that needs a call soonest. */
static void ep_arm(h3_ep_s *e) {
  if (!e->heap_n || e->closed)
    return;
  const uint64_t at = e->heap[1]->wake, now = now_ns();
  if (e->armed_at && e->armed_at <= at)
    return;
  h3_timer_s *t = malloc(sizeof(*t));
  if (!t)
    return;
  const uint64_t ms = at <= now ? 1 : (at - now + 999999) / 1000000;
  t->e = e;
  t->at = at;
  e->armed_at = at;
  atomic_fetch_add(&e->refs, 1);
  if (fio_run_every((size_t)ms, 1, timer_task, t, timer_done) == -1) {
    e->armed_at = 0;
    timer_done(t);
  }
}

/* Brings the endpoint up to date after any event: stream requests from
 * other threads, packets to send, handlers to run, timers that are due. */
static void ep_settle(h3_ep_s *e, int dispatch) {
  if (e->closed)
    return;
  for (int round = 0; round < H3_SETTLE_ROUNDS; round++) {
    touch_run(e);
    ep_flush(e);
    if (dispatch)
      ep_dispatch(e);
    if (e->closed)
      return;
    ep_run_due(e);
    if (!e->dirty_head && !e->touch_head)
      break;
  }
  ep_flush(e);
  if (e->touch_head)
    ep_kick(e);
  ep_arm(e);
  if (e->draining && !e->closing && e->conns.next == &e->conns) {
    /* drained: the last connection is gone */
    e->closing = 1;
    fio_close(e->p.uuid);
  }
}

static void pump_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h3_on_close)
    return;
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  atomic_store(&e->pump_due, 0);
  ep_settle(e, 1);
  UNLOCK(e);
}

/* Any thread, endpoint locked: has a reactor thread settle the endpoint. */
static void ep_kick(h3_ep_s *e) {
  if (e->closed || e->dispatching)
    return;
  if (!atomic_exchange(&e->pump_due, 1))
    fio_defer_io_task(e->p.uuid, .type = FIO_PR_LOCK_TASK, .task = pump_task,
                      .fallback = task_lost);
  if (!fjl_on_reactor())
    fjl_wake();
}

/* ---- connections ---- */

static int alpn_select(void *udata, const unsigned char **out,
                       unsigned char *outlen, const unsigned char *in,
                       unsigned int inlen) {
  for (unsigned int i = 0; i + 1 <= inlen; i += 1u + in[i])
    if (in[i] == 2 && i + 3 <= inlen && !memcmp(in + i + 1, "h3", 2)) {
      *out = in + i + 1;
      *outlen = 2;
      return SSL_TLSEXT_ERR_OK;
    }
  return SSL_TLSEXT_ERR_ALERT_FATAL;
  (void)udata;
}

static h3_conn_s *conn_new(h3_ep_s *e, const ngtcp2_pkt_hd *hd,
                           const struct sockaddr *peer, socklen_t peer_len,
                           const ngtcp2_cid *odcid,
                           ngtcp2_token_type token_type) {
  h3_conn_s *c = calloc(1, sizeof(*c));
  if (!c)
    return NULL;
  c->e = e;
  c->refs = 1;
  c->streams.next = c->streams.prev = &c->streams;
  memcpy(&c->peer, peer, peer_len);
  c->peer_len = peer_len;
  ngtcp2_ccerr_default(&c->err);
  c->rst = (h3_bucket_s){.tokens = e->o.reset_burst,
                         .burst = e->o.reset_burst,
                         .rate = e->o.reset_rate,
                         .last = now_ns()};

  ngtcp2_cid scid;
  scid.datalen = H3_SCIDLEN;
  RAND_bytes(scid.data, H3_SCIDLEN);

  ngtcp2_settings settings;
  ngtcp2_settings_default(&settings);
  settings.initial_ts = now_ns();
  settings.token = hd->token;
  settings.tokenlen = hd->tokenlen;
  settings.token_type = token_type;
  settings.max_stream_window = (uint64_t)e->o.initial_window_size * 4;
  settings.max_window = (uint64_t)e->o.connection_window_size * 4;

  ngtcp2_transport_params params;
  ngtcp2_transport_params_default(&params);
  params.initial_max_stream_data_bidi_local = e->o.initial_window_size;
  params.initial_max_stream_data_bidi_remote = e->o.initial_window_size;
  params.initial_max_stream_data_uni = 256 << 10;
  params.initial_max_data = e->o.connection_window_size;
  params.initial_max_streams_bidi = e->o.max_concurrent_streams;
  params.initial_max_streams_uni = 3;
  params.max_idle_timeout = (ngtcp2_duration)e->o.idle_timeout * NGTCP2_SECONDS;
  params.active_connection_id_limit = 7;
  params.stateless_reset_token_present = 1;
  ngtcp2_crypto_generate_stateless_reset_token(
      params.stateless_reset_token, e->secret, sizeof(e->secret), &scid);
  if (odcid) {
    params.original_dcid = *odcid;
    params.retry_scid = hd->dcid;
    params.retry_scid_present = 1;
  } else {
    params.original_dcid = hd->dcid;
  }
  params.original_dcid_present = 1;

  ngtcp2_path path = {
      .local = {.addr = (ngtcp2_sockaddr *)&e->local, .addrlen = e->local_len},
      .remote = {.addr = (ngtcp2_sockaddr *)&c->peer, .addrlen = peer_len},
  };
  if (ngtcp2_conn_server_new(&c->qc, &hd->scid, &scid, &path, hd->version,
                             &Q_CBS, &settings, &params, NULL, c)) {
    free(c);
    return NULL;
  }
  c->ssl = fio_tls_quic_ssl(e->tls, e);
  c->ref.get_conn = ref_get_conn;
  c->ref.user_data = c;
  if (!c->ssl || !SSL_set_min_proto_version(c->ssl, TLS1_3_VERSION) ||
      ngtcp2_crypto_ossl_ctx_new(&c->octx, c->ssl) ||
      ngtcp2_crypto_ossl_configure_server_session(c->ssl) ||
      map_add(c, hd->dcid.data, hd->dcid.datalen) ||
      map_add(c, scid.data, scid.datalen)) {
    map_del_conn(c);
    if (c->ssl)
      SSL_free(c->ssl);
    if (c->octx)
      ngtcp2_crypto_ossl_ctx_del(c->octx);
    ngtcp2_conn_del(c->qc);
    free(c);
    return NULL;
  }
  SSL_set_app_data(c->ssl, &c->ref);
  SSL_set_accept_state(c->ssl);
  ngtcp2_conn_set_tls_native_handle(c->qc, c->octx);

  c->next = &e->conns;
  c->prev = e->conns.prev;
  e->conns.prev->next = c;
  e->conns.prev = c;
  atomic_fetch_add(&e->nconns, 1);
  e->nhandshake++;
  atomic_fetch_add(&st_conns, 1);
  atomic_fetch_add(&st_open, 1);
  return c;
}

static void send_retry(h3_ep_s *e, const ngtcp2_pkt_hd *hd,
                       const struct sockaddr *peer, socklen_t peer_len) {
  uint8_t token[NGTCP2_CRYPTO_MAX_RETRY_TOKENLEN], buf[512];
  ngtcp2_cid scid;
  scid.datalen = H3_SCIDLEN;
  RAND_bytes(scid.data, H3_SCIDLEN);
  const ngtcp2_ssize tl = ngtcp2_crypto_generate_retry_token(
      token, e->secret, sizeof(e->secret), hd->version, peer, peer_len, &scid,
      &hd->dcid, now_ns());
  if (tl < 0)
    return;
  const ngtcp2_ssize n = ngtcp2_crypto_write_retry(
      buf, sizeof(buf), hd->version, &hd->scid, &scid, &hd->dcid, token,
      (size_t)tl);
  if (n > 0 && !ep_send(e, peer, peer_len, buf, (size_t)n, 0))
    atomic_fetch_add(&st_retry, 1);
}

/* Answers a packet for a connection this endpoint does not know, so the
 * sender stops. The answer is shorter than the packet and rate limited. */
static void send_stateless_reset(h3_ep_s *e, const uint8_t *dcid,
                                 size_t dcidlen, size_t pktlen,
                                 const struct sockaddr *peer,
                                 socklen_t peer_len) {
  if (pktlen < 43 || dcidlen > NGTCP2_MAX_CIDLEN || bucket_take(&e->stateless))
    return;
  ngtcp2_cid cid;
  ngtcp2_cid_init(&cid, dcid, dcidlen);
  ngtcp2_stateless_reset_token token;
  if (ngtcp2_crypto_generate_stateless_reset_token(token.data, e->secret,
                                                   sizeof(e->secret), &cid))
    return;
  uint8_t rnd[64], buf[64];
  RAND_bytes(rnd, sizeof(rnd));
  /* shorter than what it answers, and of no fixed length */
  size_t total = 41 + (size_t)(rnd[0] & 7);
  if (total > pktlen - 1)
    total = pktlen - 1;
  const ngtcp2_ssize n = ngtcp2_pkt_write_stateless_reset2(
      buf, total, &token, rnd + 1,
      total - NGTCP2_STATELESS_RESET_TOKENLEN - 1);
  if (n > 0 && !ep_send(e, peer, peer_len, buf, (size_t)n, 0))
    atomic_fetch_add(&st_stateless, 1);
}

static void on_packet(h3_ep_s *e, const uint8_t *data, size_t len,
                      const struct sockaddr *peer, socklen_t peer_len) {
  ngtcp2_version_cid vc;
  int rv = ngtcp2_pkt_decode_version_cid(&vc, data, len, H3_SCIDLEN);
  if (rv == NGTCP2_ERR_VERSION_NEGOTIATION) {
    if (len < NGTCP2_MAX_UDP_PAYLOAD_SIZE || bucket_take(&e->stateless))
      return;
    uint8_t buf[256], r;
    const uint32_t versions[] = {NGTCP2_PROTO_VER_V1, NGTCP2_PROTO_VER_V2};
    RAND_bytes(&r, 1);
    const ngtcp2_ssize n = ngtcp2_pkt_write_version_negotiation(
        buf, sizeof(buf), r, vc.scid, vc.scidlen, vc.dcid, vc.dcidlen, versions,
        2);
    if (n > 0 && !ep_send(e, peer, peer_len, buf, (size_t)n, 0))
      atomic_fetch_add(&st_vneg, 1);
    return;
  }
  if (rv)
    return;

  h3_conn_s *c = map_find(e, vc.dcid, vc.dcidlen);
  if (!c) {
    ngtcp2_pkt_hd hd;
    if (ngtcp2_accept(&hd, data, len)) {
      if (!(data[0] & 0x80))
        send_stateless_reset(e, vc.dcid, vc.dcidlen, len, peer, peer_len);
      return;
    }
    if (e->draining || len < NGTCP2_MAX_UDP_PAYLOAD_SIZE ||
        atomic_load(&e->nconns) >= e->o.max_connections)
      return;
    ngtcp2_cid odcid, *podcid = NULL;
    ngtcp2_token_type tt = NGTCP2_TOKEN_TYPE_UNKNOWN;
    if (hd.tokenlen && hd.token[0] == NGTCP2_CRYPTO_TOKEN_MAGIC_RETRY) {
      if (ngtcp2_crypto_verify_retry_token(
              &odcid, hd.token, hd.tokenlen, e->secret, sizeof(e->secret),
              hd.version, peer, peer_len, &hd.dcid,
              H3_RETRY_TOKEN_SECS * NGTCP2_SECONDS, now_ns()))
        return;
      podcid = &odcid;
      tt = NGTCP2_TOKEN_TYPE_RETRY;
    } else {
      hd.token = NULL;
      hd.tokenlen = 0;
      if (e->o.retry == 1 ||
          (e->o.retry == 0 && e->nhandshake >= H3_RETRY_PENDING)) {
        send_retry(e, &hd, peer, peer_len);
        return;
      }
    }
    c = conn_new(e, &hd, peer, peer_len, podcid, tt);
    if (!c)
      return;
  }
  if (c->dead)
    return;

  ngtcp2_path path = {
      .local = {.addr = (ngtcp2_sockaddr *)&e->local, .addrlen = e->local_len},
      .remote = {.addr = (ngtcp2_sockaddr *)peer, .addrlen = peer_len},
  };
  const ngtcp2_pkt_info pi = {0};
  rv = ngtcp2_conn_read_pkt(c->qc, &path, &pi, data, len, now_ns());
  switch (rv) {
  case 0:
    break;
  case NGTCP2_ERR_DRAINING:
  case NGTCP2_ERR_CLOSING:
  case NGTCP2_ERR_DROP_CONN:
    conn_drop(c);
    return;
  case NGTCP2_ERR_RETRY: {
    ngtcp2_pkt_hd hd;
    if (!ngtcp2_accept(&hd, data, len))
      send_retry(e, &hd, peer, peer_len);
    conn_drop(c);
    return;
  }
  case NGTCP2_ERR_CRYPTO:
    if (c->err.error_code == NGTCP2_NO_ERROR)
      ngtcp2_ccerr_set_tls_alert(&c->err, ngtcp2_conn_get_tls_alert(c->qc),
                                 NULL, 0);
    c->kill = 1;
    break;
  default:
    if (c->err.error_code == NGTCP2_NO_ERROR)
      ngtcp2_ccerr_set_liberr(&c->err, rv, NULL, 0);
    c->kill = 1;
  }
  conn_dirty(c);
}

/* ---- the UDP socket's protocol ---- */

static void h3_on_data(intptr_t uuid, fio_protocol_s *pr) {
  h3_ep_s *e = (h3_ep_s *)pr;
  atomic_fetch_add(&e->refs, 1);
  LOCK(e);
  for (int i = 0; i < H3_RX_BATCH && !e->closed; i++) {
    struct sockaddr_storage peer;
    socklen_t peer_len = sizeof(peer);
    const ssize_t n = recvfrom(e->fd, e->rxbuf, 65536, 0,
                               (struct sockaddr *)&peer, &peer_len);
    if (n < 0) {
      if (errno == EINTR)
        continue;
      break;
    }
    atomic_fetch_add(&st_rx, 1);
    atomic_fetch_add(&st_rx_bytes, (size_t)n);
    if (n > 0)
      on_packet(e, e->rxbuf, (size_t)n, (struct sockaddr *)&peer, peer_len);
  }
  ep_settle(e, 1);
  UNLOCK(e);
  ep_unref(e);
  (void)uuid;
}

static void ep_close_conns(h3_ep_s *e) {
  while (e->conns.next != &e->conns) {
    h3_conn_s *c = e->conns.next;
    if (c->h3 && !c->goaway && !nghttp3_conn_shutdown(c->h3)) {
      atomic_fetch_add(&st_goaway, 1);
      c->goaway = 1;
      conn_write(c);
    }
    if (c->dead)
      continue;
    if (c->err.error_code == NGTCP2_NO_ERROR)
      ngtcp2_ccerr_set_application_error(&c->err, NGHTTP3_H3_NO_ERROR, NULL, 0);
    conn_close(c);
  }
}

static uint8_t h3_on_shutdown(intptr_t uuid, fio_protocol_s *pr) {
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  e->draining = 1;
  ep_close_conns(e);
  UNLOCK(e);
  return 0;
  (void)uuid;
}

static void h3_ping(intptr_t uuid, fio_protocol_s *pr) {}

static void h3_on_close(intptr_t uuid, fio_protocol_s *pr) {
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  e->closed = 1;
  e->ready_head = NULL;
  e->ready_tail = &e->ready_head;
  e->touch_head = NULL;
  h3_conn_s *c;
  while ((c = e->dirty_head)) {
    e->dirty_head = c->dirty_next;
    c->dirty = 0;
    conn_unref(c);
  }
  while (e->conns.next != &e->conns)
    conn_drop(e->conns.next);
  for (h3_conn_s *z = e->zombies.next, *znext; z != &e->zombies; z = znext) {
    znext = z->next;
    z->refs++;
    for (h3_stream_s *s = z->streams.next, *next; s != &z->streams; s = next) {
      next = s->next;
      if (s->in_handler) {
        /* the dispatching thread frees it when the handler returns */
        s->touched = 0;
        s->holds = 1 + (s->app != 0);
      } else {
        stream_free(s);
      }
    }
    conn_unref(z);
  }
  UNLOCK(e);
  if (e->on_finish)
    e->on_finish(e->udata);
  ep_unref(e);
  (void)uuid;
}

static pthread_once_t h3_once = PTHREAD_ONCE_INIT;
static void h3_register(void);

static void h3_setup(void) {
  hash_host = fiobj_hash_string("host", 4);
  hash_cookie = fiobj_hash_string("cookie", 6);
  hash_expect = fiobj_hash_string("expect", 6);
  h3_version_str = fiobj_str_new("HTTP/3", 6);
  ngtcp2_crypto_ossl_init();
  fio_tls_quic_alpn_set(alpn_select);
  h3_register();
}

static int udp_bind(const char *address, const char *port,
                    struct sockaddr_storage *local, socklen_t *local_len) {
  struct addrinfo hints = {.ai_family = AF_UNSPEC,
                           .ai_socktype = SOCK_DGRAM,
                           .ai_flags = AI_PASSIVE},
                  *res = NULL;
  if (getaddrinfo(address && address[0] ? address : NULL, port, &hints, &res) ||
      !res) {
    errno = EADDRNOTAVAIL;
    return -1;
  }
  int fd = -1, err = EADDRNOTAVAIL;
  for (struct addrinfo *a = res; a && fd < 0; a = a->ai_next) {
    fd = socket(a->ai_family, SOCK_DGRAM, 0);
    if (fd < 0) {
      err = errno;
      continue;
    }
    int sz = H3_SOCKBUF, off = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sz, sizeof(sz));
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz));
    if (a->ai_family == AF_INET6)
      setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off));
    if (bind(fd, a->ai_addr, a->ai_addrlen) ||
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) ||
        fcntl(fd, F_SETFD, FD_CLOEXEC)) {
      err = errno;
      close(fd);
      fd = -1;
    }
  }
  freeaddrinfo(res);
  if (fd < 0) {
    errno = err;
    return -1;
  }
  *local_len = sizeof(*local);
  getsockname(fd, (struct sockaddr *)local, local_len);
  return fd;
}

fjl_h3_s *fjl_h3_listen(const char *address, const char *port,
                        http_settings_s *settings, const fjl_h3_opts_s *opts,
                        void (*on_finish)(void *udata), void *udata) {
  if (!settings || !settings->tls) {
    errno = EINVAL;
    return NULL;
  }
  pthread_once(&h3_once, h3_setup);
  h3_ep_s *e = calloc(1, sizeof(*e));
  if (e) {
    e->rxbuf = malloc(65536);
    e->txbuf = malloc(H3_TXBUF);
  }
  if (!e || !e->rxbuf || !e->txbuf) {
    if (e) {
      free(e->rxbuf);
      free(e->txbuf);
    }
    free(e);
    errno = ENOMEM;
    return NULL;
  }
  e->fd = udp_bind(address, port, &e->local, &e->local_len);
  if (e->fd < 0) {
    const int err = errno;
    free(e->rxbuf);
    free(e->txbuf);
    free(e);
    errno = err;
    return NULL;
  }
  e->p.protocol = (fio_protocol_s){.on_data = h3_on_data,
                                   .on_shutdown = h3_on_shutdown,
                                   .on_close = h3_on_close,
                                   .ping = h3_ping};
  e->p.settings = settings;
  e->tls = settings->tls;
  e->on_finish = on_finish;
  e->udata = udata;
  if (opts)
    e->o = *opts;
  if (!e->o.max_concurrent_streams)
    e->o.max_concurrent_streams = 100;
  if (!e->o.initial_window_size)
    e->o.initial_window_size = 1 << 20;
  if (e->o.connection_window_size < e->o.initial_window_size)
    e->o.connection_window_size = e->o.initial_window_size > (4 << 20)
                                      ? e->o.initial_window_size
                                      : 4 << 20;
  if (!e->o.max_header_list_size)
    e->o.max_header_list_size = (uint32_t)settings->max_header_size;
  if (!e->o.idle_timeout)
    e->o.idle_timeout = settings->timeout ? settings->timeout : 40;
  if (!e->o.max_connections)
    e->o.max_connections = 10000;
  if (!e->o.reset_burst)
    e->o.reset_burst = 1000;
  if (!e->o.reset_rate)
    e->o.reset_rate = 33;
  e->hdr_hard = (size_t)e->o.max_header_list_size * 4;
  if (e->hdr_hard < 65536)
    e->hdr_hard = 65536;
  RAND_bytes(e->secret, sizeof(e->secret));
  e->stateless =
      (h3_bucket_s){.tokens = 100, .burst = 100, .rate = 100, .last = now_ns()};
  pthread_mutexattr_t attr;
  pthread_mutexattr_init(&attr);
  pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
  pthread_mutex_init(&e->mu, &attr);
  pthread_mutexattr_destroy(&attr);
  atomic_store(&e->refs, 2);
  e->conns.next = e->conns.prev = &e->conns;
  e->zombies.next = e->zombies.prev = &e->zombies;
  e->ready_tail = &e->ready_head;
  e->p.uuid = fio_fd2uuid(e->fd);
  fio_attach_fd(e->fd, &e->p.protocol);
  e->p.uuid = fio_fd2uuid(e->fd);
  fio_timeout_set(e->p.uuid, 0);
  return (fjl_h3_s *)e;
}

void fjl_h3_release(fjl_h3_s *h) {
  if (h)
    ep_unref((h3_ep_s *)h);
}

size_t fjl_h3_connections(fjl_h3_s *h) {
  return h ? atomic_load(&((h3_ep_s *)h)->nconns) : 0;
}

static void drain_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h3_on_close)
    return;
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  e->draining = 1;
  for (h3_conn_s *c = e->conns.next; c != &e->conns; c = c->next)
    conn_goaway(c);
  ep_settle(e, 1);
  UNLOCK(e);
}

static void close_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h3_on_close)
    return;
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  e->draining = 1;
  e->closing = 1;
  ep_close_conns(e);
  UNLOCK(e);
  fio_close(uuid);
}

void fjl_h3_abort(fjl_h3_s *h) {
  h3_ep_s *e = (h3_ep_s *)h;
  if (!e)
    return;
  LOCK(e);
  e->on_finish = NULL;
  e->draining = 1;
  e->closing = 1;
  ep_close_conns(e);
  UNLOCK(e);
  fio_close(e->p.uuid);
}

void fjl_h3_drain(fjl_h3_s *h) {
  if (!h)
    return;
  fio_defer_io_task(((h3_ep_s *)h)->p.uuid, .type = FIO_PR_LOCK_TASK,
                    .task = drain_task, .fallback = task_lost);
  fjl_wake();
}

void fjl_h3_close(fjl_h3_s *h) {
  if (!h)
    return;
  fio_defer_io_task(((h3_ep_s *)h)->p.uuid, .type = FIO_PR_LOCK_TASK,
                    .task = close_task, .fallback = task_lost);
  fjl_wake();
}

/* ---- stream handles: what the rest of the shim calls ---- */

static intptr_t h3_handle(http_s *h) {
  h3_stream_s *s = h3s(h);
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

static int h3_stream_state(intptr_t handle) {
  fio_lock(&slots_lock);
  h3_stream_s *s = slot_get(handle);
  const int gone = !s || !s->ng_open || s->c->dead;
  fio_unlock(&slots_lock);
  return gone ? 2 : 0;
}

static intptr_t h3_stream_begin(http_s *h) {
  h3_stream_s *s = h3s(h);
  h3_ep_s *e = s->c->e;
  LOCK(e);
  const intptr_t v = h3_handle(h);
  if (v >= 0) {
    h3_submit(s, !s->is_head);
    h3_handle_done(s);
  }
  UNLOCK(e);
  return v;
}

static int h3_stream_link(intptr_t handle, void *udata,
                          void (*on_gone)(void *)) {
  h3_stream_s *s = handle_lock(handle);
  if (!s) {
    on_gone(udata);
    return -1;
  }
  s->gone_udata = udata;
  s->on_gone = on_gone;
  handle_unlock(s->c->e);
  return 0;
}

static ssize_t h3_stream_write(intptr_t handle, const char *data, size_t len,
                               void (*dealloc)(void *), int copy,
                               int send_now) {
  h3_stream_s *s = handle_lock(handle);
  if (!s || s->out_eof) {
    if (s)
      handle_unlock(s->c->e);
    if (dealloc)
      dealloc((void *)data);
    return -1;
  }
  h3_ep_s *e = s->c->e;
  ssize_t r = -1;
  if (!len || !out_push(s, data, len, dealloc, copy)) {
    r = (ssize_t)atomic_load(&s->out_bytes);
    if (s->deferred)
      stream_touch(s);
    if (send_now || s->touched)
      ep_kick(e);
  }
  handle_unlock(e);
  return r;
}

static void h3_stream_end(intptr_t handle, void *udata) {
  h3_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h3_ep_s *e = s->c->e;
  if (!udata || s->gone_udata == udata)
    s->on_gone = NULL;
  s->out_eof = 1;
  stream_touch(s);
  ep_kick(e);
  handle_unlock(e);
}

static void h3_stream_flush(intptr_t handle) {
  h3_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h3_ep_s *e = s->c->e;
  stream_touch(s);
  ep_kick(e);
  handle_unlock(e);
}

static void h3_stream_abort(intptr_t handle) {
  h3_stream_s *s = handle_lock(handle);
  if (!s)
    return;
  h3_ep_s *e = s->c->e;
  s->on_gone = NULL;
  s->abort_req = 1;
  stream_touch(s);
  ep_kick(e);
  handle_unlock(e);
}

static size_t h3_stream_pending(intptr_t handle) {
  fio_lock(&slots_lock);
  h3_stream_s *s = slot_get(handle);
  const size_t n = s ? atomic_load(&s->out_bytes) : 0;
  fio_unlock(&slots_lock);
  return n;
}

static int h3_stream_drain_notify(intptr_t handle, size_t lowat,
                                  void (*cb)(intptr_t, void *), void *udata) {
  h3_stream_s *s = handle_lock(handle);
  if (!s)
    return -1;
  h3_ep_s *e = s->c->e;
  int r = 0;
  if (atomic_load(&s->out_bytes) > lowat) {
    s->drain_low = lowat;
    s->drain_udata = udata;
    s->drain_cb = cb;
    r = 1;
    if (s->deferred) {
      stream_touch(s);
      ep_kick(e);
    }
  }
  handle_unlock(e);
  return r;
}

/* ---- request bodies ---- */

static int h3_body_info(http_s *h, http1_body_info_s *out) {
  h3_stream_s *s = h3s(h);
  *out = (http1_body_info_s){.fd = -1};
  out->mode = s->body.mode;
  out->data = s->body.data;
  out->len = s->body.len;
  out->udata = s->body.udata;
  return out->mode;
}

static void body_resume_task(intptr_t uuid, fio_protocol_s *pr, void *udata) {
  if (pr->on_close != h3_on_close)
    return;
  h3_ep_s *e = (h3_ep_s *)pr;
  LOCK(e);
  fio_lock(&slots_lock);
  h3_stream_s *s = slot_get((intptr_t)udata);
  fio_unlock(&slots_lock);
  if (s && s->c->e == e && s->body.paused) {
    s->body.paused = 0;
    if (stream_live(s) && s->body.unacked) {
      h3_credit(s->c, s->id, s->body.unacked);
      conn_dirty(s->c);
    }
    s->body.unacked = 0;
    ep_settle(e, 1);
  }
  UNLOCK(e);
}

static void h3_body_resume(intptr_t handle) {
  fio_lock(&slots_lock);
  h3_stream_s *s = slot_get(handle);
  const intptr_t uuid = s ? s->c->e->p.uuid : -1;
  fio_unlock(&slots_lock);
  if (uuid == -1)
    return;
  fio_defer_io_task(uuid, .type = FIO_PR_LOCK_TASK, .task = body_resume_task,
                    .udata = (void *)handle, .fallback = task_lost);
  fjl_wake();
}

/* ---- the client of a request ---- */

static int h3_peer(http_s *h, fjl_peer_s *out, int want_cert) {
  h3_stream_s *s = h3s(h);
  h3_conn_s *c = s->c;
  h3_ep_s *e = c->e;
  LOCK(e);
  const struct sockaddr *sa = (const struct sockaddr *)&c->peer;
  char ip[INET6_ADDRSTRLEN] = {0};
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
    inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip));
    out->port = ntohs(a->sin_port);
  } else if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
    if (IN6_IS_ADDR_V4MAPPED(&a->sin6_addr))
      inet_ntop(AF_INET, a->sin6_addr.s6_addr + 12, ip, sizeof(ip));
    else
      inet_ntop(AF_INET6, &a->sin6_addr, ip, sizeof(ip));
    out->port = ntohs(a->sin6_port);
  }
  const size_t n = strlen(ip);
  memcpy(out->ip, ip, n);
  out->ip_len = (int32_t)n;
  out->tls = 1;
  if (want_cert && c->ssl) {
    X509 *x = SSL_get1_peer_certificate(c->ssl);
    BIO *b = x ? BIO_new(BIO_s_mem()) : NULL;
    if (b && PEM_write_bio_X509(b, x)) {
      char *data = NULL;
      const long len = BIO_get_mem_data(b, &data);
      if (len > 0 && (out->cert = malloc((size_t)len + 1))) {
        memcpy(out->cert, data, (size_t)len);
        out->cert[len] = 0;
        out->cert_len = len;
      }
    }
    BIO_free(b);
    X509_free(x);
  }
  UNLOCK(e);
  return n ? 0 : -1;
}

static const fjl_mux_ops_s H3_MUX = {
    .vtable = &H3_VTABLE,
    .handle = h3_handle,
    .begin = h3_stream_begin,
    .body_info = h3_body_info,
    .state = h3_stream_state,
    .link = h3_stream_link,
    .write = h3_stream_write,
    .end = h3_stream_end,
    .flush = h3_stream_flush,
    .abort = h3_stream_abort,
    .pending = h3_stream_pending,
    .drain_notify = h3_stream_drain_notify,
    .body_resume = h3_body_resume,
    .peer = h3_peer,
};

static void h3_register(void) { h3_mux_id = fjl_mux_register(&H3_MUX); }

#endif
