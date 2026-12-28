/*
 * vsock-sshd-bridge.c — macOS guest daemon. Listens on AF_VSOCK, accepts only
 * the host (CID 2), and runs `/usr/sbin/sshd -i` for each connection over a
 * private 127.0.0.1 pair: no persistent TCP listener, and Apple's BSM-patched
 * sshd gets the AF_INET peer that setaudit_addr() requires.
 *
 * Build: cc -O2 -Wall -Wextra -Werror -o vsock-sshd-bridge vsock-sshd-bridge.c
 * Usage: vsock-sshd-bridge [vsock-port]   (default 2222)
 *
 * Tests may #include this file with FLEET_BRIDGE_UNIT_TEST defined, which
 * omits main().
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <sys/vsock.h>
#else
/* Fallback layout only for off-macOS syntax checks. */
#ifndef AF_VSOCK
#define AF_VSOCK 40
#endif
#ifndef VMADDR_CID_ANY
#define VMADDR_CID_ANY 0xFFFFFFFFU
#endif
#ifndef VMADDR_CID_HOST
#define VMADDR_CID_HOST 2U
#endif
struct sockaddr_vm {
  uint8_t svm_len;
  sa_family_t svm_family;
  uint16_t svm_reserved1;
  uint32_t svm_port;
  uint32_t svm_cid;
};
#endif

#define DEFAULT_PORT 2222U
#define MAX_ACTIVE_CONNS 8
#define SSHD_CONFIG "/etc/ssh/fleet_sshd_config"
#define RELAY_BUF_SIZE 65536
/* No bytes either way for this long ends a connection; far above keepalives. */
#define RELAY_IDLE_TIMEOUT_MS 300000
#define LOOPBACK_SETUP_TIMEOUT_MS 5000
#define SSHD_EXIT_GRACE_MS 5000

enum relay_result { RELAY_DONE = 0, RELAY_ERROR = 1, RELAY_IDLE = 2, RELAY_STOPPED = 3 };

/* One direction of the relay, with its own fixed pending buffer. */
struct direction {
  int src;
  int dst;
  size_t off;
  size_t len;
  bool eof; /* nothing more is read from src */
  bool write_failed;
  unsigned char buf[RELAY_BUF_SIZE];
};

static volatile sig_atomic_t stop_requested;

static void request_stop(int signo) {
  (void)signo;
  stop_requested = 1;
}

static long long monotonic_ms(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    perror("vsock-sshd-bridge: clock_gettime");
    _exit(1);
  }
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int set_nonblocking(int fd, bool enabled) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0) {
    return -1;
  }
  return fcntl(fd, F_SETFL, enabled ? flags | O_NONBLOCK : flags & ~O_NONBLOCK);
}

static bool would_block(int err) {
  return err == EAGAIN || err == EWOULDBLOCK || err == EINTR;
}

/* A full buffer is compacted, and read into again, only once half drained. */
static bool wants_read(const struct direction *d) {
  return !d->eof && (d->off + d->len < RELAY_BUF_SIZE || d->off >= RELAY_BUF_SIZE / 2);
}

/* Read what fits behind the pending bytes; true if any arrived. */
static bool fill(struct direction *d) {
  if (d->off > 0 && d->off + d->len == RELAY_BUF_SIZE) {
    memmove(d->buf, d->buf + d->off, d->len);
    d->off = 0;
  }
  ssize_t r = read(d->src, d->buf + d->off + d->len, RELAY_BUF_SIZE - d->off - d->len);
  if (r > 0) {
    d->len += (size_t)r;
    return true;
  }
  if (r == 0 || !would_block(errno)) {
    d->eof = true;
  }
  return false;
}

/* Write pending bytes; a sink that fails drops them and ends the direction. */
static bool drain(struct direction *d) {
  ssize_t w = write(d->dst, d->buf + d->off, d->len);
  if (w > 0) {
    d->off += (size_t)w;
    d->len -= (size_t)w;
    if (d->len == 0) {
      d->off = 0;
    }
    return true;
  }
  if (w < 0 && !would_block(errno)) {
    d->off = 0;
    d->len = 0;
    d->eof = true;
    d->write_failed = true;
  }
  return false;
}

static void watch(struct pollfd *pfd, bool wanted, int fd, short events) {
  pfd->fd = wanted ? fd : -1;
  pfd->events = events;
  pfd->revents = 0;
}

/*
 * Full duplex over non-blocking descriptors: neither side can stall the other.
 * Returns once everything sshd sent has reached the host.
 */
enum relay_result relay_connection(int vsock_fd, int sshd_fd, int idle_timeout_ms) {
  static struct direction to_sshd;
  static struct direction to_host;
  to_sshd.src = to_host.dst = vsock_fd;
  to_sshd.dst = to_host.src = sshd_fd;
  to_sshd.off = to_sshd.len = to_host.off = to_host.len = 0;
  to_sshd.eof = to_sshd.write_failed = to_host.eof = to_host.write_failed = false;

  if (set_nonblocking(vsock_fd, true) != 0 || set_nonblocking(sshd_fd, true) != 0) {
    return RELAY_ERROR;
  }

  bool half_closed = false;
  long long last_activity = monotonic_ms();
  for (;;) {
    if (stop_requested) {
      return RELAY_STOPPED;
    }
    if (to_host.write_failed) {
      return RELAY_ERROR;
    }
    if (to_sshd.eof && to_sshd.len == 0 && !half_closed) {
      if (!to_sshd.write_failed) {
        (void)shutdown(sshd_fd, SHUT_WR);
      }
      half_closed = true;
    }
    if (to_host.eof && to_host.len == 0) {
      (void)shutdown(vsock_fd, SHUT_WR);
      return RELAY_DONE;
    }

    long long remaining = last_activity + idle_timeout_ms - monotonic_ms();
    if (remaining <= 0) {
      return RELAY_IDLE;
    }
    struct pollfd pfds[4];
    watch(&pfds[0], wants_read(&to_sshd), to_sshd.src, POLLIN);
    watch(&pfds[1], to_sshd.len > 0, to_sshd.dst, POLLOUT);
    watch(&pfds[2], wants_read(&to_host), to_host.src, POLLIN);
    watch(&pfds[3], to_host.len > 0, to_host.dst, POLLOUT);

    /* Short slices, so that a signal that just missed poll() is still seen. */
    int rc = poll(pfds, 4, remaining < 1000 ? (int)remaining : 1000);
    if (rc < 0) {
      if (errno == EINTR) {
        continue;
      }
      return RELAY_ERROR;
    }

    bool moved = false;
    if (pfds[0].revents != 0) {
      moved |= fill(&to_sshd);
    }
    if (pfds[1].revents != 0) {
      moved |= drain(&to_sshd);
    }
    if (pfds[2].revents != 0) {
      moved |= fill(&to_host);
    }
    if (pfds[3].revents != 0) {
      moved |= drain(&to_host);
    }
    if (moved) {
      last_activity = monotonic_ms();
    }
  }
}

/*
 * Make a connected 127.0.0.1 pair and close the temporary listener. Only the
 * peer with our client port is accepted, so no other local process can take it.
 */
static int make_loopback_pair(int pair[2]) {
  int lfd = -1;
  int cfd = -1;
  int sfd = -1;

  lfd = socket(AF_INET, SOCK_STREAM, 0);
  if (lfd < 0) {
    goto fail;
  }
  struct sockaddr_in laddr;
  memset(&laddr, 0, sizeof(laddr));
  laddr.sin_family = AF_INET;
  laddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  laddr.sin_port = 0;
  socklen_t llen = (socklen_t)sizeof(laddr);
  if (bind(lfd, (struct sockaddr *)&laddr, sizeof(laddr)) != 0 || listen(lfd, 1) != 0 ||
      getsockname(lfd, (struct sockaddr *)&laddr, &llen) != 0 || set_nonblocking(lfd, true) != 0) {
    goto fail;
  }

  cfd = socket(AF_INET, SOCK_STREAM, 0);
  if (cfd < 0) {
    goto fail;
  }
  struct sockaddr_in cbind;
  memset(&cbind, 0, sizeof(cbind));
  cbind.sin_family = AF_INET;
  cbind.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  cbind.sin_port = 0;
  socklen_t clen = (socklen_t)sizeof(cbind);
  if (bind(cfd, (struct sockaddr *)&cbind, sizeof(cbind)) != 0 ||
      getsockname(cfd, (struct sockaddr *)&cbind, &clen) != 0) {
    goto fail;
  }

  if (set_nonblocking(cfd, true) != 0) {
    goto fail;
  }
  if (connect(cfd, (struct sockaddr *)&laddr, sizeof(laddr)) != 0 && errno != EINPROGRESS) {
    goto fail;
  }

  long long deadline = monotonic_ms() + LOOPBACK_SETUP_TIMEOUT_MS;
  for (int tries = 0; tries < 4 && sfd < 0; tries++) {
    long long remaining = deadline - monotonic_ms();
    if (remaining <= 0) {
      break;
    }
    struct pollfd pfd;
    watch(&pfd, true, lfd, POLLIN);
    int ready = poll(&pfd, 1, (int)remaining);
    if (ready < 0 && errno == EINTR) {
      continue;
    }
    if (ready <= 0) {
      break;
    }
    struct sockaddr_in peer;
    socklen_t plen = (socklen_t)sizeof(peer);
    int fd = accept(lfd, (struct sockaddr *)&peer, &plen);
    if (fd < 0) {
      if (would_block(errno) || errno == ECONNABORTED) {
        continue;
      }
      break;
    }
    if (peer.sin_family == AF_INET && peer.sin_addr.s_addr == htonl(INADDR_LOOPBACK) &&
        peer.sin_port == cbind.sin_port) {
      sfd = fd;
    } else {
      (void)close(fd);
    }
  }
  int nodelay = 1;
  /* macOS accept() inherits O_NONBLOCK, and sshd needs a blocking socket. */
  if (sfd < 0 || set_nonblocking(cfd, false) != 0 || set_nonblocking(sfd, false) != 0 ||
      setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay)) != 0 ||
      setsockopt(sfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay)) != 0) {
    goto fail;
  }

  (void)close(lfd);
  pair[0] = cfd;
  pair[1] = sfd;
  return 0;

fail:
  if (sfd >= 0) {
    (void)close(sfd);
  }
  if (cfd >= 0) {
    (void)close(cfd);
  }
  if (lfd >= 0) {
    (void)close(lfd);
  }
  return -1;
}

/* Closing the pair ends a healthy sshd; escalate if it does not. */
static void reap_sshd(pid_t pid, bool terminate_now) {
  if (terminate_now) {
    (void)kill(pid, SIGTERM);
  }
  for (int waited = 0; waited < SSHD_EXIT_GRACE_MS; waited += 100) {
    pid_t reaped = waitpid(pid, NULL, WNOHANG);
    if (reaped == pid || (reaped < 0 && errno != EINTR)) {
      return;
    }
    (void)poll(NULL, 0, 100);
  }
  (void)kill(pid, SIGKILL);
  while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {
  }
}

/* The forked child of one accepted connection; never returns. */
void handle_connection(int vsock_fd) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_handler = request_stop;
  if (sigemptyset(&action.sa_mask) != 0 || sigaction(SIGTERM, &action, NULL) != 0) {
    perror("vsock-sshd-bridge: sigaction");
    _exit(1);
  }

  int sp[2] = {-1, -1};
  if (make_loopback_pair(sp) != 0) {
    perror("vsock-sshd-bridge: make_loopback_pair");
    _exit(1);
  }

  pid_t sshd_pid = fork();
  if (sshd_pid < 0) {
    perror("vsock-sshd-bridge: fork sshd");
    _exit(1);
  }
  if (sshd_pid == 0) {
    (void)close(vsock_fd);
    (void)close(sp[0]);
    signal(SIGPIPE, SIG_DFL);
    signal(SIGTERM, SIG_DFL);
    if (dup2(sp[1], STDIN_FILENO) < 0 || dup2(sp[1], STDOUT_FILENO) < 0) {
      _exit(126);
    }
    if (sp[1] > STDERR_FILENO) {
      (void)close(sp[1]);
    }
    char *const argv[] = {"/usr/sbin/sshd", "-i", "-e", "-f", SSHD_CONFIG, NULL};
    execv(argv[0], argv);
    perror("vsock-sshd-bridge: execv sshd");
    _exit(127);
  }
  (void)close(sp[1]);

  enum relay_result result = relay_connection(vsock_fd, sp[0], RELAY_IDLE_TIMEOUT_MS);
  if (result == RELAY_IDLE) {
    fprintf(stderr, "vsock-sshd-bridge: connection idle, closing\n");
  }

  (void)close(sp[0]);
  (void)close(vsock_fd);
  reap_sshd(sshd_pid, result == RELAY_IDLE || result == RELAY_STOPPED);
  _exit(result == RELAY_DONE ? 0 : 1);
}

/* Digits only, 1024..65535; *out is left alone on failure. */
bool parse_port(const char *arg, uint32_t *out) {
  if (arg[0] < '0' || arg[0] > '9') {
    return false;
  }
  char *end = NULL;
  errno = 0;
  unsigned long port = strtoul(arg, &end, 10);
  if (errno != 0 || *end != '\0' || port < 1024UL || port > 65535UL) {
    return false;
  }
  *out = (uint32_t)port;
  return true;
}

/* Only the hypervisor host may connect. */
bool is_allowed_vsock_peer(uint32_t cid) {
  return cid == VMADDR_CID_HOST;
}

#ifndef FLEET_BRIDGE_UNIT_TEST
int main(int argc, char **argv) {
  if (argc > 2) {
    fprintf(stderr, "usage: %s [vsock-port]\n", argv[0]);
    return 2;
  }
  uint32_t port = DEFAULT_PORT;
  if (argc == 2 && !parse_port(argv[1], &port)) {
    fprintf(stderr, "vsock-sshd-bridge: invalid vsock port\n");
    return 2;
  }

  signal(SIGPIPE, SIG_IGN);

  int listen_fd = socket(AF_VSOCK, SOCK_STREAM, 0);
  if (listen_fd < 0) {
    perror("vsock-sshd-bridge: socket(AF_VSOCK)");
    return 1;
  }
  int fl = fcntl(listen_fd, F_GETFD);
  if (fl < 0 || fcntl(listen_fd, F_SETFD, fl | FD_CLOEXEC) != 0) {
    perror("vsock-sshd-bridge: fcntl");
    (void)close(listen_fd);
    return 1;
  }

  struct sockaddr_vm bind_addr;
  memset(&bind_addr, 0, sizeof(bind_addr));
#ifdef __APPLE__
  bind_addr.svm_len = (uint8_t)sizeof(bind_addr);
#endif
  bind_addr.svm_family = AF_VSOCK;
  bind_addr.svm_cid = VMADDR_CID_ANY;
  bind_addr.svm_port = port;

  if (bind(listen_fd, (struct sockaddr *)&bind_addr, sizeof(bind_addr)) != 0) {
    perror("vsock-sshd-bridge: bind");
    (void)close(listen_fd);
    return 1;
  }
  if (listen(listen_fd, SOMAXCONN) != 0) {
    perror("vsock-sshd-bridge: listen");
    (void)close(listen_fd);
    return 1;
  }

  int active = 0;
  for (;;) {
    /* Reap finished connection relays. */
    while (waitpid(-1, NULL, WNOHANG) > 0) {
      if (active > 0) {
        active--;
      }
    }

    struct pollfd pfd;
    pfd.fd = listen_fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int prc = poll(&pfd, 1, 1000);
    if (prc < 0) {
      if (errno == EINTR) {
        continue;
      }
      perror("vsock-sshd-bridge: poll");
      break;
    }
    if (prc == 0) {
      continue;
    }
    if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
      fprintf(stderr, "vsock-sshd-bridge: listener failed, exiting\n");
      break;
    }

    int conn_fd = accept(listen_fd, NULL, NULL);
    if (conn_fd < 0) {
      if (errno == EINTR || errno == EAGAIN || errno == ECONNABORTED) {
        continue;
      }
      perror("vsock-sshd-bridge: accept");
      break;
    }

    struct sockaddr_vm peer;
    memset(&peer, 0, sizeof(peer));
    socklen_t peer_len = (socklen_t)sizeof(peer);
    if (getpeername(conn_fd, (struct sockaddr *)&peer, &peer_len) != 0) {
      perror("vsock-sshd-bridge: getpeername");
      (void)close(conn_fd);
      continue;
    }
    if (peer.svm_family != AF_VSOCK || !is_allowed_vsock_peer(peer.svm_cid)) {
      fprintf(stderr, "vsock-sshd-bridge: rejected non-host peer cid=%u\n", (unsigned)peer.svm_cid);
      (void)close(conn_fd);
      continue;
    }
    if (active >= MAX_ACTIVE_CONNS) {
      fprintf(stderr, "vsock-sshd-bridge: connection limit reached\n");
      (void)close(conn_fd);
      continue;
    }

    pid_t child = fork();
    if (child < 0) {
      perror("vsock-sshd-bridge: fork");
      (void)close(conn_fd);
      continue;
    }
    if (child == 0) {
      (void)close(listen_fd);
      handle_connection(conn_fd);
    }
    active++;
    (void)close(conn_fd);
  }

  (void)close(listen_fd);
  return 1;
}
#endif /* FLEET_BRIDGE_UNIT_TEST */
