# Changelog

## Unreleased

### Review fixes

- Prevented overlapping SMTP commands from corrupting DATA. Both client
  variants reject reentrant operations with `SmtpError`.
- Required a successful EHLO before MAIL and reset abandoned SMTP
  transactions before reuse. Rejected invalid UTF-8 scalar values in
  headers and addresses while preserving 8-bit body bytes.
- Matched IMAP response keywords case-insensitively and validated UIDs
  and UIDVALIDITY. Missing UID SEARCH results now raise `ImapError`.
- Preserved braces in IMAP status text, decoded quoted FETCH escapes and
  enforced message limits during reads. Rejected incomplete FETCH lists
  and duplicate attributes.
- Added regression tests and an optional GreenMail round trip over verified
  SMTPS, IMAPS and POP3S for both the blocking and async clients.

### Category 13 — Acceptance tests and usage examples

- Added blocking and async checks for independent message limits and fixed
  session deadlines across IMAP, POP3 and SMTP connections.
- Updated the local UID and envelope examples to set explicit limits and
  show what happens when the final SMTP acknowledgment is lost.
- Documented the tested toolchain, local suite and optional MIME checks.
  Updated sign-in examples to prompt for credentials and included SMTP in
  the package description.

### Category 12 — Optional MIME reading and composition

- Added an OpenParser example that decodes an IMAP message and sends UTF-8
  text, a standalone dot line and a binary attachment over local SMTP.
- Added optional blocking and async tests that parse the captured DATA bytes
  and check the decoded text and attachment.
- Added independent import tests for the package and each protocol with
  Nimble package lookup disabled.

### Category 11 — SMTP message transfer and uncertain outcomes

- Both clients negotiate 8BITMIME and SMTPUTF8 before MAIL and reject
  unsupported messages locally.
- Added one-shot `sendData()` with CRLF normalization, dot-stuffing and
  per-recipient outcomes that preserve earlier refusals.
- Extended the loopback example and tests to check received bytes, DATA
  refusals, private content handling and missing acknowledgments without retries.

### Category 10 — SMTP envelope and recipients

- Added `beginEnvelope` for both clients with separate message bytes,
  return path (including the null path) and explicit recipients.
- Preserved ordered RCPT replies and enhanced codes, classified temporary
  and permanent refusals and limited pending transfers to accepted recipients.
- Added a loopback example and command-order tests covering mixed replies,
  sender and recipient refusals, invalid paths and session shutdown.

### Category 09 — SMTP TLS and authentication

- Added implicit TLS and mandatory STARTTLS for both SMTP clients with
  shared trust, identity and deadline checks. Only the new EHLO after
  STARTTLS supplies capabilities.
- Added AUTH PLAIN and LOGIN over verified TLS, a sign-in example and
  loopback tests for refusals, credential redaction, failed upgrades,
  invalid certificates and stalled handshakes.

### Category 08 — SMTP module and server replies

- Added standalone and umbrella imports for blocking and async SMTP clients
  using shared mail deadlines and errors without new dependencies.
- Added plaintext greetings, EHLO capability discovery and QUIT with
  structured single-line and multiline replies, including enhanced codes.
- Added a loopback example and tests for split replies, refusals, malformed
  or conflicting codes, interrupted replies and read timeouts.

### Category 07 — Read-only IMAP synchronization

- Added synchronous and asynchronous `examineUids` and `uidSource` to list
  all UIDs with UIDVALIDITY and fetch source without setting `\Seen`.
  Callers can distinguish vanished messages, empty bodies and wrong UIDs.
- Added a loopback example and tests for UID reuse after reopening, empty
  folders, gaps, concurrent flag changes and preservation of all flags.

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
