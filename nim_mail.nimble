# Package
version       = "0.1.0"
author        = "akvilary"
description   = "IMAP and POP3 client library for Nim"
license       = "MIT"
srcDir        = "src"

# Dependencies
requires "nim >= 2.0.0"

proc runSuite(name: string) =
  exec "nim c -r -d:ssl --outdir:build tests/test_" & name & ".nim"

task integration, "Run local IMAP and POP3 integration tests":
  runSuite("local")

task test, "Run parser, limits and local integration tests":
  runSuite("pop3_parse")
  runSuite("imap_parse")
  runSuite("limits")
  runSuite("local")
