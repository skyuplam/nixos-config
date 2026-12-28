/*
 * net-sink-exec.c — Run Tart with an actively drained blackhole SOCK_DGRAM
 * --net-fd, so the guest NIC drops every frame: no IP routing, no vmnet or
 * sudo, no socket-buffer backpressure, and never Tart's shared-NAT fallback.
 *
 * Usage: net-sink-exec <tart-bin> <args...> @NET_FD@ <args...>
 * Fails closed (exit 2) unless exactly one @NET_FD@ is present. Exits with the
 * child's status (128 + signal if a signal ended it).
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/* Frames drained before the child is checked again, so a flood cannot hide its exit. */
#define MAX_DRAIN_FRAMES 1024
#define POLL_MS 200

static volatile sig_atomic_t g_child_pid = 0;

static void forward_signal(int sig) {
  int saved_errno = errno;
  pid_t pid = (pid_t)g_child_pid;
  if (pid > 0) {
    (void)kill(pid, sig);
  }
  errno = saved_errno;
}

/* Returns the number of frames discarded. */
static int drain(int fd) {
  static unsigned char discard[65536];
  int frames = 0;
  while (frames < MAX_DRAIN_FRAMES && recv(fd, discard, sizeof(discard), 0) > 0) {
    frames++;
  }
  return frames;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: %s <tart-bin> <args...> @NET_FD@ <args...>\n", argv[0]);
    return 2;
  }

  int placeholder_idx = -1;
  for (int i = 2; i < argc; i++) {
    if (strcmp(argv[i], "@NET_FD@") == 0) {
      if (placeholder_idx != -1) {
        fprintf(stderr, "net-sink-exec: duplicate @NET_FD@ placeholder\n");
        return 2;
      }
      placeholder_idx = i;
    }
  }
  if (placeholder_idx == -1) {
    fprintf(stderr, "net-sink-exec: missing @NET_FD@ placeholder (refusing NAT fallback)\n");
    return 2;
  }

  int fds[2] = {-1, -1};
  if (socketpair(AF_UNIX, SOCK_DGRAM, 0, fds) != 0) {
    perror("net-sink-exec: socketpair");
    return 1;
  }

  /* Larger receive buffer so bursts drain smoothly; the default also works. */
  int rcvbuf = 1024 * 1024;
  (void)setsockopt(fds[0], SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

  /* The sink side must not leak into the child; the guest side must be inherited. */
  int sink_fd_flags = fcntl(fds[0], F_GETFD);
  if (sink_fd_flags < 0 || fcntl(fds[0], F_SETFD, sink_fd_flags | FD_CLOEXEC) != 0) {
    perror("net-sink-exec: fcntl(sink FD_CLOEXEC)");
    return 1;
  }
  int sink_status = fcntl(fds[0], F_GETFL);
  if (sink_status < 0 || fcntl(fds[0], F_SETFL, sink_status | O_NONBLOCK) != 0) {
    perror("net-sink-exec: fcntl(sink O_NONBLOCK)");
    return 1;
  }
  int guest_fd_flags = fcntl(fds[1], F_GETFD);
  if (guest_fd_flags < 0 || fcntl(fds[1], F_SETFD, guest_fd_flags & ~FD_CLOEXEC) != 0) {
    perror("net-sink-exec: fcntl(guest)");
    return 1;
  }

  char fd_buf[32];
  int n = snprintf(fd_buf, sizeof(fd_buf), "%d", fds[1]);
  if (n <= 0 || (size_t)n >= sizeof(fd_buf)) {
    fprintf(stderr, "net-sink-exec: fd format overflow\n");
    return 1;
  }

  char **child_argv = calloc((size_t)argc, sizeof(char *));
  if (child_argv == NULL) {
    perror("net-sink-exec: calloc");
    return 1;
  }
  for (int i = 1; i < argc; i++) {
    child_argv[i - 1] = (i == placeholder_idx) ? fd_buf : argv[i];
  }
  child_argv[argc - 1] = NULL;

  /* Hold signals back until the child's pid is known, so none is lost. */
  sigset_t forwarded;
  sigset_t previous;
  sigemptyset(&forwarded);
  sigaddset(&forwarded, SIGTERM);
  sigaddset(&forwarded, SIGINT);
  if (sigprocmask(SIG_BLOCK, &forwarded, &previous) != 0) {
    perror("net-sink-exec: sigprocmask");
    free(child_argv);
    return 1;
  }

  pid_t pid = fork();
  if (pid < 0) {
    perror("net-sink-exec: fork");
    free(child_argv);
    return 1;
  }
  if (pid == 0) {
    (void)close(fds[0]);
    (void)sigprocmask(SIG_SETMASK, &previous, NULL);
    execv(child_argv[0], child_argv);
    perror("net-sink-exec: execv");
    _exit(127);
  }

  g_child_pid = pid;
  (void)close(fds[1]);
  free(child_argv);

  struct sigaction sa;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = forward_signal;
  sigemptyset(&sa.sa_mask);
  if (sigaction(SIGTERM, &sa, NULL) != 0 || sigaction(SIGINT, &sa, NULL) != 0 ||
      sigprocmask(SIG_SETMASK, &previous, NULL) != 0) {
    perror("net-sink-exec: signal setup");
    (void)kill(pid, SIGKILL);
    (void)waitpid(pid, NULL, 0);
    return 1;
  }

  /* Drain and discard every Ethernet frame until the child exits. */
  int status = 0;
  for (;;) {
    pid_t reaped = waitpid(pid, &status, WNOHANG);
    if (reaped == pid) {
      break;
    }
    if (reaped < 0 && errno != EINTR) {
      perror("net-sink-exec: waitpid");
      return 1;
    }

    struct pollfd pfd;
    pfd.fd = fds[0];
    pfd.events = POLLIN;
    pfd.revents = 0;
    if (poll(&pfd, 1, POLL_MS) > 0 && drain(fds[0]) == 0) {
      /* A closed peer is reported at once, with nothing to read; do not spin. */
      (void)poll(NULL, 0, POLL_MS);
    }
  }
  g_child_pid = 0;
  (void)close(fds[0]);

  if (WIFEXITED(status)) {
    return WEXITSTATUS(status);
  }
  if (WIFSIGNALED(status)) {
    return 128 + WTERMSIG(status);
  }
  return 1;
}
