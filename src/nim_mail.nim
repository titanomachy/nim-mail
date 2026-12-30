## nim_mail - IMAP, POP3 and SMTP client library for Nim.
##
## Transport accepts raw message bytes. For optional MIME decoding and
## composition with OpenParser, see `examples/local_mime.nim`.
##
## Usage:
##   ```nim
##   import nim_mail
##   ```

import nim_mail/[types, pop3, imap, smtp]
export types, pop3, imap, smtp
