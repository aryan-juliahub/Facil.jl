/* HTTP/2 fixture: the shim's HTTP/2 protocol on the patched facil.io, without
 * Julia. usage: server <port> <threads> [tls_port cert key]
 *   GET  /tiny            small copied body
 *   GET  /big             1 MiB through http_send_body_nocopy
 *   POST /echo            the body back (planner: buffered into memory)
 *   POST /refuse          411 before the body is read
 *   POST /count           "<bytes>" (planner: streamed; reading pauses every
 *                         256 KiB and a thread resumes it 2 ms later)
 *   GET  /pause?ms        answered from another thread after `ms`
 *   GET  /stream?n        n lines written from another thread
 *   GET  /flood?mb        mb MiB written from another thread, waiting while
 *                         more than 1 MiB is pending
 *   GET  /sse             three events
 *   GET  /ws              a WebSocket, also on an HTTP/2 stream (RFC 8441):
 *                         echoes; "close:<code>" closes, "sub" subscribes to
 *                         "news", "pub:<text>" publishes there, "blobs:<n>"
 *                         sends n messages of 256 KiB
 *   GET  /stats           "<nocopy sends> <frees> <threads running> <bodies open> <h2 stats (8)>
 *                         <WebSockets accepted on streams> <WebSockets open>" */
#include "fjl.h"
#include "fjl_async.h"
#include "fjl_body.h"
#include "fjl_h2.h"
#include "fjl_http.h"
#include "fjl_stream.h"
#include "fjl_tls.h"
#include "fjl_ws.h"

#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char BIG[1 << 20];
static atomic_size_t nocopy_sent, nocopy_freed, threads_running, bodies_open;
static atomic_ullong next_id;
static atomic_long ws_open;

static void ws_on_open(void *jl, intptr_t uuid) {
  atomic_fetch_add(&ws_open, 1);
  (void)jl;
  (void)uuid;
}

static void ws_on_message(void *jl, intptr_t uuid, const char *data, size_t len,
                          int is_text) {
  if (is_text && len > 6 && !memcmp(data, "close:", 6)) {
    char num[8] = {0};
    memcpy(num, data + 6, len - 6 < 7 ? len - 6 : 7);
    fjl_ws_close(uuid, atoi(num), "asked", 5);
  } else if (is_text && len == 3 && !memcmp(data, "sub", 3)) {
    fjl_ws_subscribe(uuid, "news", 4, 0);
    fjl_ws_send(uuid, "subscribed", 10, 1);
  } else if (is_text && len > 4 && !memcmp(data, "pub:", 4)) {
    fjl_ps_publish("news", 4, data + 4, len - 4);
  } else if (is_text && len > 6 && !memcmp(data, "blobs:", 6)) {
    char num[8] = {0};
    memcpy(num, data + 6, len - 6 < 7 ? len - 6 : 7);
    for (int i = atoi(num); i > 0; i--)
      fjl_ws_send(uuid, BIG, 256 << 10, 0);
  } else {
    fjl_ws_send(uuid, data, len, is_text);
  }
  (void)jl;
}

static void ws_on_event(void *jl, intptr_t uuid) {
  (void)jl;
  (void)uuid;
}

static void ws_on_close(void *jl, intptr_t uuid, int opened) {
  if (opened)
    atomic_fetch_sub(&ws_open, 1);
  (void)jl;
  (void)uuid;
}

static void big_free(void *p) {
  (void)p;
  atomic_fetch_add(&nocopy_freed, 1);
}

static int is(http_s *h, const char *path) {
  fio_str_info_s s = fiobj_obj2cstr(h->path);
  return s.len == strlen(path) && !memcmp(s.data, path, s.len);
}

static long query_num(http_s *h, long def) {
  if (!h->query)
    return def;
  fio_str_info_s q = fiobj_obj2cstr(h->query);
  return q.len ? atol(q.data) : def;
}

typedef struct {
  intptr_t handle;
  long n;
  int chunked;
  fjl_async_s *a;
  http_sse_s *sse;
} job_s;

static void spawn(void *(*fn)(void *), job_s j) {
  job_s *p = malloc(sizeof(*p));
  *p = j;
  pthread_t t;
  atomic_fetch_add(&threads_running, 1);
  pthread_create(&t, NULL, fn, p);
  pthread_detach(t);
}

static int wr(job_s *j, const char *data, size_t len, int last) {
  int flags = FJL_W_COPY | FJL_W_WAKE | FIO_WRITE_LAZY;
  if (j->chunked)
    flags |= FJL_W_CHUNKED | (last ? FJL_W_LAST : 0);
  return fjl_stream_write(j->handle, data, len, NULL, flags) < 0 ? -1 : 0;
}

static void *stream_thread(void *arg) {
  job_s *j = arg;
  char line[64];
  for (long i = 0; i < j->n; i++) {
    int n = snprintf(line, sizeof(line), "line %ld\n", i);
    if (wr(j, line, (size_t)n, 0))
      break;
    usleep(1000);
  }
  wr(j, NULL, 0, 1);
  fjl_stream_end(j->handle, NULL, j->chunked, 2);
  free(j);
  atomic_fetch_sub(&threads_running, 1);
  return NULL;
}

static void *flood_thread(void *arg) {
  job_s *j = arg;
  static char block[65536];
  for (long i = 0; i < j->n * 16; i++) {
    int waited = 0;
    while (fjl_stream_pending(j->handle) > (1 << 20) && waited++ < 5000)
      usleep(1000);
    if (wr(j, block, sizeof(block), 0))
      break;
  }
  wr(j, NULL, 0, 1);
  fjl_stream_end(j->handle, NULL, j->chunked, 2);
  free(j);
  atomic_fetch_sub(&threads_running, 1);
  return NULL;
}

static void *pause_thread(void *arg) {
  job_s *j = arg;
  usleep((useconds_t)j->n * 1000);
  fjl_async_done(j->a);
  free(j);
  atomic_fetch_sub(&threads_running, 1);
  return NULL;
}

static void *sse_thread(void *arg) {
  job_s *j = arg;
  for (int i = 1; i <= 3; i++) {
    char ev[64];
    int n = snprintf(ev, sizeof(ev), "data: tick %d\n\n", i);
    if (fjl_stream_write(j->handle, ev, (size_t)n, NULL,
                         FJL_W_COPY | FJL_W_WAKE | FIO_WRITE_LAZY) < 0)
      break;
    usleep(2000);
  }
  fjl_sse_close(j->sse);
  fjl_sse_free(j->sse);
  free(j);
  atomic_fetch_sub(&threads_running, 1);
  return NULL;
}

static void *resume_thread(void *arg) {
  job_s *j = arg;
  usleep(2000);
  fjl_body_resume(j->handle);
  free(j);
  atomic_fetch_sub(&threads_running, 1);
  return NULL;
}

static void on_resume(http_s *h, uint64_t id) {
  http_send_body(h, "resumed", 7);
  (void)id;
}
static void on_drop(uint64_t id) { (void)id; }
static void on_gone(uint64_t id) { (void)id; }

/* ---- bodies ---- */

typedef struct {
  size_t n, since;
  intptr_t handle;
  uint8_t *mem;
} body_s;

static void body_headers(http_s *h, int64_t clen, http1_body_plan_s *plan) {
  body_s *b = calloc(1, sizeof(*b));
  atomic_fetch_add(&bodies_open, 1);
  plan->udata = b;
  if (is(h, "/refuse")) {
    plan->status = 411;
    atomic_fetch_sub(&bodies_open, 1);
    free(b);
    plan->udata = NULL;
  } else if (clen >= 0 && !is(h, "/count")) {
    plan->mode = HTTP1_BODY_EXTERN;
    plan->dest = b->mem = malloc((size_t)clen + 1);
  } else {
    plan->mode = HTTP1_BODY_STREAM;
    b->handle = fjl_body_uuid(h);
  }
}

static int body_data(http_s *h, void *udata, const uint8_t *data, size_t len) {
  body_s *b = udata;
  b->n += len;
  b->since += len;
  if (b->since < (256 << 10))
    return 0;
  b->since = 0;
  spawn(resume_thread, (job_s){.handle = b->handle});
  return 1;
  (void)h;
  (void)data;
}

static void body_done(body_s *b) {
  free(b->mem);
  free(b);
  atomic_fetch_sub(&bodies_open, 1);
}

static void body_abort(void *udata, int32_t mode) {
  if (udata)
    body_done(udata);
  (void)mode;
}

static void on_request(http_s *h) {
  char buf[256];
  int info = 0;
  http1_body_info_s bi;
  fjl_body_info(h, &bi);
  body_s *b = bi.udata;
  if (is(h, "/tiny")) {
    http_send_body(h, "hello", 5);
  } else if (is(h, "/big")) {
    atomic_fetch_add(&nocopy_sent, 1);
    http_send_body_nocopy(h, BIG, sizeof(BIG), big_free, 1);
  } else if (is(h, "/echo")) {
    if (bi.mode == HTTP1_BODY_VIEW || bi.mode == HTTP1_BODY_EXTERN)
      http_send_body(h, bi.data, bi.len);
    else
      http_send_body(h, "", 0);
  } else if (is(h, "/count")) {
    int n = snprintf(buf, sizeof(buf), "%zu", b ? b->n : bi.len);
    http_send_body(h, buf, (uintptr_t)n);
  } else if (is(h, "/pause")) {
    fjl_async_s *a = fjl_async_pause(h, atomic_fetch_add(&next_id, 1) + 1);
    if (a)
      spawn(pause_thread, (job_s){.a = a, .n = query_num(h, 10)});
    else
      http_send_error(h, 503);
  } else if (is(h, "/stream") || is(h, "/flood")) {
    const int flood = is(h, "/flood");
    const long n = query_num(h, 5);
    const intptr_t handle = fjl_stream_begin(h, 200, &info);
    if (handle == -1)
      http_send_error(h, 500);
    else if (info & FJL_STREAM_HEAD)
      fjl_stream_end(handle, NULL, 0, 1);
    else
      spawn(flood ? flood_thread : stream_thread,
            (job_s){.handle = handle, .n = n,
                    .chunked = (info & FJL_STREAM_CHUNKED) != 0});
  } else if (is(h, "/sse")) {
    intptr_t uuid;
    int tls;
    http_sse_s *sse = fjl_sse_upgrade(h, NULL, NULL, &uuid, &tls);
    if (sse)
      spawn(sse_thread, (job_s){.handle = uuid, .sse = sse});
  } else if (is(h, "/ws")) {
    fjl_ws_upgrade(h, NULL, FJL_WS_DEFLATE, 4 << 20, NULL, 0, 0);
  } else if (is(h, "/stats")) {
    uint64_t st[9];
    fjl_h2_stats(st);
    int n = snprintf(buf, sizeof(buf), "%zu %zu %zu %zu %llu %llu %llu %llu %llu %llu %llu %llu %llu %ld",
                     atomic_load(&nocopy_sent), atomic_load(&nocopy_freed),
                     atomic_load(&threads_running), atomic_load(&bodies_open),
                     (unsigned long long)st[0], (unsigned long long)st[1],
                     (unsigned long long)st[2], (unsigned long long)st[3],
                     (unsigned long long)st[4], (unsigned long long)st[5],
                     (unsigned long long)st[6], (unsigned long long)st[7],
                     (unsigned long long)st[8], atomic_load(&ws_open));
    http_send_body(h, buf, (uintptr_t)n);
  } else {
    http_send_error(h, 404);
  }
  if (b)
    body_done(b);
}

static void on_upgrade(http_s *h, char *protocol, size_t len) {
  on_request(h);
  (void)protocol;
  (void)len;
}

static char *slurp(const char *path, size_t *len) {
  FILE *f = fopen(path, "rb");
  if (!f)
    return NULL;
  fseek(f, 0, SEEK_END);
  *len = (size_t)ftell(f);
  rewind(f);
  char *p = malloc(*len + 1);
  if (fread(p, 1, *len, f) != *len)
    return NULL;
  p[*len] = 0;
  fclose(f);
  return p;
}

static int listen_on(const char *port, fio_tls_s *tls) {
  fjl_listen_s o = {.on_request = on_request,
                    .on_upgrade = on_upgrade,
                    .h2_websockets = 1,
                    .max_body_size = 64 << 20,
                    .timeout = 20,
                    .tls = tls,
                    .http2 = 1};
  fjl_server_s *srv = fjl_http_server_new(&o, NULL);
  fjl_http_server_limits(srv, 8 << 20);
  fjl_call_s call = {0};
  if (!srv || fjl_http_listen_async(srv, "127.0.0.1", port, 0, &call))
    return -1;
  while (!atomic_load(&call.done))
    usleep(1000);
  return call.result < 0 ? -1 : 0;
}

int main(int argc, char **argv) {
  if (argc < 3)
    return 2;
  memset(BIG, 'b', sizeof(BIG));
  signal(SIGPIPE, SIG_IGN);
  fjl_body_configure(body_headers, body_data, body_abort, 8 << 20, 256 << 10,
                     NULL);
  fjl_async_init(on_resume, on_drop, on_gone);
  fjl_ws_init(&(fjl_ws_callbacks_s){.on_open = ws_on_open,
                                    .on_message = ws_on_message,
                                    .on_ready = ws_on_event,
                                    .on_shutdown = ws_on_event,
                                    .on_close = ws_on_close});
  if (fjl_start(atoi(argv[2])))
    return 3;
  if (listen_on(argv[1], NULL))
    return 4;
  if (argc >= 6) {
    size_t cl, kl;
    char *cert = slurp(argv[4], &cl), *key = slurp(argv[5], &kl);
    char err[256];
    fio_tls_s *tls = fjl_tls_new();
    if (!cert || !key ||
        fjl_tls_set_cert(tls, "", cert, cl, key, kl, NULL, err, sizeof(err)) ||
        listen_on(argv[3], tls))
      return 5;
  }
  for (;;)
    pause();
}
