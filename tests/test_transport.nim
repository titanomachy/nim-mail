import std/unittest
import local_server
include nim_mail/private/transport

proc checkConnection(host, loopback: string) =
  let domain = if loopback == "::1": AF_INET6 else: AF_INET
  let listener = newSocket(domain)
  defer: listener.close()
  listener.bindAddr(Port(0), loopback)
  listener.listen()
  let baseline = activeDescriptors()
  block:
    let stream = newMailStream(MailLimits())
    defer: stream.close()
    waitFor stream.open(host, listener.getLocalAddr()[1], false, "")
    check stream.isOpen
    check stream.socket.getPeerAddr()[0] == loopback
    when declared(noSigPipeOption):
      check stream.socket.getFd().getSockOptInt(SOL_SOCKET, noSigPipeOption) != 0
  check activeDescriptors() == baseline

suite "Mail transport":
  test "IPv4 loopback":
    checkConnection("localhost", "127.0.0.1")

  test "IPv6 literal":
    checkConnection("::1", "::1")

  test "a refused connection releases its descriptor":
    let bound = newSocket()
    defer: bound.close()
    bound.bindAddr(Port(0), "127.0.0.1")
    let baseline = activeDescriptors()
    let stream = newMailStream(MailLimits())
    expect OSError:
      waitFor stream.open("127.0.0.1", bound.getLocalAddr()[1], false, "")
    check not stream.isOpen
    check activeDescriptors() == baseline

  let ipv6Host = getEnv("NIM_MAIL_IPV6_HOST")
  if ipv6Host.len > 0:
    test "hostname with an IPv6 listener":
      checkConnection(ipv6Host, "::1")

  let dualHost = getEnv("NIM_MAIL_DUAL_HOST")
  if dualHost.len > 0:
    test "either family can be unavailable":
      checkConnection(dualHost, "127.0.0.1")
      checkConnection(dualHost, "::1")

suite "Scheduled IMAP reads":
  test "only whole milliseconds are available for scheduled I/O":
    let now = getMonoTime()
    for micros in [-1000, 0, 999]:
      expect MailTimeoutError:
        discard remainingMs(now + initDuration(microseconds = micros), now)
    check remainingMs(now + initDuration(milliseconds = 1), now) == 1
    check remainingMs(now + initDuration(microseconds = 2999), now) == 2

  test "expiry before DONE aborts the pending receive without writing":
    let baseline = activeDescriptors()
    withServer([expectAbort()], port):
      let stream = newMailStream(MailLimits())
      defer: stream.close()
      waitFor stream.open(Loopback, port, false, "")
      stream.scheduleWrite("DONE\r\n", 0)
      let deadline = getMonoTime() + initDuration(microseconds = 500)
      expect MailTimeoutError:
        discard waitFor stream.receiveUntilWrite(deadline)
      check not stream.isOpen
    check activeDescriptors() == baseline

  test "a one millisecond read budget expires as a timeout":
    let baseline = activeDescriptors()
    withServer([expectDisconnect()], port):
      let stream = newMailStream(MailLimits(readTimeoutMs: 1))
      defer: stream.close()
      waitFor stream.open(Loopback, port, false, "")
      stream.scheduleWrite("DONE\r\n", 1000)
      expect MailTimeoutError:
        discard waitFor stream.receiveScheduled()
      check not stream.isOpen
    check activeDescriptors() == baseline
