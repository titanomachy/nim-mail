import std/os

# Package
version       = "0.0.1"
author        = "titanomachy"
description   = "Synchronous and asynchronous IMAP, POP3 and SMTP clients for Nim"
license       = "MIT"
srcDir        = "src"

# Dependencies
requires "nim >= 2.0.0"

proc runSuite(name: string, flags = "-d:ssl", variant = "") =
  var options = flags
  let cache = getEnv("NIM_MAIL_COVERAGE_DIR")
  if cache.len > 0:
    # Each build variant needs its own GCC counters.
    options.add " --cc:gcc --debugger:native --passC:--coverage --passL:--coverage"
    options.add " --nimcache:" & quoteShell(cache / (name & variant))
  exec "nim c -r --outdir:build " & options & " tests/test_" & name & ".nim"

proc runIntegration() =
  runSuite("transport")
  runSuite("smtp")
  runSuite("local")
  runSuite("idle")
  runSuite("tls")
  runSuite("tls", "", "_plain")
  runSuite("tls", "-d:ssl -d:nimDisableCertificateValidation", "_unverified")

task integration, "Run local IMAP, POP3 and SMTP integration tests":
  runIntegration()

task test, "Check public async APIs and run parser, limits and local integration tests":
  # Compile each entry point to catch errors deferred until code generation.
  runSuite("imports", "--noNimblePath")
  for entry in ["imapOnly", "pop3Only", "smtpOnly"]:
    runSuite("imports", "--noNimblePath -d:" & entry, "_" & entry)
  runSuite("pop3_parse")
  runSuite("imap_parse")
  runSuite("limits")
  runIntegration()

task docs, "Build the API reference in build/pages":
  exec "nim doc --project --index:on -d:ssl --outdir:build/pages src/nim_mail.nim"
  exec "nim e scripts/docs.nims"
