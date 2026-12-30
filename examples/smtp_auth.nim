## Compile with nim c -d:ssl --outdir:build examples/smtp_auth.nim
## Run build/smtp_auth HOST CLIENT_DOMAIN USER plain|login [CA.pem]
import std/[net, os, terminal]
import nim_mail/smtp

if paramCount() notin 4..5 or paramStr(4) notin ["plain", "login"]:
  quit("Usage: smtp_auth HOST CLIENT_DOMAIN USER plain|login [CA.pem]", QuitFailure)

let
  caFile = if paramCount() == 5: paramStr(5) else: ""
  client = newSmtpClient(paramStr(1), Port(587), startTls = true, caFile = caFile)
  password = readPasswordFromStdin()

try:
  defer: client.close()
  if client.connect(paramStr(2)).code != 220:
    raise newException(SmtpError, "SMTP greeting refused")
  if paramStr(4) == "plain":
    client.authPlain(paramStr(3), password)
  else:
    client.authLogin(paramStr(3), password)
  echo "Signed in over verified STARTTLS"
  discard client.quit()
except AuthenticationError:
  quit("Authentication unavailable or refused", QuitFailure)
except MailTlsError:
  quit("Could not establish verified TLS", QuitFailure)
