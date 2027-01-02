import std/[asyncdispatch, net, unittest]
import nim_mail

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

when defined(ssl) and not defined(nimDisableCertificateValidation):
  import std/[base64, logging, monotimes, os, osproc, strutils, tempfiles, times]
  import local_server

  let directory = createTempDir("nim-mail-", "")
  proc generate(args: string) =
    let (output, status) = execCmdEx("openssl " & args, workingDir = directory)
    if status != 0: raise newException(IOError, output)

  proc certificates() =
    for name in ["trusted", "other"]:
      generate("req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 " &
        "-nodes -subj /CN=" & name & " -keyout " & name & ".key -out " &
        name & ".pem -addext basicConstraints=critical,CA:TRUE")
    generate("req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 " &
      "-nodes -subj /CN=localhost -keyout server.key -out server.csr")
    for (name, names) in [("valid", "DNS:localhost,IP:127.0.0.1"),
                        ("dns", "DNS:localhost"),
                        ("wrong", "DNS:elsewhere.invalid,IP:127.0.0.2")].items:
      writeFile(directory / "extensions", "subjectAltName=" & names & "\n")
      generate("x509 -req -in server.csr -CA trusted.pem -CAkey trusted.key " &
        "-CAcreateserial -extfile extensions -out " & name & ".pem")

  template expectTlsDiagnostic(message: string, body: untyped) =
    try:
      body
      fail()
    except MailTlsError as error:
      check error.msg.splitLines()[0] == message
      check "test-secret" notin error.msg

  template tlsTests(constructor, greeting: untyped) =
    suite astToStr(constructor):
      test "private CA and matching DNS or IP SAN":
        for (host, certificate) in [("localhost", "dns.pem"), (Loopback, "valid.pem")].items:
          withServer([startTls(directory / certificate, directory / "server.key"),
                      reply(greeting), dropConnection()], port):
            let client = constructor(host, port, useSsl = true, caFile = directory / "trusted.pem")
            run client.connect()
            run client.close()

      test "system trust and a different private CA reject the local issuer":
        for ca in ["", directory / "other.pem"]:
          withServer([rejectTls(directory / "valid.pem", directory / "server.key")], port):
            let client = constructor(Loopback, port, useSsl = true, caFile = ca)
            expectTlsDiagnostic "Verified TLS connection failed":
              run client.connect()
            expect IncompleteResponseError:
              run client.login("test-user", "test-secret")

      test "reject mismatched SAN even when common name matches":
        for host in ["localhost", Loopback]:
          let baseline = activeDescriptors()
          withServer([rejectTls(directory / "wrong.pem", directory / "server.key")], port):
            let client = constructor(host, port, useSsl = true, caFile = directory / "trusted.pem")
            expectTlsDiagnostic "Server certificate identity mismatch":
              run client.connect()
            expect IncompleteResponseError:
              run client.login("test-user", "test-secret")
          check activeDescriptors() == baseline

      test "invalid CA path stays private":
        let client = constructor(Loopback, Port(1), useSsl = true, caFile = "test-secret\0")
        expectTlsDiagnostic "Invalid TLS host or CA path":
          run client.connect()

      test "stalled handshake consumes connect or session budget":
        for limits in [MailLimits(connectTimeoutMs: 100), MailLimits(sessionTimeoutMs: 100)]:
          let baseline = activeDescriptors()
          withServer([pauseMs(300), dropConnection()], port):
            let client = constructor(Loopback, port, true, limits, directory / "trusted.pem")
            when typeof(client.connect()) is Future:
              let pending = client.connect()
              when client is AsyncImapClient:
                expect ImapError:
                  waitFor client.login("test-user", "test-secret")
              else:
                expect Pop3Error:
                  waitFor client.login("test-user", "test-secret")
              expect MailTimeoutError:
                waitFor pending
            else:
              expect MailTimeoutError:
                client.connect()
            run client.close()
          check activeDescriptors() == baseline

  template upgradeTests(constructor, greeting, query, offered, missing, upgrade,
                        accepted, refused, afterTls: untyped) =
    suite astToStr(constructor) & " required upgrade":
      let prefix = @[reply(greeting), expectCommand(query)]
      let negotiation = prefix & @[reply(offered), expectCommand(upgrade)]
      let handshake = negotiation & @[reply(accepted)]
      test "verified upgrade":
        withServer(handshake & @[startTls(directory / "valid.pem", directory / "server.key")] &
                   afterTls, port):
          let client = constructor(Loopback, port, startTls = true, caFile = directory / "trusted.pem")
          run client.connect()
          run client.login("alice", "secret")
          run client.close()

      test "buffered plaintext stops upgrade without echoing it":
        withServer(negotiation & @[reply(accepted & "test-secret"), expectDisconnect()], port):
          let client = constructor(Loopback, port, startTls = true)
          expectTlsDiagnostic "Unexpected plaintext after upgrade":
            run client.connect()

      test "untrusted issuer stops upgrade":
        withServer(handshake & @[rejectTls(directory / "valid.pem", directory / "server.key")], port):
          let client = constructor(Loopback, port, startTls = true, caFile = directory / "other.pem")
          expect MailTlsError:
            run client.connect()

      test "wrong identity stops upgrade":
        withServer(handshake & @[rejectTls(directory / "wrong.pem", directory / "server.key")], port):
          let client = constructor(Loopback, port, startTls = true, caFile = directory / "trusted.pem")
          expect MailTlsError:
            run client.connect()

      test "missing or refused upgrade closes without login":
        for script in [prefix & @[reply(missing)], negotiation & @[reply(refused)]]:
          withServer(script & @[expectDisconnect()], port):
            let client = constructor(Loopback, port, startTls = true)
            expect MailTlsError:
              run client.connect()
            expect IncompleteResponseError:
              run client.login("alice", "secret")

      test "plaintext blocks credentials":
        let logout = if query == "CAPA": "QUIT" else: "A1 LOGOUT"
        withServer([reply(greeting), expectCommand(logout)], port):
          let client = constructor(Loopback, port)
          run client.connect()
          expect MailTlsError:
            run client.login("alice", "secret")
          when compiles(client.user("alice")):
            expect MailTlsError:
              run client.user("alice")
            expect MailTlsError:
              run client.pass("secret")
            expect MailTlsError:
              run client.apop("alice", "digest")
          run client.close()

  template imapUpgrade(constructor: untyped) =
    upgradeTests(constructor, "* OK ready\r\n", "A1 CAPABILITY",
      "* CAPABILITY IMAP4rev1 starttls LOGINDISABLED\r\nA1 OK done\r\n",
      "* CAPABILITY IMAP4rev1\r\nA1 OK done\r\n", "A2 STARTTLS",
      "A2 OK proceed\r\n", "A2 NO refused\r\n",
      @[expectCommand("A3 CAPABILITY"), reply("* CAPABILITY IMAP4rev1\r\nA3 OK done\r\n"),
        expectCommand("A4 LOGIN \"alice\" \"secret\""), reply("A4 OK welcome\r\n")])

  template popUpgrade(constructor: untyped) =
    upgradeTests(constructor, "+OK ready\r\n", "CAPA", "+OK\r\nstls\r\n.\r\n",
      "+OK\r\nUSER\r\n.\r\n", "STLS", "+OK proceed\r\n", "-ERR refused\r\n", @[expectCommand("USER alice"),
        reply("+OK\r\n"), expectCommand("PASS secret"), reply("+OK welcome\r\n")])

  const
    secret = "marker-password-734"
    body = "marker-body-398"
    echoed = secret & " " & body & "\r\n"

  template rejected(call: untyped) =
    try:
      run call
      fail()
    except AuthenticationError as error:
      check secret notin error.msg
      check body notin error.msg
      check encode(secret) notin error.msg
      check encode("\0alice\0" & secret) notin error.msg

  template authTests(constructor, greeting, commands, finish: untyped) =
    suite astToStr(constructor) & " authentication":
      let secure = @[startTls(directory / "valid.pem", directory / "server.key"), reply(greeting)]
      test "invalid credentials send no commands":
        withServer(secure & finish, port):
          let client = constructor(Loopback, port, useSsl = true, caFile = directory / "trusted.pem")
          run client.connect()
          for invalid in ["a\rb", "a\nb", "a\0b"]:
            expect ValueError:
              run client.login(invalid, secret)
            expect ValueError:
              run client.login("alice", invalid)
            when compiles(client.user("alice")):
              expect ValueError:
                run client.apop("alice", invalid)
          run client.close()

      test "exact quoting and redacted rejection":
        withServer(secure & commands, port):
          let client = constructor(Loopback, port, useSsl = true, caFile = directory / "trusted.pem")
          run client.connect()
          rejected client.login("a\"b\\c", secret & " \"\\")
          run client.close()

  template imapAuth(constructor: untyped) =
    test astToStr(constructor) & " IDLE uses post-login capabilities and completes over TLS":
      let secure = @[startTls(directory / "valid.pem", directory / "server.key"),
                     reply("* OK [CAPABILITY IMAP4rev1 IDLE] ready\r\n"),
                     expectCommand("A1 LOGIN \"alice\" \"secret\"")]
      withServer(secure & @[reply("A1 OK [CAPABILITY IMAP4rev1 iDlE] welcome\r\n"),
                  expectCommand("A2 EXAMINE INBOX"), reply("A2 OK ready\r\n"),
                  expectCommand("A3 IDLE"), reply("+ listening\r\n"),
                  expectCommand("DONE"), reply("* 1 EXISTS\r\nA3 OK done\r\n"),
                  expectCommand("A4 LOGOUT"), reply("* BYE\r\nA4 OK bye\r\n"),
                  expectTlsShutdown()], port):
        let client = constructor(Loopback, port, useSsl = true, caFile = directory / "trusted.pem")
        run client.connect()
        run client.login("alice", "secret")
        discard run(client.examine("INBOX"))
        var updates: seq[string]
        proc receive(update: string): bool =
          updates.add(update)
          true
        run client.idle(50, receive)
        check updates == @["1 EXISTS"]
        run client.logout()
      withServer(secure & @[reply("A1 OK welcome\r\n"), expectCommand("A2 CAPABILITY"),
                  reply("* CAPABILITY IMAP4rev1\r\nA2 OK done\r\n"),
                  expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n"), expectTlsShutdown()], port):
        let client = constructor(Loopback, port, useSsl = true, caFile = directory / "trusted.pem")
        run client.connect()
        run client.login("alice", "secret")
        expect ImapError:
          run client.idle(50, proc(update: string): bool = true)
        run client.logout()

    authTests(constructor, "* OK [CAPABILITY IMAP4rev1] ready\r\n",
      @[expectCommand("A1 LOGIN \"a\\\"b\\\\c\" \"" & secret & " \\\"\\\\\""),
        reply("A1 NO " & echoed)], @[expectCommand("A1 LOGOUT"), reply("A1 OK bye\r\n")])
    test astToStr(constructor) & " respects LOGINDISABLED":
      withServer([startTls(directory / "valid.pem", directory / "server.key"),
                  reply("* OK ready\r\n"), expectCommand("A1 CAPABILITY"),
                  reply("* CAPABILITY IMAP4rev1 logindisabled\r\nA1 OK done\r\n"),
                  expectCommand("A2 LOGOUT"), reply("A2 OK bye\r\n")], port):
        let client = constructor(Loopback, port, useSsl = true, caFile = directory / "trusted.pem")
        run client.connect()
        rejected client.login("alice", secret)
        run client.close()

  template popAuth(constructor: untyped) =
    authTests(constructor, "+OK ready\r\n",
      @[expectCommand("USER a\"b\\c"), reply("+OK\r\n"),
        expectCommand("PASS " & secret & " \"\\"), reply("-ERR " & echoed)],
      @[expectCommand("QUIT"), reply("+OK bye\r\n")])

  template smtpSecurity(constructor: untyped) =
    suite astToStr(constructor) & " TLS and AUTH":
      let
        ca = directory / "trusted.pem"
        key = directory / "server.key"
        tls = startTls(directory / "valid.pem", key)
        hello = @[reply("220 ready\r\n"), expectCommand("EHLO local")]
        implicit = @[tls] & hello
        negotiation = hello & @[reply("250-host\r\n250-AUTH PLAIN\r\n250 starttls\r\n"),
                                expectCommand("STARTTLS")]
        handshake = negotiation & @[reply("220 proceed\r\n")]
        upgraded = handshake & @[tls, expectCommand("EHLO local")]
        plain = "AUTH PLAIN " & encode("\0alice\0" & secret)
        login = @[expectCommand("AUTH LOGIN"), reply("334 VXNlcm5hbWU6\r\n"),
                  expectCommand(encode("alice")), reply("334 UGFzc3dvcmQ6\r\n"),
                  expectCommand(encode(secret))]

      test "implicit TLS and PLAIN":
        withServer(implicit & @[reply("250-host\r\n250 AUTH LOGIN PLAIN\r\n"),
                   expectCommand(plain), reply("235 welcome\r\n")], port):
          let client = constructor("localhost", port, useSsl = true, caFile = ca)
          defer: client.close()
          check run(client.connect()).code == 220
          check run(client.ehlo("local")).code == 250
          for invalid in ["", "a\0b", "a\rb", "a\nb"]:
            expect ValueError:
              run client.authPlain(invalid, secret)
            expect ValueError:
              run client.authLogin("alice", invalid)
          run client.authPlain("alice", secret)

      test "only post-upgrade EHLO authorizes LOGIN":
        withServer(upgraded & @[reply("250-host\r\n250 auth login\r\n")] &
                   login & @[reply("235 welcome\r\n")], port):
          let client = constructor(Loopback, port, startTls = true, caFile = ca)
          defer: client.close()
          check run(client.connect("local")).code == 220
          check client.capabilities == @["AUTH login"]
          rejected client.authPlain("alice", secret)
          run client.authLogin("alice", secret)

      test "long PLAIN payload waits for the challenge":
        let password = repeat("p", 380)
        withServer(implicit & @[reply("250-host\r\n250 AUTH PLAIN\r\n"),
                   expectCommand("AUTH PLAIN"), reply("334 \r\n"),
                   expectCommand(encode("\0alice\0" & password)), reply("235 ok\r\n")], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          run client.authPlain("alice", password)

      test "LOGIN refusal after username stops before password":
        withServer(implicit & @[reply("250-host\r\n250 AUTH LOGIN\r\n")] &
                   login[0..2] & @[reply("535 denied\r\n"), expectCommand("QUIT"), reply("221 bye\r\n")], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          rejected client.authLogin("alice", secret)
          discard run(client.quit())

      test "server echoes are redacted":
        for usePlain in [true, false]:
          let exchange = if usePlain: @[expectCommand(plain)] else: login
          withServer(implicit & @[reply("250-host\r\n250 AUTH PLAIN LOGIN\r\n")] &
                     exchange & @[reply("535 " & plain & " " & encode(secret) & " " & echoed)], port):
            let client = constructor(Loopback, port, useSsl = true, caFile = ca)
            defer: client.close()
            discard run(client.connect())
            discard run(client.ehlo("local"))
            if usePlain:
              rejected client.authPlain("alice", secret)
            else:
              rejected client.authLogin("alice", secret)

      test "plaintext blocks both mechanisms":
        withServer(hello & @[reply("250-host\r\n250 AUTH PLAIN LOGIN\r\n"), expectDisconnect()], port):
          let client = constructor(Loopback, port)
          defer: client.close()
          discard run(client.connect())
          discard run(client.ehlo("local"))
          expect MailTlsError:
            run client.authPlain("alice", secret)
          expect MailTlsError:
            run client.authLogin("alice", secret)

      test "missing or refused STARTTLS closes before AUTH":
        for script in [hello & @[reply("250-host\r\n250 AUTH PLAIN\r\n")],
                       negotiation & @[reply("454 unavailable\r\n")]]:
          withServer(script & @[expectDisconnect()], port):
            let client = constructor(Loopback, port, startTls = true)
            expect MailTlsError:
              discard run(client.connect("local"))
            expect IncompleteResponseError:
              run client.authPlain("alice", secret)

      test "untrusted issuer and wrong SAN prevent AUTH":
        for upgrade in [false, true]:
          for wrongName in [false, true]:
            let cert = if wrongName: "wrong.pem" else: "valid.pem"
            let roots = if wrongName: ca else: directory / "other.pem"
            let prefix = if upgrade: handshake else: @[]
            withServer(prefix & @[rejectTls(directory / cert, key)], port):
              let client = constructor(Loopback, port, useSsl = not upgrade,
                                       startTls = upgrade, caFile = roots)
              expect MailTlsError:
                discard run(client.connect(if upgrade: "local" else: ""))
              expect IncompleteResponseError:
                run client.authLogin("alice", secret)

      test "handshake is bounded in both modes":
        for upgrade in [false, true]:
          let prefix = if upgrade: handshake else: @[]
          withServer(prefix & @[pauseMs(250), dropConnection()], port):
            let client = constructor(Loopback, port, MailLimits(connectTimeoutMs: 100),
                                     useSsl = not upgrade, startTls = upgrade, caFile = ca)
            expect MailTimeoutError:
              discard run(client.connect(if upgrade: "local" else: ""))

  import std/[atomics, openssl]
  import nim_mail/private/transport
  from std/nativesockets import osInvalidSocket

  when defined(windows):
    from std/winlean import setsockopt, SOL_SOCKET, SO_LINGER, SockLen
    type TLinger {.importc: "struct linger", header: "<winsock2.h>".} = object
      l_onoff, l_linger: cushort
  else:
    from std/posix import setsockopt, SOL_SOCKET, SO_LINGER, SockLen, TLinger

  type ClientEnding = enum notify, bareTcp, resetTcp, extraData, stalled

  proc referenceClient(ending: ClientEnding, observation = expectTlsShutdown(500)) =
    let context = newContext(verifyMode = CVerifyPeer, caFile = directory / "trusted.pem")
    defer: context.destroyContext()
    let socket = newSocket()
    defer:
      if socket.getFd() != osInvalidSocket: socket.close()
    # Own SSL separately so the bare TCP control can bypass std/net.close's alert.
    let tls = SSL_new(context.context)
    doAssert tls != nil
    defer: SSL_free(tls)
    withServer([startTls(directory / "valid.pem", directory / "server.key"),
                reply("!"), observation], port):
      socket.connect(Loopback, port)
      doAssert SSL_set_fd(tls, socket.getFd()) == 1
      doAssert SSL_connect(tls) == 1
      var marker: char
      doAssert SSL_read(tls, addr marker, 1) == 1 and marker == '!'
      case ending
      of notify:
        doAssert SSL_shutdown(tls) >= 0
        doAssert (SSL_get_shutdown(tls) and SSL_SENT_SHUTDOWN) != 0
      of bareTcp: socket.close()
      of resetTcp:
        var linger = TLinger(l_onoff: 1, l_linger: 0)
        doAssert setsockopt(socket.getFd(), SOL_SOCKET, SO_LINGER, addr linger,
                            SockLen(sizeof(linger))) == 0
        socket.close()
      of extraData: doAssert SSL_write(tls, "x", 1) == 1
      of stalled: discard # Socket stays open until the worker joins.

  proc checkShutdownFailure(ending: ClientEnding, expected: string,
                            observation = expectTlsShutdown(500)) =
    try:
      referenceClient(ending, observation)
      fail()
    except IOError as error:
      check error.msg == expected

  template shutdownControls() =
    suite "TLS shutdown observer":
      test "accepts a client close_notify":
        referenceClient(notify)
      test "rejects bare TCP EOF":
        checkShutdownFailure(bareTcp, "Missing TLS close_notify")
      test "rejects extra application bytes":
        checkShutdownFailure(extraData, "Unexpected application data before TLS shutdown")
      test "bounds the wait for a silent client":
        checkShutdownFailure(stalled, "Timed out waiting for TLS close_notify")

    suite "TCP abort observer":
      test "accepts bare EOF and a connection reset":
        referenceClient(bareTcp, expectAbort())
        referenceClient(resetTcp, expectAbort())
      test "rejects a TLS alert and application data":
        for ending in [notify, extraData]:
          checkShutdownFailure(ending, "Unexpected bytes before TCP abort", expectAbort())
      test "bounds the wait for a silent client":
        checkShutdownFailure(stalled, "Timed out waiting for TCP abort", expectAbort(500))

  const bye = "* BYE closing\r\n"

  proc logoutScript(upgrade: bool): seq[Step] =
    let handshake = startTls(directory / "valid.pem", directory / "server.key")
    let greeting = reply("* OK ready\r\n")
    if upgrade:
      return @[greeting, expectCommand("A1 CAPABILITY"),
        reply("* CAPABILITY IMAP4rev1 STARTTLS\r\nA1 OK done\r\n"),
        expectCommand("A2 STARTTLS"), reply("A2 OK proceed\r\n"), handshake,
        expectCommand("A3 CAPABILITY"), reply("* CAPABILITY IMAP4rev1\r\nA3 OK done\r\n"),
        expectCommand("A4 LOGOUT")]
    @[handshake, greeting, expectCommand("A1 LOGOUT")]

  template logoutTests(constructor: untyped) =
    suite "IMAP shutdown " & astToStr(constructor):
      let ca = directory / "trusted.pem"
      for upgrade in [false, true]:
        for explicit in [false, true]:
          test (if upgrade: "STARTTLS " else: "implicit TLS ") &
              (if explicit: "logout then close" else: "close twice"):
            let tag = if upgrade: "A4" else: "A1"
            withServer(logoutScript(upgrade) & @[reply(bye), expectSilence(60),
                reply(tag & " OK logged out\r\n"), expectTlsShutdown()], port):
              let client = constructor(Loopback, port, useSsl = not upgrade,
                                       startTls = upgrade, caFile = ca)
              run client.connect()
              if explicit: run client.logout()
              else: run client.close()
              run client.close()

      test "only the matching tag completes LOGOUT":
        for status in ["NO", "BAD"]:
          withServer(logoutScript(false) & @[reply("A9 OK unrelated\r\n"),
              expectSilence(60), reply("A1 " & status & " rejected\r\n"),
              expectTlsShutdown()], port):
            let client = constructor(Loopback, port, useSsl = true, caFile = ca)
            run client.connect()
            run client.logout()

      test "invalid tagged status closes the stream":
        withServer(logoutScript(false) & @[reply("A1 INVALID\r\n")], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          run client.connect()
          expect ImapError:
            run client.logout()
          expect IncompleteResponseError:
            run client.noop()

      for fragment in [bye, bye & "A1 OK part"]:
        for alert in [false, true]:
          test "truncated reply length " & $fragment.len & " alert=" & $alert:
            for explicit in [false, true]:
              var script = logoutScript(false) & @[reply(fragment)]
              if alert: script.add dropConnection() # std/net.close sends close_notify.
              else: script.add dropWithoutAlert()
              withServer(script, port):
                let client = constructor(Loopback, port, useSsl = true, caFile = ca)
                run client.connect()
                if explicit:
                  expect IncompleteResponseError:
                    run client.logout()
                else: run client.close()
                expect IncompleteResponseError:
                  run client.noop()
                run client.close()

      test "timeout after BYE allows a fresh connection":
        let client = constructor(Loopback, useSsl = true, caFile = ca)
        client.limits.readTimeoutMs = 750
        withServer(logoutScript(false) & @[reply(bye), expectAbort()], port):
          client.port = port
          run client.connect()
          expect MailTimeoutError:
            run client.logout()
          run client.close()
        client.limits = MailLimits()
        withServer([startTls(directory / "valid.pem", directory / "server.key"),
                    reply("* OK ready\r\n"), expectCommand("A2 LOGOUT"),
                    reply(bye & "A2 OK done\r\n"), expectTlsShutdown()], port):
          client.port = port
          run client.connect()
          run client.logout()

      test "complete tagged reply survives immediate TCP close":
        withServer(logoutScript(false) & @[reply(bye & "A1 OK done\r\n"),
                                          dropWithoutAlert()], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          run client.connect()
          run client.logout()
          run client.close()

  proc serverTls(): Step =
    startTls(directory / "valid.pem", directory / "server.key")

  template popQuitTests(constructor: untyped) =
    suite "POP3 shutdown " & astToStr(constructor):
      let ca = directory / "trusted.pem"
      let greeting = reply("+OK ready\r\n")
      let implicit = @[serverTls(), greeting]
      for upgrade in [false, true]:
        for explicit in [false, true]:
          test (if upgrade: "STLS " else: "implicit TLS ") &
              (if explicit: "quit then close" else: "close twice"):
            let opening = if upgrade:
                @[greeting, expectCommand("CAPA"), reply("+OK\r\nSTLS\r\n.\r\n"),
                  expectCommand("STLS"), reply("+OK proceed\r\n"), serverTls()]
              else: implicit
            withServer(opening & @[expectCommand("QUIT"), reply("+OK bye"),
                expectSilence(60), reply("\r\n"), expectTlsShutdown()], port):
              let client = constructor(Loopback, port, useSsl = not upgrade,
                                       startTls = upgrade, caFile = ca)
              run client.connect()
              if explicit: run client.quit()
              else: run client.close()
              run client.close()

      test "login owns the connection until PASS completes":
        withServer(implicit & @[expectCommand("USER alice"), reply("+OK\r\n"),
            expectCommand("PASS secret"), expectSilence(150), reply("+OK\r\n"),
            expectCommand("QUIT"), reply("+OK\r\n"), expectTlsShutdown()], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          run client.connect()
          var rejected = false
          sleepAsync(60).addCallback(proc() {.gcsafe.} =
            try:
              run client.noop()
            except Pop3Error:
              rejected = true)
          run client.login("alice", "secret")
          check rejected
          run client.quit()

      test "cleanup while QUIT is pending sends no second command":
        withServer(implicit & @[expectCommand("QUIT"), expectSilence(60),
                                reply("+OK bye\r\n"), expectTlsShutdown()], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          run client.connect()
          when client is AsyncPop3Client:
            let pending = client.quit()
            expect Pop3Error:
              waitFor client.connect()
            waitFor client.close()
            waitFor pending
          else:
            callSoon(proc() {.gcsafe.} = client.close())
            client.quit()

      test "a complete refusal still ends the session":
        withServer(implicit & @[expectCommand("QUIT"), reply("-ERR refused\r\n"),
                               expectTlsShutdown()], port):
          let client = constructor(Loopback, port, useSsl = true, caFile = ca)
          run client.connect()
          run client.quit()
          expect IncompleteResponseError:
            run client.noop()

      test "failed QUIT after DELE is never retried and permits reconnect":
        let client = constructor(Loopback, useSsl = true, caFile = ca)
        let deleting = implicit & @[expectCommand("DELE 1"), reply("+OK\r\n"),
                                    expectCommand("QUIT")]
        for line in ["", "unknown", "+OKAY", "-ERROR"]:
          for explicit in [true, false]:
            withServer(deleting & @[reply(line & "\r\n"), expectAbort()], port):
              client.port = port
              run client.connect()
              run client.dele(1)
              if explicit:
                expect Pop3Error: run client.quit()
              else:
                run client.close()
              run client.close()
        for line in ["+OK", "-ERR", "+OK bye", "-ERR refused"]:
          withServer(deleting & @[reply(line & "\r\n"), expectTlsShutdown()], port):
            client.port = port
            run client.connect()
            run client.dele(1)
            run client.quit()
            run client.close()
        withServer(deleting & @[reply("+OK part"), dropWithoutAlert()], port):
          client.port = port
          run client.connect()
          run client.dele(1)
          expect IncompleteResponseError:
            run client.quit()
          run client.close()
        client.limits.readTimeoutMs = 750
        withServer(deleting & @[expectAbort()], port):
          client.port = port
          run client.connect()
          run client.dele(1)
          expect MailTimeoutError:
            run client.quit()
          expect IncompleteResponseError:
            run client.noop()
          run client.close()
        client.limits = MailLimits()
        withServer(implicit & @[expectCommand("QUIT"), reply("+OK bye\r\n"),
                               dropWithoutAlert()], port):
          client.port = port
          run client.connect()
          run client.quit()

  template smtpQuitTests(constructor: untyped) =
    suite "SMTP shutdown " & astToStr(constructor):
      let ca = directory / "trusted.pem"
      let greeting = reply("220 ready\r\n")
      let implicit = @[serverTls(), greeting, expectCommand("QUIT")]
      for upgrade in [false, true]:
        test (if upgrade: "STARTTLS" else: "implicit TLS") & " multiline QUIT":
          let opening = if upgrade:
              @[greeting, expectCommand("EHLO local"), reply("250-local\r\n250 STARTTLS\r\n"),
                expectCommand("STARTTLS"), reply("220 proceed\r\n"), serverTls(),
                expectCommand("EHLO local"), reply("250-local\r\n250 SIZE 100\r\n"),
                expectCommand("QUIT")]
            else: implicit
          withServer(opening & @[reply("221-first\r\n"), expectSilence(60),
                                reply("221 bye\r\n"), expectTlsShutdown()], port):
            let client = constructor(Loopback, port, useSsl = not upgrade,
                                     startTls = upgrade, caFile = ca)
            defer: client.close()
            check run(client.connect(if upgrade: "local" else: "")).code == 220
            let response = run(client.quit())
            check response.code == 221
            check response.lines == @["first", "bye"]
            check client.capabilities.len == 0

      test "refusals preserve the reply and 421 closes immediately":
        for code in [450, 550, 421]:
          var script = implicit & @[reply($code & " refused\r\n")]
          if code != 421: script.add expectTlsShutdown()
          withServer(script, port):
            let client = constructor(Loopback, port, useSsl = true, caFile = ca)
            discard run(client.connect())
            check run(client.quit()).code == code
            expect IncompleteResponseError:
              discard run(client.ehlo("local"))

      test "partial and missing replies allow reconnect and immediate peer close":
        let client = constructor(Loopback, useSsl = true, caFile = ca)
        withServer(implicit & @[reply("221-first\r\n221 part"), dropWithoutAlert()], port):
          client.port = port
          discard run(client.connect())
          expect IncompleteResponseError:
            discard run(client.quit())
        client.limits.readTimeoutMs = 750
        withServer(implicit & @[expectAbort()], port):
          client.port = port
          discard run(client.connect())
          expect MailTimeoutError:
            discard run(client.quit())
          expect IncompleteResponseError:
            discard run(client.ehlo("local"))
        client.limits = MailLimits()
        withServer(implicit & @[reply("221 bye\r\n"), dropWithoutAlert()], port):
          client.port = port
          discard run(client.connect())
          check run(client.quit()).code == 221

  when defined(futureLogging):
    import std/[asyncfutures, tables]

  proc checkDispatcherIdle() =
    # withTimeout can leave inactive timers queued until their expiry.
    # Nim 2.0 drain subtracts cumulative elapsed time on every iteration.
    let deadline = getMonoTime() + initDuration(seconds = 2)
    while hasPendingOperations() and getMonoTime() < deadline:
      poll(25)
    check not hasPendingOperations()
    when defined(futureLogging):
      for info, count in getFuturesInProgress():
        checkpoint info.fromProc
        check count == 0

  template lifetimeTests(constructor: untyped) =
    suite "TLS lifetime " & astToStr(constructor):
      test "repeated normal shutdown, abort and reconnect leave the dispatcher idle":
        let client = constructor(Loopback, useSsl = true, caFile = directory / "trusted.pem",
          limits = MailLimits(connectTimeoutMs: 1000, readTimeoutMs: 1000))
        let opening = @[serverTls(), reply("+OK ready\r\n"), expectCommand("QUIT")]
        for cycle in 1..3:
          withServer(opening & @[reply("+OK bye\r\n"), expectTlsShutdown()], port):
            client.port = port
            run client.connect()
            run client.quit()
            run client.close()
          withServer(opening & @[reply("+OK partial"), dropWithoutAlert()], port):
            client.port = port
            run client.connect()
            expect IncompleteResponseError:
              run client.quit()
            run client.close()
          check activeDescriptors() == 0
        checkDispatcherIdle()

      test "oversized and truncated messages abort without QUIT":
        let client = constructor(Loopback, useSsl = true, caFile = directory / "trusted.pem",
          limits = MailLimits(connectTimeoutMs: 1000, readTimeoutMs: 1000, maxMessageBytes: 4))
        let opening = @[serverTls(), reply("+OK ready\r\n"), expectCommand("RETR 1")]
        let baseline = activeDescriptors()
        withServer(opening & @[reply("+OK " & echoed & body & "\r\n"), expectAbort()], port):
          client.port = port
          run client.connect()
          try:
            discard run(client.retr(1))
            fail()
          except MessageTooLargeError as error:
            check body notin error.msg
            check secret notin error.msg
          run client.close()
        check activeDescriptors() == baseline
        withServer(opening & @[reply("+OK " & echoed & "ab"), dropWithoutAlert()], port):
          client.port = port
          run client.connect()
          try:
            discard run(client.retr(1))
            fail()
          except IncompleteResponseError as error:
            check body notin error.msg
            check secret notin error.msg
          run client.close()
        check activeDescriptors() == baseline

  when defined(linux): include shutdown_writes

  template idleLifetime(constructor: untyped) =
    suite "TLS IDLE lifetime " & astToStr(constructor):
      let opening = @[serverTls(), reply("* PREAUTH [CAPABILITY IMAP4rev1 IDLE] ready\r\n"),
                      expectCommand("A1 IDLE"), reply("+ listening\r\n")]
      template newListener(serverPort: Port): untyped =
        constructor(Loopback, serverPort, useSsl = true, caFile = directory / "trusted.pem",
          limits = MailLimits(connectTimeoutMs: 1000, readTimeoutMs: 1000))

      test "expiry inside FETCH and early stop both drain queued updates":
        withServer(opening & @[reply("* 3 FETCH (BODY[] {7}\r\nA1 "),
                    expectCommand("DONE"), reply("OK\r\n UID 9)\r\nA1 OK done\r\n"),
                    expectCommand("A2 IDLE"), reply("+ ready\r\n* 2 EXISTS\r\n"),
                    expectCommand("DONE"), reply("* 1 EXPUNGE\r\nA2 OK done\r\n"),
                    expectCommand("A3 LOGOUT"), reply("A3 OK bye\r\n"), expectTlsShutdown()], port):
          let client = newListener(port)
          run client.connect()
          var updates: seq[string]
          proc receive(update: string): bool =
            updates.add(update)
            update != "2 EXISTS"
          run client.idle(90, receive)
          run client.idle(2000, receive)
          check updates == @["3 FETCH (BODY[] {7}\r\nA1 OK\r\n UID 9)", "2 EXISTS", "1 EXPUNGE"]
          run client.logout()
        check activeDescriptors() == 0

      when defined(linux):
        test "failed timed DONE settles the partial reader before returning":
          withServer(opening & @[reply("* 1 EXISTS\r\n* 2 FETCH (BODY[] {7}\r\nabc"),
                      expectAbort()], port):
            let client = newListener(port)
            run client.connect()
            proc armFailure(update: string): bool =
              armSend(brokenPipe.cint)
              true
            defer: armSend(0)
            expect IncompleteResponseError: run client.idle(90, armFailure)
            check sendCalls() == 1
            check activeDescriptors() == 0
            when defined(futureLogging):
              for info, count in getFuturesInProgress():
                if info.fromProc == "readResponseLine": check count == 0
            run client.close()

  try:
    certificates()
    when defined(linux): shutdownWrites()
    idleLifetime(newImapClient)
    idleLifetime(newAsyncImapClient)
    test "TLS IDLE releases all dispatcher futures":
      checkDispatcherIdle()
    lifetimeTests(newPop3Client)
    lifetimeTests(newAsyncPop3Client)
    popQuitTests(newPop3Client)
    popQuitTests(newAsyncPop3Client)
    smtpQuitTests(newSmtpClient)
    smtpQuitTests(newAsyncSmtpClient)
    logoutTests(newImapClient)
    logoutTests(newAsyncImapClient)
    shutdownControls()
    suite "MailStream shutdown":
      for serverFirst in [false, true]:
        test (if serverFirst: "server sends first" else: "client sends first"):
          var sent: Atomic[bool]
          var script = @[startTls(directory / "valid.pem", directory / "server.key"),
                         reply("done\r\n")]
          if serverFirst: script.add sendTlsShutdown(sent)
          script.add expectTlsShutdown()
          withServer(script, port):
            let stream = newMailStream(MailLimits())
            defer: stream.close()
            waitFor stream.open(Loopback, port, true, directory / "trusted.pem")
            check waitFor(stream.readLine()) == "done"
            if serverFirst:
              for attempt in 1..100:
                if sent.load(): break
                sleep(10)
              require sent.load()
            let pending = stream.shutdown()
            check not stream.isOpen
            let repeated = stream.shutdown()
            check repeated == pending
            check stream.send("extra").failed
            check stream.readLine().failed
            stream.close()
            waitFor pending
            waitFor repeated
            waitFor stream.shutdown()
      test "plaintext closes directly and rejects buffered reads and new writes":
        withServer([reply("done\r\nextra\r\n"), expectDisconnect()], port):
          let stream = newMailStream(MailLimits())
          defer: stream.close()
          waitFor stream.open(Loopback, port, false, "")
          check waitFor(stream.readLine()) == "done"
          waitFor stream.shutdown()
          expect IncompleteResponseError:
            discard waitFor stream.readLine()
          expect IncompleteResponseError:
            discard waitFor stream.readBytes(1)
          expect IncompleteResponseError:
            waitFor stream.send("extra")

    let logPath = directory / "client.log"
    let logger = newFileLogger(logPath)
    defer: logger.file.close()
    addHandler(logger)
    smtpSecurity(newSmtpClient)
    smtpSecurity(newAsyncSmtpClient)
    imapAuth(newImapClient)
    imapAuth(newAsyncImapClient)
    popAuth(newPop3Client)
    popAuth(newAsyncPop3Client)
    imapUpgrade(newImapClient)
    imapUpgrade(newAsyncImapClient)
    popUpgrade(newPop3Client)
    popUpgrade(newAsyncPop3Client)
    tlsTests(newImapClient, "* OK ready\r\n")
    tlsTests(newAsyncImapClient, "* OK ready\r\n")
    tlsTests(newPop3Client, "+OK ready\r\n")
    tlsTests(newAsyncPop3Client, "+OK ready\r\n")
    test "client logs omit passwords and message content":
      logger.file.flushFile()
      let output = readFile(logPath)
      check secret notin output
      check body notin output
      check encode(secret) notin output
      check encode("\0alice\0" & secret) notin output
  finally:
    removeDir(directory)
else:
  template unavailable(constructor: untyped) =
    test astToStr(constructor) & " refuses TLS before opening TCP":
      for implicit in [true, false]:
        let client = constructor("127.0.0.1", Port(0), useSsl = implicit, startTls = not implicit)
        expect MailTlsError:
          when client is SmtpClient | AsyncSmtpClient:
            discard run(client.connect("local"))
          else:
            run client.connect()
  unavailable(newSmtpClient)
  unavailable(newAsyncSmtpClient)
  unavailable(newImapClient)
  unavailable(newAsyncImapClient)
  unavailable(newPop3Client)
  unavailable(newAsyncPop3Client)
