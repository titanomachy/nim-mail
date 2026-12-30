import std/[asyncdispatch, net, unittest]
import nim_mail

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

when defined(ssl) and not defined(nimDisableCertificateValidation):
  import std/[logging, os, osproc, strutils, tempfiles]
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
                        ("wrong", "DNS:elsewhere.invalid,IP:127.0.0.2")].items:
      writeFile(directory / "extensions", "subjectAltName=" & names & "\n")
      generate("x509 -req -in server.csr -CA trusted.pem -CAkey trusted.key " &
        "-CAcreateserial -extfile extensions -out " & name & ".pem")

  template tlsTests(constructor, greeting: untyped) =
    suite astToStr(constructor):
      test "private CA and matching DNS or IP SAN":
        for host in ["localhost", Loopback]:
          withServer([startTls(directory / "valid.pem", directory / "server.key"),
                      reply(greeting), dropConnection()], port):
            let client = constructor(host, port, useSsl = true, caFile = directory / "trusted.pem")
            run client.connect()
            run client.close()

      test "system trust and a different private CA reject the local issuer":
        for ca in ["", directory / "other.pem"]:
          withServer([rejectTls(directory / "valid.pem", directory / "server.key")], port):
            let client = constructor(Loopback, port, useSsl = true, caFile = ca)
            expect MailTlsError:
              run client.connect()
            expect IncompleteResponseError:
              run client.login("test-user", "test-secret")

      test "reject mismatched SAN even when common name matches":
        for host in ["localhost", Loopback]:
          withServer([rejectTls(directory / "wrong.pem", directory / "server.key")], port):
            let client = constructor(host, port, useSsl = true, caFile = directory / "trusted.pem")
            expect MailTlsError:
              run client.connect()
            expect IncompleteResponseError:
              run client.login("test-user", "test-secret")

      test "stalled handshake consumes connect or session budget":
        for limits in [MailLimits(connectTimeoutMs: 100), MailLimits(sessionTimeoutMs: 100)]:
          withServer([pauseMs(300), dropConnection()], port):
            let client = constructor(Loopback, port, true, limits, directory / "trusted.pem")
            when typeof(client.connect()) is Future:
              let pending = client.connect()
              expect IncompleteResponseError:
                waitFor client.login("test-user", "test-secret")
              expect MailTimeoutError:
                waitFor pending
            else:
              expect MailTimeoutError:
                client.connect()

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

  try:
    certificates()
    let logPath = directory / "client.log"
    let logger = newFileLogger(logPath)
    defer: logger.file.close()
    addHandler(logger)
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
  finally:
    removeDir(directory)
else:
  template unavailable(constructor: untyped) =
    test astToStr(constructor) & " refuses TLS before opening TCP":
      for implicit in [true, false]:
        let client = constructor("127.0.0.1", Port(0), useSsl = implicit, startTls = not implicit)
        expect MailTlsError:
          run client.connect()
  unavailable(newImapClient)
  unavailable(newAsyncImapClient)
  unavailable(newPop3Client)
  unavailable(newAsyncPop3Client)
