import std/unittest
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
