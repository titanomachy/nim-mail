## nim_mail - IMAP, POP3 and SMTP client library for Nim.
##
## Transport accepts raw message bytes. For optional MIME decoding and
## composition with OpenParser, see `examples/local_mime.nim`.
##
## Set MailLimits per connection. See examples/local_uid_sync.nim for
## read-only UID retrieval and examples/local_envelope.nim for handling
## deliveryUncertain when the server disconnects after DATA.
##
## Usage:
##   ```nim
##   import nim_mail
##   ```

import nim_mail/[types, pop3, imap, smtp]
export types, pop3, imap, smtp
