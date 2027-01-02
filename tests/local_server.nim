## One scripted loopback connection per test. The server runs independently
## so blocking clients and async clients can use the same scripts.
import std/[atomics, monotimes, net, os, times]
from std/nativesockets import selectRead, selectWrite, setBlocking, recv
when defined(windows):
  from std/winlean import WSAECONNRESET, wsaGetLastError
else:
  from std/posix import ECONNRESET

const
  Loopback* = "127.0.0.1"
  TimeoutMs = 3000

type
  Action = enum sendBytes, readCommand, readData, signal, delay, checkSilence, bareEof, disconnect, readEof, readAbort, sendTlsShutdown, readTlsShutdown, handshake, expectRejection
  Step* = object
    action: Action
    data, key: string
    milliseconds: Natural
    flag: ptr Atomic[bool]

  Session = object
    listener: Socket
    script: seq[Step]
    failure, receivedData: string

func reply*(data: string): Step =
  ## Send one fragment verbatim, including any line endings.
  Step(action: sendBytes, data: data)

func expectCommand*(command: string, minDelayMs: Natural = 0): Step =
  ## Match the entire command including its required CRLF.
  ## Measure any minimum delay from the start of the preceding reply.
  Step(action: readCommand, data: command & "\r\n", milliseconds: minDelayMs)

func expectData*(message: string): Step =
  ## Compare the canonical message after undoing SMTP transparency.
  Step(action: readData, data: message)

proc signal*(flag: var Atomic[bool]): Step =
  Step(action: signal, flag: addr flag)

func pauseMs*(milliseconds: Natural): Step =
  Step(action: delay, milliseconds: milliseconds)

func expectSilence*(milliseconds: Positive): Step =
  Step(action: checkSilence, milliseconds: milliseconds)

func dropConnection*(): Step =
  Step(action: disconnect)

func expectDisconnect*(withinMs: Positive = TimeoutMs): Step =
  Step(action: readEof, milliseconds: withinMs)

func expectAbort*(withinMs: Positive = TimeoutMs): Step =
  ## Require TCP EOF or reset without another command or even a TLS alert.
  Step(action: readAbort, milliseconds: withinMs)

proc readAbortiveClose(peer: Socket, withinMs: Natural) =
  let fd = peer.getFd()
  var sockets = @[fd]
  let ready = selectRead(sockets, withinMs)
  if ready < 0: raiseOSError(osLastError())
  if ready == 0: raise newException(IOError, "Timed out waiting for TCP abort")
  # Read raw bytes so a TLS close_notify cannot masquerade as EOF.
  var octet: char
  let count = recv(fd, addr octet, 1, 0)
  if count > 0: raise newException(IOError, "Unexpected bytes before TCP abort")
  if count < 0:
    when defined(windows):
      let error = wsaGetLastError()
      if error != WSAECONNRESET: raiseOSError(OSErrorCode(error))
    else:
      let error = osLastError()
      if error.int32 != ECONNRESET: raiseOSError(error)

when defined(ssl):
  import std/openssl

  func dropWithoutAlert*(): Step =
    Step(action: bareEof)

  proc sendTlsShutdown*(sent: var Atomic[bool]): Step =
    ## Signal the client only after the server has sent its alert.
    Step(action: sendTlsShutdown, flag: addr sent)

  func expectTlsShutdown*(withinMs: Positive = TimeoutMs): Step =
    ## Require a peer close_notify without intervening application bytes.
    Step(action: readTlsShutdown, milliseconds: withinMs)

  proc readCloseNotify(peer: Socket, withinMs: Natural) =
    if not peer.isSsl:
      raise newException(IOError, "TLS shutdown requires a TLS connection")
    let deadline = getMonoTime() + initDuration(milliseconds = withinMs)
    let fd = peer.getFd()
    let tls = peer.sslHandle
    # A readable descriptor may hold only part of a TLS record.
    fd.setBlocking(false)
    var octet: char
    while getMonoTime() < deadline:
      ErrClearError()
      let count = SSL_read(tls, addr octet, 1)
      if count > 0:
        raise newException(IOError, "Unexpected application data before TLS shutdown")
      let error = SSL_get_error(tls, count)
      if error == SSL_ERROR_ZERO_RETURN and
          (SSL_get_shutdown(tls) and SSL_RECEIVED_SHUTDOWN) != 0:
        return
      if error notin [SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE]:
        raise newException(IOError, "Missing TLS close_notify")
      let remaining = (deadline - getMonoTime()).inMilliseconds.int
      if remaining <= 0: break
      var pending = @[fd]
      let ready = if error == SSL_ERROR_WANT_READ: selectRead(pending, remaining)
                  else: selectWrite(pending, remaining)
      if ready < 0: raiseOSError(osLastError())
      if ready == 0: break
    raise newException(IOError, "Timed out waiting for TLS close_notify")

  func startTls*(cert, key: string): Step =
    Step(action: handshake, data: cert, key: key)

  func rejectTls*(cert, key: string): Step =
    Step(action: expectRejection, data: cert, key: key)

proc serve(session: ptr Session) {.thread.} =
  try:
    var pending = @[session.listener.getFd()]
    if selectRead(pending, TimeoutMs) <= 0:
      raise newException(IOError, "No local client connected")
    var peer: Socket
    session.listener.accept(peer)
    defer: peer.close()
    var replyStarted: MonoTime
    for index, step in session.script:
      case step.action
      of handshake, expectRejection:
        when defined(ssl):
          let context = newContext(verifyMode = CVerifyNone, certFile = step.data,
                                   keyFile = step.key)
          defer: context.destroyContext()
          try:
            context.wrapConnectedSocket(peer, handshakeAsServer)
            if step.action == expectRejection:
              if peer.recv(1, TimeoutMs).len > 0:
                raise newException(IOError, "Received data after TLS rejection")
              return
          except SslError, OSError:
            if step.action == expectRejection: return
            raise
        else:
          raise newException(IOError, "TLS server requires -d:ssl")
      of sendBytes:
        replyStarted = getMonoTime()
        peer.send(step.data)
      of signal: step.flag[].store(true)
      of delay: sleep(step.milliseconds)
      of checkSilence:
        var pending = @[peer.getFd()]
        if selectRead(pending, step.milliseconds) != 0:
          raise newException(IOError, "Client sent data or closed before the final reply")
      of bareEof, readAbort:
        when defined(ssl):
          # Don't let std/net.close send an alert on a lost or reset connection.
          if peer.isSsl:
            SSL_set_shutdown(peer.sslHandle, SSL_SENT_SHUTDOWN or SSL_RECEIVED_SHUTDOWN)
        if step.action == bareEof: return
        peer.readAbortiveClose(step.milliseconds)
      of disconnect: return
      of readEof:
        if peer.recv(1, step.milliseconds) != "":
          raise newException(IOError, "Expected client disconnect")
      of sendTlsShutdown:
        when defined(ssl):
          ErrClearError()
          if not peer.isSsl or SSL_shutdown(peer.sslHandle) < 0:
            raise newException(IOError, "Server TLS shutdown failed")
          step.flag[].store(true)
        else:
          raise newException(IOError, "TLS server requires -d:ssl")
      of readTlsShutdown:
        when defined(ssl):
          peer.readCloseNotify(step.milliseconds)
        else:
          raise newException(IOError, "TLS server requires -d:ssl")
      of readData:
        var received, line: string
        while true:
          let octet = peer.recv(1, TimeoutMs)
          if octet.len == 0 or line.len > 1000:
            raise newException(IOError, "Incomplete or oversized DATA line")
          line.add(octet)
          if line.len < 2 or line[^2..^1] != "\r\n": continue
          if line == ".\r\n": break
          received.add(if line[0] == '.': line[1..^1] else: line)
          if received.len > step.data.len:
            raise newException(IOError, "Excess DATA")
          line.setLen(0)
        if received != step.data:
          raise newException(IOError, "Unexpected DATA content")
        session.receivedData = move(received)
      of readCommand:
        if peer.recv(step.data.len, TimeoutMs) != step.data:
          raise newException(IOError, "Unexpected command at step " & $(index + 1))
        if step.milliseconds > 0 and
            (getMonoTime() - replyStarted).inMilliseconds < step.milliseconds:
          raise newException(IOError, "Premature command at step " & $(index + 1))
  except CatchableError as error:
    session.failure = error.msg

proc runServer(script: seq[Step], runClient: proc(port: Port)): string =
  # Direct SSL_read must see any bytes following the last command.
  var buffered = true
  for step in script:
    if step.action in {readTlsShutdown, readAbort}: buffered = false
  var session = Session(listener: newSocket(buffered = buffered), script: script)
  defer: session.listener.close()
  session.listener.bindAddr(Port(0), Loopback)
  session.listener.listen()
  let port = session.listener.getLocalAddr()[1]
  # Keep the stack session alive until the worker has finished writing failure.
  var worker: Thread[ptr Session]
  createThread(worker, serve, addr session)
  try:
    runClient(port)
  finally:
    joinThread(worker)
  if session.failure.len > 0:
    raise newException(IOError, session.failure)
  result = move(session.receivedData)

template withServer*(script, port, body: untyped) =
  ## Run a client against an ephemeral port and propagate script failures.
  discard runServer(@(script), proc(port: Port) = body)

template captureData*(script, port, body: untyped): string =
  ## Return the last unstuffed DATA payload after the worker has joined.
  runServer(@(script), proc(port: Port) = body)
