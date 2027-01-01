/* Linux linker wrapper. Only the client thread's next descriptor is armed. */
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>

static _Thread_local int mode, target, calls, mismatched;
static _Thread_local unsigned char original[256];
static _Thread_local size_t total, sent;

void armSend(int fault) {
  mode = fault;
  target = -1;
  calls = mismatched = total = sent = 0;
}
int sendCalls(void) { return calls; }
int sendTarget(void) { return target; }
int sentExactlyOnce(void) { return total && sent == total && !mismatched; }

ssize_t __real_send(int, const void *, size_t, int);
ssize_t __wrap_send(int fd, const void *buf, size_t len, int flags) {
  if (!mode || (target != -1 && target != fd))
    return __real_send(fd, buf, len, flags);
  /* asyncdispatch invokes outstanding callbacks when closing a descriptor. */
  if (fcntl(fd, F_GETFD) == -1) return -1;
  target = fd;
  calls++;
  if (mode == 4) { errno = EPIPE; return -1; }
  if (mode == 2 || mode == 3) {
    errno = mode == 2 ? EAGAIN : EIO;
    return -1;
  }
  if (!total && len <= sizeof original) {
    memcpy(original, buf, len);
    total = len;
  }
  if (!total || len != total - sent || memcmp(original + sent, buf, len)) {
    mismatched = 1;
    errno = EIO;
    return -1;
  }
  ssize_t n = __real_send(fd, buf, 1, flags);
  if (n > 0) sent += n;
  return n;
}
