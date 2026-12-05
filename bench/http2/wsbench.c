/* WebSocket echo load over HTTP/1.1 upgrades or HTTP/2 streams (RFC 8441),
 * cleartext, with the same frames and the same closed loop for both.
 * usage: wsbench <h1|h2> <host> <port> <path> <connections> <sockets> <bytes> <seconds>
 *   h1: <connections> WebSockets, one per TCP connection, shared by <sockets>
 *       client threads (poll)
 *   h2: <connections> TCP connections, one client thread each, with <sockets>
 *       WebSockets as streams on every one
 * Every WebSocket sends one binary message of <bytes>, waits for its echo and
 * sends the next. Prints one JSON line: messages, errors, msgs/s, MiB/s of
 * payload echoed and latency percentiles in milliseconds. */
#include <nghttp2/nghttp2.h>

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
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
static int port, per_thread;
static size_t msg_bytes, frame_len;
static uint8_t *frame_buf; /* one masked frame; the key is zero */
static double deadline;
static char authority[128];

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

/* Follows the server's frames far enough to see a message end. */
typedef struct {
  uint8_t head[10];
  uint8_t nhead, need, fin;
  uint64_t left;
} parser_s;

typedef struct {
  parser_s p;
  size_t out_off; /* bytes of the message in flight already handed over */
  double start;
  int fd;
  int32_t id;
  int status;
  uint8_t sending, dead;
} sock_s;

typedef struct {
  nghttp2_session *session;
  sock_s *socks;
  int nsocks, fd, ready;
  long done, errors;
  float *lat;
  long nlat, caplat;
  int failed;
} worker_s;

/* Returns the number of messages that ended in `data`. */
static int parse(parser_s *p, const uint8_t *data, size_t len) {
  int done = 0;
  while (len) {
    if (p->left) {
      const size_t k = len < p->left ? len : (size_t)p->left;
      p->left -= k;
      data += k;
      len -= k;
      if (!p->left && p->fin)
        done++;
      continue;
    }
    p->head[p->nhead++] = *data++;
    len--;
    if (p->nhead == 2) {
      const uint8_t n = p->head[1] & 0x7f;
      p->need = n == 126 ? 4 : n == 127 ? 10 : 2;
    }
    if (p->nhead < 2 || p->nhead < p->need)
      continue;
    const uint8_t n = p->head[1] & 0x7f;
    uint64_t plen = n;
    if (n == 126)
      plen = ((uint64_t)p->head[2] << 8) | p->head[3];
    else if (n == 127) {
      plen = 0;
      for (int i = 2; i < 10; i++)
        plen = (plen << 8) | p->head[i];
    }
    p->fin = (p->head[0] & 0x80) && (p->head[0] & 0x0f) < 8;
    p->nhead = 0;
    p->left = plen;
    if (!plen && p->fin)
      done++;
  }
  return done;
}

static void echoed(worker_s *w, sock_s *s, double t) {
  w->done++;
  if (w->nlat < w->caplat)
    w->lat[w->nlat++] = (float)((t - s->start) * 1e3);
  s->sending = 0;
}

static int tcp_connect(void) {
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, host, &a.sin_addr);
  const int fd = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
  if (connect(fd, (struct sockaddr *)&a, sizeof(a))) {
    close(fd);
    return -1;
  }
  return fd;
}

/* ---- HTTP/1.1 ---- */

static int h1_open(sock_s *s) {
  s->fd = tcp_connect();
  if (s->fd < 0)
    return -1;
  char req[512];
  const int n = snprintf(req, sizeof(req),
                         "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\n"
                         "Connection: Upgrade\r\nSec-WebSocket-Key: "
                         "dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
                         path, authority);
  if (send(s->fd, req, (size_t)n, 0) != n)
    return -1;
  char res[1024];
  size_t got = 0;
  while (got < sizeof(res) - 1) {
    const ssize_t r = recv(s->fd, res + got, 1, 0);
    if (r <= 0)
      return -1;
    got++;
    if (got >= 4 && !memcmp(res + got - 4, "\r\n\r\n", 4))
      break;
  }
  if (got < 12 || memcmp(res + 9, "101", 3))
    return -1;
  fcntl(s->fd, F_SETFL, fcntl(s->fd, F_GETFL, 0) | O_NONBLOCK);
  return 0;
}

static void h1_write(worker_s *w, sock_s *s) {
  while (s->sending && s->out_off < frame_len) {
    const ssize_t n = send(s->fd, frame_buf + s->out_off, frame_len - s->out_off, 0);
    if (n < 0 && errno == EINTR)
      continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
      return;
    if (n <= 0) {
      s->dead = 1;
      w->errors++;
      return;
    }
    s->out_off += (size_t)n;
  }
}

static void h1_next(worker_s *w, sock_s *s, double t) {
  s->start = t;
  s->out_off = 0;
  s->sending = 1;
  h1_write(w, s);
}

static void *h1_run(void *arg) {
  worker_s *w = arg;
  static _Thread_local uint8_t buf[256 * 1024];
  struct pollfd *pfd = calloc((size_t)w->nsocks, sizeof(*pfd));
  for (int i = 0; i < w->nsocks; i++) {
    if (h1_open(&w->socks[i])) {
      w->socks[i].dead = 1;
      w->failed++;
    }
  }
  double t = now();
  for (int i = 0; i < w->nsocks; i++)
    if (!w->socks[i].dead)
      h1_next(w, &w->socks[i], t);
  const double hard = deadline + 5;
  for (;;) {
    int busy = 0;
    for (int i = 0; i < w->nsocks; i++) {
      sock_s *s = &w->socks[i];
      pfd[i].fd = s->dead || !s->sending ? -1 : s->fd;
      pfd[i].events = POLLIN | (s->out_off < frame_len ? POLLOUT : 0);
      busy += pfd[i].fd >= 0;
    }
    if (!busy || now() > hard)
      break;
    if (poll(pfd, (nfds_t)w->nsocks, 1000) <= 0)
      continue;
    t = now();
    for (int i = 0; i < w->nsocks; i++) {
      sock_s *s = &w->socks[i];
      if (pfd[i].fd < 0 || !pfd[i].revents)
        continue;
      if (pfd[i].revents & POLLOUT)
        h1_write(w, s);
      if (!(pfd[i].revents & (POLLIN | POLLHUP | POLLERR)) || s->dead)
        continue;
      const ssize_t r = recv(s->fd, buf, sizeof(buf), 0);
      if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
        continue;
      if (r <= 0) {
        s->dead = 1;
        w->errors++;
        continue;
      }
      if (parse(&s->p, buf, (size_t)r)) {
        echoed(w, s, t);
        if (t < deadline)
          h1_next(w, s, t);
      }
    }
  }
  for (int i = 0; i < w->nsocks; i++)
    if (w->socks[i].fd >= 0)
      close(w->socks[i].fd);
  free(pfd);
  return NULL;
}

/* ---- HTTP/2 ---- */

static ssize_t h2_read(nghttp2_session *session, int32_t id, uint8_t *buf,
                       size_t length, uint32_t *flags,
                       nghttp2_data_source *source, void *ud) {
  sock_s *s = source->ptr;
  if (!s->sending || s->out_off == frame_len)
    return NGHTTP2_ERR_DEFERRED;
  size_t n = frame_len - s->out_off;
  if (n > length)
    n = length;
  memcpy(buf, frame_buf + s->out_off, n);
  s->out_off += n;
  return (ssize_t)n;
  (void)session;
  (void)id;
  (void)flags;
  (void)ud;
}

static void h2_next(worker_s *w, sock_s *s, double t) {
  s->start = t;
  s->out_off = 0;
  s->sending = 1;
  nghttp2_session_resume_data(w->session, s->id);
}

static int h2_on_header(nghttp2_session *session, const nghttp2_frame *f,
                        const uint8_t *name, size_t namelen,
                        const uint8_t *value, size_t valuelen, uint8_t flags,
                        void *ud) {
  if (f->hd.type == NGHTTP2_HEADERS && namelen == 7 &&
      !memcmp(name, ":status", 7)) {
    sock_s *s = nghttp2_session_get_stream_user_data(session, f->hd.stream_id);
    if (s)
      s->status = atoi((const char *)value);
  }
  (void)valuelen;
  (void)flags;
  (void)ud;
  return 0;
}

static int h2_on_frame(nghttp2_session *session, const nghttp2_frame *f,
                       void *ud) {
  worker_s *w = ud;
  if (f->hd.type == NGHTTP2_SETTINGS && !(f->hd.flags & NGHTTP2_FLAG_ACK)) {
    w->ready = 1;
  } else if (f->hd.type == NGHTTP2_HEADERS) {
    sock_s *s = nghttp2_session_get_stream_user_data(session, f->hd.stream_id);
    if (s && s->status == 200 && !s->sending)
      h2_next(w, s, now());
  }
  return 0;
}

static int h2_on_data(nghttp2_session *session, uint8_t flags, int32_t id,
                      const uint8_t *data, size_t len, void *ud) {
  worker_s *w = ud;
  sock_s *s = nghttp2_session_get_stream_user_data(session, id);
  if (s && parse(&s->p, data, len)) {
    const double t = now();
    echoed(w, s, t);
    if (t < deadline)
      h2_next(w, s, t);
  }
  (void)flags;
  return 0;
}

static int h2_on_close(nghttp2_session *session, int32_t id, uint32_t code,
                       void *ud) {
  worker_s *w = ud;
  sock_s *s = nghttp2_session_get_stream_user_data(session, id);
  if (s && !s->dead) {
    s->dead = 1;
    w->errors++;
  }
  (void)code;
  return 0;
}

static int h2_busy(worker_s *w) {
  for (int i = 0; i < w->nsocks; i++)
    if (!w->socks[i].dead && (w->socks[i].sending || !w->socks[i].status))
      return 1;
  return 0;
}

static void *h2_run(void *arg) {
  worker_s *w = arg;
  static _Thread_local uint8_t buf[256 * 1024];
  w->fd = tcp_connect();
  if (w->fd < 0) {
    w->failed = 1;
    return NULL;
  }
  nghttp2_session_callbacks *cb;
  nghttp2_session_callbacks_new(&cb);
  nghttp2_session_callbacks_set_on_header_callback(cb, h2_on_header);
  nghttp2_session_callbacks_set_on_frame_recv_callback(cb, h2_on_frame);
  nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cb, h2_on_data);
  nghttp2_session_callbacks_set_on_stream_close_callback(cb, h2_on_close);
  nghttp2_session_client_new(&w->session, cb, w);
  nghttp2_session_callbacks_del(cb);
  nghttp2_settings_entry iv[] = {
      {NGHTTP2_SETTINGS_INITIAL_WINDOW_SIZE, 16 << 20},
      {NGHTTP2_SETTINGS_ENABLE_PUSH, 0},
  };
  nghttp2_submit_settings(w->session, NGHTTP2_FLAG_NONE, iv, 2);
  nghttp2_session_set_local_window_size(w->session, NGHTTP2_FLAG_NONE, 0,
                                        1 << 30);
  int opened = 0;
  const double hard = deadline + 5;
  while (now() < hard) {
    if (w->ready && !opened) {
      /* the server's settings allow the extended CONNECT from here on */
      opened = 1;
      nghttp2_nv nv[] = {
          {(uint8_t *)":method", (uint8_t *)"CONNECT", 7, 7, 0},
          {(uint8_t *)":protocol", (uint8_t *)"websocket", 9, 9, 0},
          {(uint8_t *)":scheme", (uint8_t *)"http", 7, 4, 0},
          {(uint8_t *)":path", (uint8_t *)path, 5, strlen(path), 0},
          {(uint8_t *)":authority", (uint8_t *)authority, 10, strlen(authority), 0},
          {(uint8_t *)"sec-websocket-version", (uint8_t *)"13", 21, 2, 0},
      };
      for (int i = 0; i < w->nsocks; i++) {
        sock_s *s = &w->socks[i];
        nghttp2_data_provider prd = {.source = {.ptr = s}, .read_callback = h2_read};
        s->id = nghttp2_submit_request(w->session, NULL, nv, 6, &prd, s);
        if (s->id < 0) {
          s->dead = 1;
          w->errors++;
        }
      }
    }
    if (opened && !h2_busy(w))
      break;
    for (;;) {
      const uint8_t *data;
      ssize_t n = nghttp2_session_mem_send(w->session, &data);
      if (n <= 0)
        break;
      while (n > 0) {
        const ssize_t k = send(w->fd, data, (size_t)n, 0);
        if (k < 0 && errno == EINTR)
          continue;
        if (k <= 0) {
          w->failed = 1;
          return NULL;
        }
        data += k;
        n -= k;
      }
    }
    struct pollfd p = {.fd = w->fd, .events = POLLIN};
    if (poll(&p, 1, 1000) <= 0)
      continue;
    const ssize_t r = recv(w->fd, buf, sizeof(buf), 0);
    if (r <= 0 || nghttp2_session_mem_recv(w->session, buf, (size_t)r) < 0) {
      w->failed = 1;
      break;
    }
  }
  close(w->fd);
  return NULL;
}

static int cmp(const void *a, const void *b) {
  const float x = *(const float *)a, y = *(const float *)b;
  return (x > y) - (x < y);
}

int main(int argc, char **argv) {
  if (argc < 9) {
    fprintf(stderr, "usage: wsbench <h1|h2> host port path connections sockets bytes seconds\n");
    return 2;
  }
  const int h2 = !strcmp(argv[1], "h2");
  host = argv[2];
  port = atoi(argv[3]);
  path = argv[4];
  const int nconn = atoi(argv[5]);
  per_thread = atoi(argv[6]);
  msg_bytes = (size_t)atol(argv[7]);
  const double secs = atof(argv[8]);
  snprintf(authority, sizeof(authority), "%s:%d", host, port);

  frame_buf = malloc(msg_bytes + 14);
  size_t h = 0;
  frame_buf[h++] = 0x82;
  if (msg_bytes < 126) {
    frame_buf[h++] = (uint8_t)(0x80 | msg_bytes);
  } else if (msg_bytes < 65536) {
    frame_buf[h++] = 0x80 | 126;
    frame_buf[h++] = (uint8_t)(msg_bytes >> 8);
    frame_buf[h++] = (uint8_t)msg_bytes;
  } else {
    frame_buf[h++] = 0x80 | 127;
    for (int i = 7; i >= 0; i--)
      frame_buf[h++] = (uint8_t)((uint64_t)msg_bytes >> (8 * i));
  }
  memset(frame_buf + h, 0, 4);
  h += 4;
  for (size_t i = 0; i < msg_bytes; i++)
    frame_buf[h + i] = (uint8_t)(i * 31 + 7);
  frame_len = h + msg_bytes;

  /* h1: `per_thread` threads share the connections; h2: a thread per connection */
  const int nworkers = h2 ? nconn : (per_thread < nconn ? per_thread : nconn);
  worker_s *ws = calloc((size_t)nworkers, sizeof(*ws));
  pthread_t *ts = calloc((size_t)nworkers, sizeof(*ts));
  long total = 0;
  for (int i = 0; i < nworkers; i++) {
    ws[i].nsocks = h2 ? per_thread : nconn / nworkers + (i < nconn % nworkers);
    ws[i].socks = calloc((size_t)ws[i].nsocks, sizeof(sock_s));
    for (int k = 0; k < ws[i].nsocks; k++)
      ws[i].socks[k].fd = -1;
    total += ws[i].nsocks;
  }
  const double t0 = now();
  deadline = t0 + secs;
  for (int i = 0; i < nworkers; i++) {
    ws[i].caplat = 4000000 / nworkers + 1000;
    ws[i].lat = malloc(sizeof(float) * (size_t)ws[i].caplat);
    pthread_create(&ts[i], NULL, h2 ? h2_run : h1_run, &ws[i]);
  }
  long done = 0, errors = 0, nlat = 0, failed = 0;
  for (int i = 0; i < nworkers; i++) {
    pthread_join(ts[i], NULL);
    done += ws[i].done;
    errors += ws[i].errors;
    nlat += ws[i].nlat;
    failed += ws[i].failed;
  }
  const double elapsed = now() - t0;
  float *all = malloc(sizeof(float) * (size_t)(nlat + 1));
  long k = 0;
  for (int i = 0; i < nworkers; i++) {
    memcpy(all + k, ws[i].lat, sizeof(float) * (size_t)ws[i].nlat);
    k += ws[i].nlat;
  }
  qsort(all, (size_t)nlat, sizeof(float), cmp);
  const double p50 = nlat ? all[nlat / 2] : 0, p99 = nlat ? all[nlat * 99 / 100] : 0;
  printf("{\"sockets\":%ld,\"messages\":%ld,\"errors\":%ld,\"failed_connections\":%ld,"
         "\"msgs_s\":%.0f,\"mib_s\":%.1f,\"p50_ms\":%.3f,\"p99_ms\":%.3f,\"seconds\":%.2f}\n",
         total, done, errors, failed, (double)done / elapsed,
         (double)done * (double)msg_bytes / elapsed / 1048576.0, p50, p99, elapsed);
  return 0;
}
