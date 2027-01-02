# POP3 client

[Quick start](../README.md#quick-start) · [TLS and limits](connections.md) · [API reference](https://titanomachy.github.io/nim-mail/nim_mail/pop3.html)

POP3 (Post Office Protocol v3, [RFC 1939](https://www.rfc-editor.org/rfc/rfc1939.html)) downloads messages from a mailbox.
Compile with `nim c -d:ssl` and supply your server and account details.

## Blocking client

```nim
import nim_mail
import std/[net, terminal]

proc main() =
  let password = readPasswordFromStdin()
  let client = newPop3Client("pop3.example.com", Port(995), useSsl = true)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)
  let mailbox = client.stat()
  echo "Messages: ", mailbox.count

main()
```

## Async client

```nim
import nim_mail
import std/[asyncdispatch, net, terminal]

proc main() {.async.} =
  let password = readPasswordFromStdin()
  let client = newAsyncPop3Client("pop3.example.com", Port(995), useSsl = true)
  defer: await client.close()
  await client.connect()
  await client.login("user@example.com", password)
  let mailbox = await client.stat()
  echo "Messages: ", mailbox.count

waitFor main()
```

## One operation per client

Finish each call before starting another on the same client. Overlapping
commands, including reconnects, raise `Pop3Error` before sending anything.
The first call keeps its connection through STLS negotiation, both steps of
`login`, or the final dot of a multiline reply. This also applies to callbacks
that run while a blocking call drives the async dispatcher.

If you need to interrupt a download, call `close()` and handle the failure
of the pending call before reconnecting. Closing during an active operation
aborts the connection without QUIT, so it does not commit pending deletions.
If QUIT has already started, `close()` leaves it to finish. Await the original
`quit()` to learn whether the reply arrived.

## POP3 commands

### Connection

| Proc | Description |
|---|---|
| `newPop3Client(host, port = Port(110), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): Pop3Client` | Create synchronous POP3 client |
| `newAsyncPop3Client(host, port = Port(110), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncPop3Client` | Create asynchronous POP3 client |
| `connect(client)` | Connect to server and read greeting |
| `close(client)` | Send QUIT when idle or interrupt active work as described above |

### Authentication

| Proc | Description |
|---|---|
| `login(client, username, password)` | Authenticate using USER + PASS |
| `user(client, username)` | Send USER command |
| `pass(client, password)` | Send PASS command |
| `apop(client, username, digest)` | Authenticate using APOP (MD5 challenge-response) |

### Mailbox operations

Message numbers start at 1. Use `top(msgNum, 0)` for headers only.
Both clients raise `ValueError` before sending a command if the message
number is below 1 or the requested line count is negative.

STAT, LIST and UIDL accept repeated spaces and tabs between fields.
Missing fields, nondecimal numbers and integer overflow raise `Pop3Error`.
The parser preserves unknown status lines such as `-ERROR` in
`Pop3Response.message`.

| Proc | Returns | Description |
|---|---|---|
| `stat(client)` | `MessageStat` | Get message count and total size |
| `list(client)` | `seq[MessageInfo]` | List all messages with sizes |
| `list(client, msgNum)` | `MessageInfo` | Get info for a specific message |
| `retr(client, msgNum)` | `string` | Retrieve full message content |
| `top(client, msgNum, lines)` | `string` | Retrieve headers + first N lines of body |
| `dele(client, msgNum)` | - | Mark message for deletion |
| `rset(client)` | - | Unmark all messages marked for deletion |
| `uidl(client)` | `seq[MessageUid]` | Get unique IDs for all messages |
| `uidl(client, msgNum)` | `MessageUid` | Get unique ID for a specific message |
| `noop(client)` | - | Keep-alive (no operation) |
| `quit(client)` | - | Send QUIT and wait for the full reply |

## Download messages once

Message numbers can change after a reconnect. On servers that support
UIDL, keep the UID for each successful download in a per-account store.
Use the message number from the current listing for `retr`. The client
removes dot-stuffing and joins lines with CRLF.

```nim
import std/sets
import nim_mail/pop3

proc download(client: Pop3Client, saved: var HashSet[string],
              save: proc(uid, message: string)) =
  for entry in client.uidl():
    if entry.uid notin saved:
      let message = client.retr(entry.id)
      save(entry.uid, message)
      saved.incl(entry.uid)
```

Call this with a signed-in client and save the updated set for the next
session. Treat UIDs as opaque server data. Avoid using them directly as
file paths.

## Deletion and cleanup

`dele` marks a message for deletion. To keep the messages, call `rset`
before ending the session. Both `quit` and idle cleanup in `close` can
commit deletions because both send QUIT.

Explicit `quit()` accepts `+OK` and `-ERR` alone or followed by a space
and text. Both trigger bounded [TLS shutdown](connections.md#ending-a-session)
and return no status. A normal return therefore cannot confirm deletion.

A blank or malformed reply raises `Pop3Error` without exposing server text.
A timeout raises `MailTimeoutError` and an interrupted line raises
`IncompleteResponseError`. In each case the connection closes and the
deletion outcome is unknown. Cleanup with `close()` suppresses errors and
never retries QUIT. Await either call on an async client.

When UIDL is available, save each message's UID before calling `dele`.
To verify the outcome, reconnect to the same account, sign in and compare
the saved UIDs with a fresh `uidl()` listing. A matching UID means the
message is still present. Never repeat DELE using an old message number.
See the [loopback example](../examples/local_tls_shutdown.nim).
