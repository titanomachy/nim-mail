import std/[asyncdispatch, net, unittest]
import nim_mail
import local_server

suite "Local server":
  test "an unexpected command fails the script":
    expect IOError:
      withServer([expectCommand("NOOP")], port):
        let peer = newSocket()
        defer: peer.close()
        peer.connect(Loopback, port)
        peer.send("QUIT\r\n")

  test "send fragments and close on demand":
    withServer([reply("hel"), pauseMs(5), reply("lo"), dropConnection(),
                reply("unreachable")], port):
      let peer = newSocket()
      defer: peer.close()
      peer.connect(Loopback, port)
      check peer.recv(5, 1000) == "hello"
      check peer.recv(1, 1000) == ""

const
  ImapGreeting = [
    reply("* OK [CAPA"), pauseMs(5), reply("BILITY IMAP4rev1] ready\r\n"),
    expectCommand("A1 LOGOUT"), reply("* BYE closing\r\nA1 OK done\r\n")]
  Pop3Greeting = [
    reply("+O"), pauseMs(5), reply("K ready\r\n"),
    expectCommand("QUIT"), reply("+OK bye\r\n")]

template runClientCall(call: untyped) =
  when typeof(call) is Future[void]:
    waitFor call
  else:
    call

template greetingTests(label, constructor, script, errorType: untyped) =
  suite label:
    test "read a split greeting":
      withServer(script, port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        when client is ImapClient | AsyncImapClient:
          check client.capabilities == @["IMAP4rev1"]
        else:
          check client.greeting == "ready"

    test "reject disconnect before greeting":
      withServer([dropConnection()], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        expect errorType:
          runClientCall(client.connect())

greetingTests("IMAP", newImapClient, ImapGreeting, ImapError)
greetingTests("Async IMAP", newAsyncImapClient, ImapGreeting, ImapError)
greetingTests("POP3", newPop3Client, Pop3Greeting, Pop3Error)
greetingTests("Async POP3", newAsyncPop3Client, Pop3Greeting, Pop3Error)
