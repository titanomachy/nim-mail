# IMAP client

[Quick start](../README.md#quick-start) · [TLS and limits](connections.md) · [API reference](https://titanomachy.github.io/nim-mail/nim_mail/imap.html)

IMAP (Internet Message Access Protocol v4rev1, [RFC 3501](https://www.rfc-editor.org/rfc/rfc3501.html)) supports folders, flags, search and server-side message storage.
Compile with `nim c -d:ssl` and supply your server and account details.

For a read-only mirror, start with [UID synchronization](#read-only-synchronization).
Use [IDLE](#live-mailbox-updates) to receive changes while the mailbox is open.
For individual messages, see [reading the original message](#reading-the-original-message).

## Blocking client

```nim
import nim_mail
import std/[net, terminal]

proc main() =
  let password = readPasswordFromStdin()
  let client = newImapClient("imap.example.com", Port(993), useSsl = true)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)
  let mailbox = client.examineUids("INBOX")
  echo "Messages: ", mailbox.uids.len

main()
```

## Async client

```nim
import nim_mail
import std/[asyncdispatch, net, terminal]

proc main() {.async.} =
  let password = readPasswordFromStdin()
  let client = newAsyncImapClient("imap.example.com", Port(993), useSsl = true)
  defer: await client.close()
  await client.connect()
  await client.login("user@example.com", password)
  let mailbox = await client.examineUids("INBOX")
  echo "Messages: ", mailbox.uids.len

waitFor main()
```

## IMAP commands

Low-level commands take IMAP syntax directly. Use trusted values for
mailbox arguments, sequence sets and search expressions. The higher-level
`examineUids` helper quotes mailbox names for you.

### Connection

| Proc | Description |
|---|---|
| `newImapClient(host, port = Port(143), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): ImapClient` | Create synchronous IMAP client |
| `newAsyncImapClient(host, port = Port(143), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncImapClient` | Create asynchronous IMAP client |
| `connect(client)` | Connect to server, read greeting, extract capabilities |
| `close(client)` | Gracefully disconnect (sends LOGOUT if connected) |

The greeting must start with `* OK` or `* PREAUTH`, ignoring case. The
status token must end at a space or the end of the line. Both greetings
can supply capabilities. Any other greeting closes the stream and raises
`ImapError` before capability negotiation.

### Authentication

| Proc | Returns | Description |
|---|---|---|
| `login(client, username, password)` | - | Authenticate with LOGIN command |
| `capability(client)` | `seq[string]` | Query server capabilities |
| `logout(client)` | - | Send LOGOUT and close connection |

Call `logout()` to observe sign-off errors. The server's untagged BYE
alone is insufficient. The client waits for the matching tagged reply
before [TLS shutdown](connections.md#ending-a-session). If the connection
ends after BYE but before that reply, `logout()` raises
`IncompleteResponseError`. Cleanup with `close()` suppresses errors and
never repeats LOGOUT. Await either call on an async client.

### Mailbox management

| Proc | Returns | Description |
|---|---|---|
| `select(client, mailbox)` | `MailboxStatus` | Open mailbox for read/write |
| `examine(client, mailbox, requireSyncStatus = false)` | `MailboxStatus` | Open mailbox read-only |
| `idle(client, durationMs, onUpdate)` | - | Listen for changes until the interval ends or the handler requests a stop |
| `list(client, reference, pattern)` | `seq[MailboxInfo]` | List mailboxes matching pattern |
| `lsub(client, reference, pattern)` | `seq[MailboxInfo]` | List subscribed mailboxes |
| `status(client, mailbox, items)` | `MailboxStatus` | Get mailbox status without selecting |
| `create(client, mailbox)` | - | Create a new mailbox |
| `delete(client, mailbox)` | - | Delete a mailbox |
| `rename(client, oldName, newName)` | - | Rename a mailbox |
| `subscribe(client, mailbox)` | - | Subscribe to a mailbox |
| `unsubscribe(client, mailbox)` | - | Unsubscribe from a mailbox |

LIST and LSUB return the mailbox name in `MailboxInfo.name`. Quoted names
decode escaped quotes and backslashes. Literal names keep every declared
byte, including leading and trailing spaces. For example, `{7}\r\n"Hello"`
includes both quotes and `{4}\r\nBox ` ends in a space. A space delimiter
stays a space and NIL becomes an empty string. See the
[loopback example](../examples/local_mailboxes.nim).

STATUS accepts quoted mailbox names containing parentheses. MESSAGES,
RECENT and UNSEEN accept unsigned decimal counts including zero. UIDNEXT
and UIDVALIDITY must be positive with no leading zeroes. All must fit both
an unsigned 32-bit integer and Nim's `int`. An incomplete list or invalid
value raises `ImapError`.

SELECT and EXAMINE take EXISTS and RECENT counts from numbered updates
such as `* 2 EXISTS`. In `* OK [UIDVALIDITY 42] recent`, the last word is
descriptive text. The mailbox has UIDVALIDITY 42.

### Message operations

| Proc | Returns | Description |
|---|---|---|
| `fetch(client, sequence, items)` | `ImapResponse` | Fetch message data (FLAGS, BODY, etc.) |
| `search(client, criteria)` | `SearchResult` | Search messages by criteria |
| `store(client, sequence, action, flags)` | `ImapResponse` | Modify message flags |
| `copy(client, sequence, mailbox)` | - | Copy messages to another mailbox |
| `expunge(client)` | - | Permanently remove messages marked \Deleted |
| `append(client, mailbox, message, flags)` | - | Append a message to a mailbox |
| `closeMailbox(client)` | - | Close selected mailbox and expunge \Deleted messages |
| `noop(client)` | - | Keep-alive / poll for server updates |

Command headers containing CR, LF or NUL raise `ValueError` before transmission.
APPEND treats the message as a separate literal. It raises `MessageTooLargeError`
before sending the header if the message exceeds `maxMessageBytes`. The client
waits through unsolicited updates for the continuation before sending the
literal. A tagged refusal leaves the connection usable. Unexpected framing
closes it. See the [loopback example](../examples/local_greetings.nim).

### UID commands

UIDs identify messages within a mailbox while UIDVALIDITY stays the same.

| Proc | Returns | Description |
|---|---|---|
| `examineUids(client, mailbox)` | Tuple of `uidValidity` and `uids` | Open read-only and enumerate all UIDs |
| `uidSource(client, uid)` | `Option[string]` | Read one complete message without setting `\Seen` |
| `uidFetch(client, sequence, items)` | `ImapResponse` | Fetch by UID |
| `uidSearch(client, criteria)` | `SearchResult` | Search by UID |
| `uidStore(client, sequence, action, flags)` | `ImapResponse` | Modify flags by UID |
| `uidCopy(client, sequence, mailbox)` | - | Copy by UID |

### Live mailbox updates

After login, open a mailbox with `examine`, `examineUids` or `select`.
The blocking and async clients both call your handler as updates arrive.
Return `true` to keep listening or `false` to ask the client to send `DONE`.
This example waits up to one minute for the message count to change.

```nim
import nim_mail/imap
import std/[net, strutils, terminal]

proc main() =
  let password = readPasswordFromStdin()
  let limits = MailLimits(readTimeoutMs: 65_000, sessionTimeoutMs: 90_000)
  let client = newImapClient("imap.example.com", Port(993), useSsl = true, limits = limits)
  defer: client.close()
  client.connect()
  client.login("user@example.com", password)
  let before = client.examineUids("INBOX")
  var changed = false
  proc receive(update: string): bool =
    let fields = update.split(' ', 2)
    if fields.len == 2 and fields[1].toUpperAscii in ["EXISTS", "EXPUNGE"]:
      changed = true
    return not changed

  client.idle(60_000, receive)
  if changed:
    let uids = client.uidSearch("ALL")
    echo "UIDVALIDITY ", before.uidValidity, ", messages now ", uids.len

main()
```

With an async client, use `await client.idle(60_000, receive)`. The handler
runs synchronously on both clients. Keep it short. It receives each complete
untagged response without the leading `* ` or final CRLF, including updates
before the continuation and queued updates after `DONE`. For example,
`4 EXISTS` gives a total count and `2 EXPUNGE` refers to a sequence number.
Use a UID search to identify messages. Pass a numbered `FETCH` update to
`parseFetchResponseLine` to read flag changes.

The client checks the advertised `IDLE` capability, querying `CAPABILITY`
if the current list is unknown. A missing capability or a server refusal
raises `ImapError`. Wait for `idle` to finish before sending another command.
Overlapping commands raise `ImapError`. Return `false` for a normal early
stop. The client sends `DONE` once and finishes any split FETCH literal
before returning the queued updates to your handler.

The interval starts at the server's `+` continuation. Set `readTimeoutMs`
above `durationMs` with room for the write and tagged reply. A quiet read
can span the entire interval and sending `DONE` does not restart its timer.
Set `sessionTimeoutMs` to cover connection setup, authentication, earlier
commands, the interval and completion. The example allows 65 seconds per
read and 90 seconds for the session around a 60-second interval. The
[defaults](connections.md#session-limits) are 5 and 15 seconds respectively.

When less than one whole millisecond remains for a scheduled wait or write,
`idle` raises `MailTimeoutError` and closes the connection. An invalid
duration or handler raises `ValueError` before the command starts.

A failed `DONE` write, handler exception or explicit `close` also aborts
the connection. With an async client, still await the pending `idle` call
to observe the failure. Reconnect and resynchronize before listening again.
After normal completion you can repeat `idle` within the remaining budget.
[RFC 2177](https://www.rfc-editor.org/rfc/rfc2177.html#section-3) recommends
renewing IDLE at least every 29 minutes.

### Read-only synchronization

If you track a cursor and need a message count, use
`client.examine("INBOX", requireSyncStatus = true)` after signing in.
This checks the EXAMINE reply without an extra command. Both blocking and
async clients raise `ImapError` if the server omits the EXISTS count or
reports zero or multiple UIDVALIDITY values. Repeating the same UIDVALIDITY
also fails. Keep the saved cursor on error and retry synchronization later.

An explicit `0 EXISTS` means the mailbox is empty. If several numbered
EXISTS updates arrive, the last count wins. The option defaults to
`false` for compatibility.

To enumerate all messages, use `examineUids` to open a mailbox with `EXAMINE` and
list its UIDs with `UID SEARCH ALL`. Pass the printable ASCII mailbox name
without quotes. UIDs can have gaps. Another reader changing `\Seen` does
not affect which messages the search finds.

An explicit empty SEARCH response gives an empty UID list. A missing SEARCH
response or an invalid UID or UIDVALIDITY raises `ImapError`. Identifiers
must be decimal integers from 1 through 4294967295 and fit the platform's
`int` type.

```nim
import std/options

let snapshot = client.examineUids("INBOX")
for uid in snapshot.uids:
  let source = client.uidSource(uid)
  if source.isSome:
    echo snapshot.uidValidity, " / ", uid, " returned ", source.get.len, " bytes"
```

Keep progress per account and mailbox in your application. If
`snapshot.uidValidity` changes after reopening, discard the old cursor.
The same UID can now identify a different message.

`uidSource` uses `BODY.PEEK[]` to preserve flags. It returns `none(string)`
if the message disappeared after the search and `some("")` for an empty
message. A wrong UID raises `ImapError`. With an asynchronous client,
`await` both calls.

Run the [local synchronization example](../examples/local_uid_sync.nim) to
read UID 42 with a 1 MiB message limit and a 15-second session deadline.
The example also handles a changed UIDVALIDITY and a missing message.

```sh
nim c -r --outdir:build examples/local_uid_sync.nim
```

### FETCH items

Pass the items to `fetch` or `uidFetch` as one string.

| Item | Description |
|---|---|
| `FLAGS` | Message flags (\Seen, \Answered, etc.) |
| `UID` | Unique identifier |
| `RFC822.SIZE` | Message size in bytes |
| `RFC822` | Full message (headers + body) |
| `RFC822.HEADER` | Message headers only |
| `BODY[]` | Full message content |
| `BODY[HEADER]` | Headers only |
| `BODY[TEXT]` | Body only |
| `BODY.PEEK[]` | Full message without setting \Seen |
| `BODY.PEEK[HEADER]` | Headers without setting \Seen |
| `ENVELOPE` | Envelope in the raw response |
| `INTERNALDATE` | Server-assigned date |

Combine items in parentheses, for example `"(FLAGS UID RFC822.SIZE)"`.
`parseFetchResponse` extracts the sequence number, UID, flags, size, headers
and body. Inspect `response.untagged` for other items such as `ENVELOPE` and
`INTERNALDATE`.

### Reading the original message

With a mailbox open, request `BODY.PEEK[]` to read the full message without
setting `\Seen`. Pass the untagged responses directly to the parser.

```nim
let response = client.uidFetch("42", "(UID BODY.PEEK[])")
for message in parseFetchResponse(response.untagged):
  echo "UID ", message.uid, " returned ", message.body.len, " bytes"
```

The server returns `BODY[]`. Its literal becomes `message.body`, including
headers, blank lines, CRLF and encoded attachments. Each raw FETCH entry in
`response.untagged` retains the `{N}` marker and CRLF so the parser knows
where the next attribute starts. A disconnect during the literal or before
tagged completion raises `IncompleteResponseError`.

The parser accepts mixed-case response keywords and decodes escaped quotes
and backslashes in quoted FETCH values. Malformed attribute lists and duplicate
attributes raise `ImapError`. Both quoted message data and literals are subject
to one `maxMessageBytes` budget across all FETCH entries in a reply.
For quoted data the client counts decoded bytes as they
arrive, so an escape pair counts as one byte.

Run the [32-byte loopback example](../examples/local_fetch.nim) without an account.

```sh
nim c -r --outdir:build examples/local_fetch.nim
```

### SEARCH criteria

Pass IMAP search syntax to `search` or `uidSearch`. Both return an empty
sequence for an explicit `* SEARCH` with no matches. A tagged success
without an untagged SEARCH response raises `ImapError`, as do invalid
identifiers and tagged rejections. Once the tagged reply has been read,
you can issue another command on the same connection.

```nim
# Simple searches
let unseen = client.search("UNSEEN")
let flagged = client.search("FLAGGED")
let recent = client.search("RECENT")

# Search by sender/subject
let fromBoss = client.search("FROM \"boss@company.com\"")
let important = client.search("SUBJECT \"urgent\"")

# Date-based searches
let thisWeek = client.search("SINCE 20-Mar-2026")
let oldMail = client.search("BEFORE 01-Jan-2026")

# Combined criteria (AND is implicit)
let unreadFromBoss = client.search("UNSEEN FROM \"boss@company.com\"")

# OR searches
let orSearch = client.search("OR FROM \"alice\" FROM \"bob\"")

# Size-based
let largeMails = client.search("LARGER 1000000")
```

### STORE actions

Select a writable mailbox first. Use `store` for message sequence numbers
and `uidStore` for UIDs. Both accept an array or sequence of flag strings.
Blocking calls return `ImapResponse`. Await the async result to get the same
response. Tagged NO and BAD replies raise `ImapError`.

The [async loopback example](../examples/local_store.nim) shows how to read
updated flags with `parseFetchResponse(response.untagged)`.

```sh
nim c -r -d:ssl --outdir:build examples/local_store.nim
```

| Action | Description |
|---|---|
| `+FLAGS` | Add flags to existing flags |
| `-FLAGS` | Remove specified flags |
| `FLAGS` | Replace all flags |
| `+FLAGS.SILENT` | Add flags, don't return updated flags |
| `-FLAGS.SILENT` | Remove flags, don't return updated flags |
| `FLAGS.SILENT` | Replace flags, don't return updated flags |

### Copy and mark messages for deletion

Select the source mailbox for writing and check the destination before
marking the originals. This sequence uses UIDs and leaves expunging to
the caller.

```nim
discard client.select("INBOX")
client.uidCopy("42,57", "Archive")
discard client.uidStore("42,57", "+FLAGS", @["\\Deleted"])
```

These commands run separately. If the copy succeeds and the flag update
fails, retrying both can create duplicates. `expunge()` removes **all**
messages marked `\Deleted` in the mailbox, including messages marked by
other sessions.
