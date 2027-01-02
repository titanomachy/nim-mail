# Changelog

## [0.0.2](https://github.com/titanomachy/nim-mail/releases/tag/v0.0.2) – 2027-01-02

- Both IMAP clients support [`examine("INBOX", requireSyncStatus = true)`](docs/imap.md#read-only-synchronization).
  This raises `ImapError` unless the server reports at least one EXISTS count
  and exactly one UIDVALIDITY. An explicit `0 EXISTS` is valid. If the server sends
  several counts, the last one wins. Existing calls keep their default behavior.

## [0.0.1](https://github.com/titanomachy/nim-mail/releases/tag/v0.0.1) – 2027-01-02

This first release provides blocking and async clients for IMAP, POP3 and
SMTP. All three use the Nim standard library and require Nim 2.0.0 or newer.

### Highlights

- [IMAP](docs/imap.md) supports read-only UID synchronization, fetching
  messages without marking them as read and live mailbox updates with IDLE.
- [POP3](docs/pop3.md) lets you track downloads by unique ID, retrieve
  raw messages and manage pending deletions.
- [SMTP](docs/smtp.md) reports acceptance for each recipient and flags
  uncertain delivery when the server's final acknowledgment is missing.
- Sign-in requires [verified TLS](docs/connections.md). Install OpenSSL
  and compile with `-d:ssl` for implicit TLS or a required upgrade.

See the [quick start](README.md#quick-start) or try the
[local inbox demo](README.md#try-it-without-an-account) without a mail account.

### Release verification

- Fixed timing races in the SMTP and IMAP IDLE loopback tests, including
  the IDLE failure on macOS.
- Checked all public async client overloads through aggregate and standalone
  imports, including sequence arguments for STATUS and APPEND, default APPEND
  flags and the SMTP upgrade identity. Verified returned flags in the STORE example.
- Added parser, limits, SMTP and IDLE regressions to macOS and Windows CI.
- Verified all 11 review fixes and independent TLS shutdown on Linux with
  Nim 2.0.0 and 2.4.4. Checked the API reference, OpenParser MIME round trips
  and GreenMail delivery and post-IDLE reuse with Nim 2.4.4.

### IMAP IDLE deadlines

- Raise `MailTimeoutError` when a scheduled read or write has less than
  one millisecond left. Sending `DONE` preserves the original read deadline.
- Test both clients over plaintext and verified TLS for timeout cleanup,
  a single timed `DONE` and reconnect. Cover the 1 ms read limit separately.

### IMAP greetings, search results and mailbox counters

- Close invalid greetings before capability negotiation. Accept complete
  OK and PREAUTH tokens regardless of case.
- Raise `ImapError` for missing SEARCH results and invalid STATUS counts.
  Explicit empty results and zero counts remain valid.
- Read numbered EXISTS and RECENT updates separately from OK text so
  EXAMINE retains UIDVALIDITY. Cover both clients with loopback tests and
  update the local greeting and UID synchronization examples.

### IMAP LIST and LSUB literal mailbox names

- Preserve spaces, quotes and backslashes in literal names on both clients.
  Quoted names still decode escapes.
- Cover split and empty literals, truncation, size limits and subsequent
  commands with parser and loopback tests. Show the returned names in
  `examples/local_mailboxes.nim`.

### SMTP envelope replacement and headerless messages

- Cancel pending DATA when a replacement starts, even if local validation
  fails. Defer RSET until the next valid envelope and preserve active work
  when a competing call is rejected.
- Treat all paragraphs after a leading blank line as body bytes. With ASCII
  paths, 8-bit content needs only 8BITMIME.
- Cover both clients with loopback tests and demonstrate replacement after
  an invalid recipient in `examples/local_envelope.nim`.

### POP3 sign-off after deletion

- Reject blank and malformed QUIT replies with a redacted `Pop3Error`.
  Preserve timeout and EOF errors. Both `+OK` and `-ERR` still trigger
  bounded TLS shutdown and return no status.
- Test both clients after DELE, including cleanup without a second QUIT
  and reconnects. Show how to verify deletion by UID in the POP3 guide
  and `examples/local_tls_shutdown.nim`.

### Exclusive POP3 operations

- Reject overlapping calls with `Pop3Error` before sending bytes or replacing
  the connection. Both APIs keep ownership through STLS, USER and PASS,
  multiline replies and QUIT.
- Abort active work on `close()` without committing deletions. Preserve a
  pending QUIT and keep idle cleanup unchanged.
- Cover async overlap, blocking dispatcher callbacks, cleanup and recovery
  after errors. Show sequential RETR and STAT in `examples/local_greetings.nim`.

### Async IMAP flag updates and public API checks

- Fix compilation of async `store` and `uidStore` with flag arrays and
  sequences. Both clients retain the same arguments and reply types.
- Test exact commands, returned flags, tagged refusals and invalid headers
  on both clients. Add an async example in `examples/local_store.nim`.
- Compile every public async client operation through the aggregate and
  standalone imports during `nimble test`. Qualify the POSIX socket type
  so Nim can generate the API reference.

### Test stability, CI matrix and pre-release QA verification

- Limit short loopback deadlines to deliberate stalls and check for client
  disconnects when the server withholds a final reply.
- Test Nim 2.0.0 and stable in CI. Keep coverage and Pages on stable.
- Fix repeated IMAP IDLE on Nim 2.0 and demonstrate a second interval on
  the same connection in `examples/local_idle.nim`.

### POP3 parser hardening and argument validation

- Preserve unknown status prefixes and accept repeated whitespace in STAT,
  LIST and UIDL. Raise `Pop3Error` for missing fields and invalid numbers.
- Reject message numbers below 1 and negative TOP line counts before sending.
- Cover parser errors and both client APIs on loopback and demonstrate
  STAT and UIDL in the local greetings example.

### IMAP IDLE TLS concurrency and cleanup safety

- Serialize TLS reads and timed `DONE` writes while preserving split FETCH
  literals and queued updates through tagged completion.
- Close on failed writes, callback exceptions, timeout or abort and settle
  the pending read before returning.
- Test both APIs with loopback TLS, descriptor and future checks, and
  injected Linux write failures. Document timeout sizing and add a local
  example of early stop.

### IMAP command safety and mailbox parsing

- Reject CR, LF and NUL in command headers and close on BYE greetings.
- Check APPEND size before transmission, accept unsolicited updates before
  continuation and close on lost synchronization. Document both return types.
- Decode quoted LIST names and space delimiters, handle parentheses in STATUS
  mailbox names and reject incomplete lists and invalid UIDNEXT values.
- Cover parser boundaries and both client APIs with loopback tests and an
  APPEND and STATUS example.

### Transport bounds, TLS diagnostics and API consistency

- Added `MailLimits.maxMetadataBytes` (1 MiB by default) for greetings and
  cumulative IMAP, POP3 and SMTP replies. Oversized responses close the stream.
  IMAP now checks combined FETCH data against the message limit.
- Preserved safe TLS configuration, upgrade and certificate diagnostics while
  keeping raw handshake errors private.
- Exported SMTP `useSsl`, `startTls`, `caFile` and `newSmtpError`. IMAP login
  checks for overlapping operations before checking TLS.
- Added blocking and async loopback regressions for response limits, TLS
  diagnostics and login conflicts, plus unit checks for the public API.

### Release preparation

- Added the MIT `LICENSE` file retaining attribution for both `akvilary/mailclient`
  and `nim-mail`, updated the Nimble package author metadata to `titanomachy`,
  and translated the README protocol reference section to English.

### IMAP IDLE

- Both clients now support `idle(durationMs, onUpdate)` for live mailbox
  changes. The client sends DONE on request or expiry and delivers queued
  updates through the final reply.
- Overlapping IMAP commands raise `ImapError`. Calling `close()` while a
  command is in progress aborts the connection.

### TLS shutdown regression checks

- Added the independent 208-session OpenSSL probe to Linux CI alongside
  the strict loopback checks in `nimble test`.
- Verified SMTP 221, explicit IMAP and POP3 sign-off and matching message
  bytes for both APIs with GreenMail 2.1.3.
- Documented shutdown deadlines, protocol-specific cleanup and how to
  reproduce the checks. The loopback example now demonstrates SMTP abort.

### Independent OpenSSL shutdown tests

- Added a Linux loopback probe that pins and verifies TLS 1.2 and 1.3,
  checks complete protocol exchanges and counts incoming client alerts
  in both shutdown orders. Four bare TCP disconnects verify rejection.
- Verified one alert per session and zero unexpected EOFs across 160 IMAP,
  32 POP3 and 16 SMTP sessions with both APIs and both TLS modes.

### TLS shutdown deadlines and resource lifetime

- POSIX clients check the remaining time before each shutdown write. A
  delayed dispatcher can no longer send alert bytes after expiry.
- Added Linux tests for short, blocked and failed writes, descriptor reuse
  and concurrent connections. Both APIs exercise aborts, redacted errors
  and repeated reconnects with dispatcher and future checks.
- Verified separate imports and TLS, plaintext and disabled-verification
  builds on Nim 2.0.4, 2.2.12 and 2.4.4.

### POP3 and SMTP QUIT

- Both APIs now flush TLS `close_notify` after complete QUIT replies on
  implicit and upgraded connections. SMTP preserves multiline replies and
  refusals, with immediate closure on 421.
- POP3 cleanup cannot repeat a pending or failed QUIT after DELE. SMTP
  cleanup remains synchronous and local, with no automatic DATA retry.
- Added loopback checks for alert receipt, interrupted replies, timeouts,
  reconnects, immediate disconnects and DATA outcomes during cleanup.

### IMAP LOGOUT

- Both IMAP APIs now flush TLS `close_notify` after the matching tagged
  reply over implicit TLS and STARTTLS. A peer disconnect after that reply
  preserves the result. Repeated cleanup sends no extra LOGOUT.
- Explicit logout reports interrupted replies and timeouts. Cleanup closes
  the failed stream so the client can reconnect.
- Moved the IMAP probe into the default suite and added split replies,
  truncation with and without a peer alert, and immediate peer disconnects.

### Bounded TLS shutdown in MailStream

- Added a private asynchronous shutdown operation for verified streams.
  It blocks new I/O, shares one write across repeated calls and flushes
  the encrypted alert within the existing socket and session limits.
  Plaintext and error paths retain immediate cleanup.
- Added loopback tests for both shutdown orders, repeated calls and
  plaintext closure, plus a runnable transport example.

### TLS shutdown tests

- Added a bounded loopback check for a received TLS `close_notify`. Both
  integration and full test runs cover a valid alert, bare TCP EOF, extra
  data and a stalled peer. The original IMAP LOGOUT probe reproduced the
  missing alert in both blocking and asynchronous clients.

### Upgrading

- **Sign-in requires verified TLS.** Compile with `-d:ssl` and choose
  implicit TLS or a mandatory upgrade. Plaintext connections can still
  issue unauthenticated commands. See [TLS modes and ports](docs/connections.md).
- All clients now enforce per-connection limits. The defaults are 5 seconds
  to connect, 5 seconds per socket wait, 15 seconds per session and 1 MiB
  per message. Pass `limits = MailLimits(...)` to change them.
- Raw IMAP FETCH entries now retain literal markers and CRLF. Pass
  `response.untagged` directly to `parseFetchResponse`. Code that previously
  split responses into lines can break on multiline messages.

### Added

- [Blocking and async SMTP clients](docs/smtp.md) with EHLO discovery,
  multiline replies, enhanced status codes, verified implicit TLS,
  required STARTTLS and AUTH PLAIN or LOGIN.
- Separate SMTP envelope negotiation and one-shot DATA transfer. The
  client checks SMTPUTF8 and 8BITMIME before MAIL, normalizes CRLF,
  escapes leading dots and preserves individual RCPT replies. A missing
  final acknowledgment yields `deliveryUncertain` for accepted recipients.
  The client never resends automatically.
- [Read-only IMAP synchronization](docs/imap.md#read-only-synchronization)
  with `examineUids` and `uidSource`. The snapshot includes UIDVALIDITY.
  Source retrieval preserves flags and distinguishes vanished messages
  from empty ones.
- IMAP STARTTLS and POP3 STLS with capability checks, system trust roots
  or a per-connection PEM `caFile`. TLS verifies the certificate chain and
  the server's DNS or IP subject alternative name.
- Typed errors for failed TLS verification, timeouts, oversized messages
  and incomplete responses. A monotonic session deadline bounds successive
  reads and writes across commands.
- An optional [OpenParser example](docs/development.md#optional-mime-example)
  that decodes an IMAP message and submits multipart text and a binary
  attachment over SMTP. The protocol modules still use only
  the Nim standard library.

### Fixed

- IMAP FETCH now preserves the original message bytes across split reads,
  including empty literals, embedded CRLF and encoded attachments. It
  decodes quoted escapes, preserves braces in status text and rejects
  duplicate attributes and incomplete lists.
- IMAP handles mixed-case response keywords and rejects invalid UIDs,
  invalid UIDVALIDITY and missing UID SEARCH results. It honors
  LOGINDISABLED and escapes LOGIN arguments.
- IMAP checks literal lengths before downloading data and limits decoded
  quoted values while reading. POP3 limits RETR and TOP after dot removal
  and detects missing terminators.
- SMTP rejects overlapping operations and requires successful EHLO before
  MAIL on each connection. Starting another envelope resets an abandoned
  transaction. Invalid UTF-8 in headers and addresses is rejected while
  8-bit body bytes are preserved.
- Authentication errors omit server text that could expose credentials.
  Failed TLS upgrades close the connection without a plaintext retry.

### Testing and documentation

- Added `nimble integration` and a scripted local server for split replies,
  disconnects, deadlines, size boundaries and TLS verification. `nimble test`
  includes parser tests and isolated imports of all four entry points.
- Added [GreenMail interoperability tests](docs/development.md#optional-greenmail-interoperability-test)
  for SMTP submission followed by IMAP and POP3 retrieval over verified
  TLS, plus MIME round trips for both client APIs.
- Added a [GitHub Actions workflow](.github/workflows/ci.yml) for pull
  requests and pushes to `master`. It measures core line coverage with GCC
  and LCOV, runs both optional suites and publishes the API reference and
  coverage badge to GitHub Pages after successful pushes to `master`.
- Added `nimble docs`, a [quick start](README.md#quick-start) and guides
  for [IMAP](docs/imap.md), [POP3](docs/pop3.md) and [SMTP](docs/smtp.md).
