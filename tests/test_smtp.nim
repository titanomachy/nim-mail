import std/[asyncdispatch, strutils, unittest]
import nim_mail
import local_server

template run(call: untyped): untyped =
  when typeof(call) is Future:
    waitFor call
  else:
    call

template smtpTests(label, constructor: untyped) =
  suite label:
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
