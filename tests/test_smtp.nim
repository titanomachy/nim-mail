import std/[asyncdispatch, options, strutils, unittest]
import nim_mail
import local_server

template run(call: untyped): untyped =
  when typeof(call) is Future:
    waitFor call
  else:
    call

template smtpTests(label, constructor: untyped) =
  suite label:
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
