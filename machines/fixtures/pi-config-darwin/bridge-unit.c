/* Include the real bridge to exercise its loopback socket factory as well. */
#include "vsock-sshd-bridge.c"
#include <assert.h>
#include <limits.h>

int main(int argc, char **argv) {
  assert(argc == 3);
  char *end = NULL;
  long inherited = strtol(argv[1], &end, 10);
  assert(end != argv[1] && *end == '\0' && inherited >= 0 && inherited <= INT_MAX);
  int left = (int)inherited;
  inherited = strtol(argv[2], &end, 10);
  assert(end != argv[2] && *end == '\0' && inherited >= 0 && inherited <= INT_MAX);
  int right = (int)inherited;

  const struct { const char *input; uint32_t port; } ports[] = {
    {"2222", 2222}, {"65535", 65535}, {"0", 0}, {"1023", 0},
    {"65536", 0}, {"abc", 0}, {"2222x", 0},
  };
  for (size_t i = 0; i < sizeof(ports) / sizeof(*ports); i++) {
    uint32_t port = UINT32_MAX;
    assert(parse_port(ports[i].input, &port) == (ports[i].port != 0));
    assert(port == (ports[i].port != 0 ? ports[i].port : UINT32_MAX));
  }
  assert(is_allowed_vsock_peer(VMADDR_CID_HOST));
  assert(is_allowed_vsock_peer(2));
  const uint32_t forbidden[] = {0, 1, 3, UINT32_MAX};
  for (size_t i = 0; i < sizeof(forbidden) / sizeof(*forbidden); i++) {
    assert(!is_allowed_vsock_peer(forbidden[i]));
  }

  int tcp[2];
  assert(make_loopback_pair(tcp) == 0);
  for (size_t i = 0; i < 2; i++) {
    int nodelay = 0;
    socklen_t len = sizeof(nodelay);
    assert(getsockopt(tcp[i], IPPROTO_TCP, TCP_NODELAY, &nodelay, &len) == 0);
    assert(nodelay == 1);
    assert(close(tcp[i]) == 0);
  }

  assert(signal(SIGTERM, request_stop) != SIG_ERR);
  assert(signal(SIGPIPE, SIG_IGN) != SIG_ERR);
  assert(relay_connection(left, right, 5000) == RELAY_DONE);
  assert((fcntl(left, F_GETFL) & O_NONBLOCK) != 0);
  assert((fcntl(right, F_GETFL) & O_NONBLOCK) != 0);
  int idle_host[2], idle_guest[2];
  assert(socketpair(AF_UNIX, SOCK_STREAM, 0, idle_host) == 0);
  assert(socketpair(AF_UNIX, SOCK_STREAM, 0, idle_guest) == 0);
  assert(relay_connection(idle_host[0], idle_guest[0], 50) == RELAY_IDLE);
  assert(relay_connection(-1, idle_guest[0], 50) == RELAY_ERROR);
  assert(raise(SIGTERM) == 0);
  assert(relay_connection(idle_host[0], idle_guest[0], 50) == RELAY_STOPPED);
  for (size_t i = 0; i < 2; i++) {
    assert(close(idle_host[i]) == 0);
    assert(close(idle_guest[i]) == 0);
  }
  return 0;
}
