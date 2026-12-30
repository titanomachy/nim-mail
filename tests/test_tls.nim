import std/[asyncdispatch, net, unittest]
import nim_mail

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

when defined(ssl) and not defined(nimDisableCertificateValidation):
  import std/[os, osproc, tempfiles]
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

  try:
    certificates()
    tlsTests(newImapClient, "* OK ready\r\n")
    tlsTests(newAsyncImapClient, "* OK ready\r\n")
    tlsTests(newPop3Client, "+OK ready\r\n")
    tlsTests(newAsyncPop3Client, "+OK ready\r\n")
  finally:
    removeDir(directory)
else:
  template unavailable(constructor: untyped) =
    test astToStr(constructor) & " refuses TLS before opening TCP":
      let client = constructor("127.0.0.1", Port(0), useSsl = true)
      expect MailTlsError:
        run client.connect()
  unavailable(newImapClient)
  unavailable(newAsyncImapClient)
  unavailable(newPop3Client)
  unavailable(newAsyncPop3Client)
