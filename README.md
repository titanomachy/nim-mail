# nim-mail

[![Coverage](https://titanomachy.github.io/nim-mail/coverage.svg)](https://github.com/titanomachy/nim-mail/actions/workflows/ci.yml)

Read, send and synchronize email in Nim. Choose a blocking or async client
for IMAP, POP3 or SMTP. All three use only the Nim standard library.

[Quick start](#quick-start) · [Examples](#examples) · [API reference](https://titanomachy.github.io/nim-mail/) · [Changelog](CHANGELOG.md)

| What would you like to do? | Start here |
| --- | --- |
| Read a message without marking it as read | [Local IMAP demo](#try-it-without-an-account) |
| Watch for new mail | [IMAP IDLE](docs/imap.md#live-mailbox-updates) |
| Validate mailbox counts and resume a sync | [IMAP synchronization](docs/imap.md#read-only-synchronization) |
| Download messages and track what you've saved | [POP3 example](#download-email-with-pop3) |
| Send mail and check acceptance for each recipient | [SMTP example](#send-email-with-smtp) |
| Decode text or add an attachment | [MIME example](#working-with-mime-and-attachments) |
| Choose a port or adjust timeouts | [Connections and limits](docs/connections.md) |

## Installation

To install [v0.0.1](https://github.com/titanomachy/nim-mail/releases/tag/v0.0.1),
use Nim 2.0.0 or newer. To sign in, install OpenSSL and compile with `-d:ssl`.

```sh
nimble install https://github.com/titanomachy/nim-mail@0.0.1
```

To pin the same version in your project's `.nimble` file, add this line.

```nim
requires "https://github.com/titanomachy/nim-mail == 0.0.1"
```

Import `nim_mail` for all three clients or just the module you need.

## Quick start

**Check your inbox with IMAP.** Save this as `inbox.nim` and replace the
host and username. It prompts for your password and counts unread messages
without downloading them.

```nim
import std/[net, terminal]
import nim_mail/imap

proc main() =
  let password = readPasswordFromStdin()
  let client = newImapClient("imap.example.com", Port(993), useSsl = true)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)

  let inbox = client.status("INBOX", ["MESSAGES", "UNSEEN"])
  echo inbox.unseen, " unread out of ", inbox.exists, " messages"

main()
```

Run `nim c -r -d:ssl inbox.nim`. You'll see a count such as `3 unread out of 128 messages`.

### Try it without an account

From a checkout, run the [local inbox example](examples/local_inbox.nim).
It starts its own IMAP server, checks the same counts, then reads a sample
message with `uidSource`. Watch the unread count stay at three.

```sh
nim c -r --outdir:build examples/local_inbox.nim
```

[![Local IMAP demo showing three unread messages before and after reading Ada's email](docs/images/inbox.gif)](examples/local_inbox.nim)

[Recording source](docs/recordings/inbox.cast) · [IMAP guide](docs/imap.md) · [Async IMAP](docs/imap.md#async-client)

## Download email with POP3

POP3 numbers messages starting at 1. Save this as `download.nim`, replace
the host and username, then run `nim c -r -d:ssl download.nim`.

```nim
import std/[net, terminal]
import nim_mail/pop3

proc main() =
  let password = readPasswordFromStdin()
  let client = newPop3Client("pop3.example.com", Port(995), useSsl = true)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)

  if client.stat().count > 0:
    let message = client.retr(1)
    echo "Downloaded ", message.len, " bytes"
  else:
    echo "Inbox is empty"

main()
```

For a 2,481-byte message, you'll see `Downloaded 2481 bytes`. To
[download each message once](docs/pop3.md#download-messages-once), save the
IDs from `uidl()`. Message numbers can change between sessions.

**Deleting mail?** After `dele()`, both `quit()` and `close()` on an idle
client can commit deletions. Call [`rset()`](docs/pop3.md#deletion-and-cleanup) first to undo them.

[POP3 guide](docs/pop3.md) · [Async POP3](docs/pop3.md#async-client)

## Send email with SMTP

**This sends a real message.** Save it as `send.nim` and replace the server
and client domain. Use your own email address for both sender and recipient
on the first run. The example uses the sender address to sign in.

```nim
import std/[net, options, terminal, times]
import nim_mail/smtp

proc main() =
  let sender = "user@example.com"
  let recipient = "ada@example.com"
  let password = readPasswordFromStdin()
  let client = newSmtpClient("smtp.example.com", Port(465), useSsl = true)
  defer: client.close()
  if client.connect().code != 220 or client.ehlo("client.example.com").code != 250:
    raise newException(SmtpError, "SMTP greeting or EHLO refused")
  client.authPlain(sender, password)

  let date = now().utc.format("ddd, dd MMM yyyy HH:mm:ss") & " +0000"
  let message = "From: " & sender & "\nTo: " & recipient & "\nDate: " & date &
                "\nSubject: Lunch tomorrow?\n\nMeet at the station at noon?"
  let envelope = client.beginEnvelope(message, sender, @[recipient])
  if envelope.pending.isNone:
    echo "Sender reply: ", envelope.senderReply.code
    for entry in envelope.recipients:
      echo entry.address, " ", entry.reply.code
    return

  let delivery = client.sendData()
  for entry in delivery.recipients:
    echo entry.recipient.address, " ", entry.outcome
  if delivery.reply.isSome and delivery.reply.get.code != 421:
    discard client.quit()

main()
```

Run `nim c -r -d:ssl send.nim`. Output like `ada@example.com deliveryAccepted`
means the server accepted the message. For **`deliveryUncertain`**, check
whether the server queued it before retrying to avoid sending a duplicate.

[SMTP guide](docs/smtp.md) · [Async SMTP](docs/smtp.md#async-client) · [Try a local submission](examples/local_envelope.nim)

## Async support

Import `std/asyncdispatch` and use `newAsyncImapClient`, `newAsyncPop3Client`
or `newAsyncSmtpClient`. Await each network call before starting another
on the same client. For [cleanup](docs/connections.md#ending-a-session),
use `defer: await client.close()` for IMAP and POP3, and `defer: client.close()` for SMTP.

## TLS and authentication

Sign-in requires verified TLS. Set the port explicitly. Use `useSsl = true`
for TLS from the start or `startTls = true` for a required upgrade.
See the [port table](docs/connections.md) and [SMTP sign-in on port 587](docs/smtp.md#smtp-sign-in).

The default session lasts up to 15 seconds, including idle time. Message
data and reply metadata each have a 1 MiB limit. Adjust [`MailLimits`](docs/connections.md#session-limits)
before connecting for longer sessions or larger messages.

## Working with MIME and attachments

IMAP and POP3 return raw messages. SMTP accepts a message you've composed.
The optional [OpenParser example](docs/development.md#optional-mime-example)
decodes text and sends a multipart message with an attachment. It requires Nim 2.2.10 or newer.

## Examples

Run any of these [examples](examples/) from the repository root without a mail
account. Replace `NAME` in `nim c -r -d:ssl --outdir:build examples/NAME.nim`.

| Explore | Examples |
| --- | --- |
| Read and sync | [Inbox](examples/local_inbox.nim) · [UID sync](examples/local_uid_sync.nim) · [Live updates](examples/local_idle.nim) · [Raw messages](examples/local_fetch.nim) |
| Manage mail | [Folders](examples/local_mailboxes.nim) · [Flags](examples/local_store.nim) · [IMAP and POP3](examples/local_greetings.nim) |
| Send mail | [Server capabilities](examples/local_smtp.nim) · [Mixed recipient outcomes](examples/local_envelope.nim) |
| Test connections | [Size limits](examples/local_limits.nim) · [Deadlines](examples/session_limits.nim) · [TLS shutdown](examples/local_tls_shutdown.nim) |

## Platform support

The full suite passed on Linux x86-64 with Nim 2.0.0 and 2.4.4 (C backend).
[CI](.github/workflows/ci.yml) runs a subset on Windows and macOS with stable Nim.

## Development and documentation

Run `nimble test` for the full core suite, `nimble integration` for local
server tests or `nimble docs` to build the API reference in `build/pages/`.

[Development and testing](docs/development.md) · [API reference](https://titanomachy.github.io/nim-mail/) · [Protocol standards](docs/rfcs.md)

## Attribution and license

`nim-mail` began as a fork of [akvilary/mailclient](https://github.com/akvilary/mailclient),
an MIT-licensed IMAP and POP3 library by [Andrey Smirnov](https://github.com/akvilary).
This standalone library is also released under the [MIT License](LICENSE).
