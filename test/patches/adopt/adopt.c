/* fio_listen on a socket that is already listening (patch 38).
 *   adopt bad                  descriptors fio_listen must refuse; one line each
 *   adopt open <port> <n>      binds 127.0.0.1:<port>, starts <n> processes that
 *                              each adopt the socket, prints their pids, waits
 *   adopt serve <fd> <port>    one such process; replies with its pid */
#include <fio.h>

#include <arpa/inet.h>
#include <errno.h>
#include <limits.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void on_data(intptr_t uuid, fio_protocol_s *pr) {
  char in[2048], body[32], out[256];
  if (fio_read(uuid, in, sizeof(in)) <= 0)
    return;
  int bl = snprintf(body, sizeof(body), "%d", (int)getpid());
  int ol = snprintf(out, sizeof(out),
                    "HTTP/1.1 200 OK\r\nContent-Length: %d\r\n"
                    "Connection: close\r\n\r\n%s",
                    bl, body);
  fio_write(uuid, out, (size_t)ol);
  fio_close(uuid);
  (void)pr;
}

static void on_close(intptr_t uuid, fio_protocol_s *pr) {
  free(pr);
  (void)uuid;
}

static void on_open(intptr_t uuid, void *udata) {
  fio_protocol_s *pr = calloc(1, sizeof(*pr));
  pr->on_data = on_data;
  pr->on_close = on_close;
  fio_attach(uuid, pr);
  (void)udata;
}

static intptr_t finished_with = 0;
static void on_finish(intptr_t uuid, void *udata) {
  finished_with = uuid;
  (void)udata;
}

static int tcp_socket(int port, int do_listen) {
  int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
  struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof(a)) ||
      (do_listen && listen(fd, 128))) {
    perror("socket");
    exit(2);
  }
  return fd;
}

static void refused(const char *name, int fd, int want_errno) {
  finished_with = 0;
  errno = 0;
  intptr_t r = fio_listen(.port = "3858", .address = "127.0.0.1",
                          .on_open = on_open, .on_finish = on_finish, .fd = fd);
  int ok = r == -1 && errno == want_errno && finished_with == -1;
  printf("%s %s (returned %ld, errno %d, on_finish %ld)\n", ok ? "ok" : "no",
         name, (long)r, errno, (long)finished_with);
}

int main(int argc, char **argv) {
  if (argc == 2 && !strcmp(argv[1], "bad")) {
    int p[2];
    if (pipe(p))
      return 2;
    refused("a pipe", p[0], ENOTSOCK);
    refused("a UDP socket", socket(AF_INET, SOCK_DGRAM, 0), EINVAL);
    refused("a descriptor that is not open", 9000, EBADF);
    refused("a descriptor above the capacity", INT_MAX, EMFILE);
#ifdef __linux__
    refused("a TCP socket that does not listen", tcp_socket(0, 0), EINVAL);
#endif
    return 0;
  }
  if (argc == 4 && !strcmp(argv[1], "serve")) {
    if (fio_listen(.port = argv[3], .address = "127.0.0.1", .on_open = on_open,
                   .fd = atoi(argv[2])) == -1) {
      perror("fio_listen");
      return 2;
    }
    fio_start(.threads = 1, .workers = 1);
    return 0;
  }
  if (argc == 4 && !strcmp(argv[1], "open")) {
    int fd = tcp_socket(atoi(argv[2]), 1), n = atoi(argv[3]);
    char fdarg[16];
    snprintf(fdarg, sizeof(fdarg), "%d", fd);
    signal(SIGCHLD, SIG_IGN);
    for (int i = 0; i < n; i++) {
      pid_t pid = fork();
      if (pid == 0) {
        execl(argv[0], argv[0], "serve", fdarg, argv[2], (char *)NULL);
        _exit(127);
      }
      printf("%d\n", (int)pid);
    }
    fflush(stdout);
    for (;;)
      pause();
  }
  fprintf(stderr, "usage: adopt bad | open <port> <n> | serve <fd> <port>\n");
  return 2;
}
