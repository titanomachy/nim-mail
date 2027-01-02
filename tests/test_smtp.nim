import std/[asyncdispatch, atomics, options, strutils, unittest]
import nim_mail
import local_server

template run(call: untyped): untyped =
  when typeof(call) is Future:
    waitFor call
  else:
    call

template smtpTests(label, constructor: untyped) =
  suite label:
    test "a short attempt expires despite progress while another stays open":
      withServer([reply("220 ready\r\n"), expectCommand("QUIT"),
                  reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port, limits = MailLimits(sessionTimeoutMs: 8_000))
        defer: client.close()
        check run(client.connect()).code == 220
        withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                    pauseMs(120), reply("250-host\r\n"), pauseMs(120),
                    reply("250-SIZE 100\r\n"), expectDisconnect(280)], otherPort):
          let other = constructor(Loopback, otherPort,
            limits = MailLimits(readTimeoutMs: 350, sessionTimeoutMs: 400))
          defer: other.close()
          check run(other.connect()).code == 220
          expect MailTimeoutError:
            discard run(other.ehlo("local"))
        check run(client.quit()).code == 221

    test "reject oversized input, binary data and overlong lines before MAIL":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port, limits = MailLimits(maxMessageBytes: 1000))
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        expect MessageTooLargeError:
          discard run(client.beginEnvelope(repeat('x', 1001), "", @["a@example.org"]))
        for message in ["secret\0", repeat('x', 999), "Subject: \xff\n\nsecret"]:
          expect ValueError:
            discard run(client.beginEnvelope(message, "", @["a@example.org"]))
        discard run(client.quit())

    test "missing extensions fail before MAIL without disclosing content":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        for message in ["Subject: privé\n\nsecret", "Subject: secret\n\ncafé"]:
          expect SmtpError:
            try: discard run(client.beginEnvelope(message, "", @["a@example.org"]))
            except SmtpError as error:
              check "secret" notin error.msg
              raise
        expect SmtpError:
          discard run(client.beginEnvelope("secret", "é@example.org", @["a@example.org"]))
        expect ValueError:
          discard run(client.beginEnvelope("secret", "", @["\xff@example.org"]))
        discard run(client.quit())

    test "negotiate only required options and unstuff canonical DATA":
      for (message, address, parameters, canonical) in [
          ("Subject: café\n\nhello", "a", " SMTPUTF8", "Subject: café\r\n\r\nhello\r\n"),
          ("café", "a", " BODY=8BITMIME", "café\r\n"),
          (".\n..test\r.end\r\n\r\n", "é", " SMTPUTF8", ".\r\n..test\r\n.end\r\n\r\n"),
          ("Subject: x\n\ncafé", "é", " BODY=8BITMIME SMTPUTF8", "Subject: x\r\n\r\ncafé\r\n"),
          ("", "a", "", "")]:
        withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                    reply("250-host\r\n250-8bitmime\r\n250 smtputf8\r\n"),
                    expectCommand("MAIL FROM:<>" & parameters), reply("250 ok\r\n"),
                    expectCommand("RCPT TO:<" & address & "@example.org>"), reply("250 ok\r\n"),
                    expectCommand("DATA"), reply("354 go\r\n"), expectData(canonical),
                    reply("250 2.0.0 queued\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
          let client = constructor(Loopback, port)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          discard run(client.beginEnvelope(message, "", @[address & "@example.org"]))
          let delivery = run(client.sendData())
          check delivery.reply.get.enhancedCode == "2.0.0"
          check delivery.recipients[0].outcome == deliveryAccepted
          expect SmtpError:
            discard run(client.sendData())
          discard run(client.quit())

    test "DATA refusal or lost acknowledgment preserves earlier RCPT refusals":
      for ending in ["before", "after", "accepted", "drop", "timeout", "malformed"]:
        var script = @[reply("220 ready\r\n"), expectCommand("EHLO local"),
          reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
          expectCommand("RCPT TO:<a@example.org>"), reply("250 ok\r\n"),
          expectCommand("RCPT TO:<b@example.org>"), reply("550 denied\r\n"),
          expectCommand("DATA")]
        if ending != "before":
          script.add([reply("354 go\r\n"), expectData("secret\r\n")])
        case ending
        of "accepted": script.add([reply("250 queued\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")])
        of "drop": script.add(dropConnection())
        of "timeout": script.add(expectDisconnect())
        of "malformed": script.add([reply("bad secret\r\n"), expectDisconnect()])
        else: script.add([reply("451 secret\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")])
        withServer(script, port):
          var limits = MailLimits(sessionTimeoutMs: 8_000)
          if ending == "timeout": limits.readTimeoutMs = 750
          let client = constructor(Loopback, port, limits = limits)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          discard run(client.beginEnvelope("secret", "", @["a@example.org", "b@example.org"]))
          let delivery = run(client.sendData())
          check delivery.recipients[1].recipient.reply.code == 550
          check delivery.recipients[1].outcome == deliveryRefused
          expect SmtpError:
            discard run(client.sendData())
          if ending == "accepted":
            check delivery.recipients[0].outcome == deliveryAccepted
            discard run(client.quit())
          elif ending in ["before", "after"]:
            check delivery.recipients[0].outcome == deliveryRefused
            check delivery.reply.get.code == 451
            discard run(client.quit())
          else:
            check delivery.recipients[0].outcome == deliveryUncertain
            check delivery.reply.isNone

    test "validate the entire envelope before MAIL and stop on sender refusal":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("MAIL FROM:<bounce@example.org>"),
                  reply("553 5.1.7 invalid sender\r\n"),
                  expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        let addresses = @["first@example.org"]
        expect ValueError:
          discard run(client.beginEnvelope("body", "", @[]))
        expect ValueError:
          discard run(client.beginEnvelope("body", "x\r\nQUIT", addresses))
        for bad in ["", "x\r\nQUIT", "x> SIZE=1", "<x>", "a\0b", repeat('x', 255)]:
          expect ValueError:
            discard run(client.beginEnvelope("body", "", addresses & bad))
        let envelope = run(client.beginEnvelope("body", "bounce@example.org", addresses))
        check envelope.senderReply.code == 553
        check envelope.recipients.len == 0
        check envelope.pending.isNone
        discard run(client.quit())

    test "all recipients refused leaves no pending transfer":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<a@example.org>"), reply("451 later\r\n"),
                  expectCommand("RCPT TO:<b@example.org>"), reply("550 denied\r\n"),
                  expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        let envelope = run(client.beginEnvelope("body", "", @["a@example.org", "b@example.org"]))
        check envelope.recipients.len == 2
        check envelope.pending.isNone
        discard run(client.quit())

    test "421 cancels earlier acceptance and stops remaining commands":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<a@example.org>"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<b@example.org>"), reply("421 closing\r\n"),
                  expectDisconnect()], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        let envelope = run(client.beginEnvelope("body", "",
          @["a@example.org", "b@example.org", "c@example.org"]))
        check envelope.recipients.len == 2
        check envelope.recipients[1].reply.code == 421
        check envelope.pending.isNone

    test "unexpected continuation closes the session":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"),
                  reply("354 unexpected\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        expect SmtpError:
          discard run(client.beginEnvelope("body", "", @["a@example.org"]))

    test "null return path and explicit recipients independent of headers":
      const message = "From: author@example.org\r\nTo: list@example.org\r\n\r\nHello"
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 ok\r\n"), expectCommand("MAIL FROM:<>"),
                  reply("250 2.1.0 sender ok\r\n"),
                  expectCommand("RCPT TO:<first@example.org>"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<busy@example.org>"), reply("450 4.2.0 busy\r\n"),
                  expectCommand("RCPT TO:<gone@example.org>"), reply("550 5.1.1 unknown\r\n"),
                  expectCommand("RCPT TO:<last@example.org>"), reply("251 forwarded\r\n"),
                  expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        let addresses = @["first@example.org", "busy@example.org", "gone@example.org",
                          "last@example.org"]
        let envelope = run(client.beginEnvelope(message, "", addresses))
        check envelope.senderReply.enhancedCode == "2.1.0"
        check envelope.recipients.len == addresses.len
        for i, recipient in envelope.recipients:
          check recipient.address == addresses[i]
          check recipient.reply.code == [250, 450, 550, 251][i]
          check recipient.status == [rcptAccepted, rcptTemporaryFailure,
                                     rcptPermanentFailure, rcptAccepted][i]
        check envelope.recipients[1].reply.enhancedCode == "4.2.0"
        check envelope.recipients[2].reply.enhancedCode == "5.1.1"
        check envelope.recipients[2].reply.lines == @["unknown"]
        let pending = envelope.pending.get()
        check pending.message == message
        check pending.recipients == @[addresses[0], addresses[3]]
        discard run(client.quit())

    test "split greeting, extensions with parameters and enhanced QUIT":
      withServer([reply("22"), pauseMs(5), reply("0-first\r\n220 ready\r\n"),
                  expectCommand("EHLO client.example"),
                  reply("250-mail.example\r\n250-si"), pauseMs(5),
                  reply("ze 2048\r\n250 AUTH PLAIN LOGIN\r\n"),
                  expectCommand("QUIT"), reply("221 2.0.0 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        let greeting = run(client.connect())
        check greeting.code == 220
        check greeting.lines == @["first", "ready"]
        check greeting.enhancedCode == ""
        let response = run(client.ehlo("client.example"))
        check response.code == 250
        check client.capabilities == @["SIZE 2048", "AUTH PLAIN LOGIN"]
        let goodbye = run(client.quit())
        check goodbye.code == 221
        check goodbye.enhancedCode == "2.0.0"
        check goodbye.lines == @["bye"]

    test "single-line EHLO does not advertise the server name":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250 2.0.0.example ready\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        let response = run(client.ehlo("local"))
        check response.enhancedCode == ""
        check response.lines == @["2.0.0.example ready"]
        check client.capabilities.len == 0

    test "negative greetings close without commands":
      withServer([reply("421 4.3.2 unavailable\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        let greeting = run(client.connect())
        check greeting.code == 421
        check greeting.enhancedCode == "4.3.2"

    test "rejected EHLO clears capabilities and retains refusal details":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250-host\r\n250 PIPELINING\r\n"), expectCommand("EHLO local"),
                  reply("550-5.7.1 denied\r\n550 5.7.1 policy\r\n"),
                  expectCommand("QUIT"), reply("221\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        expect ValueError:
          discard run(client.ehlo("local\r\nQUIT"))
        discard run(client.ehlo("local"))
        check client.capabilities == @["PIPELINING"]
        let refusal = run(client.ehlo("local"))
        check refusal.code == 550
        check refusal.enhancedCode == "5.7.1"
        check refusal.lines == @["denied", "policy"]
        check client.capabilities.len == 0
        check run(client.quit()).lines == @[""]

    test "malformed and mixed codes close without leaking reply text":
      for bad in ["220-secret\r\n250 done", "22x secret", "220!secret", "199 secret"]:
        withServer([reply(bad & "\r\n"), expectDisconnect()], port):
          let client = constructor(Loopback, port)
          expect SmtpError:
            try: discard run(client.connect())
            except SmtpError as error:
              check "secret" notin error.msg
              raise

    test "interrupted multiline reply":
      withServer([reply("220-first\r\n220 partial"), dropConnection()], port):
        let client = constructor(Loopback, port)
        expect IncompleteResponseError:
          discard run(client.connect())

    test "shared timeout closes stalled greeting":
      withServer([pauseMs(150), expectDisconnect()], port):
        let client = constructor(Loopback, port, limits = MailLimits(readTimeoutMs: 50))
        expect MailTimeoutError:
          discard run(client.connect())

smtpTests("SMTP", newSmtpClient)
smtpTests("Async SMTP", newAsyncSmtpClient)

const transferScript = @[
  reply("220 ready\r\n"), expectCommand("EHLO local"), reply("250 ok\r\n"),
  expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
  expectCommand("RCPT TO:<a@example.org>"), reply("250 ok\r\n"),
  expectCommand("DATA"), pauseMs(20), reply("354 go\r\n"),
  expectData("original\r\n")]
const acceptedScript = transferScript & @[reply("250 queued\r\n"), expectCommand("QUIT")]
const exclusiveScript = acceptedScript & @[reply("221 bye\r\n")]

template prepareTransfer(client: untyped) =
  discard run(client.connect())
  discard run(client.ehlo("local"))
  discard run(client.beginEnvelope("original", "", @["a@example.org"]))

suite "Exclusive SMTP operations":
  test "an async transfer owns the client until the final reply":
    withServer(exclusiveScript, port):
      let client = newAsyncSmtpClient(Loopback, port)
      defer: client.close()
      prepareTransfer(client)
      let pending = client.sendData()
      expect SmtpError:
        discard waitFor client.beginEnvelope("other", "other@example.org", @["b@example.org"])
      expect SmtpError:
        discard waitFor client.ehlo("other")
      expect SmtpError:
        waitFor client.authPlain("alice", "secret")
      expect SmtpError:
        waitFor client.authLogin("alice", "secret")
      expect SmtpError:
        discard waitFor client.quit()
      expect SmtpError:
        discard waitFor client.connect()
      check (waitFor pending).recipients[0].outcome == deliveryAccepted
      check (waitFor client.quit()).code == 221

  test "a dispatcher callback cannot re-enter a blocking transfer":
    withServer(exclusiveScript, port):
      let client = newSmtpClient(Loopback, port)
      defer: client.close()
      prepareTransfer(client)
      var rejected = false
      callSoon(proc() {.gcsafe.} =
        try:
          discard client.beginEnvelope("other", "", @["b@example.org"])
        except SmtpError:
          rejected = true)
      check client.sendData().recipients[0].outcome == deliveryAccepted
      check rejected
      check client.quit().code == 221

template smtpStateTests(constructor: untyped) =
  suite astToStr(constructor) & " SMTP session state":
    test "local close interrupts DATA without QUIT or retry":
      var received: Atomic[bool]
      withServer(transferScript & @[signal(received), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        prepareTransfer(client)
        # Interrupt only the final reply, after the server verified the DATA terminator.
        var finished = false
        proc closeAfterData() {.async.} =
          while not finished:
            if received.load():
              client.close()
              return
            await sleepAsync(5)
        let closing = closeAfterData()
        defer:
          finished = true
          waitFor closing
        let delivery = run(client.sendData())
        check closing.finished
        check delivery.recipients[0].outcome == deliveryUncertain
        expect SmtpError:
          discard run(client.sendData())

    test "interrupted QUIT leaves accepted DATA intact":
      withServer(acceptedScript & @[reply("221 part")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        prepareTransfer(client)
        let delivery = run(client.sendData())
        expect IncompleteResponseError:
          discard run(client.quit())
        check delivery.recipients[0].outcome == deliveryAccepted
        expect SmtpError:
          discard run(client.sendData())

    test "MAIL requires a successful EHLO on this connection":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"), reply("250 ok\r\n"),
                  expectCommand("EHLO local"), reply("550 denied\r\n"), expectDisconnect()], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        expect SmtpError:
          discard run(client.beginEnvelope("body", "", @["a@example.org"]))
        discard run(client.ehlo("local"))
        discard run(client.ehlo("local"))
        expect SmtpError:
          discard run(client.beginEnvelope("body", "", @["a@example.org"]))
        withServer([reply("220 ready\r\n"), expectDisconnect()], otherPort):
          client.port = otherPort
          discard run(client.connect())
          expect SmtpError:
            discard run(client.beginEnvelope("body", "", @["a@example.org"]))
          client.close()

    test "failed replacements abandon DATA and defer reset until valid MAIL":
      for failure in ["sender", "recipient", "size", "content", "8BITMIME", "SMTPUTF8"]:
        withServer([reply("220 ready\r\n"), expectCommand("EHLO local"), reply("250 ok\r\n"),
                    expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                    expectCommand("RCPT TO:<old@example.org>"), reply("250 ok\r\n"),
                    expectCommand("RSET"), reply("250 reset\r\n"),
                    expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                    expectCommand("RCPT TO:<new@example.org>"), reply("250 ok\r\n"),
                    expectCommand("DATA"), reply("354 go\r\n"), expectData("new\r\n"),
                    reply("250 queued\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
          let client = constructor(Loopback, port, limits = MailLimits(maxMessageBytes: 32))
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          let original = run(client.beginEnvelope("old", "", @["old@example.org"]))
          check original.pending.isSome
          let recipients = @["new@example.org"]
          case failure
          of "sender":
            expect ValueError:
              discard run(client.beginEnvelope("new", "bad sender", recipients))
          of "recipient":
            expect ValueError:
              discard run(client.beginEnvelope("new", "", @["bad recipient"]))
          of "size":
            expect MessageTooLargeError:
              discard run(client.beginEnvelope(repeat('x', 33), "", recipients))
          of "content":
            expect ValueError:
              discard run(client.beginEnvelope("new\0", "", recipients))
          of "8BITMIME":
            expect SmtpError:
              discard run(client.beginEnvelope("\r\ncafé\r\n\r\nhello", "", recipients))
          else:
            expect SmtpError:
              discard run(client.beginEnvelope("new", "é@example.org", recipients))
          expect SmtpError:
            discard run(client.sendData())
          discard run(client.beginEnvelope("new", "", recipients))
          let delivery = run(client.sendData())
          check delivery.recipients.len == 1
          check delivery.recipients[0].recipient.address == recipients[0]
          check delivery.recipients[0].outcome == deliveryAccepted
          discard run(client.quit())

    test "missing 8BITMIME leaves the server transaction untouched until QUIT":
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250-host\r\n250 SMTPUTF8\r\n"),
                  expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<a@example.org>"), reply("250 ok\r\n"),
                  expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        prepareTransfer(client)
        for message in ["\r\ncafé\r\n\r\nhello", "\ncafé\n\nhello", "\n\xff\n\nhello"]:
          expect SmtpError:
            discard run(client.beginEnvelope(message, "", @["b@example.org"]))
          expect SmtpError:
            discard run(client.sendData())
        discard run(client.quit())

    test "a leading blank line makes every paragraph body data":
      for (message, canonical) in [
          ("\r\ncafé\r\n\r\nhello", "\r\ncafé\r\n\r\nhello\r\n"),
          ("\ncafé\n\nhello", "\r\ncafé\r\n\r\nhello\r\n"),
          ("\n\xff\n\nhello", "\r\n\xff\r\n\r\nhello\r\n")]:
        withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                    reply("250-host\r\n250 8BITMIME\r\n"),
                    expectCommand("MAIL FROM:<> BODY=8BITMIME"), reply("250 ok\r\n"),
                    expectCommand("RCPT TO:<a@example.org>"), reply("250 ok\r\n"),
                    expectCommand("DATA"), reply("354 go\r\n"), expectData(canonical),
                    reply("250 queued\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
          let client = constructor(Loopback, port)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          let recipients = @["a@example.org"]
          expect SmtpError:
            discard run(client.beginEnvelope("Subject: café\n\nhello", "", recipients))
          expect SmtpError:
            discard run(client.beginEnvelope(message, "é@example.org", recipients))
          discard run(client.beginEnvelope(message, "", recipients))
          check run(client.sendData()).recipients[0].outcome == deliveryAccepted
          discard run(client.quit())

    test "reset rejected and abandoned envelopes, then reuse completed DATA":
      for scenario in ["all rejected", "abandoned", "DATA refused", "reset refused"]:
        var script = @[reply("220 ready\r\n"), expectCommand("EHLO local"), reply("250 ok\r\n"),
                       expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                       expectCommand("RCPT TO:<a@example.org>")]
        script.add(reply(if scenario == "all rejected": "550 denied\r\n" else: "250 ok\r\n"))
        if scenario == "DATA refused":
          script.add([expectCommand("DATA"), reply("451 later\r\n")])
        script.add(expectCommand("RSET"))
        if scenario == "reset refused":
          script.add([reply("500 denied\r\n"), expectDisconnect()])
        else:
          script.add(reply("250 reset\r\n"))
          for i in 1..2:
            script.add([expectCommand("MAIL FROM:<>"), reply("250 ok\r\n"),
                        expectCommand("RCPT TO:<b@example.org>"), reply("250 ok\r\n"),
                        expectCommand("DATA"), reply("354 go\r\n"), expectData("new\r\n"),
                        reply("250 queued\r\n")])
          script.add([expectCommand("QUIT"), reply("221 bye\r\n")])
        withServer(script, port):
          let client = constructor(Loopback, port)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          discard run(client.beginEnvelope("old", "", @["a@example.org"]))
          if scenario == "DATA refused":
            check run(client.sendData()).recipients[0].outcome == deliveryRefused
          if scenario == "reset refused":
            expect SmtpError:
              discard run(client.beginEnvelope("new", "", @["b@example.org"]))
            expect SmtpError:
              discard run(client.sendData())
          else:
            for i in 1..2:
              discard run(client.beginEnvelope("new", "", @["b@example.org"]))
              check run(client.sendData()).recipients[0].outcome == deliveryAccepted
            discard run(client.quit())

    test "strict Unicode scalar boundaries in addresses and headers only":
      const boundary = "\xe0\xa0\x80\xed\x9f\xbf\xf0\x90\x80\x80\xf4\x8f\xbf\xbf"
      withServer([reply("220 ready\r\n"), expectCommand("EHLO local"),
                  reply("250-host\r\n250-SMTPUTF8\r\n250 8BITMIME\r\n"),
                  expectCommand("MAIL FROM:<> BODY=8BITMIME SMTPUTF8"), reply("250 ok\r\n"),
                  expectCommand("RCPT TO:<" & boundary & "@example.org>"), reply("250 ok\r\n"),
                  expectCommand("QUIT"), reply("221 bye\r\n")], port):
        let client = constructor(Loopback, port)
        defer: client.close()
        discard run(client.connect())
        discard run(client.ehlo("local"))
        for bad in ["\xed\xa0\x80", "\xe0\x80\x80", "\xf0\x8f\x80\x80", "\xf4\x90\x80\x80",
                    "\xf5\x80\x80\x80", "\xe0", "\xf4", "\xc0\x80", "\xff"]:
          expect ValueError:
            discard run(client.beginEnvelope("Subject: " & bad & "\n\nbody", "", @["a@example.org"]))
          expect ValueError:
            discard run(client.beginEnvelope("body", bad & "@example.org", @["a@example.org"]))
          expect ValueError:
            discard run(client.beginEnvelope("body", "", @[bad & "@example.org"]))
        let envelope = run(client.beginEnvelope("Subject: " & boundary & "\n\n\xff", "",
                                               @[boundary & "@example.org"]))
        check envelope.pending.isSome
        discard run(client.quit())

smtpStateTests(newSmtpClient)
smtpStateTests(newAsyncSmtpClient)
