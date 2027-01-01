## Compile with nim c -d:ssl --outdir:build examples/verified_tls.nim
## Run build/verified_tls HOST [CA.pem] against a server offering both protocols.
import std/[asyncdispatch, net, os]
import nim_mail

if paramCount() notin 1..2:
  quit("Usage: verified_tls HOST [CA.pem]", QuitFailure)

let
  host = paramStr(1)
  caFile = if paramCount() == 2: paramStr(2) else: ""

proc checkImap() =
  let client = newImapClient(host, Port(993), useSsl = true, caFile = caFile)
  client.connect()
  defer: client.close()
  echo "IMAP greeting received over verified TLS"
  client.logout()
  # Only the peer can confirm receipt of our TLS close_notify.
  echo "IMAP LOGOUT reply received"

proc checkPop3() {.async.} =
  let client = newAsyncPop3Client(host, Port(995), useSsl = true, caFile = caFile)
  await client.connect()
  echo "POP3 greeting received over verified TLS"
  await client.close()

checkImap()
waitFor checkPop3()
