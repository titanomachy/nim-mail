## Compile with nim c -d:ssl --outdir:build examples/secure_login.nim
## Run build/secure_login imap|pop3 HOST USER [CA.pem] from a terminal.
import std/[asyncdispatch, os, terminal]
import nim_mail

if paramCount() notin 3..4 or paramStr(1) notin ["imap", "pop3"]:
  quit("Usage: secure_login imap|pop3 HOST USER [CA.pem]", QuitFailure)

let
  host = paramStr(2)
  username = paramStr(3)
  caFile = if paramCount() == 4: paramStr(4) else: ""
  password = readPasswordFromStdin()

try:
  if paramStr(1) == "imap":
    let client = newImapClient(host, startTls = true, caFile = caFile)
    client.connect()
    defer: client.close()
    client.login(username, password)
  else:
    let client = newAsyncPop3Client(host, startTls = true, caFile = caFile)
    waitFor client.connect()
    defer: waitFor client.close()
    waitFor client.login(username, password)
  echo "Signed in over verified TLS"
except AuthenticationError:
  quit("Server refused sign-in", QuitFailure)
except MailTlsError:
  quit("Could not establish verified TLS", QuitFailure)
