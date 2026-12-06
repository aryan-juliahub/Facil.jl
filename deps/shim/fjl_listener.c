#include "fjl_listener.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

static int neg_errno(void) { return errno ? -errno : -EIO; }

static int set_flags(int fd) {
  int fl = fcntl(fd, F_GETFL);
  if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0)
    return -1;
  int fdfl = fcntl(fd, F_GETFD);
  return (fdfl < 0 || fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC) < 0) ? -1 : 0;
}

int fjl_listener_open(const char *address, const char *port, int reuse_port,
                      int backlog) {
  struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM,
                           .ai_flags = AI_PASSIVE},
                  *res = NULL;
  if (getaddrinfo(address, port, &hints, &res) || !res)
    return -EADDRNOTAVAIL;
  int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
  int one = 1, err = 0;
  if (fd < 0) {
    err = neg_errno();
    goto done;
  }
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  if (set_flags(fd) ||
      (reuse_port &&
       setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one))) ||
      bind(fd, res->ai_addr, res->ai_addrlen) ||
      listen(fd, backlog > 0 ? backlog : SOMAXCONN)) {
    err = neg_errno();
    close(fd);
  }
done:
  freeaddrinfo(res);
  return err ? err : fd;
}

int fjl_listener_info(int fd, char *host, size_t host_len) {
  struct sockaddr_storage ss;
  socklen_t len = sizeof(ss);
  int type = 0, listening = 0;
  socklen_t ol = sizeof(type);
  char serv[16];
  if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &ol) ||
      getsockname(fd, (struct sockaddr *)&ss, &len))
    return neg_errno();
  ol = sizeof(listening);
  /* macOS does not know SO_ACCEPTCONN; there any bound TCP socket passes */
  if (type != SOCK_STREAM ||
      (!getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &listening, &ol) &&
       !listening) ||
      (ss.ss_family != AF_INET && ss.ss_family != AF_INET6))
    return -EINVAL;
  if (getnameinfo((struct sockaddr *)&ss, len, host, (socklen_t)host_len, serv,
                  sizeof(serv), NI_NUMERICHOST | NI_NUMERICSERV))
    return -EINVAL;
  return atoi(serv);
}

int fjl_listener_close(int fd) { return close(fd) ? neg_errno() : 0; }

int fjl_fd_send(int sock, int fd) {
  char byte = 'F';
  struct iovec iov = {.iov_base = &byte, .iov_len = 1};
  union {
    struct cmsghdr align;
    char buf[CMSG_SPACE(sizeof(int))];
  } u;
  memset(&u, 0, sizeof(u));
  struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = u.buf,
                       .msg_controllen = sizeof(u.buf)};
  struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
  c->cmsg_level = SOL_SOCKET;
  c->cmsg_type = SCM_RIGHTS;
  c->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(c), &fd, sizeof(int));
  ssize_t n;
  do
    n = sendmsg(sock, &msg, 0);
  while (n < 0 && errno == EINTR);
  return n == 1 ? 0 : neg_errno();
}

static int fd_recv(int sock) {
  char byte;
  struct iovec iov = {.iov_base = &byte, .iov_len = 1};
  union {
    struct cmsghdr align;
    char buf[CMSG_SPACE(sizeof(int))];
  } u;
  struct msghdr msg = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = u.buf,
                       .msg_controllen = sizeof(u.buf)};
  ssize_t n;
  do
    n = recvmsg(sock, &msg, 0);
  while (n < 0 && errno == EINTR);
  if (n < 0)
    return neg_errno();
  for (struct cmsghdr *c = CMSG_FIRSTHDR(&msg); c; c = CMSG_NXTHDR(&msg, c)) {
    if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS &&
        c->cmsg_len >= CMSG_LEN(sizeof(int))) {
      int fd;
      memcpy(&fd, CMSG_DATA(c), sizeof(int));
      if (set_flags(fd)) {
        int err = neg_errno();
        close(fd);
        return err;
      }
      return fd;
    }
  }
  return -ENOMSG;
}

int fjl_fd_request(const char *path, const char *msg, int want_fd,
                   int timeout_ms) {
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  size_t plen = strlen(path), mlen = strlen(msg), off = 0;
  if (plen >= sizeof(addr.sun_path))
    return -ENAMETOOLONG;
  memcpy(addr.sun_path, path, plen + 1);
  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (s < 0)
    return neg_errno();
  int r = 0;
  struct timeval tv = {.tv_sec = timeout_ms / 1000,
                       .tv_usec = (timeout_ms % 1000) * 1000};
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
  setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#ifdef SO_NOSIGPIPE
  int one = 1;
  setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
  if (connect(s, (struct sockaddr *)&addr, sizeof(addr))) {
    r = neg_errno();
    goto done;
  }
  while (off < mlen) {
#ifdef MSG_NOSIGNAL
    ssize_t n = send(s, msg + off, mlen - off, MSG_NOSIGNAL);
#else
    ssize_t n = send(s, msg + off, mlen - off, 0);
#endif
    if (n < 0 && errno == EINTR)
      continue;
    if (n <= 0) {
      r = neg_errno();
      goto done;
    }
    off += (size_t)n;
  }
  if (want_fd)
    r = fd_recv(s);
done:
  close(s);
  return r;
}

static _Atomic int signal_hits;

static void signal_hit(int signo) {
  atomic_fetch_add(&signal_hits, 1);
  (void)signo;
}

int fjl_signal_count(int signo) {
  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = signal_hit;
  sa.sa_flags = SA_RESTART;
  sigemptyset(&sa.sa_mask);
  return sigaction(signo, &sa, NULL) ? neg_errno() : 0;
}

int fjl_signal_take(void) { return atomic_exchange(&signal_hits, 0); }
