## Run with nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
## Repository-only example of mail protocol and transport shutdown on loopback.
import std/[asyncdispatch, atomics, os, osproc, tempfiles]
import nim_mail/[imap, pop3, smtp, private/transport]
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

  # An incomplete QUIT leaves the client disconnected. Reuse it only after
  # connecting again. Never replay a previous session's deletions.
  let pop = newPop3Client(Loopback, useSsl = true, caFile = cert)
  withServer([startTls(cert, key), reply("+OK ready\r\n"),
              expectCommand("QUIT"), reply("+OK part"), dropWithoutAlert()], port):
    pop.port = port
    pop.connect()
    defer: pop.close()
    try:
      pop.quit()
      raise newException(IOError, "Expected an interrupted QUIT")
    except IncompleteResponseError:
      # The deferred close cannot repeat QUIT on this disconnected client.
      echo "POP3 QUIT interrupted, reconnecting"

  withServer([startTls(cert, key), reply("+OK ready\r\n"),
              expectCommand("QUIT"), reply("+OK bye\r\n"), expectTlsShutdown()], port):
    pop.port = port
    pop.connect()
    defer: pop.close()
    pop.quit()
  echo "Loopback server received close_notify after POP3 QUIT"

  withServer([startTls(cert, key), reply("220 ready\r\n"), expectAbort()], port):
    let client = newAsyncSmtpClient(Loopback, port, useSsl = true, caFile = cert)
    defer: client.close() # No await and no QUIT on local abort.
    discard waitFor client.connect()
  echo "SMTP close disconnected without QUIT"

  # The SMTP server sends its alert before reading the client alert.
  var sent: Atomic[bool]
  withServer([startTls(cert, key), reply("220 ready\r\n"),
              expectCommand("QUIT"), reply("221 bye\r\n"),
              sendTlsShutdown(sent), expectTlsShutdown()], port):
    let client = newAsyncSmtpClient(Loopback, port, useSsl = true, caFile = cert)
    defer: client.close() # Local cleanup only, even for the async client.
    if (waitFor client.connect()).code != 220:
      raise newException(IOError, "Unexpected SMTP greeting")
    if (waitFor client.quit()).code != 221:
      raise newException(IOError, "Unexpected SMTP QUIT reply")
  doAssert sent.load()
  echo "SMTP server sent and received close_notify after QUIT"

main()
