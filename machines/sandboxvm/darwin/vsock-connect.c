/*
 * vsock-connect.c — Relay stdin/stdout to Tart's --vsock-socket
 * (vsock-<port>.sock), for the SSH path into the guest. Binary-safe: it writes
 * nothing but socket data to stdout, and half-closes the socket when stdin ends.
 *
 * Usage: vsock-connect <unix-socket-path>
 *        vsock-connect --banner <timeout-ms> <unix-socket-path>
 *
 * --banner is the host's readiness probe: it prints the first line the guest
 * sends (printable ASCII only) and exits, 1 if none arrives in time.
 *
 * Connecting is bounded by CONNECT_TIMEOUT_MS, and the relay fails after
 * RELAY_IDLE_TIMEOUT_MS without a byte moved in either direction.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

/* After the socket ends, how long idle stdin is still waited for. */
#define LINGER_MS 1000
#ifndef CONNECT_TIMEOUT_MS
#define CONNECT_TIMEOUT_MS 10000
#endif
#ifndef RELAY_IDLE_TIMEOUT_MS
#define RELAY_IDLE_TIMEOUT_MS 300000
#endif
#define RELAY_BUF_SIZE 65536
#define BANNER_MAX 256
#define BANNER_MIN_TIMEOUT_MS 100L
#define BANNER_MAX_TIMEOUT_MS 30000L

/* One direction of the relay, with its own fixed pending buffer. */
struct direction {
  int src;
  int dst;
  size_t off;
  size_t len;
  bool eof; /* nothing more is read from src */
  bool read_failed;
  bool write_failed;
  unsigned char buf[RELAY_BUF_SIZE];
};

static bool would_block(int err) {
  return err == EAGAIN || err == EWOULDBLOCK || err == EINTR;
}

/* A full buffer is compacted, and read into again, only once half drained. */
static bool wants_read(const struct direction *d) {
  return !d->eof && (d->off + d->len < RELAY_BUF_SIZE || d->off >= RELAY_BUF_SIZE / 2);
}

/* Read what fits behind the pending bytes, true if any arrived; only call while
 * wants_read(). */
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
  if (r == 0) {
    d->eof = true;
  } else if (!would_block(errno)) {
    d->eof = true;
    d->read_failed = true;
  }
  return false;
}

/* Write pending bytes, true if any left; a sink that fails drops them and ends
 * the direction. */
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

static long long monotonic_ms(void) {
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    perror("vsock-connect: clock_gettime");
    exit(1);
  }
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Full duplex over non-blocking descriptors: neither side can stall the other. */
static int relay(int s) {
  static struct direction to_sock;
  static struct direction to_stdout;
  to_sock.src = STDIN_FILENO;
  to_sock.dst = s;
  to_stdout.src = s;
  to_stdout.dst = STDOUT_FILENO;

  bool half_closed = false;
  long long last_activity = monotonic_ms();
  for (;;) {
    if (to_sock.eof && to_sock.len == 0 && !half_closed) {
      if (!to_sock.write_failed) {
        (void)shutdown(s, SHUT_WR);
      }
      half_closed = true;
    }
    bool sock_done = to_stdout.eof && to_stdout.len == 0;
    if (to_stdout.write_failed || (sock_done && half_closed)) {
      break;
    }

    long long idle_left = last_activity + RELAY_IDLE_TIMEOUT_MS - monotonic_ms();
    if (idle_left <= 0) {
      fprintf(stderr, "vsock-connect: idle timeout\n");
      return 1;
    }
    bool lingering = sock_done && to_sock.len == 0;
    int timeout = (int)idle_left;
    if (lingering && timeout > LINGER_MS) {
      timeout = LINGER_MS;
    }

    struct pollfd pfds[4];
    watch(&pfds[0], wants_read(&to_sock), to_sock.src, POLLIN);
    watch(&pfds[1], to_sock.len > 0, to_sock.dst, POLLOUT);
    watch(&pfds[2], wants_read(&to_stdout), to_stdout.src, POLLIN);
    watch(&pfds[3], to_stdout.len > 0, to_stdout.dst, POLLOUT);

    int rc = poll(pfds, 4, timeout);
    if (rc < 0) {
      if (errno == EINTR) {
        continue;
      }
      perror("vsock-connect: poll");
      return 1;
    }
    if (rc == 0) {
      if (lingering) {
        break;
      }
      continue;
    }

    bool moved = false;
    if (pfds[0].revents != 0) {
      moved |= fill(&to_sock);
    }
    if (pfds[1].revents != 0) {
      moved |= drain(&to_sock);
    }
    if (pfds[2].revents != 0) {
      moved |= fill(&to_stdout);
    }
    if (pfds[3].revents != 0) {
      moved |= drain(&to_stdout);
    }
    if (moved) {
      last_activity = monotonic_ms();
    }
  }

  return (to_sock.write_failed || to_stdout.write_failed || to_stdout.read_failed) ? 1 : 0;
}

/* connect() on a non-blocking socket, within CONNECT_TIMEOUT_MS. */
static int connect_unix(int s, const struct sockaddr_un *addr) {
  long long deadline = monotonic_ms() + CONNECT_TIMEOUT_MS;
  while (connect(s, (const struct sockaddr *)addr, sizeof(*addr)) != 0) {
    if (errno == EINPROGRESS) {
      struct pollfd pfd;
      watch(&pfd, true, s, POLLOUT);
      int rc;
      do {
        long long remaining = deadline - monotonic_ms();
        rc = poll(&pfd, 1, remaining > 0 ? (int)remaining : 0);
      } while (rc < 0 && errno == EINTR);
      int err = rc == 0 ? ETIMEDOUT : 0;
      socklen_t err_len = sizeof(err);
      if (rc < 0 || (rc > 0 && getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &err_len) != 0)) {
        return -1;
      }
      errno = err;
      return err == 0 ? 0 : -1;
    }
    /* Linux reports a full listen backlog as EAGAIN: retry until the deadline. */
    if (errno != EAGAIN) {
      return -1;
    }
    if (monotonic_ms() >= deadline) {
      errno = ETIMEDOUT;
      return -1;
    }
    (void)poll(NULL, 0, 10);
  }
  return 0;
}

/* Print the first line (or first BANNER_MAX bytes) the socket sends. */
static int print_banner(int s, int timeout_ms) {
  unsigned char line[BANNER_MAX];
  size_t len = 0;
  bool complete = false;
  long long deadline = monotonic_ms() + timeout_ms;

  while (!complete) {
    long long remaining = deadline - monotonic_ms();
    if (remaining <= 0) {
      break;
    }
    struct pollfd pfd;
    watch(&pfd, true, s, POLLIN);
    int rc = poll(&pfd, 1, (int)remaining);
    if (rc < 0 && errno == EINTR) {
      continue;
    }
    if (rc <= 0) {
      break;
    }
    ssize_t r = read(s, line + len, sizeof(line) - len);
    if (r < 0 && would_block(errno)) {
      continue;
    }
    if (r <= 0) {
      break;
    }
    const unsigned char *newline = memchr(line + len, '\n', (size_t)r);
    len += (size_t)r;
    if (newline != NULL) {
      len = (size_t)(newline - line);
      complete = true;
    } else if (len == sizeof(line)) {
      complete = true;
    }
  }

  char out[BANNER_MAX + 1];
  size_t out_len = 0;
  for (size_t i = 0; complete && i < len; i++) {
    if (line[i] >= 0x20 && line[i] <= 0x7e) {
      out[out_len++] = (char)line[i];
    }
  }
  if (out_len == 0) {
    fprintf(stderr, "vsock-connect: no banner\n");
    return 1;
  }
  out[out_len++] = '\n';
  return fwrite(out, 1, out_len, stdout) == out_len && fflush(stdout) == 0 ? 0 : 1;
}

/* Digits only, within the banner timeout bounds. */
static bool parse_timeout(const char *text, int *out) {
  size_t len = strlen(text);
  if (len == 0 || len > 5 || strspn(text, "0123456789") != len) {
    return false;
  }
  long value = strtol(text, NULL, 10);
  if (value < BANNER_MIN_TIMEOUT_MS || value > BANNER_MAX_TIMEOUT_MS) {
    return false;
  }
  *out = (int)value;
  return true;
}

int main(int argc, char **argv) {
  bool banner = argc == 4 && strcmp(argv[1], "--banner") == 0;
  if (argc != 2 && !banner) {
    fprintf(stderr, "usage: %s [--banner <timeout-ms>] <unix-socket-path>\n", argv[0]);
    return 2;
  }
  int timeout_ms = 0;
  if (banner && !parse_timeout(argv[2], &timeout_ms)) {
    fprintf(stderr, "vsock-connect: invalid banner timeout\n");
    return 2;
  }
  const char *path = argv[argc - 1];
  signal(SIGPIPE, SIG_IGN);

  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  size_t path_len = strlen(path);
  if (path_len == 0 || path_len >= sizeof(addr.sun_path)) {
    fprintf(stderr, "vsock-connect: invalid socket path length\n");
    return 2;
  }
  memcpy(addr.sun_path, path, path_len);

  /* lstat, so that a symlink is refused rather than followed. */
  struct stat st;
  if (lstat(path, &st) != 0) {
    perror("vsock-connect: lstat");
    return 1;
  }
  if (!S_ISSOCK(st.st_mode)) {
    fprintf(stderr, "vsock-connect: not a socket\n");
    return 1;
  }

  int s = socket(AF_UNIX, SOCK_STREAM, 0);
  if (s < 0) {
    perror("vsock-connect: socket");
    return 1;
  }
  if (fcntl(s, F_SETFL, O_NONBLOCK) != 0) {
    perror("vsock-connect: fcntl");
    (void)close(s);
    return 1;
  }
  if (connect_unix(s, &addr) != 0) {
    perror("vsock-connect: connect");
    (void)close(s);
    return 1;
  }
  if (banner) {
    int result = print_banner(s, timeout_ms);
    (void)close(s);
    return result;
  }

  /* Read both flags first: stdin and stdout may share one file description. */
  int in_flags = fcntl(STDIN_FILENO, F_GETFL);
  int out_flags = fcntl(STDOUT_FILENO, F_GETFL);
  if (in_flags < 0 || out_flags < 0 || fcntl(STDIN_FILENO, F_SETFL, in_flags | O_NONBLOCK) != 0 ||
      fcntl(STDOUT_FILENO, F_SETFL, out_flags | O_NONBLOCK) != 0) {
    perror("vsock-connect: fcntl");
    (void)close(s);
    return 1;
  }

  int status = relay(s);

  (void)fcntl(STDIN_FILENO, F_SETFL, in_flags);
  (void)fcntl(STDOUT_FILENO, F_SETFL, out_flags);
  (void)close(s);
  return status;
}
