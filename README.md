# nim-mail

[![CI](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml)
[![Coverage](https://titanomachy.github.io/nim-mail/coverage.svg)](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml)

Read mail with IMAP or POP3 and send it with SMTP from Nim. Each protocol
has a blocking client and an async client. Import `nim_mail` for all three
or use one protocol module on its own.

- **IMAP** can fetch the original message by UID without marking it as read.
- **POP3** can list persistent message IDs and download messages or previews.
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
- [Protocolhandleiding (RFC’s)](#protocolhandleiding-rfcs)
  - [POP3](#pop3)
  - [IMAP](#imap)
  - [SMTP](#smtp)
  - [TLS en certificaatverificatie](#tls-en-certificaatverificatie)
  - [Authenticatie (SASL)](#authenticatie-sasl)
  - [Berichtformaat en MIME](#berichtformaat-en-mime)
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
wait, 15 seconds for the whole session and 1 MiB per message. The session
clock keeps running between commands. Set limits on each client separately.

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
| [local_greetings](examples/local_greetings.nim) | Blocking IMAP and async POP3 connections |
| [local_uid_sync](examples/local_uid_sync.nim) | Changed UIDVALIDITY and a missing message |
| [local_fetch](examples/local_fetch.nim) | A byte-for-byte IMAP FETCH across split reads |
| [local_limits](examples/local_limits.nim) | IMAP size rejection and POP3 dot removal |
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

[GitHub Actions](.github/workflows/ci.yml) runs the core suite with coverage
and runs the [independent shutdown probe](docs/development.md#tls-shutdown),
MIME round trips and GreenMail interoperability checks separately.
See [development and testing](docs/development.md) to reproduce these checks
and generate the coverage badge locally.

## Protocolhandleiding (RFC’s)

Gebruik onderstaande specificaties als leidraad voor het protocolgedrag, foutafhandeling en interoperabiliteit. Waar een RFC alleen relevant is voor vervolgstappen (zoals OAuth2), staat dat erbij.

### POP3

- **[RFC 1939](https://www.rfc-editor.org/rfc/rfc1939) — Post Office Protocol – Version 3** — basisprotocol (sessiestatussen AUTHORIZATION/TRANSACTION/UPDATE, `+OK`/`-ERR`-antwoorden, CRLF-regelafsluiting, meerregelige antwoorden en byte-stuffing/dot-stuffing).
- **[RFC 2449](https://www.rfc-editor.org/rfc/rfc2449) — POP3 Extension Mechanism** — `CAPA`-commando en uitgebreide antwoordcodes voor het opvragen van servermogelijkheden.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STLS` voor verplichte upgrade naar TLS binnen een bestaande POP3-verbinding.
- **[RFC 5034](https://www.rfc-editor.org/rfc/rfc5034) — POP3 SASL Authentication Mechanism** — `AUTH`-commando voor SASL-authenticatie binnen POP3.

### IMAP

- **[RFC 3501](https://www.rfc-editor.org/rfc/rfc3501) — Internet Message Access Protocol – Version 4rev1** — primaire specificatie voor de IMAP-client (`EXAMINE`, `UIDVALIDITY`, `UID FETCH`, `BODY.PEEK[]`, getagde/ongetagde antwoorden, vlaggen zoals `\Seen` en exacte lengteverwerking van literals `{n}\r\n`).
- **[RFC 9051](https://www.rfc-editor.org/rfc/rfc9051) — IMAP4rev2** — moderne opvolger en verduidelijking van RFC 3501 voor randgevallen en strengere beveiligingseisen.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STARTTLS` en `LOGINDISABLED` (geen aanmelding toestaan vóór geslaagde TLS-onderhandeling).
- **[RFC 2177](https://www.rfc-editor.org/rfc/rfc2177) — IMAP4 IDLE command** — live mailboxupdates met `idle(durationMs, onUpdate)`.

### SMTP

- **[RFC 5321](https://www.rfc-editor.org/rfc/rfc5321) — Simple Mail Transfer Protocol** — basisprotocol (`EHLO`/`HELO`, envelopcommando’s `MAIL FROM` inclusief leeg retourpad `<>` en `RCPT TO`, `DATA`, CRLF, transparantie/dot-stuffing §4.5.2, meerregelige serverantwoorden en statuscodes 2xx/4xx/5xx).
- **[RFC 6409](https://www.rfc-editor.org/rfc/rfc6409) — Message Submission for Mail** — verzending vanaf een mailclient naar een Message Submission Agent (poort 587).
- **[RFC 3207](https://www.rfc-editor.org/rfc/rfc3207) — SMTP Service Extension for Secure SMTP over TLS** — `STARTTLS` voor SMTP (inclusief verplicht opnieuw uitvoeren van `EHLO` na de TLS-handshake).
- **[RFC 4954](https://www.rfc-editor.org/rfc/rfc4954) — SMTP Service Extension for Authentication** — `AUTH`-commando voor SMTP-authenticatie.
- **[RFC 2034](https://www.rfc-editor.org/rfc/rfc2034) & [RFC 3463](https://www.rfc-editor.org/rfc/rfc3463) — Enhanced Mail System Status Codes** — gedetailleerde statuscodes (`2.x.x`, `4.x.x`, `5.x.x`) voor nauwkeurige rapportage per ontvanger.
- **[RFC 6152](https://www.rfc-editor.org/rfc/rfc6152) — 8BITMIME & [RFC 6531](https://www.rfc-editor.org/rfc/rfc6531) — SMTPUTF8** — ondersteuning voor 8-bits berichtinhoud en UTF-8 in adressen en headers.

### TLS en certificaatverificatie

- **[RFC 8314](https://www.rfc-editor.org/rfc/rfc8314) — Cleartext Considered Obsolete: Use of TLS for Email Submission and Access** — norm voor impliciete TLS op vaste poorten (IMAPS 993, POP3S 995, SMTPS 465) naast STARTTLS en het weigeren van onversleutelde authenticatie.
- **[RFC 8446](https://www.rfc-editor.org/rfc/rfc8446) — TLS 1.3** *(en [RFC 5246](https://www.rfc-editor.org/rfc/rfc5246) voor TLS 1.2)* — transportbeveiliging en handshake.
- **[RFC 9525](https://www.rfc-editor.org/rfc/rfc9525) — Service Identity in TLS** *(vervangt RFC 6125)* & **[RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) — X.509 PKI Certificate Profile** — controle van de certificaatketen en serveridentiteit via Subject Alternative Names (SAN) voor zowel DNS-namen als IP-adressen.

### Authenticatie (SASL)

- **[RFC 4422](https://www.rfc-editor.org/rfc/rfc4422) — Simple Authentication and Security Layer (SASL)** — algemeen authenticatieraamwerk gebruikt door SMTP, IMAP en POP3.
- **[RFC 4616](https://www.rfc-editor.org/rfc/rfc4616) — The PLAIN SASL Mechanism** — codering van `AUTH PLAIN` (`\0username\0password` in Base64 volgens [RFC 4648](https://www.rfc-editor.org/rfc/rfc4648)) uitsluitend over TLS.
- **`AUTH LOGIN`** *(historische de-facto standaard op basis van `draft-murchison-sasl-login`, nooit als officiële RFC gepubliceerd)* — Base64-uitwisseling in twee stappen voor gebruikersnaam en wachtwoord uitsluitend over TLS.
- **[RFC 7628](https://www.rfc-editor.org/rfc/rfc7628) — SASL Mechanisms for OAuth** — *(vervolgfase)* `OAUTHBEARER` voor OAuth2-authenticatie.

### Berichtformaat en MIME

- **[RFC 5322](https://www.rfc-editor.org/rfc/rfc5322) — Internet Message Format** — opbouw van e-mailberichten, headers zoals `From`, `Date` en `Message-ID`, CRLF-regelafsluiting en regellengtes.
- **[RFC 2045](https://www.rfc-editor.org/rfc/rfc2045)–[RFC 2049](https://www.rfc-editor.org/rfc/rfc2049) — Multipurpose Internet Mail Extensions (MIME)** — `multipart/*`-structuur voor bijlagen, `Content-Transfer-Encoding` (Base64, Quoted-Printable) en niet-ASCII-headers ([RFC 2047](https://www.rfc-editor.org/rfc/rfc2047)). In dit project afgehandeld via optionele integratie met `openparser/mime`.
- **[RFC 6532](https://www.rfc-editor.org/rfc/rfc6532) — Internationalized Email Headers** — directe UTF-8-ondersteuning in berichtheaders in combinatie met `SMTPUTF8`.

## Attribution and license

`nim-mail` began as a fork of [akvilary/mailclient](https://github.com/akvilary/mailclient),
an IMAP and POP3 client library for Nim written by [Andrey Smirnov](https://github.com/akvilary)
and released under the MIT License. We built `nim-mail` as a new, standalone
library on top of that codebase.

`nim-mail` is also released under the MIT License.
