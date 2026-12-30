# Package
version       = "0.1.0"
author        = "akvilary"
description   = "Synchronous and asynchronous IMAP, POP3 and SMTP clients for Nim"
license       = "MIT"
srcDir        = "src"

# Dependencies
requires "nim >= 2.0.0"

proc runSuite(name: string) =
  exec "nim c -r -d:ssl --outdir:build tests/test_" & name & ".nim"

proc runIntegration() =
  runSuite("smtp")
  runSuite("local")
  runSuite("tls")
  exec "nim c -r --outdir:build tests/test_tls.nim"
  exec "nim c -r -d:ssl -d:nimDisableCertificateValidation --outdir:build tests/test_tls.nim"

task integration, "Run local IMAP, POP3 and SMTP integration tests":
  runIntegration()

task test, "Run parser, limits and local integration tests":
  for entry in ["", "-d:imapOnly", "-d:pop3Only", "-d:smtpOnly"]:
    exec "nim c -r --noNimblePath --outdir:build " & entry & " tests/test_imports.nim"
  runSuite("pop3_parse")
  runSuite("imap_parse")
  runSuite("limits")
  runIntegration()
