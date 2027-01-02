## Read mail over IMAP or POP3 and submit messages over SMTP.
## Import `nim_mail` for all three protocols or choose a module below.
## Each protocol provides blocking and async clients.
##
## * [IMAP](nim_mail/imap.html) — use `examineUids` and `uidSource` to
##   retrieve the original message without changing its flags. To update
##   flags in a writable mailbox, use `store` by sequence number or
##   `uidStore` by UID. Both accept arrays and sequences on either client.
## * [POP3](nim_mail/pop3.html) — use `uidl` to identify messages across
##   sessions and `retr` to download by message number.
## * [SMTP](nim_mail/smtp.html) — check `beginEnvelope` for accepted
##   recipients, then call `sendData` once and inspect each outcome.
## * [Limits and errors](nim_mail/types.html) — configure per-connection
##   deadlines and message sizes with `MailLimits`.
##
## Compile with `-d:ssl` for sign-in. Choose implicit TLS with `useSsl`
## or a mandatory upgrade with `startTls`. Set the port explicitly for
## implicit TLS. Both options verify the host and certificate chain.
##
## See the [quick start and examples](https://github.com/titanomachy/nim-mail#quick-start)
## for local demonstrations, including optional MIME support with OpenParser.

import nim_mail/[types, pop3, imap, smtp]
export types, pop3, imap, smtp
