# SMTP client

[Quick start](../README.md#quick-start) · [TLS and limits](connections.md) · [API reference](https://titanomachy.github.io/nim-mail/nim_mail/smtp.html)

Use `import nim_mail/smtp` or `import nim_mail`. SMTP supports extension
discovery, authentication, envelope negotiation and message transfer.

Finish each operation before starting another on the same client. Overlapping
commands raise `SmtpError` before sending bytes. Use separate clients for
concurrent submissions. You can still call `close()` for local cleanup.

| Call | Result |
| --- | --- |
| `newSmtpClient(host)` or `newAsyncSmtpClient(host)` | Client on port 25 by default. Both accept `port` and `limits`. |
| `connect()` | Greeting. Continue only on 220. |
| `ehlo("client.example")` | On 250, `client.capabilities` lists uppercase extension names with their parameters. |
| `connect("client.example")` | With `startTls = true`, performs EHLO, requires STARTTLS and repeats EHLO over verified TLS. |
| `authPlain(user, password)` or `authLogin(user, password)` | Requires verified TLS and the selected mechanism in the latest EHLO. Returns on 235 and raises `AuthenticationError` on refusal. |
| `beginEnvelope(message, returnPath, recipients)` | Returns an `SmtpEnvelope` with sender and recipient replies. |
| `sendData()` | Returns an `SmtpDelivery` with the DATA reply and per-recipient outcomes. |
| `quit()` | Final reply, normally 221. Closes the connection. |
| `close()` | Immediate local cleanup for either client. |

For async clients, await every network operation. Call `close()` directly.
The `connect`, `ehlo` and `quit` operations each return a
`SmtpReply` with integer `code`, optional `enhancedCode` (empty when absent)
and text `lines` without status prefixes. Inspect 4xx and 5xx replies directly.
Malformed or conflicting codes raise `SmtpError`. A truncated reply raises
`IncompleteResponseError`.

## Ending a session

`quit()` waits for the complete reply and [TLS shutdown](connections.md#ending-a-session).
A 421 closes the connection immediately. A QUIT failure after DATA acceptance
does not undo delivery. Keep the DATA result and avoid resending the message.
Use `defer: client.close()` with either API. It releases local resources
without sending QUIT, even during an unfinished operation.

## SMTP sign-in

Compile with `-d:ssl`. For required STARTTLS on port 587, pass your client's
domain to `connect`. Only the second EHLO supplies capabilities for AUTH.

```nim
import std/net
import nim_mail/smtp

proc signIn(host, clientDomain, user, password: string) =
  let client = newSmtpClient(host, Port(587), startTls = true)
  defer: client.close()
  if client.connect(clientDomain).code == 220:
    client.authPlain(user, password)
    discard client.quit()
```

For implicit TLS, use `Port(465), useSsl = true`, call `connect()` and check
for 220, then call `ehlo(clientDomain)` and check for 250 before AUTH.
Both modes accept `caFile` for private roots. Await authentication on async
clients. Plaintext connections reject both authentication methods.

The [sign-in example](../examples/smtp_auth.nim) prompts for a password and
accepts `plain` or `login` as the mechanism.

```sh
nim c -d:ssl --outdir:build examples/smtp_auth.nim
build/smtp_auth smtp.example.com client.example.com alice plain
```

## SMTP envelopes

After EHLO and any required sign-in, supply the composed message, return
path and recipients separately. Only the envelope addresses determine
routing. Use bare UTF-8 addresses without spaces or angle brackets
(up to 254 bytes each). An empty return path sends `MAIL FROM:<>`.

```nim
import std/options
import nim_mail/smtp

proc submit(client: SmtpClient, message: string) =
  let envelope = client.beginEnvelope(message, "", @["ada@example.org", "bob@example.org"])
  if envelope.senderReply.code div 100 != 2:
    echo "Sender refused with ", envelope.senderReply.code
    return
  for recipient in envelope.recipients:
    echo recipient.address, " ", recipient.status, " ", recipient.reply.enhancedCode
  if envelope.pending.isSome:
    let delivery = client.sendData()
    for entry in delivery.recipients:
      echo entry.recipient.address, " ", entry.outcome
    if delivery.reply.isNone:
      echo "Check server acceptance before retrying."
```

With an async client, use `await client.beginEnvelope(...)`. Check
`senderReply` first. A refused sender skips all recipients. Each attempted
recipient has a full `reply` and a status of `rcptAccepted` (2xx),
`rcptTemporaryFailure` (4xx) or `rcptPermanentFailure` (5xx).

`pending` holds the original message and accepted addresses only. It is
empty if the sender or all recipients were refused, or if a 421 closed the
session. No message bytes have been sent. QUIT abandons the transaction.

Each connection needs a successful EHLO before MAIL, including after a
reconnect. Once `beginEnvelope` takes ownership of the client, it cancels
the previous pending transfer. If validation fails, the client sends no
commands and `sendData()` raises `SmtpError`. Correct the input and call
`beginEnvelope` again. A call rejected because the client is busy leaves
the active operation untouched.

After validation, the client sends one `RSET` if a server transaction is
still open, even if every recipient was refused. A refused reset closes
the connection and raises `SmtpError`.

Before MAIL, the client checks `maxMessageBytes` against the original input.
Use lines of at most 998 bytes without NUL. Separate headers from the body
with a blank line. A leading blank line ends an empty header section.
For example, `\ncafé\n\nhello` needs only `8BITMIME` with ASCII addresses.
Both paragraphs are body text. Input without a separator also counts as body text.
Non-ASCII addresses or headers require `SMTPUTF8`. An 8-bit body requires
`8BITMIME`. A missing extension raises `SmtpError` before transmission.
Invalid UTF-8 in an address or header raises `ValueError`. The body may
contain non-UTF-8 bytes when the server supports `8BITMIME`.

Call `sendData()` once on the same client (async clients use
`await client.sendData()`). After a 354 reply the client normalizes line
endings to CRLF, escapes leading dots and sends one terminating dot line.
Each entry retains its original `recipient.reply`. A refused RCPT stays
refused regardless of the DATA result.

| Outcome | Meaning |
| --- | --- |
| `deliveryAccepted` | The server accepted responsibility for the message. |
| `deliveryRefused` | Check the RCPT reply or `delivery.reply` for the refusal. |
| `deliveryUncertain` | The client closed without a reliable final reply. Check for acceptance before resending. |

The client never retries automatically. A lost acknowledgment can mean
the server already queued the message. Avoid logging reply text because
servers can echo private data.

The [mixed recipient example](../examples/local_envelope.nim) runs two
independent loopback submissions with an 8-second deadline each. Both
replace a draft after correcting an invalid recipient. The first server
confirms acceptance with 250. The second reads the entire message and
disconnects. Only Ada, whose RCPT succeeded, gets `deliveryUncertain`.

```sh
nim c -r --outdir:build examples/local_envelope.nim
```

## Async client

This version of the [SMTP example](../README.md#send-email-with-smtp)
submits a composed message to one recipient. Pass the server hostname,
client domain, sender address, password, recipient address and message
to `submit`. It uses the sender address as the login name.

```nim
import std/[asyncdispatch, net, options]
import nim_mail/smtp

proc submit(host, domain, sender, password, recipient, message: string) {.async.} =
  let client = newAsyncSmtpClient(host, Port(465), useSsl = true)
  defer: client.close()
  if (await client.connect()).code != 220:
    raise newException(SmtpError, "SMTP greeting refused")
  if (await client.ehlo(domain)).code != 250:
    raise newException(SmtpError, "EHLO refused")
  await client.authPlain(sender, password)

  let envelope = await client.beginEnvelope(message, sender, @[recipient])
  if envelope.pending.isNone:
    echo "Sender reply: ", envelope.senderReply.code
    for entry in envelope.recipients:
      echo entry.address, " ", entry.reply.code
    return

  let delivery = await client.sendData()
  for entry in delivery.recipients:
    echo entry.recipient.address, " ", entry.outcome
  if delivery.reply.isSome and delivery.reply.get.code != 421:
    discard await client.quit()
```

Use `await submit(...)` inside an async procedure or `waitFor submit(...)`
at the program entry point. Check for [uncertain delivery](#smtp-envelopes)
before retrying, even if the connection closed.

## Local discovery example

Run the [loopback example](../examples/local_smtp.nim) without a mail account.

```sh
nim c -r --outdir:build examples/local_smtp.nim
```

```text
Greeting: 220
SIZE 2048
8BITMIME
QUIT: 221 2.0.0
```
