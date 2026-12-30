# Changelog

## Unreleased

### Category 06 — Byte-exact IMAP FETCH literals

- Fixed empty `FetchResult.body` values for messages fetched with `BODY.PEEK[]`.
  Raw FETCH entries retain literal lengths and CRLF across split reads.
- Added a 32-byte loopback example and synchronous and asynchronous tests
  for multipart source, empty literals, interrupted downloads and missing
  tagged completion.

### Category 05 — Secure IMAP and POP3 sign-in

- Added required IMAP STARTTLS and POP3 STLS with capability checks,
  certificate verification and no plaintext fallback.
- All authentication methods now require verified TLS. IMAP honors
  LOGINDISABLED and quotes LOGIN credentials. POP3 validates arguments
  before transmission.
- Removed server text from protocol and authentication errors. Added
  loopback tests for upgrades, rejection and redaction, plus a sign-in example.

### Category 04 — Verified implicit TLS for IMAP and POP3

- Both APIs check certificate chains and DNS or IP subject alternative names
  using system roots or a per-connection PEM `caFile`.
- Included the handshake in the connection and session deadlines. Requested
  TLS fails before authentication when verification is unavailable or fails.
- Added local certificate and trust isolation tests, builds without verified
  TLS support and a credential-free greeting example.

### Category 03 — Bounded IMAP and POP3 connections

- Enforced connection, greeting, read, write and session timeouts for both
  APIs. Timeouts and incomplete responses close the connection.
- Rejected malformed, overflowing and oversized IMAP literal lengths before
  reading the literal. Bounded POP3 RETR and TOP and detected missing dot lines.
- Added a local example and loopback tests for the 1 MiB boundary, oversized
  announcements without data, stalled greetings and slow replies.

### Category 02 — Configurable limits and typed errors

- Added optional connection, read, session and message limits to all four
  constructors while preserving existing calls.
- Added monotonic session timing and a simulated read example.
- Added TLS, timeout, message size and incomplete response errors alongside
  `AuthenticationError` under `MailError`.
- Included boundary, repeated read and exception hierarchy tests in `nimble test`.

### Category 01 — Local test servers and parser baseline

- Confirmed the baseline on Linux with Nim 2.4.4 and `-d:ssl`. All 27 IMAP
  and 21 POP3 parser tests passed, matching the expected 48.
- Added a scripted loopback server with command checks, split replies,
  delays, disconnects and automatic cleanup.
- Covered split greetings and disconnects before greetings for synchronous
  and asynchronous IMAP and POP3 clients. Added a local greeting example.
- Added `nimble integration` and included the local suite in `nimble test`
  alongside both parser suites.
