// The subset of kqueue the clients use, over epoll on Linux: EVFILT_READ (level-triggered)
// and EVFILT_WRITE with EV_ONESHOT, one udata per fd. On macOS it is the real kqueue.
#ifndef KQ_COMPAT_H
#define KQ_COMPAT_H
#ifdef __APPLE__
#include <sys/event.h>
#else
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/epoll.h>
#include <time.h>

#define EVFILT_READ (-1)
#define EVFILT_WRITE (-2)
#define EV_ADD 0x0001
#define EV_DELETE 0x0002
#define EV_ONESHOT 0x0010

struct kevent {
  uintptr_t ident;
  int16_t filter;
  uint16_t flags;
  uint32_t fflags;
  intptr_t data;
  void *udata;
};
#define EV_SET(kev, a, b, c, d, e, f) \
  do { (kev)->ident = (a); (kev)->filter = (b); (kev)->flags = (c); (kev)->fflags = (d); (kev)->data = (e); (kev)->udata = (f); } while (0)

/* Per-fd filter bits (1 = read, 2 = write) and udata; an fd belongs to one epoll set at a time. */
#define KQC_MAXFD (1 << 21)
static uint8_t *kqc_mask;
static void **kqc_udata;

static inline int kqueue(void) {
  if (!kqc_mask) {
    kqc_mask = calloc(KQC_MAXFD, 1);
    kqc_udata = calloc(KQC_MAXFD, sizeof(void *));
  }
  return epoll_create1(0);
}

static inline int kqc_apply(int ep, int fd, uint8_t mask) {
  struct epoll_event e = {.events = (mask & 1 ? EPOLLIN : 0) | (mask & 2 ? EPOLLOUT : 0), .data.fd = fd};
  if (!mask) return epoll_ctl(ep, EPOLL_CTL_DEL, fd, &e);
  if (epoll_ctl(ep, EPOLL_CTL_MOD, fd, &e) == 0) return 0;
  return epoll_ctl(ep, EPOLL_CTL_ADD, fd, &e);
}

static inline int kevent(int ep, const struct kevent *ch, int nch, struct kevent *out, int nout,
                         const struct timespec *ts) {
  for (int i = 0; i < nch; i++) {
    int fd = (int)ch[i].ident;
    if (fd < 0 || fd >= KQC_MAXFD) continue;
    uint8_t bit = ch[i].filter == EVFILT_WRITE ? 2 : 1;
    uint8_t m = (ch[i].flags & EV_DELETE) ? (kqc_mask[fd] & ~bit) : (kqc_mask[fd] | bit);
    if (ch[i].flags & EV_ADD) kqc_udata[fd] = ch[i].udata;
    kqc_mask[fd] = m;
    kqc_apply(ep, fd, m);
  }
  if (!nout) return 0;
  struct epoll_event evs[512];
  int max = nout / 2 > 0 ? nout / 2 : 1;
  if (max > 512) max = 512;
  int ms = ts ? (int)(ts->tv_sec * 1000 + (ts->tv_nsec + 999999) / 1000000) : -1;
  int n = epoll_wait(ep, evs, max, ms);
  if (n < 0) return errno == EINTR ? 0 : -1;
  int k = 0;
  for (int i = 0; i < n && k < nout; i++) {
    int fd = evs[i].data.fd;
    uint32_t e = evs[i].events;
    if ((e & (EPOLLOUT | EPOLLERR | EPOLLHUP)) && (kqc_mask[fd] & 2)) {
      kqc_mask[fd] &= ~2;
      kqc_apply(ep, fd, kqc_mask[fd]);
      EV_SET(&out[k], fd, EVFILT_WRITE, 0, 0, 0, kqc_udata[fd]);
      k++;
    }
    if ((e & (EPOLLIN | EPOLLERR | EPOLLHUP | EPOLLRDHUP)) && (kqc_mask[fd] & 1) && k < nout) {
      EV_SET(&out[k], fd, EVFILT_READ, 0, 0, 0, kqc_udata[fd]);
      k++;
    }
  }
  return k;
}

/* CLOCK_MONOTONIC on Linux: the servers stamp messages with it (Julia time_ns, Node hrtime). */
static inline uint64_t clock_gettime_nsec_np(clockid_t c) {
  struct timespec t;
  (void)c;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
#endif
#endif
