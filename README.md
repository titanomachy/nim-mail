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
| [IMAP](docs/imap.md) | `nim_mail/imap` | `examineUids`, `uidSource`, `search`, `fetch`, `store` |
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

The [transport example](examples/local_tls_shutdown.nim) checks that the
loopback server receives the alert after a complete reply. The private
`MailStream` waits for the write within the remaining session budget.
The protocol clients still use their existing cleanup paths.

```sh
nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
```

The [verified TLS example](examples/verified_tls.nim) shows how to wait for
the IMAP LOGOUT reply. To check what the server receives after that reply,
run the separate loopback probe.

```sh
nim c -d:ssl -d:imapShutdownProbe -o:build/imap_probe tests/test_tls.nim
build/imap_probe 'IMAP shutdown probe::*'
```

Both IMAP clients currently fail this probe with `Missing TLS close_notify`
after the server sends BYE and the matching tagged OK.

[GitHub Actions](.github/workflows/ci.yml) runs the core suite with coverage
and separately tests MIME round trips and interoperability with GreenMail.
See [development and testing](docs/development.md) to reproduce these checks
and generate the coverage badge locally.

## Attribution and license

`nim-mail` began as a fork of [akvilary/mailclient](https://github.com/akvilary/mailclient),
an IMAP and POP3 client library for Nim written by [Andrey Smirnov](https://github.com/akvilary)
and released under the MIT License. We built `nim-mail` as a new, standalone
library on top of that codebase.

`nim-mail` is also released under the MIT License.
