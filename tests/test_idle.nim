import std/[asyncdispatch, strutils, unittest]
import nim_mail/imap
import local_server, idle_deadlines

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

const
  greeting = reply("* PREAUTH [CAPABILITY IMAP4rev1 iDlE] ready\r\n")
  start = [greeting, expectCommand("A1 IDLE")]
  listening = @start & @[reply("+ idling\r\n")]
  finish = [expectCommand("A2 LOGOUT"), reply("* BYE\r\nA2 OK done\r\n")]

proc keepListening(update: string): bool = true
proc stopListening(update: string): bool = false

suite "Plaintext IDLE deadlines":
  test "quiet and post-DONE timeouts abort and allow reconnect":
    checkIdleTimeouts(newImapClient(Loopback), @[], @[])
    checkIdleTimeouts(newAsyncImapClient(Loopback), @[], @[])
    checkDispatcherIdle()

template idleTests(constructor: untyped) =
  suite astToStr(constructor) & " IDLE":
    test "deliver live changes in order, finish once and reuse the mailbox":
      withServer([greeting, expectCommand("A1 EXAMINE INBOX"),
                  reply("* 2 EXISTS\r\nA1 OK ready\r\n"), expectCommand("A2 IDLE"),
                  reply("* 1 EXPUNGE\r\n+ id"), pauseMs(5),
                  reply("ling\r\n* 2 EX"), pauseMs(5), reply("ISTS\r\n"),
                  expectCommand("DONE"), reply("* 2 FETCH (FLAGS (\\Seen))\r\n"),
                  expectSilence(20), reply("A2 ok done\r\n"),
                  expectCommand("A3 UID SEARCH ALL"), reply("* SEARCH 5 9\r\nA3 OK done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        discard run(client.examine("INBOX"))
        var updates: seq[string]
        proc receive(update: string): bool =
          updates.add(update)
          update != "2 EXISTS"
        run client.idle(1_000, receive)
        check updates == @["1 EXPUNGE", "2 EXISTS", "2 FETCH (FLAGS (\\Seen))"]
        check run(client.uidSearch("ALL")) == @[5, 9]

    test "stop before continuation waits for plus and keeps queued changes":
      withServer(@start & @[reply("* 0 RECENT\r\n"), expectSilence(30),
                  reply("+\r\n"), expectCommand("DONE"),
                  reply("* 1 EXISTS\r\nA1 OK done\r\n")] & @finish, port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        var updates: seq[string]
        proc receive(update: string): bool =
          updates.add(update)
          false
        run client.idle(1_000, receive)
        check updates == @["0 RECENT", "1 EXISTS"]

    test "expire quietly, then re-enter IDLE and finish a split FETCH across DONE":
      withServer(listening & @[expectSilence(15), expectCommand("DONE"),
                  reply("A1 OK done\r\n"), expectCommand("A2 IDLE"),
                  reply("+ ready\r\n* 3 FETCH (BODY[] {7}\r\nA2 "),
                  expectCommand("DONE"), reply("OK\r\n UID 9)\r\nA2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        var updates: seq[string]
        proc receive(update: string): bool =
          updates.add(update)
          true
        run client.idle(60, receive)
        check updates.len == 0
        run client.idle(60, receive)
        check updates == @["3 FETCH (BODY[] {7}\r\nA2 OK\r\n UID 9)"]

    test "discover support and reject invalid arguments before transmission":
      withServer([reply("* PREAUTH ready\r\n"), expectCommand("A1 CAPABILITY"),
                  reply("* CAPABILITY IMAP4rev1 IDLE\r\nA1 OK done\r\n"),
                  expectCommand("A2 IDLE"), reply("+ ready\r\n* 1 EXISTS\r\n"),
                  expectCommand("DONE"), reply("A2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        expect ValueError: run client.idle(0, keepListening)
        expect ValueError: run client.idle(100, nil)
        run client.idle(1_000, stopListening)

    test "no IDLE without an exact capability":
      withServer([reply("* PREAUTH [CAPABILITY IMAP4rev1 XIDLE] ready\r\n"),
                  expectCommand("A1 LOGOUT"), reply("A1 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        expect ImapError: run client.idle(1_000, keepListening)

    test "redact rejection before or after DONE and keep the stream synchronized":
      for script in [@start & @[reply("A1 NO private\r\n")],
                     listening & @[reply("A1 NO private\r\n")],
                     listening & @[reply("* 1 EXISTS\r\n"), expectCommand("DONE"),
                                   reply("A1 BAD private\r\n")]]:
        withServer(script & @finish, port):
          let client = constructor(Loopback, port)
          defer: run client.close()
          run client.connect()
          try:
            run client.idle(1_000, stopListening)
            fail()
          except ImapError as error:
            check "private" notin error.msg

    test "block other commands from the handler until completion":
      withServer(listening & @[reply("* 1 EXISTS\r\n"), expectCommand("DONE"),
                  reply("A1 OK done\r\n")] & @finish, port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        proc receive(update: string): bool =
          expect ImapError: run client.noop()
          expect ImapError: run client.login("alice", "secret")
          expect ImapError: run client.append("INBOX", "data")
          expect ImapError: run client.logout()
          expect ImapError: run client.connect()
          expect ImapError: run client.idle(1_000, keepListening)
          false
        run client.idle(1_000, receive)

    test "APPEND can use its own continuation after IDLE":
      withServer(listening & @[reply("* 1 EXISTS\r\n"), expectCommand("DONE"),
                  reply("A1 OK done\r\n"), expectCommand("A2 APPEND INBOX (\\Seen) {4}"),
                  reply("+ ready\r\n"), expectCommand("data"), reply("A2 OK stored\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: run client.close()
        run client.connect()
        run client.idle(1_000, stopListening)
        run client.append("INBOX", "data", ["\\Seen"])

    test "abort on unexpected response or failed callback":
      for data in ["A1 OK early\r\n", "+ ready\r\n+ again\r\n", "A2 OK wrong tag\r\n"]:
        withServer(@start & @[reply(data), expectDisconnect()], port):
          let client = constructor(Loopback, port)
          run client.connect()
          expect ImapError: run client.idle(1_000, keepListening)
          run client.close()
      withServer(listening & @[reply("* 1 EXISTS\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        run client.connect()
        proc broken(update: string): bool = raise newException(ValueError, "failed")
        expect ValueError: run client.idle(1_000, broken)
        run client.close()

    test "BYE and interrupted completion close the connection":
      for script in [@[reply("* bYe closing\r\n"), expectDisconnect()],
                     @[reply("* 1 EXISTS\r\n"), expectCommand("DONE"), reply("A1 OK")]]:
        withServer(listening & script, port):
          let client = constructor(Loopback, port)
          run client.connect()
          expect IncompleteResponseError: run client.idle(1_000, stopListening)
          run client.close()

    test "preserve message size, read and session limits":
      withServer(listening & @[reply("* 1 FETCH (BODY[] {4}\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port, limits = MailLimits(maxMessageBytes: 3))
        run client.connect()
        expect MessageTooLargeError: run client.idle(1_000, keepListening)
        run client.close()
      for limits in [MailLimits(readTimeoutMs: 100), MailLimits(sessionTimeoutMs: 100)]:
        withServer(listening & @[expectDisconnect(500)], port):
          let client = constructor(Loopback, port, limits = limits)
          run client.connect()
          expect MailTimeoutError: run client.idle(1_000, keepListening)
          run client.close()

idleTests(newImapClient)
idleTests(newAsyncImapClient)

suite "Async IMAP IDLE":
  test "close aborts a pending read without sending LOGOUT":
    withServer(listening & @[reply("* 1 EXISTS\r\n"), expectDisconnect()], port):
      let client = newAsyncImapClient(Loopback, port)
      waitFor client.connect()
      let received = newFuture[void]("received")
      proc receive(update: string): bool =
        received.complete()
        true
      let pending = client.idle(1_000, receive)
      waitFor received
      expect ImapError: waitFor client.noop()
      waitFor client.close()
      expect IncompleteResponseError: waitFor pending
      waitFor client.close()

template abortTests(constructor: untyped) =
  suite astToStr(constructor) & " IDLE cleanup":
    test "handler failure after timed DONE closes before returning":
      withServer(listening & @[expectCommand("DONE"), reply("* 1 EXISTS\r\n"),
                  expectDisconnect()], port):
        let client = constructor(Loopback, port)
        run client.connect()
        proc broken(update: string): bool = raise newException(ValueError, "failed")
        expect ValueError: run client.idle(40, broken)
        check activeDescriptors() == 0
        expect IncompleteResponseError: run client.noop()
        run client.close()

abortTests(newImapClient)
abortTests(newAsyncImapClient)
