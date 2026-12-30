# Changelog

## Unreleased

### Category 01 — Local test servers and parser baseline

- Confirmed the baseline on Linux with Nim 2.4.4 and `-d:ssl`. All 27 IMAP
  and 21 POP3 parser tests passed, matching the expected 48.
- Added a scripted loopback server with command checks, split replies,
  delays, disconnects and automatic cleanup.
- Covered split greetings and disconnects before greetings for synchronous
  and asynchronous IMAP and POP3 clients. Added a local greeting example.
- Added `nimble integration` and included the local suite in `nimble test`
  alongside both parser suites.
