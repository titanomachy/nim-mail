## Both APIs use unbuffered async sockets so each wait, including writes,
## can be interrupted. Blocking callers drive the same operations with waitFor.
import std/[asyncdispatch, asyncnet, monotimes, times, nativesockets, net, options, os, strutils]
import ../types

type MailStream* = ref object
  socket: AsyncSocket
  ready, verified, closed: bool
  shutdownFuture: Future[void]
  limits*: MailLimits
  session: MailSession
  buffer: string
  offset: int
  scheduled: string
  writeAt: MonoTime

proc newMailStream*(limits: MailLimits): MailStream =
  MailStream(session: startSession(limits), limits: limits)

proc close*(stream: MailStream) =
  ## Abort immediately unless normal shutdown already owns the socket.
  if stream != nil and stream.shutdownFuture == nil:
    stream.closed = true
    stream.ready = false
    if stream.socket != nil and not stream.socket.isClosed:
      stream.socket.close()

proc isOpen*(stream: MailStream): bool =
  stream != nil and stream.ready and not stream.socket.isClosed

proc requireOpen(stream: MailStream) =
  if not stream.isOpen:
    raise newException(IncompleteResponseError, "mail connection closed")

template waitWithinBudget(stream: MailStream, timeout: int, operation: untyped): untyped =
  block:
    let budget = stream.session.waitMs(timeout)
    let pending = operation
    if not await withTimeout(pending, budget):
      raise newException(MailTimeoutError, "mail socket wait expired")
    discard stream.session.waitMs(timeout)
    pending.read()

template timed(stream: MailStream, timeout: int, operation: untyped): untyped =
  try:
    waitWithinBudget(stream, timeout, operation)
  except CatchableError:
    stream.close()
    raise

when defined(ssl) and not defined(nimDisableCertificateValidation):
  import std/openssl

  when not declared(SSL_get_wbio):
    proc SSL_get_wbio(tls: SslPtr): BIO {.cdecl, importc, dynlib: DLLSSLName.}

  proc drainOutput(output: BIO, data: var string) =
    var offset = data.len
    data.setLen(offset + bioCtrlPending(output).int)
    while offset < data.len:
      let count = bioRead(output, cast[cstring](addr data[offset]), (data.len - offset).cint)
      if count <= 0:
        raise newException(MailTlsError, "Could not read TLS output")
      offset += count

  proc shutdownOutput(tls: SslPtr): string =
    # asyncnet owns both BIOs. Copy ciphertext before yielding to the dispatcher.
    let output = SSL_get_wbio(tls)
    if output == nil:
      raise newException(MailTlsError, "Missing TLS output buffer")
    # Allow one retry only if draining the memory BIO made room to write.
    for attempt in 1..2:
      ErrClearError()
      let status = SSL_shutdown(tls)
      # Zero means our alert is ready. Only negative results take SSL_get_error.
      let error = if status < 0: SSL_get_error(tls, status) else: SSL_ERROR_NONE
      if error notin [SSL_ERROR_NONE, SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE]:
        raise newException(MailTlsError, "TLS shutdown failed")
      let previous = result.len
      output.drainOutput(result)
      if error != SSL_ERROR_WANT_WRITE:
        if result.len > 0 and (SSL_get_shutdown(tls) and SSL_SENT_SHUTDOWN) != 0:
          return
        break
      if result.len == previous: break
    raise newException(MailTlsError, "Incomplete TLS shutdown")

  when defined(posix):
    from std/posix import SocketHandle, send, MSG_NOSIGNAL, EINTR, EAGAIN, EWOULDBLOCK

    proc sendAlert(stream: MailStream, data: string) {.async.} =
      # A writable event can run before an expired timer. AsyncFD.send retries
      # short writes internally, so check both budgets at each syscall here.
      let now = getMonoTime()
      let budget = stream.session.waitMs(stream.limits.readTimeoutMs, now)
      let deadline = now + initDuration(milliseconds = budget)
      let pending = newFuture[void]("sendAlert")
      var offset = 0
      proc writeReady(fd: AsyncFD): bool {.gcsafe.} =
        result = true
        # closeSocket invokes remaining callbacks after unregistering the fd.
        if pending.finished: return
        if getMonoTime() >= deadline:
          pending.fail(newException(MailTimeoutError, "TLS shutdown wait expired"))
          return
        let count = send(posix.SocketHandle(fd), unsafeAddr data[offset],
                         data.len - offset, MSG_NOSIGNAL)
        if count < 0:
          let error = osLastError()
          if error.int32 in [EINTR, EAGAIN, EWOULDBLOCK]: return false
          pending.fail(newOSError(error))
        elif count == 0:
          pending.fail(newException(MailTlsError, "TLS shutdown made no progress"))
        else:
          offset += count
          if offset < data.len: return false
          pending.complete()

      addWrite(AsyncFD(stream.socket.getFd()), writeReady)
      if not (await withTimeout(pending, budget)) and not pending.finished:
        pending.fail(newException(MailTimeoutError, "TLS shutdown wait expired"))
      pending.read()
      discard stream.session.waitMs(stream.limits.readTimeoutMs)

  proc finishTls(stream: MailStream) {.async.} =
    try:
      discard stream.session.waitMs(stream.limits.readTimeoutMs)
      let data = shutdownOutput(stream.socket.sslHandle)
      when defined(posix):
        await stream.sendAlert(data)
      else:
        let fd = AsyncFD(stream.socket.getFd())
        waitWithinBudget(stream, stream.limits.readTimeoutMs, fd.send(data, {}))
    except CatchableError as failure:
      try: stream.socket.close()
      except CatchableError: discard
      raise failure
    stream.socket.close()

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

proc shutdown*(stream: MailStream): Future[void] =
  ## After a complete final reply, flush our TLS alert without waiting for
  ## the peer's alert. Concurrent callers share the same bounded write.
  if stream != nil and stream.shutdownFuture != nil:
    return stream.shutdownFuture
  when defined(ssl) and not defined(nimDisableCertificateValidation):
    if stream.isOpen and stream.verified:
      stream.ready = false
      stream.shutdownFuture = stream.finishTls()
      return stream.shutdownFuture
  stream.close()
  result = newFuture[void]("MailStream.shutdown")
  result.complete()

proc shutdownAfterReply*(stream: MailStream) {.async.} =
  ## Preserve a complete protocol result if the peer has already left.
  try:
    await stream.shutdown()
  except OSError as error:
    # A peer may disconnect immediately after the complete final reply.
    if not {SocketFlag.SafeDisconn}.isDisconnectionError(OSErrorCode(error.errorCode)):
      raise

proc validateTlsMode*(implicit, upgrade: bool) =
  if implicit and upgrade:
    raise newException(ValueError, "Choose one TLS mode")
  when not defined(ssl) or defined(nimDisableCertificateValidation):
    if implicit or upgrade:
      raise newException(MailTlsError, "Build lacks verified TLS support")

proc requireTls*(stream: MailStream) =
  stream.requireOpen()
  if not stream.verified:
    raise newException(MailTlsError, "Authentication requires verified TLS")

when defined(macosx) or defined(freebsd) or defined(netbsd) or defined(dragonfly):
  var noSigPipeOption {.importc: "SO_NOSIGPIPE", header: "<sys/socket.h>".}: cint

proc connectDeadline(stream: MailStream): MonoTime =
  getMonoTime() + initDuration(milliseconds = stream.limits.connectTimeoutMs)

proc remainingMs(deadline: MonoTime, now = getMonoTime()): int =
  result = (deadline - now).inMilliseconds.int
  if result < 1:
    raise newException(MailTimeoutError, "mail connection deadline exhausted")

proc dial(stream: MailStream, host: string, port: Port, deadline: MonoTime) {.async.} =
  # Keep ownership of each pending socket so a timeout can close it immediately.
  if host.len == 0 or '\0' in host:
    raise newException(ValueError, "Invalid mail server host")
  let addresses = getAddrInfo(host, port, AF_UNSPEC)
  defer: freeAddrInfo(addresses)
  var candidate = addresses
  var lastError: ref OSError
  while candidate != nil:
    let address = candidate
    candidate = candidate.ai_next
    let domain = address.ai_family.toKnownDomain()
    if domain.isNone or domain.get notin {AF_INET, AF_INET6}: continue
    let numeric = getAddrString(address.ai_addr)
    let budget = deadline.remainingMs()
    try:
      stream.socket = newAsyncSocket(domain.get, buffered = false)
      when declared(noSigPipeOption):
        stream.socket.getFd().setSockOptInt(SOL_SOCKET, noSigPipeOption, 1)
      waitWithinBudget(stream, budget, stream.socket.connect(numeric, port))
      discard deadline.remainingMs()
      return
    except OSError as error:
      if stream.closed: raise
      if stream.socket != nil and not stream.socket.isClosed:
        stream.socket.close()
      lastError = error
  if lastError != nil: raise lastError
  raise newException(IOError, "No IPv4 or IPv6 address for mail server")

proc verifiedTls(stream: MailStream, host, caFile: string, port: Option[Port]) {.async.} =
  stream.ready = false
  when defined(ssl) and not defined(nimDisableCertificateValidation):
    try:
      if host.len == 0 or '\0' in host or '\0' in caFile:
        raise newException(MailTlsError, "Invalid TLS host or CA path")
      let context = newContext(verifyMode = CVerifyPeer, caFile = caFile)
      defer: context.destroyContext()
      let deadline = stream.connectDeadline()
      if port.isSome:
        await stream.dial(host, port.get, deadline)
      elif stream.offset != stream.buffer.len:
        raise newException(MailTlsError, "Unexpected plaintext after upgrade")
      context.wrapConnectedSocket(stream.socket, handshakeAsClient, host)
      # asyncnet defers the handshake until I/O. Drive it without sending data.
      let budget = deadline.remainingMs()
      timed(stream, budget, stream.socket.send(nil, 0, {}))
      discard deadline.remainingMs()
      verifyIdentity(stream.socket, host)
      stream.verified = true
      stream.ready = true
    except MailTimeoutError, MailTlsError:
      stream.close()
      raise
    except CatchableError as error:
      stream.close()
      # Newer asyncnet checks identity before verifyIdentity. Only translate
      # its known diagnostics, ignoring any appended async traceback.
      if error of SslError:
        case error.msg.split('\n', 1)[0]
        of "SSL Certificate check failed.":
          raise newException(MailTlsError, "Server certificate identity mismatch")
        of "No SSL certificate found.":
          raise newException(MailTlsError, "Missing server certificate")
        else: discard
      raise newException(MailTlsError, "Verified TLS connection failed")
  else:
    stream.close()
    raise newException(MailTlsError, "Build lacks verified TLS support")

proc open*(stream: MailStream, host: string, port: Port, useSsl: bool,
           caFile: string) {.async.} =
  if stream.shutdownFuture != nil or stream.closed or stream.socket != nil:
    raise newException(IncompleteResponseError, "mail connection closed")
  if useSsl:
    await stream.verifiedTls(host, caFile, some(port))
  else:
    try:
      await stream.dial(host, port, stream.connectDeadline())
    except CatchableError:
      stream.close()
      raise
    stream.ready = true

proc upgrade*(stream: MailStream, host, caFile: string): Future[void] =
  stream.requireOpen()
  stream.verifiedTls(host, caFile, none(Port))

proc send*(stream: MailStream, data: string) {.async.} =
  stream.requireOpen()
  timed(stream, stream.limits.readTimeoutMs, stream.socket.send(data))

proc scheduleWrite*(stream: MailStream, data: string, delayMs: int) =
  stream.writeAt = getMonoTime() + initDuration(milliseconds = delayMs)
  stream.scheduled = data

proc cancelScheduledWrite*(stream: MailStream) =
  # Nim 2.0 skips assignment of the same literal if setLen(0) kept its pointer.
  stream.scheduled = ""

proc writePending*(stream: MailStream): bool = stream.scheduled.len > 0

proc writeDue*(stream: MailStream): bool = getMonoTime() >= stream.writeAt

proc sendScheduled*(stream: MailStream) {.async.} =
  stream.requireOpen()
  timed(stream, stream.limits.readTimeoutMs, stream.socket.send(stream.scheduled, {}))
  stream.cancelScheduledWrite()

when defined(ssl) and not defined(nimDisableCertificateValidation):
  when not declared(SSL_get_rbio):
    proc SSL_get_rbio(tls: SslPtr): BIO {.cdecl, importc, dynlib: DLLSSLName.}

  proc encryptScheduled(stream: MailStream): string =
    # A raw receive already owns the next ciphertext. Never start a second
    # reader if a renegotiation would require more input to finish this write.
    let tls = stream.socket.sslHandle
    ErrClearError()
    if SSL_write(tls, stream.scheduled.cstring, stream.scheduled.len) != stream.scheduled.len:
      raise newException(MailTlsError, "TLS scheduled write failed")
    SSL_get_wbio(tls).drainOutput(result)
    if result.len == 0:
      raise newException(MailTlsError, "Missing TLS write output")

proc receiveUntilWrite(stream: MailStream, deadline: MonoTime): Future[string] {.async.} =
  # Race only the raw socket wait. No asyncnet SSL loop is suspended when
  # the timer fires, and the same receive supplies the next record afterward.
  stream.requireOpen()
  let fd = AsyncFD(stream.socket.getFd())
  let pending = fd.recv(8192)
  try:
    if stream.writePending and stream.writeAt < deadline:
      let delay = (stream.writeAt - getMonoTime()).inMilliseconds.int
      if delay > 0 and await withTimeout(pending, delay):
        discard stream.session.waitMs(deadline.remainingMs())
        return pending.read()
      stream.requireOpen()
      var data = stream.scheduled
      when defined(ssl) and not defined(nimDisableCertificateValidation):
        if stream.verified: data = stream.encryptScheduled()
      timed(stream, deadline.remainingMs(), fd.send(data, {}))
      stream.cancelScheduledWrite()
    return waitWithinBudget(stream, deadline.remainingMs(), pending)
  except CatchableError as failure:
    stream.close()
    # Closing wakes the raw receive. Join it without masking the write error.
    yield pending
    raise failure

proc receiveScheduled(stream: MailStream): Future[string] {.async.} =
  # DONE and any TLS output share the original read and session deadlines.
  let now = getMonoTime()
  let budget = stream.session.waitMs(stream.limits.readTimeoutMs, now)
  let deadline = now + initDuration(milliseconds = budget)
  when defined(ssl) and not defined(nimDisableCertificateValidation):
    if stream.verified:
      # Drain buffered plaintext first. Feed asyncnet's borrowed memory BIO
      # directly so partial records and post-handshake traffic stay serialized.
      result = newString(8192)
      while true:
        stream.requireOpen()
        let tls = stream.socket.sslHandle
        ErrClearError()
        let count = SSL_read(tls, addr result[0], result.len)
        let error = if count > 0: SSL_ERROR_NONE else: SSL_get_error(tls, count)
        var output = ""
        SSL_get_wbio(tls).drainOutput(output)
        if output.len > 0:
          let fd = AsyncFD(stream.socket.getFd())
          timed(stream, deadline.remainingMs(), fd.send(output, {}))
        if count > 0:
          result.setLen(count)
          return
        if error == SSL_ERROR_WANT_WRITE and output.len > 0: continue
        if error != SSL_ERROR_WANT_READ:
          raise newException(IncompleteResponseError, "TLS response interrupted")
        let data = await stream.receiveUntilWrite(deadline)
        stream.requireOpen()
        if data.len == 0: return ""
        if bioWrite(SSL_get_rbio(tls), data.cstring, data.len.cint) != data.len:
          raise newException(MailTlsError, "TLS input failed")
  return await stream.receiveUntilWrite(deadline)

proc refill(stream: MailStream) {.async.} =
  try:
    if stream.writePending:
      stream.buffer = await stream.receiveScheduled()
    else:
      stream.buffer = timed(stream, stream.limits.readTimeoutMs, stream.socket.recv(8192))
  except OSError:
    raise newException(IncompleteResponseError, "mail response interrupted")
  stream.offset = 0
  if stream.buffer.len == 0:
    stream.close()
    raise newException(IncompleteResponseError, "mail response ended early")

type LineObserver* = proc(line: string, first: int) {.closure, gcsafe.}

type ResponseBudget* = ref object
  metadata*, message*: int

proc responseBudget*(stream: MailStream): ResponseBudget =
  stream.requireOpen()
  ResponseBudget(metadata: stream.limits.maxMetadataBytes,
                 message: stream.limits.maxMessageBytes)

proc consume*(stream: MailStream, remaining: var int, count: int) =
  if count > remaining:
    stream.close()
    raise newException(MessageTooLargeError, "mail response exceeds byte limit")
  remaining -= count

proc readLine*(stream: MailStream, maximum: int,
               observe: LineObserver = nil): Future[string] {.async.} =
  stream.requireOpen()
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

proc readLine*(stream: MailStream, budget: ResponseBudget,
               maximum = high(int)): Future[string] {.async.} =
  result = await stream.readLine(min(maximum, budget.metadata))
  stream.consume(budget.metadata, result.len + 2)

proc readLine*(stream: MailStream): Future[string] {.async.} =
  return await stream.readLine(stream.responseBudget())

proc readBytes*(stream: MailStream, size: int): Future[string] {.async.} =
  stream.requireOpen()
  while result.len < size:
    if stream.offset == stream.buffer.len:
      await stream.refill()
    let count = min(size - result.len, stream.buffer.len - stream.offset)
    result.add(stream.buffer[stream.offset .. stream.offset + count - 1])
    stream.offset += count
