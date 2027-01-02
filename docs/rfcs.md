# Protocol reference (RFCs)

These specifications guide protocol behavior, error handling and interoperability. Where an RFC applies only to future work (such as OAuth2), it is noted below.

## POP3

- **[RFC 1939](https://www.rfc-editor.org/rfc/rfc1939) — Post Office Protocol – Version 3** — core protocol (AUTHORIZATION/TRANSACTION/UPDATE states, `+OK`/`-ERR` responses, CRLF line endings, multiline responses and byte-stuffing/dot-stuffing).
- **[RFC 2449](https://www.rfc-editor.org/rfc/rfc2449) — POP3 Extension Mechanism** — `CAPA` command and extended response codes for discovering server capabilities.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STLS` for mandatory TLS upgrades on an existing POP3 connection.
- **[RFC 5034](https://www.rfc-editor.org/rfc/rfc5034) — POP3 SASL Authentication Mechanism** — `AUTH` command for SASL authentication in POP3.

## IMAP

- **[RFC 3501](https://www.rfc-editor.org/rfc/rfc3501) — Internet Message Access Protocol – Version 4rev1** — primary specification for the IMAP client (`EXAMINE`, `UIDVALIDITY`, `UID FETCH`, `BODY.PEEK[]`, tagged/untagged responses, flags such as `\Seen` and exact `{n}\r\n` literal length handling).
- **[RFC 9051](https://www.rfc-editor.org/rfc/rfc9051) — IMAP4rev2** — modern successor clarifying RFC 3501 edge cases and stricter security requirements.
- **[RFC 2595](https://www.rfc-editor.org/rfc/rfc2595) — Using TLS with IMAP, POP3 and ACAP** — `STARTTLS` and `LOGINDISABLED` (forbidding login before a verified TLS upgrade).
- **[RFC 2177](https://www.rfc-editor.org/rfc/rfc2177) — IMAP4 IDLE command** — live mailbox updates with `idle(durationMs, onUpdate)`.

## SMTP

- **[RFC 5321](https://www.rfc-editor.org/rfc/rfc5321) — Simple Mail Transfer Protocol** — core protocol (`EHLO`/`HELO`, envelope commands `MAIL FROM` including the null return path `<>` and `RCPT TO`, `DATA`, CRLF, transparency/dot-stuffing §4.5.2, multiline replies and 2xx/4xx/5xx status codes).
- **[RFC 6409](https://www.rfc-editor.org/rfc/rfc6409) — Message Submission for Mail** — message submission from a mail client to a Message Submission Agent (port 587).
- **[RFC 3207](https://www.rfc-editor.org/rfc/rfc3207) — SMTP Service Extension for Secure SMTP over TLS** — `STARTTLS` for SMTP (including the required second `EHLO` after the TLS handshake).
- **[RFC 4954](https://www.rfc-editor.org/rfc/rfc4954) — SMTP Service Extension for Authentication** — `AUTH` command for SMTP authentication.
- **[RFC 2034](https://www.rfc-editor.org/rfc/rfc2034) & [RFC 3463](https://www.rfc-editor.org/rfc/rfc3463) — Enhanced Mail System Status Codes** — structured status codes (`2.x.x`, `4.x.x`, `5.x.x`) for accurate per-recipient reporting.
- **[RFC 6152](https://www.rfc-editor.org/rfc/rfc6152) — 8BITMIME & [RFC 6531](https://www.rfc-editor.org/rfc/rfc6531) — SMTPUTF8** — support for 8-bit message bodies and UTF-8 addresses and headers.

## TLS and certificate verification

- **[RFC 8314](https://www.rfc-editor.org/rfc/rfc8314) — Cleartext Considered Obsolete: Use of TLS for Email Submission and Access** — standard for implicit TLS on dedicated ports (IMAPS 993, POP3S 995, SMTPS 465) alongside STARTTLS, and refusing cleartext authentication.
- **[RFC 8446](https://www.rfc-editor.org/rfc/rfc8446) — TLS 1.3** *(and [RFC 5246](https://www.rfc-editor.org/rfc/rfc5246) for TLS 1.2)* — transport security and handshake.
- **[RFC 9525](https://www.rfc-editor.org/rfc/rfc9525) — Service Identity in TLS** *(obsoletes RFC 6125)* & **[RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) — X.509 PKI Certificate Profile** — certificate chain validation and server identity verification via Subject Alternative Names (SAN) for both DNS names and IP addresses.

## Authentication (SASL)

- **[RFC 4422](https://www.rfc-editor.org/rfc/rfc4422) — Simple Authentication and Security Layer (SASL)** — general authentication framework used by SMTP, IMAP and POP3.
- **[RFC 4616](https://www.rfc-editor.org/rfc/rfc4616) — The PLAIN SASL Mechanism** — `AUTH PLAIN` encoding (`\0username\0password` in Base64 per [RFC 4648](https://www.rfc-editor.org/rfc/rfc4648)) over verified TLS only.
- **`AUTH LOGIN`** *(historical de-facto convention based on `draft-murchison-sasl-login`, never published as an RFC)* — two-step Base64 username and password exchange over verified TLS only.
- **[RFC 7628](https://www.rfc-editor.org/rfc/rfc7628) — SASL Mechanisms for OAuth** — *(future work)* `OAUTHBEARER` for OAuth2 authentication.

## Message format and MIME

- **[RFC 5322](https://www.rfc-editor.org/rfc/rfc5322) — Internet Message Format** — email message structure, headers such as `From`, `Date` and `Message-ID`, CRLF line endings and line-length limits.
- **[RFC 2045](https://www.rfc-editor.org/rfc/rfc2045)–[RFC 2049](https://www.rfc-editor.org/rfc/rfc2049) — Multipurpose Internet Mail Extensions (MIME)** — `multipart/*` structure for attachments, `Content-Transfer-Encoding` (Base64, Quoted-Printable) and non-ASCII headers ([RFC 2047](https://www.rfc-editor.org/rfc/rfc2047)), handled in this repository through optional integration with `openparser/mime`.
- **[RFC 6532](https://www.rfc-editor.org/rfc/rfc6532) — Internationalized Email Headers** — direct UTF-8 support in message headers together with `SMTPUTF8`.
