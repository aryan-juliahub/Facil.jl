/* Patch 40: an SSL for QUIC made from the TLS object's contexts, and the
 * per-request hook. usage: quic <cert.pem> <key.pem> <port> <public_dir>
 * Prints PASS/FAIL lines; exits non-zero when a check fails. */
#include <fio.h>
#include <fio_tls.h>
#include <http.h>
#include <http_internal.h>

#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include <arpa/inet.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failed;
static void check(const char *name, int ok) {
  printf("%s  quic: %s\n", ok ? "PASS" : "FAIL", name);
  failed += !ok;
}

static int quic_marker;
static int alpn_calls;
static int alpn_select(void *udata, const unsigned char **out,
                       unsigned char *outlen, const unsigned char *in,
                       unsigned int inlen) {
  alpn_calls += udata == &quic_marker;
  for (unsigned int i = 0; i + 1 <= inlen; i += 1u + in[i])
    if (in[i] == 2 && i + 3 <= inlen && !memcmp(in + i + 1, "h3", 2)) {
      *out = in + i + 1;
      *outlen = 2;
      return SSL_TLSEXT_ERR_OK;
    }
  return SSL_TLSEXT_ERR_ALERT_FATAL;
}

/* Moves handshake bytes between two SSL objects joined by memory BIOs. */
static int handshake(SSL *client, SSL *server) {
  for (int i = 0; i < 20; i++) {
    const int c = SSL_do_handshake(client), s = SSL_do_handshake(server);
    if (c == 1 && s == 1)
      return 0;
    const int ce = SSL_get_error(client, c), se = SSL_get_error(server, s);
    if ((c != 1 && ce != SSL_ERROR_WANT_READ && ce != SSL_ERROR_WANT_WRITE) ||
        (s != 1 && se != SSL_ERROR_WANT_READ && se != SSL_ERROR_WANT_WRITE))
      return -1;
  }
  return -1;
}

static SSL *client_new(SSL_CTX *ctx, const char *alpn, size_t alpn_len,
                       const char *name) {
  SSL *c = SSL_new(ctx);
  SSL_set_connect_state(c);
  SSL_set_alpn_protos(c, (const unsigned char *)alpn, (unsigned int)alpn_len);
  if (name)
    SSL_set_tlsext_host_name(c, name);
  return c;
}

static void join(SSL *client, SSL *server) {
  BIO *c2s = NULL, *s2c = NULL;
  BIO_new_bio_pair(&c2s, 1 << 16, &s2c, 1 << 16);
  SSL_set_bio(client, c2s, c2s);
  SSL_set_bio(server, s2c, s2c);
}

static void h1_selected(intptr_t uuid, void *udata, void *udata_tls) {}

static void quic_ssl_checks(const char *cert, const char *key) {
  fio_tls_s *tls = fio_tls_new("localhost", cert, key, NULL);
  fio_tls_alpn_add(tls, "http/1.1", h1_selected, NULL, NULL);
  check("no SSL before the ALPN function is set", !fio_tls_quic_ssl(tls, &quic_marker));
  fio_tls_quic_alpn_set(alpn_select);
  check("no SSL without udata", !fio_tls_quic_ssl(tls, NULL));
  SSL *server = fio_tls_quic_ssl(tls, &quic_marker);
  check("an SSL from the TLS object's context", server && SSL_get_SSL_CTX(server) == fio_tls_ctx(tls));
  if (!server)
    return;
  SSL_set_accept_state(server);
  SSL_CTX *cctx = SSL_CTX_new(TLS_client_method());
  SSL *client = client_new(cctx, "\x02h3", 3, "localhost");
  join(client, server);
  const int hs = handshake(client, server);
  check("handshake completes", hs == 0);
  const unsigned char *proto = NULL;
  unsigned int plen = 0;
  SSL_get0_alpn_selected(client, &proto, &plen);
  check("the ALPN function picked h3", plen == 2 && !memcmp(proto, "h3", 2) && alpn_calls == 1);
  X509 *peer = SSL_get1_peer_certificate(client);
  char cn[128] = {0};
  if (peer)
    X509_NAME_get_text_by_NID(X509_get_subject_name(peer), NID_commonName, cn, sizeof(cn));
  check("the listener's certificate is served", !strcmp(cn, "localhost"));
  X509_free(peer);
  SSL_free(client);
  SSL_free(server);

  /* a client that does not offer h3 is refused by the same function */
  server = fio_tls_quic_ssl(tls, &quic_marker);
  SSL_set_accept_state(server);
  client = client_new(cctx, "\x08http/1.1", 9, "localhost");
  join(client, server);
  check("no h3 offered: handshake fails", handshake(client, server) != 0);
  ERR_clear_error();
  SSL_free(client);
  SSL_free(server);
  SSL_CTX_free(cctx);
  fio_tls_destroy(tls);
}

/* ---- the request hook ---- */

static int port;
static void hook(http_s *h, http_settings_s *settings) {
  http_set_header2(h, (fio_str_info_s){.data = "x-hook", .len = 6},
                   (fio_str_info_s){.data = "yes", .len = 3});
}
static void on_request(http_s *h) { http_send_body(h, "handler", 7); }

static int fetch(const char *req, char *out, size_t cap) {
  const int fd = socket(AF_INET, SOCK_STREAM, 0);
  struct sockaddr_in sa = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr);
  struct timeval tv = {.tv_sec = 3};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  size_t n = 0;
  if (!connect(fd, (struct sockaddr *)&sa, sizeof(sa)) &&
      write(fd, req, strlen(req)) > 0) {
    ssize_t r;
    while (n + 1 < cap && (r = read(fd, out + n, cap - 1 - n)) > 0)
      n += (size_t)r;
  }
  out[n] = 0;
  close(fd);
  return (int)n;
}

static void *client_thread(void *arg) {
  char buf[4096];
  usleep(300000);
  fetch("GET /dyn HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", buf, sizeof(buf));
  check("hook header on a handler response", strstr(buf, "x-hook:yes") && strstr(buf, "handler"));
  fetch("GET /a.txt HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", buf, sizeof(buf));
  check("hook header on a static file", strstr(buf, " 200 ") && strstr(buf, "x-hook:yes"));
  fetch("HEAD /a.txt HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", buf, sizeof(buf));
  check("hook header on a HEAD", strstr(buf, " 200 ") && strstr(buf, "x-hook:yes"));
  http_request_hook_set(NULL);
  fetch("GET /dyn HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n", buf, sizeof(buf));
  check("no header once the hook is removed", strstr(buf, "handler") && !strstr(buf, "x-hook"));
  fio_stop();
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 5)
    return 2;
  quic_ssl_checks(argv[1], argv[2]);
  port = atoi(argv[3]);
  http_request_hook_set(hook);
  if (http_listen(argv[3], "127.0.0.1", .on_request = on_request,
                  .public_folder = argv[4]) == -1) {
    check("listen", 0);
    return 1;
  }
  pthread_t t;
  pthread_create(&t, NULL, client_thread, NULL);
  fio_start(.threads = 1);
  pthread_join(t, NULL);
  return failed != 0;
}
