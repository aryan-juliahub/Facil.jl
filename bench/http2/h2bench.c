/* HTTP/2 load generator for bench/http2 (cleartext, prior knowledge).
 * usage: h2bench <host> <port> <path> <connections> <streams> <seconds>
 * Each connection runs on its own thread and keeps <streams> GET requests in
 * progress. Prints one JSON line: requests, errors, req/s, MiB/s and latency
 * percentiles in milliseconds. */
#include <nghttp2/nghttp2.h>

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static const char *host, *path;
static int port, streams;
static double deadline;
static char authority[128];

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

typedef struct {
  nghttp2_session *session;
  int fd;
  int open;
  long done, errors, bytes;
  float *lat;
  long nlat, caplat;
  int failed;
} conn_s;

typedef struct {
  double start;
  int status;
} req_s;

static void submit(conn_s *c) {
  nghttp2_nv nv[] = {
      {(uint8_t *)":method", (uint8_t *)"GET", 7, 3, 0},
      {(uint8_t *)":scheme", (uint8_t *)"http", 7, 4, 0},
      {(uint8_t *)":path", (uint8_t *)path, 5, strlen(path), 0},
      {(uint8_t *)":authority", (uint8_t *)authority, 10, strlen(authority), 0},
  };
  req_s *r = malloc(sizeof(*r));
  r->start = now();
  r->status = 0;
  if (nghttp2_submit_request(c->session, NULL, nv, 4, NULL, r) < 0) {
    free(r);
    return;
  }
  c->open++;
}

static int on_header(nghttp2_session *s, const nghttp2_frame *f,
                     const uint8_t *name, size_t namelen, const uint8_t *value,
                     size_t valuelen, uint8_t flags, void *ud) {
  if (f->hd.type == NGHTTP2_HEADERS && namelen == 7 &&
      !memcmp(name, ":status", 7)) {
    req_s *r = nghttp2_session_get_stream_user_data(s, f->hd.stream_id);
    if (r)
      r->status = atoi((const char *)value);
  }
  (void)valuelen;
  (void)flags;
  (void)ud;
  return 0;
}

static int on_data(nghttp2_session *s, uint8_t flags, int32_t id,
                   const uint8_t *data, size_t len, void *ud) {
  ((conn_s *)ud)->bytes += (long)len;
  (void)s;
  (void)flags;
  (void)id;
  (void)data;
  return 0;
}

static int on_close(nghttp2_session *s, int32_t id, uint32_t code, void *ud) {
  conn_s *c = ud;
  req_s *r = nghttp2_session_get_stream_user_data(s, id);
  if (!r)
    return 0;
  const double t = now();
  c->open--;
  if (code || r->status != 200) {
    c->errors++;
  } else {
    c->done++;
    if (c->nlat < c->caplat)
      c->lat[c->nlat++] = (float)((t - r->start) * 1e3);
  }
  free(r);
  if (t < deadline)
    submit(c);
  return 0;
}

static void *run(void *arg) {
  conn_s *c = arg;
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, host, &a.sin_addr);
  c->fd = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  if (connect(c->fd, (struct sockaddr *)&a, sizeof(a))) {
    c->failed = 1;
    return NULL;
  }
  nghttp2_session_callbacks *cb;
  nghttp2_session_callbacks_new(&cb);
  nghttp2_session_callbacks_set_on_header_callback(cb, on_header);
  nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cb, on_data);
  nghttp2_session_callbacks_set_on_stream_close_callback(cb, on_close);
  nghttp2_session_client_new(&c->session, cb, c);
  nghttp2_session_callbacks_del(cb);
  nghttp2_settings_entry iv[] = {
      {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, 16 << 20},
      {NGHTTP2_SETTINGS_ENABLE_PUSH, 0},
  };
  nghttp2_submit_settings(c->session, NGHTTP2_FLAG_NONE, iv, 2);
  nghttp2_session_set_local_window_size(c->session, NGHTTP2_FLAG_NONE, 0,
                                        1 << 30);
  for (int i = 0; i < streams; i++)
    submit(c);
  static _Thread_local uint8_t buf[256 * 1024];
  const double hard = deadline + 5;
  while (c->open > 0 && now() < hard) {
    for (;;) {
      const uint8_t *data;
      ssize_t n = nghttp2_session_mem_send(c->session, &data);
      if (n <= 0)
        break;
      while (n > 0) {
        ssize_t w = send(c->fd, data, (size_t)n, 0);
        if (w < 0 && errno == EINTR)
          continue;
        if (w <= 0) {
          c->failed = 1;
          return NULL;
        }
        data += w;
        n -= w;
      }
    }
    struct pollfd p = {.fd = c->fd, .events = POLLIN};
    if (poll(&p, 1, 1000) <= 0)
      continue;
    ssize_t r = recv(c->fd, buf, sizeof(buf), 0);
    if (r <= 0 || nghttp2_session_mem_recv(c->session, buf, (size_t)r) < 0) {
      c->failed = 1;
      break;
    }
  }
  c->errors += c->open;
  close(c->fd);
  return NULL;
}

static int cmp(const void *a, const void *b) {
  const float x = *(const float *)a, y = *(const float *)b;
  return (x > y) - (x < y);
}

int main(int argc, char **argv) {
  if (argc < 7) {
    fprintf(stderr, "usage: h2bench host port path connections streams seconds\n");
    return 2;
  }
  host = argv[1];
  port = atoi(argv[2]);
  path = argv[3];
  const int nconn = atoi(argv[4]);
  streams = atoi(argv[5]);
  const double secs = atof(argv[6]);
  snprintf(authority, sizeof(authority), "%s:%d", host, port);
  conn_s *cs = calloc((size_t)nconn, sizeof(*cs));
  pthread_t *ts = calloc((size_t)nconn, sizeof(*ts));
  const double t0 = now();
  deadline = t0 + secs;
  for (int i = 0; i < nconn; i++) {
    cs[i].caplat = 2000000 / nconn + 1000;
    cs[i].lat = malloc(sizeof(float) * (size_t)cs[i].caplat);
    pthread_create(&ts[i], NULL, run, &cs[i]);
  }
  long done = 0, errors = 0, bytes = 0, nlat = 0, failed = 0;
  for (int i = 0; i < nconn; i++) {
    pthread_join(ts[i], NULL);
    done += cs[i].done;
    errors += cs[i].errors;
    bytes += cs[i].bytes;
    nlat += cs[i].nlat;
    failed += cs[i].failed;
  }
  const double elapsed = now() - t0;
  float *all = malloc(sizeof(float) * (size_t)(nlat + 1));
  long k = 0;
  for (int i = 0; i < nconn; i++) {
    memcpy(all + k, cs[i].lat, sizeof(float) * (size_t)cs[i].nlat);
    k += cs[i].nlat;
  }
  qsort(all, (size_t)nlat, sizeof(float), cmp);
  const double p50 = nlat ? all[nlat / 2] : 0, p99 = nlat ? all[nlat * 99 / 100] : 0;
  printf("{\"requests\":%ld,\"errors\":%ld,\"failed_connections\":%ld,\"rps\":%.0f,"
         "\"mib_s\":%.1f,\"p50_ms\":%.3f,\"p99_ms\":%.3f,\"seconds\":%.2f}\n",
         done, errors, failed, (double)done / elapsed,
         (double)bytes / elapsed / 1048576.0, p50, p99, elapsed);
  return 0;
}
