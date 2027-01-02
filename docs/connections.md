# Connections, TLS and limits

All sign-in methods require verified TLS. Compile with OpenSSL support.

```sh
nim c -d:ssl your_app.nim
```

Pass a hostname or an IPv4 or IPv6 literal. Clients resolve hostnames with
`AF_UNSPEC` and try TCP addresses in system resolver order, including hosts
with only IPv6 records. All attempts share one connect deadline. A stalled
address can consume the remaining time. TLS uses the original hostname for
SNI and certificate verification. A TLS failure ends the connection.

Choose one mode for each client. The constructor flags do not change the port.

| Mode | Constructor option | IMAP | POP3 | SMTP |
| --- | --- | --- | --- | --- |
| Implicit TLS | `useSsl = true` | 993 | 995 | 465 |
| Required upgrade | `startTls = true` | STARTTLS on port 143 | STLS on port 110 | STARTTLS on port 587 |

For [SMTP submission](smtp.md#smtp-sign-in), pass your EHLO identity to
`connect` for STARTTLS. With implicit TLS, issue `ehlo` yourself.

With both options off, connections allow unauthenticated commands only.
Enabling both raises `ValueError`. All clients verify the
certificate chain and require a matching DNS or IP subject alternative name.
By default they use system trust roots. Pass `caFile` to use a PEM file
instead for that connection. Setting `caFile` alone leaves TLS off.

`connect()` raises `MailTlsError` if verification fails or the build lacks
verified TLS support. It never retries in plaintext. TCP connection and TLS
handshake share the connect deadline for implicit TLS. An upgrade gets
its own handshake timeout of `connectTimeoutMs`. The session deadline
covers the entire exchange. Expiry raises `MailTimeoutError`.

The [verified greeting example](../examples/verified_tls.nim) checks IMAP and POP3
on one host without sending credentials. Omit the last argument
to use system roots.

```sh
nim c -d:ssl --outdir:build examples/verified_tls.nim
build/verified_tls mail.example.com /path/to/ca.pem
```

## Sign in with a required upgrade

`connect()` checks the advertised capabilities and closes the connection
if the server omits or refuses the upgrade. IMAP refreshes capabilities
after STARTTLS and blocks LOGIN when the server advertises LOGINDISABLED.

The [sign-in example](../examples/secure_login.nim) prompts for a password
without echoing it and closes the session after authentication.

```sh
nim c -d:ssl --outdir:build examples/secure_login.nim
build/secure_login imap mail.example.com alice
build/secure_login pop3 mail.example.com alice /path/to/ca.pem
```

Use printable ASCII credentials for IMAP and POP3. IMAP quotes both arguments and escapes
quotes and backslashes. POP3 requires a nonempty username without spaces
and a nonempty password that may include spaces. APOP takes a 32-digit
hexadecimal digest. Invalid arguments raise `ValueError`. Rejected sign-ins
raise `AuthenticationError` without including server text.

A `MailTlsError` can identify an invalid host or CA path, buffered plaintext
after an upgrade, a missing certificate or an identity mismatch. Other
handshake failures use a generic diagnostic to keep low-level details private.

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

`maxMetadataBytes` defaults to 1 MiB per greeting or reply. It includes
line endings, IMAP untagged lines and tagged completion, POP3 status and
terminator lines for CAPA, LIST and UIDL, and all SMTP continuations.
SMTP also enforces its 512-byte reply line limit. Each command gets a fresh
budget from the limits captured at connect.

IMAP checks each advertised literal length before reading its data.
FETCH literals and decoded quoted message bytes share `maxMessageBytes`
across the entire response. Request smaller batches if needed. Other
literals count toward metadata and still obey the individual literal limit.
Malformed or overflowing lengths raise `ImapError`. POP3 checks the size of
the message returned by `retr` or `top` as it arrives. The count includes
CRLF between lines and excludes extra transparency dots and the final
dot line.

A timeout (`MailTimeoutError`), premature EOF (`IncompleteResponseError`),
or incoming size violation (`MessageTooLargeError`) closes the connection.
SMTP rejects oversized input locally. After DATA permission, transport
errors close the connection and return an uncertain outcome.
Call `connect()` again to start a new session.

Run the [local size checks](../examples/local_limits.nim) or the
[deadline simulation](../examples/session_limits.nim) without a mail account.

```sh
nim c -r --outdir:build examples/local_limits.nim
nim c -r --outdir:build examples/session_limits.nim
```

## Ending a session

| Protocol | Explicit sign-off | Cleanup on an async client |
| --- | --- | --- |
| [IMAP](imap.md) | `await client.logout()` waits for the matching tagged reply | `defer: await client.close()` attempts LOGOUT if connected |
| [POP3](pop3.md) | `await client.quit()` can commit pending deletions | `defer: await client.close()` attempts QUIT on an idle connection |
| [SMTP](smtp.md) | `let reply = await client.quit()` returns the full reply | `defer: client.close()` releases the socket locally without QUIT |

Omit `await` for blocking clients. IMAP and POP3 cleanup suppress sign-off
errors. Use explicit sign-off to detect an interrupted reply or timeout.
Deferred cleanup is safe after explicit sign-off.

After a complete final reply on an open, verified TLS connection, the client
sends `close_notify` within the smaller of `readTimeoutMs` and the remaining
session budget. It can finish without waiting for the peer's alert. A peer
disconnect during this write preserves the completed reply. An early EOF
during the reply raises `IncompleteResponseError`. Reconnect before reuse.

## Error handling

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

All protocol and transport errors below inherit from `MailError`.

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
