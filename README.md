# nim-mail

[![CI](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml)
[![Coverage](https://titanomachy.github.io/nim-mail/coverage.svg)](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml)

Read mail with IMAP or POP3 and send it with SMTP from Nim. Each protocol
has a blocking client and an async client. Import `nim_mail` for all three
or use one protocol module on its own.

- **IMAP** can fetch the original message by UID without marking it as read.
- **POP3** can list persistent message IDs and download messages or previews.
  Message numbers start at 1. Use `top(1, 0)` for the first message’s headers.
- **SMTP** reports the outcome for each recipient, including cases where the
  server may have accepted the message before the connection dropped.

[API reference](https://titanomachy.github.io/nim-mail/) · [Changelog](CHANGELOG.md)

## Contents

- [Platform support](#platform-support)
- [Requirements](#requirements)
- [Installation](#installation)
- [Quick start](#quick-start)
- [API overview](#api-overview)
  - [Connections](#connections)
  - [Receiving mail](#receiving-mail)
  - [Sending mail](#sending-mail)
- [Examples](#examples)
- [Development and documentation](#development-and-documentation)
- [Protocol reference (RFCs)](#protocol-reference-rfcs)
  - [POP3](#pop3)
  - [IMAP](#imap)
  - [SMTP](#smtp)
  - [TLS and certificate verification](#tls-and-certificate-verification)
  - [Authentication (SASL)](#authentication-sasl)
  - [Message format and MIME](#message-format-and-mime)
- [Attribution and license](#attribution-and-license)

## Platform support

Tested on Linux x86-64 with Nim's C backend. Windows and macOS are unverified.

## Requirements

- Nim 2.0.0 or newer. The protocol modules use only the Nim standard library.
- OpenSSL and `-d:ssl` for TLS. All sign-in methods require verified TLS.
- Optional [OpenParser](docs/development.md#optional-mime-example) for the
  MIME example with Nim 2.2.10 or newer.

## Installation

```sh
nimble install https://github.com/titanomachy/nim-mail
```

To depend on the repository directly, add this line to your `.nimble` file.

```nim
requires "https://github.com/titanomachy/nim-mail"
```

## Quick start

From a checkout, run a read-only IMAP sync against a local test server.
No account or credentials are needed.

```sh
nim c -r --outdir:build examples/local_uid_sync.nim
```

```text
UID 3 disappeared after the search
UID 42 returned 7 bytes
```

The [example](examples/local_uid_sync.nim) handles a mailbox whose UIDVALIDITY
changed. The saved cursor is stale, so it checks both UIDs again. One message
vanished between listing and fetching.

For a real mailbox, save the following as `inbox.nim` and replace the host
and username. Compile with `nim c -r -d:ssl inbox.nim`. The program prompts
for a password and reads the first available UID from the snapshot.

```nim
import std/[net, options, terminal]
import nim_mail/imap

proc main() =
  let password = readPasswordFromStdin()
  let client = newImapClient("imap.example.com", Port(993), useSsl = true)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)

  let inbox = client.examineUids("INBOX")
  echo "Messages: ", inbox.uids.len
  for uid in inbox.uids:
    let source = client.uidSource(uid)
    if source.isSome:
      echo "UID ", uid, " returned ", source.get.len, " bytes"
      break

main()
```

`uidSource` returns `none(string)` for a vanished message and `some("")`
for an empty one. For the [async version](docs/imap.md#async-client), use
`newAsyncImapClient` and await the network calls.

## API overview

| Guide | Import | Start with |
| --- | --- | --- |
| [IMAP](docs/imap.md) | `nim_mail/imap` | `examineUids`, `uidSource`, [`idle`](docs/imap.md#live-mailbox-updates), `search`, `fetch`, `store` |
| [POP3](docs/pop3.md) | `nim_mail/pop3` | `stat`, `uidl`, `retr`, `top` |
| [SMTP](docs/smtp.md) | `nim_mail/smtp` | `ehlo`, `authPlain`, `authLogin`, `beginEnvelope`, `sendData` |
| [TLS, limits and errors](docs/connections.md) | `nim_mail/types` | `MailLimits`, `MailError`, `MailTimeoutError` |

### Connections

Choose `useSsl = true` for implicit TLS or `startTls = true` for a required
upgrade. Set the port explicitly. Both modes verify the server against
system roots or a per-connection PEM `caFile`. See the [port table](docs/connections.md).

The default `MailLimits` allow 5 seconds to connect, 5 seconds per socket
wait and 15 seconds for the whole session, including time between commands.
Each client has separate 1 MiB defaults for message data (`maxMessageBytes`)
and server reply metadata (`maxMetadataBytes`). For large IMAP or POP3
listings, raise the metadata limit before connecting.

### Receiving mail

For [IMAP synchronization](docs/imap.md#read-only-synchronization), store
UIDVALIDITY with the UIDs for each account and mailbox. For
[POP3 downloads](docs/pop3.md#download-messages-once), keep the identifiers
from `uidl()` across sessions and pass the current message number to `retr()`.

Both clients return message bytes. The [MIME example](docs/development.md#optional-mime-example)
shows how to decode text and compose a multipart message with an attachment.

### Sending mail

After a successful EHLO and any required authentication, give
`beginEnvelope` the message, return path and recipients separately.
Check the sender and recipient replies. When `pending.isSome`, call
`sendData()` once on the same client.

| Outcome | What to do |
| --- | --- |
| `deliveryAccepted` | Record server acceptance for this recipient. |
| `deliveryRefused` | Inspect the RCPT or DATA reply before deciding whether to retry. |
| `deliveryUncertain` | Check whether the server queued the message before resending. |

Run [the SMTP example](examples/local_envelope.nim) to compare a confirmed
submission with one that loses its final reply. See the [SMTP guide](docs/smtp.md#smtp-envelopes)
for 8BITMIME, SMTPUTF8 and per-recipient handling.

```sh
nim c -r --outdir:build examples/local_envelope.nim
```

## Examples

Run any of these from the repository root with
`nim c -r -d:ssl --outdir:build examples/NAME.nim`. They use loopback
servers or simulated time.

| Example | What it demonstrates |
| --- | --- |
| [local_greetings](examples/local_greetings.nim) | IMAP APPEND and STATUS after greeting, plus async POP3 STAT and UIDL |
| [local_uid_sync](examples/local_uid_sync.nim) | Changed UIDVALIDITY and a missing message |
| [local_idle](examples/local_idle.nim) | Stop IDLE early, drain queued updates and listen again on the same connection |
| [local_fetch](examples/local_fetch.nim) | A byte-for-byte IMAP FETCH across split reads |
| [local_limits](examples/local_limits.nim) | IMAP literal limits, POP3 dot removal and SMTP multiline limits |
| [session_limits](examples/session_limits.nim) | A fixed deadline across successive reads |
| [local_smtp](examples/local_smtp.nim) | Greeting, EHLO capabilities and QUIT |
| [local_envelope](examples/local_envelope.nim) | Mixed RCPT replies and uncertain delivery |

[local_mime](examples/local_mime.nim) needs the [OpenParser setup](docs/development.md#optional-mime-example).
The remaining examples connect to a server you specify. Follow the build
and run instructions for [TLS greetings](docs/connections.md),
[IMAP or POP3 login](docs/connections.md#sign-in-with-a-required-upgrade)
and [SMTP authentication](docs/smtp.md#smtp-sign-in).

## Development and documentation

```sh
nimble test          # Imports, parsers, limits, loopback servers and TLS variants
nimble integration   # Loopback and TLS tests only
nimble docs          # Open build/pages/index.html
```

The tests use the OpenSSL command-line tools to create temporary certificates.
Both suites check that the loopback server accepts a TLS `close_notify` and
rejects bare TCP EOF, extra application bytes and a silent client.

Both IMAP clients wait for the matching tagged LOGOUT reply after BYE.
On verified TLS they then send `close_notify` within the remaining session
budget. Use `logout()` to detect an incomplete reply or timeout. Use
`close()` for cleanup. It logs out if the connection is still open and
suppresses logout errors. Calling it after `logout()` is safe.

POP3 and SMTP send `close_notify` after a complete QUIT reply on verified
TLS. Their cleanup behavior differs.

- **POP3** `close()` attempts QUIT once and suppresses errors. QUIT can
  commit pending deletions. Explicit `quit()` reports interrupted replies
  and timeouts but returns normally on a complete `-ERR`.
- **SMTP** `quit()` returns the full reply, including refusals. A 421 closes
  the connection immediately. Use `defer: client.close()` for synchronous
  local cleanup with either API. It never sends QUIT. If DATA was accepted,
  a later QUIT failure is no reason to resend the message.

The [loopback example](examples/local_tls_shutdown.nim) checks alert receipt
for all three protocols, reconnects after an interrupted POP3 QUIT and
shows how SMTP `close()` disconnects without sending QUIT.
The SMTP server sends its own alert before reading the client's alert.
The shutdown write shares the session deadline and is capped by
`readTimeoutMs`. On timeout, reconnect before issuing another command.
The Linux tests force short writes, blocked sends and write errors, then
check that late callbacks leave a reused socket descriptor untouched.

```sh
nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
```

On Linux, run `sh tests/openssl_shutdown.sh` with a C compiler, OpenSSL
headers and libraries, and the OpenSSL CLI. A separate server counts incoming
`close_notify` alerts for TLS 1.2 and 1.3. It tests both shutdown orders,
both APIs, and implicit and upgraded TLS. Expect one alert per session across
160 IMAP, 32 POP3 and 16 SMTP sessions. Four deliberate TCP disconnects
must fail the server check.

[GitHub Actions](.github/workflows/ci.yml) runs the core suite and the
[independent shutdown probe](docs/development.md#tls-shutdown) on Nim 2.0.0
and stable. The stable job also measures coverage, builds the API reference
and checks MIME round trips and GreenMail interoperability.
See [development and testing](docs/development.md) to reproduce these checks
and generate the coverage badge locally.

## Protocol reference (RFCs)

These specifications guide protocol behavior, error handling and interoperability. Where an RFC applies only to future work (such as OAuth2), it is noted below.

### POP3

- **[RFC 1939](https://www.rfc-editor.org/rfc/rfc1939) — Post Office Protocol – Version 3** — core protocol (AUTHORIZATION/TRANSACTION/UPDATE states, `+OK`/`-ERR` responses, CRLF line endings, multiline responses and byte-stuffing/dot-stuffing).
- **[RFC 2449](https://www.rfc-editor.org/rfc/rfc2449) — POP3 Extension Mechanism** — `CAPA` command and extended response codes for discovering server capabilities.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STLS` for mandatory TLS upgrades on an existing POP3 connection.
- **[RFC 5034](https://www.rfc-editor.org/rfc/rfc5034) — POP3 SASL Authentication Mechanism** — `AUTH` command for SASL authentication in POP3.

### IMAP

- **[RFC 3501](https://www.rfc-editor.org/rfc/rfc3501) — Internet Message Access Protocol – Version 4rev1** — primary specification for the IMAP client (`EXAMINE`, `UIDVALIDITY`, `UID FETCH`, `BODY.PEEK[]`, tagged/untagged responses, flags such as `\Seen` and exact `{n}\r\n` literal length handling).
- **[RFC 9051](https://www.rfc-editor.org/rfc/rfc9051) — IMAP4rev2** — modern successor clarifying RFC 3501 edge cases and stricter security requirements.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STARTTLS` and `LOGINDISABLED` (forbidding login before a verified TLS upgrade).
- **[RFC 2177](https://www.rfc-editor.org/rfc/rfc2177) — IMAP4 IDLE command** — live mailbox updates with `idle(durationMs, onUpdate)`.

### SMTP

- **[RFC 5321](https://www.rfc-editor.org/rfc/rfc5321) — Simple Mail Transfer Protocol** — core protocol (`EHLO`/`HELO`, envelope commands `MAIL FROM` including the null return path `<>` and `RCPT TO`, `DATA`, CRLF, transparency/dot-stuffing §4.5.2, multiline replies and 2xx/4xx/5xx status codes).
- **[RFC 6409](https://www.rfc-editor.org/rfc/rfc6409) — Message Submission for Mail** — message submission from a mail client to a Message Submission Agent (port 587).
- **[RFC 3207](https://www.rfc-editor.org/rfc/rfc3207) — SMTP Service Extension for Secure SMTP over TLS** — `STARTTLS` for SMTP (including the required second `EHLO` after the TLS handshake).
- **[RFC 4954](https://www.rfc-editor.org/rfc/rfc4954) — SMTP Service Extension for Authentication** — `AUTH` command for SMTP authentication.
- **[RFC 2034](https://www.rfc-editor.org/rfc/rfc2034) & [RFC 3463](https://www.rfc-editor.org/rfc/rfc3463) — Enhanced Mail System Status Codes** — structured status codes (`2.x.x`, `4.x.x`, `5.x.x`) for accurate per-recipient reporting.
- **[RFC 6152](https://www.rfc-editor.org/rfc/rfc6152) — 8BITMIME & [RFC 6531](https://www.rfc-editor.org/rfc/rfc6531) — SMTPUTF8** — support for 8-bit message bodies and UTF-8 addresses and headers.

### TLS and certificate verification

- **[RFC 8314](https://www.rfc-editor.org/rfc/rfc8314) — Cleartext Considered Obsolete: Use of TLS for Email Submission and Access** — standard for implicit TLS on dedicated ports (IMAPS 993, POP3S 995, SMTPS 465) alongside STARTTLS, and refusing cleartext authentication.
- **[RFC 8446](https://www.rfc-editor.org/rfc/rfc8446) — TLS 1.3** *(and [RFC 5246](https://www.rfc-editor.org/rfc/rfc5246) for TLS 1.2)* — transport security and handshake.
- **[RFC 9525](https://www.rfc-editor.org/rfc/rfc9525) — Service Identity in TLS** *(obsoletes RFC 6125)* & **[RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) — X.509 PKI Certificate Profile** — certificate chain validation and server identity verification via Subject Alternative Names (SAN) for both DNS names and IP addresses.

### Authentication (SASL)

- **[RFC 4422](https://www.rfc-editor.org/rfc/rfc4422) — Simple Authentication and Security Layer (SASL)** — general authentication framework used by SMTP, IMAP and POP3.
- **[RFC 4616](https://www.rfc-editor.org/rfc/rfc4616) — The PLAIN SASL Mechanism** — `AUTH PLAIN` encoding (`\0username\0password` in Base64 per [RFC 4648](https://www.rfc-editor.org/rfc/rfc4648)) over verified TLS only.
- **`AUTH LOGIN`** *(historical de-facto convention based on `draft-murchison-sasl-login`, never published as an RFC)* — two-step Base64 username and password exchange over verified TLS only.
- **[RFC 7628](https://www.rfc-editor.org/rfc/rfc7628) — SASL Mechanisms for OAuth** — *(future work)* `OAUTHBEARER` for OAuth2 authentication.

### Message format and MIME

- **[RFC 5322](https://www.rfc-editor.org/rfc/rfc5322) — Internet Message Format** — email message structure, headers such as `From`, `Date` and `Message-ID`, CRLF line endings and line-length limits.
- **[RFC 2045](https://www.rfc-editor.org/rfc/rfc2045)–[RFC 2049](https://www.rfc-editor.org/rfc/rfc2049) — Multipurpose Internet Mail Extensions (MIME)** — `multipart/*` structure for attachments, `Content-Transfer-Encoding` (Base64, Quoted-Printable) and non-ASCII headers ([RFC 2047](https://www.rfc-editor.org/rfc/rfc2047)), handled in this repository through optional integration with `openparser/mime`.
- **[RFC 6532](https://www.rfc-editor.org/rfc/rfc6532) — Internationalized Email Headers** — direct UTF-8 support in message headers together with `SMTPUTF8`.

## Attribution and license

`nim-mail` began as a fork of [akvilary/mailclient](https://github.com/akvilary/mailclient),
an IMAP and POP3 client library for Nim written by [Andrey Smirnov](https://github.com/akvilary)
and released under the MIT License. We built `nim-mail` as a new, standalone
library on top of that codebase.

`nim-mail` is also released under the [MIT License](LICENSE).
