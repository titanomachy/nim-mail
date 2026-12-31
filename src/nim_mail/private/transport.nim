## Both APIs use unbuffered async sockets so each wait, including writes,
## can be interrupted. Blocking callers drive the same operations with waitFor.
import std/[asyncdispatch, asyncnet, net, options, strutils]
import ../types

type MailStream* = ref object
  socket: AsyncSocket
  ready, verified: bool
  limits*: MailLimits
  session: MailSession
  buffer: string
  offset: int

proc newMailStream*(limits: MailLimits, host: string): MailStream =
  let session = startSession(limits)
  let domain = if ':' in host and host.isIpAddress: AF_INET6 else: AF_INET
  MailStream(session: session, limits: limits,
             socket: newAsyncSocket(domain, buffered = false))

proc close*(stream: MailStream) =
  if stream != nil:
    stream.socket.close()

proc isOpen*(stream: MailStream): bool =
  stream != nil and stream.ready and not stream.socket.isClosed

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

when defined(ssl) and not defined(nimDisableCertificateValidation):
  import std/openssl

  when not declared(X509_check_ip_asc):
    proc X509_check_ip_asc(cert: PX509, address: cstring, flags: cuint): cint
      {.cdecl, importc, dynlib: DLLUtilName.}

  proc verifyIdentity(socket: AsyncSocket, host: string) =
    # Older asyncnet versions only verify the chain. Require SANs even
    # when the runtime also checks the certificate's common name.
    const
      NoPartialWildcards = 0x4.cuint
      NeverCheckSubject = 0x20.cuint
    let cert = SSL_get_peer_certificate(socket.sslHandle)
    if cert == nil:
      raise newException(MailTlsError, "Missing server certificate")
    defer: X509_free(cert)
    let matches =
      if host.isIpAddress:
        X509_check_ip_asc(cert, host.cstring, 0)
      else:
        X509_check_host(cert, host.cstring, host.len.cint,
                        NoPartialWildcards or NeverCheckSubject, nil)
    if matches != 1:
      raise newException(MailTlsError, "Server certificate identity mismatch")

proc validateTlsMode*(implicit, upgrade: bool) =
  if implicit and upgrade:
    raise newException(ValueError, "Choose one TLS mode")
  when not defined(ssl) or defined(nimDisableCertificateValidation):
    if implicit or upgrade:
      raise newException(MailTlsError, "Build lacks verified TLS support")

proc requireTls*(stream: MailStream) =
  if not stream.isOpen:
    raise newException(IncompleteResponseError, "mail connection closed")
  if not stream.verified:
    raise newException(MailTlsError, "Authentication requires verified TLS")

proc verifiedTls(stream: MailStream, host, caFile: string, port: Option[Port]) {.async.} =
  stream.ready = false
  when defined(ssl) and not defined(nimDisableCertificateValidation):
    try:
      if host.len == 0 or '\0' in host or '\0' in caFile:
        raise newException(MailTlsError, "Invalid TLS host or CA path")
      let context = newContext(verifyMode = CVerifyPeer, caFile = caFile)
      defer: context.destroyContext()
      if port.isSome:
        context.wrapSocket(stream.socket)
        timed(stream, stream.limits.connectTimeoutMs, stream.socket.connect(host, port.get))
      else:
        if stream.offset != stream.buffer.len:
          raise newException(MailTlsError, "Unexpected plaintext after upgrade")
        context.wrapConnectedSocket(stream.socket, handshakeAsClient, host)
        # asyncnet defers the handshake until I/O. Drive it without sending data.
        timed(stream, stream.limits.connectTimeoutMs, stream.socket.send(nil, 0, {}))
      verifyIdentity(stream.socket, host)
      stream.verified = true
      stream.ready = true
    except MailTimeoutError:
      raise
    except CatchableError:
      stream.close()
      raise newException(MailTlsError, "Verified TLS connection failed")
  else:
    stream.close()
    raise newException(MailTlsError, "Build lacks verified TLS support")

proc open*(stream: MailStream, host: string, port: Port, useSsl: bool,
           caFile: string) {.async.} =
  if useSsl:
    await stream.verifiedTls(host, caFile, some(port))
  else:
    timed(stream, stream.limits.connectTimeoutMs, stream.socket.connect(host, port))
    stream.ready = true

proc upgrade*(stream: MailStream, host, caFile: string): Future[void] =
  stream.verifiedTls(host, caFile, none(Port))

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

type LineObserver* = proc(line: string, first: int) {.closure, gcsafe.}

proc readLine*(stream: MailStream, maximum = high(int),
               observe: LineObserver = nil): Future[string] {.async.} =
  while true:
    if stream.offset == stream.buffer.len:
      await stream.refill()
    let newline = stream.buffer.find('\n', stream.offset)
    let stop = if newline < 0: stream.buffer.len else: newline
    if stop - stream.offset > maximum - result.len:
      stream.close()
      raise newException(MessageTooLargeError, "mail line exceeds remaining budget")
    let first = result.len
    result.add(stream.buffer[stream.offset .. stop - 1])
    if observe != nil:
      observe(result, first)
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
