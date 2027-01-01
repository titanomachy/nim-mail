## Run with nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
## Repository-only example of IMAP and transport shutdown on loopback.
import std/[asyncdispatch, os, osproc, tempfiles]
import nim_mail/[imap, private/transport]
import ../tests/local_server

proc main() =
  let directory = createTempDir("nim-mail-", "")
  defer: removeDir(directory)
  let cert = directory / "server.pem"
  let key = directory / "server.key"
  let (_, status) = execCmdEx(
    "openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 " &
    "-nodes -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 " &
    "-keyout server.key -out server.pem", workingDir = directory)
  if status != 0: quit("Cannot create loopback certificate", QuitFailure)

  withServer([startTls(cert, key), reply("done\r\n"), expectTlsShutdown()], port):
    let stream = newMailStream(MailLimits(), Loopback)
    defer: stream.close() # Abort on an incomplete or unexpected reply.
    waitFor stream.open(Loopback, port, true, cert)
    if waitFor(stream.readLine()) != "done":
      raise newException(IOError, "Unexpected final reply")
    waitFor stream.shutdown()
  echo "Loopback server received close_notify"

  withServer([startTls(cert, key), reply("* OK ready\r\n"),
              expectCommand("A1 LOGOUT"), reply("* BYE closing\r\n"),
              reply("A1 OK logged out\r\n"), expectTlsShutdown()], port):
    let client = newAsyncImapClient(Loopback, port, useSsl = true, caFile = cert)
    waitFor client.connect()
    defer: waitFor client.close() # Safe after an explicit logout.
    waitFor client.logout()
  echo "Loopback server received close_notify after IMAP LOGOUT"

main()
