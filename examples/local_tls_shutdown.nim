## Run with nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
## Repository-only example of the private transport and strict server check.
import std/[asyncdispatch, os, osproc, tempfiles]
import nim_mail/[types, private/transport]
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

main()
