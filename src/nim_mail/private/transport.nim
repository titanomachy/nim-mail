## Both APIs use unbuffered async sockets so each wait, including writes,
## can be interrupted. Blocking callers drive the same operations with waitFor.
import std/[asyncdispatch, asyncnet, net, strutils]
import ../types

type MailStream* = ref object
  socket: AsyncSocket
  limits*: MailLimits
  session: MailSession
  buffer: string
  offset: int

proc newMailStream*(limits: MailLimits): MailStream =
  let session = startSession(limits)
  MailStream(session: session, limits: limits, socket: newAsyncSocket(buffered = false))

proc close*(stream: MailStream) =
  if stream != nil:
    stream.socket.close()

proc isOpen*(stream: MailStream): bool =
  stream != nil and not stream.socket.isClosed

template timed(stream: MailStream, timeout: int, operation: untyped): untyped =
  try:
    let budget = stream.session.waitMs(timeout)
    let pending = operation
    if not await withTimeout(pending, budget):
      raise newException(MailTimeoutError, "mail socket wait expired")
    discard stream.session.waitMs(timeout)
    pending.read()
  except CatchableError:
    stream.close()
    raise

proc open*(stream: MailStream, host: string, port: Port) {.async.} =
  timed(stream, stream.limits.connectTimeoutMs, stream.socket.connect(host, port))

when defined(ssl):
  proc wrap*(stream: MailStream, context: SslContext) =
    context.wrapSocket(stream.socket)

proc send*(stream: MailStream, data: string) {.async.} =
  if not stream.isOpen:
    raise newException(IncompleteResponseError, "mail connection closed")
  timed(stream, stream.limits.readTimeoutMs, stream.socket.send(data))

proc refill(stream: MailStream) {.async.} =
  try:
    stream.buffer = timed(stream, stream.limits.readTimeoutMs, stream.socket.recv(8192))
  except OSError:
    raise newException(IncompleteResponseError, "mail response interrupted")
  stream.offset = 0
  if stream.buffer.len == 0:
    stream.close()
    raise newException(IncompleteResponseError, "mail response ended early")

proc readLine*(stream: MailStream, maximum = high(int)): Future[string] {.async.} =
  while true:
    if stream.offset == stream.buffer.len:
      await stream.refill()
    let newline = stream.buffer.find('\n', stream.offset)
    let stop = if newline < 0: stream.buffer.len else: newline
    if stop - stream.offset > maximum - result.len:
      stream.close()
      raise newException(MessageTooLargeError, "mail line exceeds remaining budget")
    result.add(stream.buffer[stream.offset .. stop - 1])
    stream.offset = stop
    if newline >= 0:
      inc stream.offset
      if result.endsWith('\r'):
        result.setLen(result.len - 1)
      return

proc readBytes*(stream: MailStream, size: int): Future[string] {.async.} =
  while result.len < size:
    if stream.offset == stream.buffer.len:
      await stream.refill()
    let count = min(size - result.len, stream.buffer.len - stream.offset)
    result.add(stream.buffer[stream.offset .. stream.offset + count - 1])
    stream.offset += count
