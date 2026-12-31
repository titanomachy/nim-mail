# nim-mail

Read mail over IMAP and POP3 and send messages over [SMTP](#smtp-envelopes).
Both synchronous and asynchronous APIs use only the Nim standard library.

## Installation

```
nimble install https://github.com/titanomachy/nim-mail
```

Or add to your `.nimble` file:

```nim
requires "nim_mail"
```

## Verified TLS and sign-in

All sign-in methods require verified TLS. Compile with OpenSSL support.

```
nim c -d:ssl your_app.nim
```

Choose one mode for synchronous or asynchronous IMAP and POP3 clients.

| Mode | Constructor option | IMAP | POP3 |
| --- | --- | --- | --- |
| Implicit TLS | `useSsl = true` | Specify port 993 | Specify port 995 |
| Required upgrade | `startTls = true` | STARTTLS on port 143 | STLS on port 110 |

With both options off, connections allow unauthenticated commands only.
Enabling both raises `ValueError`. All clients verify the
certificate chain and require a matching DNS or IP subject alternative name.
By default they use system trust roots. Pass `caFile` to use a PEM file
instead for that connection. Setting `caFile` alone leaves TLS off.

`connect()` raises `MailTlsError` if verification fails or the build lacks
verified TLS support. It never retries in plaintext. TCP connection and TLS
handshake share the connect deadline for implicit TLS. An upgrade gets
its own handshake timeout of `connectTimeoutMs`. The session deadline
covers the entire exchange. Expiry raises
`MailTimeoutError`.

The [verified greeting example](examples/verified_tls.nim) checks both
protocols on one host without sending credentials. Omit the last argument
to use system roots.

```sh
nim c -d:ssl --outdir:build examples/verified_tls.nim
build/verified_tls mail.example.com /path/to/ca.pem
```

### Sign in with a required upgrade

`connect()` checks the advertised capabilities and closes the connection
if the server omits or refuses the upgrade. IMAP refreshes capabilities
after STARTTLS and blocks LOGIN when the server advertises LOGINDISABLED.

The [sign-in example](examples/secure_login.nim) prompts for a password
without echoing it and closes the session after authentication.

```sh
nim c -d:ssl --outdir:build examples/secure_login.nim
build/secure_login imap mail.example.com alice
build/secure_login pop3 mail.example.com alice /path/to/ca.pem
```

Use printable ASCII credentials. IMAP quotes both arguments and escapes
quotes and backslashes. POP3 requires a nonempty username without spaces
and a nonempty password that may include spaces. APOP takes a 32-digit
hexadecimal digest. Invalid arguments raise `ValueError`. Rejected sign-ins
raise `AuthenticationError` without including server text.

## POP3 Client

POP3 (Post Office Protocol v3, [RFC 1939](https://www.rfc-editor.org/rfc/rfc1939.html)) is a simple protocol for downloading email from a server. The client supports all standard POP3 commands.

### Quick Start (Synchronous)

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

### Quick Start (Asynchronous)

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

### POP3 API Reference

#### Connection

| Proc | Description |
|---|---|
| `newPop3Client(host, port = Port(110), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): Pop3Client` | Create synchronous POP3 client |
| `newAsyncPop3Client(host, port = Port(110), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncPop3Client` | Create asynchronous POP3 client |
| `connect(client)` | Connect to server and read greeting |
| `close(client)` | Gracefully disconnect (sends QUIT if connected) |

#### Authentication

| Proc | Description |
|---|---|
| `login(client, username, password)` | Authenticate using USER + PASS |
| `user(client, username)` | Send USER command |
| `pass(client, password)` | Send PASS command |
| `apop(client, username, digest)` | Authenticate using APOP (MD5 challenge-response) |

#### Mailbox Operations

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
| `quit(client)` | - | Send QUIT and close connection (deletions take effect) |

### POP3 Types

```nim
type
  Pop3Response = object
    ok: bool            # true for +OK, false for -ERR
    message: string     # response text

  MessageStat = object
    count: int          # number of messages in mailbox
    size: int           # total size in octets

  MessageInfo = object
    id: int             # message number (1-based)
    size: int           # message size in octets

  MessageUid = object
    id: int             # message number
    uid: string         # unique identifier (persistent across sessions)
```

---

## IMAP Client

IMAP (Internet Message Access Protocol v4rev1, [RFC 3501](https://www.rfc-editor.org/rfc/rfc3501.html)) provides full mailbox management — folders, flags, search, and server-side message storage.

### Quick Start (Synchronous)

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

### Quick Start (Asynchronous)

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

### IMAP API Reference

#### Connection

| Proc | Description |
|---|---|
| `newImapClient(host, port = Port(143), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): ImapClient` | Create synchronous IMAP client |
| `newAsyncImapClient(host, port = Port(143), useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncImapClient` | Create asynchronous IMAP client |
| `connect(client)` | Connect to server, read greeting, extract capabilities |
| `close(client)` | Gracefully disconnect (sends LOGOUT if connected) |

#### Authentication

| Proc | Returns | Description |
|---|---|---|
| `login(client, username, password)` | - | Authenticate with LOGIN command |
| `capability(client)` | `seq[string]` | Query server capabilities |
| `logout(client)` | - | Send LOGOUT and close connection |

#### Mailbox Management

| Proc | Returns | Description |
|---|---|---|
| `select(client, mailbox)` | `MailboxStatus` | Open mailbox for read/write |
| `examine(client, mailbox)` | `MailboxStatus` | Open mailbox read-only |
| `list(client, reference, pattern)` | `seq[MailboxInfo]` | List mailboxes matching pattern |
| `lsub(client, reference, pattern)` | `seq[MailboxInfo]` | List subscribed mailboxes |
| `status(client, mailbox, items)` | `MailboxStatus` | Get mailbox status without selecting |
| `create(client, mailbox)` | - | Create a new mailbox |
| `delete(client, mailbox)` | - | Delete a mailbox |
| `rename(client, oldName, newName)` | - | Rename a mailbox |
| `subscribe(client, mailbox)` | - | Subscribe to a mailbox |
| `unsubscribe(client, mailbox)` | - | Unsubscribe from a mailbox |

#### Message Operations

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

#### UID Commands

UID variants use persistent unique identifiers instead of sequence numbers:

| Proc | Returns | Description |
|---|---|---|
| `uidFetch(client, sequence, items)` | `ImapResponse` | Fetch by UID |
| `uidSearch(client, criteria)` | `SearchResult` | Search by UID |
| `uidStore(client, sequence, action, flags)` | `ImapResponse` | Modify flags by UID |
| `uidCopy(client, sequence, mailbox)` | - | Copy by UID |

#### Read-only synchronization

After signing in, use `examineUids` to open a mailbox with `EXAMINE` and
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

Run the [local synchronization example](examples/local_uid_sync.nim) to
read UID 42 with a 1 MiB message limit and a 15-second session deadline.
The example also handles a changed UIDVALIDITY and a missing message.

```sh
nim c -r --outdir:build examples/local_uid_sync.nim
```

#### FETCH Items

The `items` parameter in `fetch`/`uidFetch` is a standard IMAP fetch data items string:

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
| `ENVELOPE` | Parsed envelope (from, to, subject, date) |
| `INTERNALDATE` | Server-assigned date |

Combine multiple items in parentheses: `"(FLAGS UID RFC822.SIZE)"`

#### Reading the original message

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
to `maxMessageBytes`. For quoted data the client counts decoded bytes as they
arrive, so an escape pair counts as one byte.

Run the [32-byte loopback example](examples/local_fetch.nim) without an account.

```sh
nim c -r --outdir:build examples/local_fetch.nim
```

#### SEARCH Criteria

The `criteria` parameter in `search`/`uidSearch` uses standard IMAP search syntax:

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

#### STORE Actions

The `action` parameter in `store`/`uidStore`:

| Action | Description |
|---|---|
| `+FLAGS` | Add flags to existing flags |
| `-FLAGS` | Remove specified flags |
| `FLAGS` | Replace all flags |
| `+FLAGS.SILENT` | Add flags, don't return updated flags |
| `-FLAGS.SILENT` | Remove flags, don't return updated flags |
| `FLAGS.SILENT` | Replace flags, don't return updated flags |

### IMAP Types

```nim
type
  ImapResponseKind = enum
    irkOk, irkNo, irkBad

  ImapResponse = object
    kind: ImapResponseKind      # OK, NO, or BAD
    tag: string                 # command tag (e.g., "A1")
    text: string                # status text
    untagged: seq[string]       # untagged data lines from server

  MailboxInfo = object
    name: string                # mailbox name (e.g., "INBOX")
    flags: seq[string]          # mailbox flags (e.g., \HasNoChildren)
    delimiter: string           # hierarchy delimiter (e.g., ".")

  MailboxStatus = object
    name: string                # mailbox name
    exists: int                 # total messages
    recent: int                 # recent (new) messages
    unseen: int                 # first unseen message number
    uidNext: int                # next UID to be assigned
    uidValidity: int            # UID validity value
    flags: seq[string]          # defined flags
    permanentFlags: seq[string] # flags that can be permanently set

  FetchResult = object
    id: int                     # sequence number
    uid: int                    # unique identifier
    flags: seq[string]          # message flags
    size: int                   # RFC822.SIZE
    headers: string             # message headers
    body: string                # message body

  SearchResult = seq[int]       # sequence numbers or UIDs
```

---

## SMTP Client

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

For async clients, await `connect`, `ehlo` and `quit`. Each returns a
`SmtpReply` with integer `code`, optional `enhancedCode` (empty when absent)
and text `lines` without status prefixes. Inspect 4xx and 5xx replies directly.
Malformed or conflicting codes raise `SmtpError`. A truncated reply raises
`IncompleteResponseError`.

### SMTP sign-in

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

The [sign-in example](examples/smtp_auth.nim) prompts for a password and
accepts `plain` or `login` as the mechanism.

```sh
nim c -d:ssl --outdir:build examples/smtp_auth.nim
build/smtp_auth smtp.example.com client.example.com alice plain
```

### SMTP envelopes

After EHLO and any required sign-in, supply the composed message, return
path and recipients separately. Only the envelope addresses determine
routing. Use bare UTF-8 addresses without spaces or angle brackets
(up to 254 bytes each). An empty return path sends `MAIL FROM:<>`.

```nim
import std/options
import nim_mail/smtp

proc submit(client: SmtpClient, message: string) =
  let envelope = client.beginEnvelope(message, "", @["ada@example.org", "bob@example.org"])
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
reconnect. If a previous envelope is still open, `beginEnvelope` sends
`RSET` before starting a new one. This includes the case where every
recipient was refused. A refused reset closes the connection and raises
`SmtpError`. Starting a new envelope abandons the previous pending message.

Before MAIL, the client checks `maxMessageBytes` against the original input.
Use lines of at most 998 bytes without NUL. Separate headers from the body
with a blank line. Input without that separator counts as body text.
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

The [mixed recipient example](examples/local_envelope.nim) runs two
independent loopback submissions with an 8-second deadline each. The first
server confirms delivery with 250. The second reads the entire message
and disconnects. Only Ada, whose RCPT succeeded, gets `deliveryUncertain`.

```sh
nim c -r --outdir:build examples/local_envelope.nim
```

### SMTP discovery

Run the [loopback example](examples/local_smtp.nim) without a mail account.

```sh
nim c -r --outdir:build examples/local_smtp.nim
```

```text
Greeting: 220
SIZE 2048
8BITMIME
QUIT: 221 2.0.0
```

## Optional MIME example

The [loopback example](examples/local_mime.nim) fetches a message by IMAP
UID and decodes its quoted-printable text with `openparser/mime`. It adds a
line containing just a dot and a binary attachment, then sends the multipart
message to a local SMTP server. The server removes SMTP dot-stuffing before
the example parses the received bytes.

With Nim 2.2.10 or newer, run the example and optional tests from the
repository root. These commands use OpenParser 0.4.12 from a local checkout
and disable SIMD so no extra Nimble packages are needed.

```sh
git clone https://github.com/openpeeps/openparser build/openparser
git -C build/openparser checkout ae3cd9685bdf436687732b9d2be1afa400d54ba4
nim c -r --outdir:build --path:build/openparser/src -d:openparserMimeNoSimd examples/local_mime.nim
nim c -r --outdir:build --path:build/openparser/src -d:openparserMimeNoSimd tests/test_mime.nim
```

The example prints the decoded text and attachment size.

```text
Café
.
End
sample.bin (5 bytes)
```

The optional tests compare the text and attachment bytes for both client
APIs. The transport modules and `nimble test` require no OpenParser checkout.

## Session limits

All clients start a monotonic session deadline in `connect()`. The
connection wait uses `connectTimeoutMs`. Each subsequent socket read or
write, including the greeting, uses `readTimeoutMs`. Progress never extends
the session. The system DNS resolver can block before socket polling begins.

```nim
import nim_mail

let limits = MailLimits(readTimeoutMs: 3_000)
let client = newAsyncPop3Client("pop.example.com", limits = limits)
```

By default, connection and read waits each have 5 seconds, a session has
15 seconds, and a message may contain up to 1 MiB. Constructors raise
`ValueError` for nonpositive limits or timeouts over 2,147,483,647 ms.

IMAP checks each advertised literal length before reading its data.
Malformed or overflowing lengths raise `ImapError`. POP3 checks the size of
the message returned by `retr` or `top` as it arrives. The count includes
CRLF between lines and excludes extra transparency dots and the final
dot line.

A timeout (`MailTimeoutError`), premature EOF (`IncompleteResponseError`),
or incoming size violation (`MessageTooLargeError`) closes the connection.
SMTP rejects oversized input locally. After DATA permission, transport
errors close the connection and return an uncertain outcome.
Call `connect()` again to start a new session.

Run the [local size checks](examples/local_limits.nim) or the
[deadline simulation](examples/session_limits.nim) without a mail account.

```sh
nim c -r --outdir:build examples/local_limits.nim
nim c -r --outdir:build examples/session_limits.nim
```

## Error Handling

Use a verified TLS client and supply the password at runtime.
Catch specific mail errors before the shared `MailError` base class.

```nim
try:
  client.connect()
  client.login("user", password)
except AuthenticationError as e:
  echo "Login failed: ", e.msg
except Pop3Error as e:
  echo "POP3 protocol error: ", e.msg
except ImapError as e:
  echo "IMAP protocol error: ", e.msg
except MailError as e:
  echo "General mail error: ", e.msg
```

Exception hierarchy:

```
IOError
  └── MailError
        ├── Pop3Error
        ├── ImapError
        ├── SmtpError
        ├── AuthenticationError
        ├── MailTlsError
        ├── MailTimeoutError
        ├── MessageTooLargeError
        └── IncompleteResponseError
```

## Common Patterns

### Download All Messages (POP3)

```nim
let client = newPop3Client("mail.example.com", Port(995), useSsl = true)
client.connect()
client.login("user@example.com", password)

let stats = client.stat()
for i in 1..stats.count:
  let content = client.retr(i)
  writeFile("message_" & $i & ".eml", content)

client.quit()
```

### Monitor Inbox for New Messages (IMAP)

```nim
let client = newImapClient("imap.example.com", Port(993), useSsl = true)
client.connect()
client.login("user@example.com", password)
let status = client.select("INBOX")

let unseen = client.search("UNSEEN")
if unseen.len > 0:
  let resp = client.fetch($unseen[0], "(BODY.PEEK[HEADER] FLAGS)")
  for line in resp.untagged:
    echo line

client.logout()
```

### Move Messages Between Folders (IMAP)

```nim
# Copy to destination, then delete from source
client.copy("1:5", "Archive")
discard client.store("1:5", "+FLAGS", @["\\Deleted"])
client.expunge()
```

## Requirements

- Nim >= 2.0.0
- No external dependencies
- For SSL/TLS: compile with `-d:ssl` (requires OpenSSL)

## Local testing

Tested on Linux x86-64 with nim-mail 0.1.0, Nim 2.4.4 (C backend,
ORC, threads on) and OpenSSL 4.1.1. Run from the repository root.
The [optional MIME tests](#optional-mime-example) run separately.

```sh
nimble integration   # Local server and client tests
nimble test          # Parser, limits and integration tests
nim doc --project -d:ssl --outdir:build/docs src/nim_mail.nim
```

`nimble test` also builds and runs separate import checks for `nim_mail`,
`nim_mail/imap`, `nim_mail/pop3` and `nim_mail/smtp` with `--noNimblePath`.

Both commands write binaries to `build/`. Loopback tests use the OpenSSL
CLI to generate temporary certificates and need no mail account. They cover
TLS trust and identity, split greetings, disconnects, deadlines and message
size boundaries for both APIs. Separate builds check that clients refuse
requested TLS without `-d:ssl` or with `-d:nimDisableCertificateValidation`.

The [local greeting example](examples/local_greetings.nim) reads IMAP
capabilities synchronously and a POP3 greeting asynchronously.

```sh
nim c -r -d:ssl --outdir:build examples/local_greetings.nim
```

```text
IMAP capabilities: @["IMAP4rev1"]
POP3 greeting: ready
```

### Optional GreenMail interoperability test

Run these commands from the repository root on Linux with a JDK (tested
with OpenJDK 25), `keytool`, OpenSSL, `sha256sum` and `curl` available.
This test runs separately from `nimble test`.

```sh
mkdir -p build
curl -fsSL -o build/greenmail-standalone-2.1.3.jar \
  https://repo.maven.apache.org/maven2/com/icegreen/greenmail-standalone/2.1.3/greenmail-standalone-2.1.3.jar
sh tests/greenmail.sh
```

The launcher checks the JAR checksum, creates a temporary TLS certificate
and starts GreenMail on ephemeral IPv4 loopback ports. Both client APIs
submit a synthetic message over SMTPS, read it by UID over IMAPS and
compare the bytes with POP3S retrieval. GreenMail adds routing headers
and consumes the final DATA line ending. The test checks the original
headers and body, including lines beginning with dots.

The launcher stops the in-memory server and removes its temporary keys
on exit. The JAR and compiled test remain in `build/` for reuse.

## Attribution and license

`nim-mail` began as a fork of [akvilary/mailclient](https://github.com/akvilary/mailclient),
an IMAP and POP3 client library for Nim written by [Andrey Smirnov](https://github.com/akvilary)
and released under the MIT License. We built `nim-mail` as a new, standalone
library on top of that codebase.

`nim-mail` is also released under the MIT License.
