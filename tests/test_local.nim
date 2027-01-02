import std/[asyncdispatch, net, options, strutils, unittest]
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

  test "an immediate DONE fails the minimum delay check":
    expect IOError:
      withServer([reply("+ idling\r\n"), expectCommand("DONE", minDelayMs = 3_000)], port):
        let peer = newSocket()
        defer: peer.close()
        peer.connect(Loopback, port)
        check peer.recv(10, 1000) == "+ idling\r\n"
        peer.send("DONE\r\n")

  test "send fragments and close on demand":
    withServer([reply("hel"), pauseMs(5), reply("lo"), dropConnection(),
                reply("unreachable")], port):
      let peer = newSocket()
      defer: peer.close()
      peer.connect(Loopback, port)
      check peer.recv(5, 1000) == "hello"
      check peer.recv(1, 1000) == ""

const
  CanUpgrade = defined(ssl) and not defined(nimDisableCertificateValidation)
  ImapGreeting = [
    reply("* OK [CAPA"), pauseMs(5), reply("BILITY IMAP4rev1] ready\r\n"),
    expectCommand("A1 LOGOUT"), reply("* BYE closing\r\nA1 OK done\r\n")]
  Pop3Greeting = [
    reply("+O"), pauseMs(5), reply("K ready\r\n"),
    expectCommand("QUIT"), reply("+OK bye\r\n")]

template runClientCall(call: untyped): untyped =
  when typeof(call) is Future:
    waitFor call
  else:
    call

template greetingTests(label, constructor, script: untyped) =
  suite label:
    test "unterminated greeting exceeds metadata limit":
      withServer([reply(repeat('x', 33)), expectDisconnect()], port):
        let client = constructor(Loopback, port, limits = MailLimits(maxMetadataBytes: 32))
        expect MessageTooLargeError:
          runClientCall(client.connect())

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
        expect IncompleteResponseError:
          runClientCall(client.connect())

greetingTests("IMAP", newImapClient, ImapGreeting)
greetingTests("Async IMAP", newAsyncImapClient, ImapGreeting)
greetingTests("POP3", newPop3Client, Pop3Greeting)
greetingTests("Async POP3", newAsyncPop3Client, Pop3Greeting)

template deadlineTests(label, constructor, greeting, command: untyped) =
  suite label:
    test "stalled greeting closes the socket":
      withServer([pauseMs(150), expectDisconnect()], port):
        let client = constructor(Loopback, port, limits = MailLimits(readTimeoutMs: 50))
        expect MailTimeoutError:
          runClientCall(client.connect())

    test "a partial command response is incomplete":
      withServer([reply(greeting), expectCommand(command), reply("partial")], port):
        let client = constructor(Loopback, port)
        runClientCall(client.connect())
        expect IncompleteResponseError:
          runClientCall(client.noop())

    test "progress cannot renew the session":
      withServer([reply(greeting), expectCommand(command), pauseMs(120),
                  reply("a"), pauseMs(120), reply("b"),
                  expectDisconnect(280)], port):
        let limits = MailLimits(readTimeoutMs: 350, sessionTimeoutMs: 400)
        let client = constructor(Loopback, port, limits = limits)
        runClientCall(client.connect())
        expect MailTimeoutError:
          runClientCall(client.noop())

deadlineTests("IMAP deadlines", newImapClient, "* OK hi\r\n", "A1 NOOP")
deadlineTests("Async IMAP deadlines", newAsyncImapClient, "* OK hi\r\n", "A1 NOOP")
deadlineTests("POP3 deadlines", newPop3Client, "+OK hi\r\n", "NOOP")
deadlineTests("Async POP3 deadlines", newAsyncPop3Client, "+OK hi\r\n", "NOOP")

const
  MiB = 1_048_576
  incoming = MailLimits(maxMessageBytes: MiB, sessionTimeoutMs: 15_000)
  small = MailLimits(maxMessageBytes: 3, sessionTimeoutMs: 2_000)

proc literalScript(size: string): seq[Step] =
  @[reply("* OK ready\r\n"), expectCommand("A1 UID FETCH 42 (BODY.PEEK[])"),
    reply("* 1 FETCH (BODY[] {" & size & "}\r\n")]

template literalTests(label, constructor: untyped) =
  suite label:
    test "UID FETCH returns all 32 bytes across split reads":
      const source = "Subject: Test\r\n\r\nHello world!!\r\n"
      static: doAssert source.len == 32
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (UID 42 BODY[] {32}\r\n" & source[0..13]),
                  pauseMs(10), reply(source[14..^1] & ")\r\nA1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let response = runClientCall(client.uidFetch("42", "(UID BODY.PEEK[])"))
        let messages = parseFetchResponse(response.untagged)
        require messages.len == 1
        check messages[0].uid == 42
        check messages[0].body == source

    test "zero bytes leave the next literal and UID intact":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 FETCH 1 (BODY.PEEK[] BODY.PEEK[HEADER] UID)"),
                  reply("* 1 FETCH (BODY[] {0}\r\n BODY[HEADER] {2}\r\n\r\n UID 42)\r\nA1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let response = runClientCall(client.fetch("1", "(BODY.PEEK[] BODY.PEEK[HEADER] UID)"))
        let messages = parseFetchResponse(response.untagged)
        require messages.len == 1
        check messages[0].body == ""
        check messages[0].headers == "\r\n"
        check messages[0].uid == 42

    test "disconnect during a literal or before tagged completion fails":
      for data in ["abc", "abcd)\r\n"]:
        withServer(literalScript("4") & @[reply(data), dropConnection()], port):
          let client = constructor(Loopback, port)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          expect IncompleteResponseError:
            discard runClientCall(client.uidFetch("42", "(BODY.PEEK[])"))

    test "preserve multipart source and parse attributes after the literal":
      const source = "Content-Type: multipart/mixed; boundary=b\r\n\r\n" &
        "--b\r\nContent-Type: text/plain\r\n\r\n) UID 7 {99}\r\nA1 OK done\r\n" &
        "--b\r\nContent-Disposition: attachment; filename=test.bin\r\n" &
        "Content-Transfer-Encoding: base64\r\n\r\nAP8=\r\n--b--\r\n"
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* 2 FETCH (BODY[] {" & $source.len & "}\r\n" & source),
                  pauseMs(5), reply(" UID 42)\r\nA1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let response = runClientCall(client.uidFetch("42", "(UID BODY.PEEK[])"))
        let messages = parseFetchResponse(response.untagged)
        require messages.len == 1
        check messages[0].uid == 42
        check messages[0].body == source

    test "accept exactly 1 MiB":
      let script = literalScript($MiB) & @[reply(repeat('x', MiB) & ")\r\nA1 OK done\r\n"),
        expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")]
      withServer(script, port):
        let client = constructor(Loopback, port, limits = incoming)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        withServer(literalScript("4") & @[expectDisconnect()], otherPort):
          let other = constructor(Loopback, otherPort, limits = small)
          defer: runClientCall(other.close())
          runClientCall(other.connect())
          expect MessageTooLargeError:
            discard runClientCall(other.uidFetch("42", "(BODY.PEEK[])"))
        let response = runClientCall(client.uidFetch("42", "(BODY.PEEK[])"))
        check response.untagged == @["1 FETCH (BODY[] {" & $MiB & "}\r\n" & repeat('x', MiB) & ")"]

    test "reject a length before waiting for data":
      for size in [$(MiB + 1), "", "-1", "+1", "1_0", "abc", repeat('9', 30)]:
        withServer(literalScript(size) & @[expectDisconnect()], port):
          let client = constructor(Loopback, port)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          if size == $(MiB + 1):
            expect MessageTooLargeError:
              discard runClientCall(client.uidFetch("42", "(BODY.PEEK[])"))
          else:
            expect ImapError:
              discard runClientCall(client.uidFetch("42", "(BODY.PEEK[])"))

literalTests("IMAP literals", newImapClient)
literalTests("Async IMAP literals", newAsyncImapClient)

proc messageScript(data: string): seq[Step] =
  @[reply("+OK ready\r\n"), expectCommand("RETR 1"), reply("+OK message\r\n" & data)]

template messageTests(label, constructor: untyped) =
  suite label:
    test "QUIT after DELE requires an exact status and never retries":
      let client = constructor(Loopback)
      let deleting = @[reply("+OK ready\r\n"), expectCommand("DELE 1"),
                       reply("+OK\r\n"), expectCommand("QUIT")]
      for line in ["", "unknown", "+OKAY", "-ERROR", "+OK\tprivate", "-ERR\tprivate"]:
        withServer(deleting & @[reply(line & "\r\n"), expectDisconnect()], port):
          client.port = port
          runClientCall(client.connect())
          runClientCall(client.dele(1))
          try:
            runClientCall(client.quit())
            fail()
          except Pop3Error as error:
            check error.msg.startsWith("Invalid POP3 QUIT reply")
            check "private" notin error.msg
          runClientCall(client.close())
      withServer(deleting & @[reply("+OK part")], port):
        client.port = port
        runClientCall(client.connect())
        runClientCall(client.dele(1))
        expect IncompleteResponseError: runClientCall(client.quit())
        runClientCall(client.close())
      for line in ["+OK", "-ERR", "+OK bye", "-ERR refused"]:
        withServer(deleting & @[reply(line & "\r\n"), expectDisconnect()], port):
          client.port = port
          runClientCall(client.connect())
          runClientCall(client.dele(1))
          runClientCall(client.quit())
          runClientCall(client.close())

    test "malformed metadata leaves subsequent replies synchronized":
      withServer([reply("+OK ready\r\n"),
                  expectCommand("STAT"), reply("+OK 2\r\n"),
                  expectCommand("LIST 1"), reply("+OK 1 bad\r\n"),
                  expectCommand("UIDL 1"), reply("+OK 1\r\n"),
                  expectCommand("LIST"), reply("+OK\r\n1\r\n2 5\r\n.\r\n"),
                  expectCommand("UIDL"), reply("+OK\r\nbad id\r\n.\r\n"),
                  expectCommand("STAT"), reply("+OK  1   5\r\n"),
                  expectCommand("LIST 1"), reply("+OK 1\t 5\r\n"),
                  expectCommand("UIDL 1"), reply("+OK 1   id\r\n"),
                  expectCommand("QUIT"), reply("+OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect Pop3Error: discard runClientCall(client.stat())
        expect Pop3Error: discard runClientCall(client.list(1))
        expect Pop3Error: discard runClientCall(client.uidl(1))
        expect Pop3Error: discard runClientCall(client.list())
        expect Pop3Error: discard runClientCall(client.uidl())
        check runClientCall(client.stat()).size == 5
        check runClientCall(client.list(1)).size == 5
        check runClientCall(client.uidl(1)).uid == "id"

    test "invalid arguments send nothing and TOP accepts zero lines":
      withServer([reply("+OK ready\r\n"), expectCommand("TOP 1 0"),
                  reply("+OK\r\nSubject: example\r\n.\r\n"),
                  expectCommand("QUIT"), reply("+OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        for number in [0, -1]:
          expect ValueError: discard runClientCall(client.list(number))
          expect ValueError: discard runClientCall(client.retr(number))
          expect ValueError: runClientCall(client.dele(number))
          expect ValueError: discard runClientCall(client.top(number, 0))
          expect ValueError: discard runClientCall(client.uidl(number))
        expect ValueError: discard runClientCall(client.top(1, -1))
        check runClientCall(client.top(1, 0)) == "Subject: example"

    test "count unstuffed bytes, blank lines and CRLF up to 1 MiB":
      let body = ".\r\n\r\n" & repeat('x', MiB - 5)
      let script = messageScript("." & body & "\r\n.\r\n") &
        @[expectCommand("QUIT"), reply("+OK bye\r\n")]
      withServer(script, port):
        let client = constructor(Loopback, port, limits = incoming)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        withServer(messageScript("abcd\r\n") & @[expectDisconnect()], otherPort):
          let other = constructor(Loopback, otherPort, limits = small)
          defer: runClientCall(other.close())
          runClientCall(other.connect())
          expect MessageTooLargeError:
            discard runClientCall(other.retr(1))
        let message = runClientCall(client.retr(1))
        check message.len == MiB
        check message == body

    test "reject a cumulative excess of one byte":
      let data = "a\r\n" & repeat('x', MiB - 2) & "\r\n"
      withServer(messageScript(data) & @[expectDisconnect()], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect MessageTooLargeError:
          discard runClientCall(client.retr(1))

    test "bound TOP before the end of a long line":
      withServer([reply("+OK ready\r\n"), expectCommand("TOP 1 0"),
                  reply("+OK headers\r\nlong header"), expectDisconnect()], port):
        let client = constructor(Loopback, port,
          limits = MailLimits(maxMessageBytes: 4))
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect MessageTooLargeError:
          discard runClientCall(client.top(1, 0))

    test "missing dot line cannot return a partial message":
      withServer(messageScript("partial\r\n."), port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect IncompleteResponseError:
          discard runClientCall(client.retr(1))

messageTests("POP3 messages", newPop3Client)
messageTests("Async POP3 messages", newAsyncPop3Client)

template uidSyncTests(label, constructor: untyped) =
  suite label:
    test "strict EXAMINE rejects missing counts and duplicate generations but accepts zero":
      const validity = "* OK [UIDVALIDITY 73] stable\r\n"
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE INBOX"),
                  reply(validity & "A1 OK done\r\n"),
                  expectCommand("A2 EXAMINE INBOX"),
                  reply("* 1 EXISTS\r\n" & validity & validity & "A2 OK done\r\n"),
                  expectCommand("A3 EXAMINE INBOX"),
                  reply("* 0 EXISTS\r\n" & validity & "A3 OK done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect ImapError:
          discard runClientCall(client.examine("INBOX", requireSyncStatus = true))
        expect ImapError:
          discard runClientCall(client.examine("INBOX", requireSyncStatus = true))
        let empty = runClientCall(client.examine("INBOX", requireSyncStatus = true))
        check empty.name == "INBOX"
        check empty.exists == 0
        check empty.uidValidity == 73

    test "read-only snapshot reports UIDVALIDITY and all available UIDs":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE INBOX"),
                  reply("* OK [UIDVALIDITY 91] valid\r\nA1 OK [READ-ONLY] done\r\n"),
                  expectCommand("A2 UID SEARCH ALL"),
                  reply("* SEARCH 3 42\r\nA2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let snapshot = runClientCall(client.examineUids("INBOX"))
        check snapshot.uidValidity == 91
        check snapshot.uids == @[3, 42]

    test "distinguish disappearance, empty source and a wrong UID":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 UID FETCH 3 (UID BODY.PEEK[])"),
                  reply("* 9 FETCH (FLAGS ())\r\nA1 OK gone\r\n"),
                  expectCommand("A2 UID FETCH 4 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (BODY[] {0}\r\n UID 4)\r\nA2 OK done\r\n"),
                  expectCommand("A3 UID FETCH 5 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (UID 4 BODY[] {3}\r\nbad)\r\nA3 OK done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let missing = runClientCall(client.uidSource(3))
        check missing.isNone
        let empty = runClientCall(client.uidSource(4))
        check empty == some("")
        expect ImapError:
          discard runClientCall(client.uidSource(5))

    test "reopening exposes UID reuse under a new UIDVALIDITY":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE INBOX"),
                  reply("* OK [UIDVALIDITY 7] valid\r\nA1 OK done\r\n"),
                  expectCommand("A2 UID SEARCH ALL"),
                  reply("* SEARCH 42\r\nA2 OK done\r\n"),
                  expectCommand("A3 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (UID 42 BODY[] {3}\r\nold)\r\nA3 OK done\r\n"),
                  expectCommand("A4 EXAMINE INBOX"),
                  reply("* OK [UIDVALIDITY 8] valid\r\nA4 OK done\r\n"),
                  expectCommand("A5 UID SEARCH ALL"),
                  reply("* SEARCH 42\r\nA5 OK done\r\n"),
                  expectCommand("A6 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (UID 42 BODY[] {3}\r\nnew)\r\nA6 OK done\r\n"),
                  expectCommand("A7 LOGOUT"), reply("A7 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let first = runClientCall(client.examineUids("INBOX"))
        let original = runClientCall(client.uidSource(first.uids[0]))
        let second = runClientCall(client.examineUids("INBOX"))
        check first.uidValidity != second.uidValidity
        check first.uids == second.uids
        let replacement = runClientCall(client.uidSource(second.uids[0]))
        check original == some("old")
        check replacement == some("new")

    test "reject missing UIDVALIDITY before searching":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE INBOX"), reply("A1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect ImapError:
          discard runClientCall(client.examineUids("INBOX"))

    test "an empty mailbox still has a UIDVALIDITY":
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE \"Empty Folder\""),
                  reply("* 0 EXISTS\r\n* OK [UIDVALIDITY 9] valid\r\nA1 OK done\r\n"),
                  expectCommand("A2 UID SEARCH ALL"), reply("* SEARCH\r\nA2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let snapshot = runClientCall(client.examineUids("Empty Folder"))
        check snapshot.uidValidity == 9
        check snapshot.uids.len == 0

    test "another reader changes Seen and fetching preserves every flag":
      const flags = "* 1 FETCH (UID 3 FLAGS (\\Seen \\Flagged custom))\r\n" &
                    "* 2 FETCH (UID 42 FLAGS (\\Answered \\Draft))\r\n"
      withServer([reply("* OK ready\r\n"),
                  expectCommand("A1 EXAMINE INBOX"),
                  reply("* OK [UIDVALIDITY 9] valid\r\nA1 OK done\r\n"),
                  expectCommand("A2 UID SEARCH ALL"),
                  reply("* 1 FETCH (FLAGS (\\Flagged custom))\r\n* SEARCH 3 42\r\nA2 OK done\r\n"),
                  expectCommand("A3 UID SEARCH ALL"),
                  reply("* 1 FETCH (FLAGS (\\Seen \\Flagged custom))\r\n" &
                        "* SEARCH 3 42\r\nA3 OK done\r\n"),
                  expectCommand("A4 UID FETCH 3,42 (UID FLAGS)"),
                  reply(flags & "A4 OK done\r\n"),
                  expectCommand("A5 UID FETCH 3 (UID BODY.PEEK[])"),
                  reply("* 1 FETCH (UID 3 BODY[] {1}\r\na)\r\nA5 OK done\r\n"),
                  expectCommand("A6 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* 2 FETCH (UID 42 BODY[] {1}\r\nb)\r\nA6 OK done\r\n"),
                  expectCommand("A7 UID FETCH 3,42 (UID FLAGS)"),
                  reply(flags & "A7 OK done\r\n"),
                  expectCommand("A8 LOGOUT"), reply("A8 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let snapshot = runClientCall(client.examineUids("INBOX"))
        let updated = runClientCall(client.uidSearch("ALL"))
        check updated == snapshot.uids
        let before = runClientCall(client.uidFetch("3,42", "(UID FLAGS)"))
        for uid in updated:
          let source = runClientCall(client.uidSource(uid))
          check source.isSome
        let after = runClientCall(client.uidFetch("3,42", "(UID FLAGS)"))
        let messages = parseFetchResponse(before.untagged)
        check messages[0].flags == @["\\Seen", "\\Flagged", "custom"]
        check messages[1].flags == @["\\Answered", "\\Draft"]
        check parseFetchResponse(after.untagged) == messages

uidSyncTests("IMAP read-only UID sync", newImapClient)
uidSyncTests("Async IMAP read-only UID sync", newAsyncImapClient)

template snapshotTests(constructor: untyped) =
  suite astToStr(constructor) & " UID validation":
    test "mixed case keywords preserve mailbox, UID and literal bytes":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 EXAMINE MiXeD"),
                  reply("* ok [UidValidity 4294967295] recent\r\nA1 oK done\r\n"),
                  expectCommand("A2 UID SEARCH ALL"),
                  reply("* search 4294967295\r\nA2 ok done\r\n"),
                  expectCommand("A3 UID FETCH 4294967295 (UID BODY.PEEK[])"),
                  reply("* OK FETCH started\r\n* 1 fEtCh (body[] {4}\r\naBcD uid 4294967295)\r\nA3 ok done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let snapshot = runClientCall(client.examineUids("MiXeD"))
        check snapshot.uidValidity == 4294967295
        require snapshot.uids.len == 1
        check snapshot.uids[0] == 4294967295
        check runClientCall(client.uidSource(snapshot.uids[0])) == some("aBcD")

    test "missing SEARCH and invalid server identifiers cannot become snapshots":
      for bad in ["", "0", "01", "-1", "+1", "1_2", "4294967296", repeat('9', 30)]:
        for validity in [false, true]:
          var script = @[reply("* OK ready\r\n"), expectCommand("A1 EXAMINE INBOX")]
          if validity:
            script.add(reply("* OK [UIDVALIDITY " & bad & "] valid\r\nA1 OK done\r\n"))
          else:
            script.add([reply("* OK [UIDVALIDITY 1] valid\r\nA1 OK done\r\n"),
                        expectCommand("A2 UID SEARCH ALL")])
            if bad.len > 0: script.add(reply("* SEARCH 1 " & bad & "\r\n"))
            script.add(reply("A2 OK done\r\n"))
          let tag = if validity: "A2" else: "A3"
          script.add([expectCommand(tag & " LOGOUT"), reply(tag & " OK bye\r\n")])
          withServer(script, port):
            let client = constructor(Loopback, port)
            defer: runClientCall(client.close())
            runClientCall(client.connect())
            expect ImapError:
              discard runClientCall(client.examineUids("INBOX"))

snapshotTests(newImapClient)
snapshotTests(newAsyncImapClient)

template fetchSyntaxTests(constructor: untyped) =
  suite astToStr(constructor) & " FETCH response boundaries":
    test "status braces, split escapes and exact decoded limit":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
                  reply("* OK FETCH in progress {99}\r\n* 1 FETCH (UID 42 BODY[] \"a\\"),
                  pauseMs(5), reply("\"\\\\\")\r\nA1 OK completed {notice}\r\n"),
                  expectCommand("A2 LIST \"\" \"*\""),
                  reply("* list () \"/\" {3}\r\nMiX\r\nA2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port, limits = small)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        check runClientCall(client.uidSource(42)) == some("a\"\\")
        let mailboxes = runClientCall(client.list())
        require mailboxes.len == 1
        check mailboxes[0].name == "MiX"

    test "close before the end of an oversized quoted message":
      for prefix in ["", "BODY[HEADER] {1}\r\nx "]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
                    reply("* 1 FETCH (UID 42 " & prefix & "BODY[] \"abc"), pauseMs(5),
                    reply("d"), expectDisconnect(500)], port):
          let client = constructor(Loopback, port, limits = small)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          expect MessageTooLargeError:
            discard runClientCall(client.uidSource(42))

    test "incomplete and duplicate FETCH data cannot succeed":
      for attrs in ["UID 42 BODY[] {3}\r\nabc", "UID 42 BODY[] \"a\" BODY[] \"b\")",
                    "UID 42 UID 42 BODY[] \"x\")", "UID 42 BODY[] \"a\\q\")"]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 UID FETCH 42 (UID BODY.PEEK[])"),
                    reply("* 1 FETCH (" & attrs & "\r\nA1 OK done\r\n"),
                    expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
          let client = constructor(Loopback, port)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          expect ImapError:
            discard runClientCall(client.uidSource(42))

fetchSyntaxTests(newImapClient)
fetchSyntaxTests(newAsyncImapClient)

template responseBounds(imapClient, popClient, smtpClient: untyped) =
  suite astToStr(imapClient) & " response budgets":
    let limits = MailLimits(maxMetadataBytes: 32)

    test "IMAP accounts for all untagged lines and literal framing":
      for data in [repeat("* 1 EXISTS\r\n", 3), "* OK " & repeat('x', 32),
                   "* ID ({2}\r\nab {2}\r\ncd {20}\r\n"]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 NOOP"),
                    reply(data), expectDisconnect()], port):
          let client = imapClient(Loopback, port, limits = limits)
          runClientCall(client.connect())
          expect MessageTooLargeError:
            runClientCall(client.noop())

    test "IMAP rejects cumulative FETCH data before reading the next literal":
      for data in [" BODY[HEADER] {2}\r\n", ")\r\n* 2 FETCH (BODY[] {2}\r\n"]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 NOOP"),
                    reply("* 1 FETCH (BODY[] {2}\r\nab" & data), expectDisconnect()], port):
          let client = imapClient(Loopback, port, limits = small)
          runClientCall(client.connect())
          expect MessageTooLargeError:
            runClientCall(client.noop())

    test "POP3 metadata includes status and each data line":
      for command in ["CAPA", "LIST", "UIDL"]:
        # CAPA is sent only during STLS negotiation, which requires verified TLS.
        if command == "CAPA" and not CanUpgrade:
          continue
        withServer([reply("+OK ready\r\n"), expectCommand(command),
                    reply("+OK\r\n" & repeat("1 2\r\n", 6)), expectDisconnect()], port):
          let client = popClient(Loopback, port, limits = limits, startTls = command == "CAPA")
          expect MessageTooLargeError:
            runClientCall(client.connect())
            if command == "LIST": discard runClientCall(client.list())
            if command == "UIDL": discard runClientCall(client.uidl())

    test "each POP3 reply can fill the metadata budget exactly":
      let exact = MailLimits(maxMessageBytes: 1, maxMetadataBytes: 13)
      withServer([reply("+OK ready\r\n"), expectCommand("LIST"),
                  reply("+OK\r\n1 2\r\n.\r\n"), expectCommand("QUIT"),
                  reply("+OK bye\r\n")], port):
        let client = popClient(Loopback, port, limits = exact)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        check runClientCall(client.list()).len == 1

    test "SMTP bounds short continuation lines together":
      withServer([reply(repeat("220-\r\n", 6)), expectDisconnect()], port):
        let client = smtpClient(Loopback, port, limits = limits)
        expect MessageTooLargeError:
          discard runClientCall(client.connect())

responseBounds(newImapClient, newPop3Client, newSmtpClient)
responseBounds(newAsyncImapClient, newAsyncPop3Client, newAsyncSmtpClient)

template mailboxTests(constructor: untyped) =
  suite astToStr(constructor) & " mailbox commands":
    test "STORE and UID STORE preserve tags and return flag updates":
      withServer([reply("* PREAUTH ready\r\n"),
                  expectCommand("A1 STORE 1:2 +FLAGS (\\Seen \\Flagged)"),
                  reply("* 1 FETCH (FLAGS (\\Seen \\Flagged))\r\nA1 OK updated\r\n"),
                  expectCommand("A2 UID STORE 42 -FLAGS (\\Seen)"),
                  reply("* 1 FETCH (UID 42 FLAGS ())\r\nA2 OK cleared\r\n"),
                  expectCommand("A3 STORE 1 FLAGS ()"), reply("A3 NO denied\r\n"),
                  expectCommand("A4 UID STORE 42 FLAGS ()"), reply("A4 BAD invalid\r\n"),
                  expectCommand("A5 LOGOUT"), reply("A5 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        for control in ["\r", "\n", "\0"]:
          expect ValueError: discard runClientCall(client.store("1" & control, "FLAGS", []))
          expect ValueError: discard runClientCall(client.uidStore("42", "FLAGS" & control, []))
          expect ValueError: discard runClientCall(client.store("1", "FLAGS", [control]))
          expect ValueError: discard runClientCall(client.uidStore("42", "FLAGS", @[control]))
        let added: ImapResponse = runClientCall(client.store("1:2", "+FLAGS", ["\\Seen", "\\Flagged"]))
        check added.kind == irkOk
        check added.tag == "A1"
        check added.text == "updated"
        check parseFetchResponse(added.untagged)[0].flags == @["\\Seen", "\\Flagged"]
        let removed: ImapResponse = runClientCall(client.uidStore("42", "-FLAGS", @["\\Seen"]))
        check removed.kind == irkOk
        check removed.tag == "A2"
        check removed.text == "cleared"
        let update = parseFetchResponse(removed.untagged)[0]
        check update.uid == 42
        check update.flags.len == 0
        expect ImapError: discard runClientCall(client.store("1", "FLAGS", []))
        expect ImapError: discard runClientCall(client.uidStore("42", "FLAGS", []))

    test "invalid greetings disconnect before capability negotiation":
      for greeting in ["* bye", "* NO", "* BAD", "* 1 EXISTS", "* OKAY",
                       "* PREAUTHENTICATED", "* OK\t", "OK"]:
        withServer([reply(greeting & " private-text\r\n"), expectDisconnect()], port):
          let client = constructor(Loopback, port, startTls = CanUpgrade)
          try:
            runClientCall(client.connect())
            fail()
          except ImapError as error:
            check "private-text" notin error.msg

    test "bare and mixed case greeting tokens preserve capabilities":
      for greeting in ["* oK", "* PrEaUtH", "* oK [Capability IDLE] ready",
                       "* pReAuTh [CAPABILITY IDLE] ready"]:
        withServer([reply(greeting & "\r\n"), expectCommand("A1 LOGOUT"),
                    reply("A1 OK bye\r\n")], port):
          let client = constructor(Loopback, port)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          check ("IDLE" in client.capabilities) == ("IDLE" in greeting)

    test "SEARCH distinguishes missing, invalid, rejected and empty results":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 SEARCH ALL"),
                  reply("* SEARCHING 1\r\nA1 OK done\r\n"),
                  expectCommand("A2 SEARCH ALL"), reply("* SEARCH 0\r\nA2 OK done\r\n"),
                  expectCommand("A3 SEARCH ALL"), reply("* SEARCH 2\r\nA3 NO refused\r\n"),
                  expectCommand("A4 SEARCH ALL"), reply("* sEaRcH\r\nA4 OK done\r\n"),
                  expectCommand("A5 SEARCH ALL"), reply("* Search 1 4\r\nA5 OK done\r\n"),
                  expectCommand("A6 LOGOUT"), reply("A6 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        for attempt in 1..3:
          expect ImapError: discard runClientCall(client.search("ALL"))
        check runClientCall(client.search("ALL")).len == 0
        check runClientCall(client.search("ALL")) == @[1, 4]

    test "STATUS rejects invalid counts and leaves the next command synchronized":
      for item in ["MESSAGES", "RECENT", "UNSEEN"]:
        for value in ["-1", "+1", "1_2", "x", "4294967296", "99999999999999999999"]:
          withServer([reply("* OK ready\r\n"),
                      expectCommand("A1 STATUS INBOX (" & item & ")"),
                      reply("* STATUS INBOX (" & item & " " & value & ")\r\nA1 OK done\r\n"),
                      expectCommand("A2 STATUS INBOX (MESSAGES RECENT UNSEEN)"),
                      reply("* status INBOX (Messages 4294967295 Recent 0 Unseen 03)\r\nA2 OK done\r\n"),
                      expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
            let client = constructor(Loopback, port)
            defer: runClientCall(client.close())
            runClientCall(client.connect())
            expect ImapError: discard runClientCall(client.status("INBOX", [item]))
            let info = runClientCall(client.status("INBOX", ["MESSAGES", "RECENT", "UNSEEN"]))
            check info.exists == 4294967295
            check info.recent == 0
            check info.unseen == 3

    test "reject unsafe headers and oversized literals before allocating a tag":
      withServer([reply("* PREAUTH ready\r\n"),
                  expectCommand("A1 APPEND INBOX {4}"),
                  reply("* 1 EXISTS\r\n* 2 EXISTS\r\n+ ready\r\n"),
                  expectCommand("a"), expectCommand("b"),
                  reply("A1 OK stored\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port, limits = MailLimits(maxMessageBytes: 4))
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        for control in ["\r", "\n", "\0", "\r\n"]:
          expect ValueError: discard runClientCall(client.search("ALL" & control))
          expect ValueError: runClientCall(client.append("box" & control, "x"))
          expect ValueError: runClientCall(client.append("box", "x", [control]))
        expect MessageTooLargeError: runClientCall(client.append("INBOX", "12345"))
        runClientCall(client.append("INBOX", "a\r\nb"))

    test "LIST and LSUB preserve split literal names through the next command":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 LIST \"\" \"*\""),
                  reply("* LIST () \" \" {7}\r\n\"He"), pauseMs(5),
                  reply("llo\"\r\n* LIST () NIL {4}\r\nBox \r\nA1 OK done\r\n"),
                  expectCommand("A2 LSUB \"\" \"*\""),
                  reply("* lsub () NIL {4}\r\n "), pauseMs(5),
                  reply("a\\b\r\n* LSUB () NIL {0}\r\n\r\nA2 OK done\r\n"),
                  expectCommand("A3 NOOP"), reply("A3 OK done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let boxes = runClientCall(client.list())
        require boxes.len == 2
        check boxes[0].delimiter == " "
        check boxes[0].name == "\"Hello\""
        check boxes[1].name == "Box "
        let subscribed = runClientCall(client.lsub())
        require subscribed.len == 2
        check subscribed[0].name == " a\\b"
        check subscribed[1].name == ""
        runClientCall(client.noop())

    test "truncated mailbox literal fails":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 LSUB \"\" \"*\""),
                  reply("* LSUB () NIL {4}\r\nBox"), dropConnection()], port):
        let client = constructor(Loopback, port)
        runClientCall(client.connect())
        expect IncompleteResponseError: discard runClientCall(client.lsub())

    test "literal and cumulative metadata limits close before reading the payload":
      let marker = "* LIST () NIL {4}\r\n"
      let first = marker & "Box \r\n"
      for (limits, data) in [(small, marker),
          (MailLimits(maxMetadataBytes: first.len + marker.len + 3), first & marker)]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 LIST \"\" \"*\""),
                    reply(data), expectDisconnect()], port):
          let client = constructor(Loopback, port, limits = limits)
          runClientCall(client.connect())
          expect MessageTooLargeError: discard runClientCall(client.list())

    test "LIST decodes a quoted delimiter and mailbox":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 LIST \"\" \"*\""),
                  reply("* LIST () \" \" \"a\\\"b\\\\c\"\r\nA1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        let boxes = runClientCall(client.list())
        require boxes.len == 1
        check boxes[0].delimiter == " "
        check boxes[0].name == "a\"b\\c"

    test "APPEND shares one reply budget across continuation":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 APPEND INBOX {1}"),
                  reply("* 1 EXISTS\r\n+ ready\r\n"), expectCommand("x"),
                  reply("A1 OK stored\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port, limits = MailLimits(maxMetadataBytes: 32))
        runClientCall(client.connect())
        expect MessageTooLargeError: runClientCall(client.append("INBOX", "x"))

    test "APPEND refusal leaves a synchronized connection":
      withServer([reply("* OK ready\r\n"), expectCommand("A1 APPEND INBOX {1}"),
                  reply("A1 NO denied\r\n"), expectCommand("A2 LOGOUT"),
                  reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: runClientCall(client.close())
        runClientCall(client.connect())
        expect ImapError: runClientCall(client.append("INBOX", "x"))

    test "APPEND closes on unexpected replies before or after continuation":
      for response in ["A1 OK early", "A2 NO wrong tag", "* BYE closing", "+ bad"]:
        var script = @[reply("* OK ready\r\n"), expectCommand("A1 APPEND INBOX {1}")]
        if response == "+ bad":
          script.add([reply("+ ready\r\n"), expectCommand("x")])
        script.add([reply(response & "\r\n"), expectDisconnect()])
        withServer(script, port):
          let client = constructor(Loopback, port)
          runClientCall(client.connect())
          expect ImapError: runClientCall(client.append("INBOX", "x"))

    test "STATUS uses the final list and validates UIDNEXT":
      for data in ["UIDNEXT 42)", "UIDNEXT 42", "UIDNEXT 0)", "UIDNEXT 4294967296)"]:
        withServer([reply("* OK ready\r\n"), expectCommand("A1 STATUS \"a(b\" (UIDNEXT)"),
                    reply("* STATUS \"a(b\" (" & data & "\r\nA1 OK done\r\n"),
                    expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
          let client = constructor(Loopback, port)
          defer: runClientCall(client.close())
          runClientCall(client.connect())
          if data == "UIDNEXT 42)":
            let info = runClientCall(client.status("\"a(b\"", ["UIDNEXT"]))
            check info.uidNext == 42
          else:
            expect ImapError: discard runClientCall(client.status("\"a(b\"", ["UIDNEXT"]))

mailboxTests(newImapClient)
mailboxTests(newAsyncImapClient)

suite "POP3 exclusive access":
  test "async STAT cannot interrupt RETR before the final dot":
    withServer([reply("+OK ready\r\n"), expectCommand("RETR 1"),
                reply("+OK\r\nfirst\r\n"), expectSilence(120),
                reply("second\r\n.\r\n"), expectCommand("STAT"),
                reply("+OK 1 13\r\n"), expectCommand("QUIT"), reply("+OK\r\n")], port):
      let client = newAsyncPop3Client(Loopback, port)
      waitFor client.connect()
      let download = client.retr(1)
      waitFor sleepAsync(40)
      expect Pop3Error:
        discard waitFor client.stat()
      check (waitFor download) == "first\r\nsecond"
      check (waitFor client.stat()).count == 1
      waitFor client.quit()

template popOwnershipTests(constructor: untyped) =
  suite astToStr(constructor) & " exclusive access":
    test "reconnect cannot replace a stream during LIST":
      withServer([reply("+OK\r\n"), expectCommand("LIST"), reply("+OK\r\n1 42\r\n"),
                  expectSilence(120), reply(".\r\n"), expectCommand("QUIT"),
                  reply("+OK\r\n")], port):
        let client = constructor(Loopback, port)
        runClientCall(client.connect())
        var rejected = false
        sleepAsync(40).addCallback(proc() {.gcsafe.} =
          try:
            runClientCall(client.connect())
          except Pop3Error:
            rejected = true)
        check runClientCall(client.list()) == @[MessageInfo(id: 1, size: 42)]
        check rejected
        runClientCall(client.close())

    test "close interrupts TOP after DELE without sending QUIT":
      let client = constructor(Loopback)
      withServer([reply("+OK\r\n"), expectCommand("DELE 1"), reply("+OK\r\n"),
                  expectCommand("TOP 2 0"), reply("+OK\r\nSubject: sample\r\n"),
                  expectDisconnect()], port):
        client.port = port
        runClientCall(client.connect())
        runClientCall(client.dele(1))
        let active = client
        sleepAsync(100).addCallback(proc() {.gcsafe.} = runClientCall(active.close()))
        expect IncompleteResponseError:
          discard runClientCall(client.top(2, 0))
        runClientCall(client.close())
      withServer(Pop3Greeting, port):
        client.port = port
        runClientCall(client.connect())
        runClientCall(client.quit())

    test "validation, refusal and timeout all release ownership":
      let client = constructor(Loopback, limits = MailLimits(readTimeoutMs: 200))
      withServer([reply("+OK\r\n"), expectCommand("UIDL 1"), reply("-ERR\r\n"),
                  expectCommand("UIDL"), reply("+OK\r\n1 sample\r\n"),
                  expectDisconnect()], port):
        client.port = port
        runClientCall(client.connect())
        expect ValueError:
          discard runClientCall(client.uidl(0))
        expect Pop3Error:
          discard runClientCall(client.uidl(1))
        expect MailTimeoutError:
          discard runClientCall(client.uidl())
      withServer(Pop3Greeting, port):
        client.port = port
        client.limits = MailLimits()
        runClientCall(client.connect())
        runClientCall(client.close())

popOwnershipTests(newPop3Client)
popOwnershipTests(newAsyncPop3Client)
