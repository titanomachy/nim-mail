# Development and testing

## Local testing

Tested on Linux x86-64 with nim-mail 0.0.2, Nim 2.0.0 and 2.4.4 (C backend,
ORC, threads on) and OpenSSL 3.5.10 in the client. Run from the repository root.
The [GreenMail](#optional-greenmail-interoperability-test) and
[MIME](#optional-mime-example) tests run separately.

```sh
nimble check         # Package metadata
nimble integration   # Local server and client tests
nimble test          # Parser, limits and integration tests
nimble docs          # API reference in build/pages/index.html
```

`nimble test` also builds and runs separate import checks for `nim_mail`,
`nim_mail/imap`, `nim_mail/pop3` and `nim_mail/smtp` with `--noNimblePath`.
Keep [the import fixture](../tests/test_imports.nim) in sync with every
public async method and overload. Its exported procedure forces Nim to
generate code for the calls without making network connections. Compare
the signatures with the module indexes in `build/pages/nim_mail/*.idx`
after running `nimble docs`.

Both test tasks write binaries to `build/`. Loopback tests use the OpenSSL
CLI to generate temporary certificates and need no mail account. They cover
TLS trust and identity, split greetings, disconnects, deadlines and message
size boundaries for both APIs. Separate builds check that clients refuse
requested TLS without `-d:ssl` or with `-d:nimDisableCertificateValidation`.

The [local greeting example](../examples/local_greetings.nim) reads IMAP
capabilities synchronously and a POP3 greeting asynchronously.

```sh
nim c -r -d:ssl --outdir:build examples/local_greetings.nim
```

```text
IMAP capabilities: @["IMAP4rev1"]
2 messages, 0 recent, 0 unseen
Next predicted UID: 3
POP3 greeting: ready
First POP3 message ID: sample-id
Downloaded bytes: 6
Mailbox count after download: 1
```

## TLS shutdown

Both local suites run `tests/test_tls.nim`. The loopback server rejects
extra application bytes, missing alerts and stalled clients. A complete
sign-off must yield an incoming TLS alert. Truncated replies must still
fail explicit sign-off.

The [shutdown example](../examples/local_tls_shutdown.nim) checks alert
receipt for all three protocols. It also checks a saved POP3 UID after a
malformed QUIT reply and demonstrates how SMTP `close()` disconnects
without QUIT. The SMTP server sends its own alert first. Linux tests force
short writes, blocked sends and write errors, then check that late callbacks
leave a reused socket descriptor untouched.

Linux CI also runs a separate C server outside the coverage measurement.
Use a C11 compiler, the OpenSSL CLI and development headers and libraries
with TLS 1.2 and 1.3 enabled (`openssl` and `libssl-dev` on Ubuntu).
The Arch Linux run used OpenSSL 4.1.1 for the CLI and C server. The
client and server can load different libraries because they run in
separate processes.

```sh
nim c -r -d:ssl --outdir:build examples/local_tls_shutdown.nim
sh tests/openssl_shutdown.sh
```

The probe must reject four bare TCP disconnects. It checks the negotiated
version, both alert orders, both APIs and implicit and upgraded TLS.
Each successful session requires a complete exchange, exactly one incoming
client `close_notify`, clean TLS EOF and completed server shutdown.

| Protocol | Methods | Repetitions per combination | Required passes |
| --- | --- | --- | --- |
| IMAP | `logout()`, `close()` | 5 | 160/160 |
| POP3 | `quit()`, `close()` | 1 | 32/32 |
| SMTP | `quit()` | 1 | 16/16 |

## Optional GreenMail interoperability test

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
headers and body, including lines beginning with dots. It also requires
SMTP 221 on QUIT and explicit IMAP LOGOUT and POP3 QUIT to finish.
Both IMAP clients also listen with IDLE while a separate SMTP connection
delivers a message. The test checks the pushed EXISTS count and runs a UID
search on the same IMAP connection after DONE.

The launcher stops the in-memory server and removes its temporary keys
on exit. The JAR and compiled test remain in `build/` for reuse.

## Optional MIME example

The [loopback example](../examples/local_mime.nim) fetches a message by IMAP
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

## README recording

The [inbox demo](../examples/local_inbox.nim) uses a scripted IMAP server
on loopback. The [recording script](recordings/inbox.sh) adds color and
short pauses to the program's output. Run these commands from the repository
root to refresh the [recording](recordings/inbox.cast) and [GIF](images/inbox.gif).
Skip the first two commands to render the existing recording.

```sh
nim c --outdir:build examples/local_inbox.nim
asciinema record --headless --quiet --return --capture-env TERM \
  --window-size 36x11 --title "nim-mail | Read an IMAP message without marking it as read" \
  --command 'sh docs/recordings/inbox.sh' --overwrite docs/recordings/inbox.cast
agg --text-font-family 'JetBrainsMono Nerd Font Mono' --font-size 20 \
  --line-height 1.4 --renderer swash --theme dracula --last-frame-duration 3 \
  --select '0.01..' docs/recordings/inbox.cast docs/images/inbox.gif
```

## Coverage and GitHub Pages

Run these commands from the repository root with Bash, GCC and LCOV 2.x.
The [workflow](../.github/workflows/ci.yml) runs `nimble check`, `nimble test`
and the OpenSSL shutdown probe on Ubuntu 24.04 with Nim 2.0.0 and stable.
Only stable builds the Pages artifact and runs the optional integrations.
The macOS and Windows jobs use stable Nim for transport, both parsers,
limits, local IMAP and POP3 sessions, SMTP, IDLE and TLS shutdown.
Deployment waits for both Linux compiler jobs and both portability jobs.

```sh
nimble check
nimble docs -y
bash scripts/coverage.sh
```

The coverage script runs `nimble test` with GCC instrumentation. Each
suite and build variant has its own temporary compiler cache. LCOV keeps
only executable lines mapped to `src/**/*.nim`, including the shared
transport. Generated C, the Nim standard library, test fixtures and
examples are excluded. The badge shows the total number of hit lines
divided by the total number of instrumented lines across the package.
The optional MIME and GreenMail suites run separately from the measurement.

Open `build/pages/index.html` to browse the API. To regenerate just the SVG
from the current trace, run `bash scripts/coverage_badge.sh`. The report
stays in `build/coverage.info` and the badge in `build/pages/coverage.svg`.
Use `lcov --no-function-coverage --summary build/coverage.info` to review
the line counts. Generated C functions can share Nim source locations,
so function boundaries can produce LCOV warnings.

Pull requests build the documentation and run all checks. A newer commit
cancels the previous run for that PR. Only successful pushes to `master`
in `titanomachy/nim-mail` publish the [API reference](https://titanomachy.github.io/nim-mail/)
and [coverage badge](https://titanomachy.github.io/nim-mail/coverage.svg).
In **Settings → Pages → Build and deployment**, the source must be
**GitHub Actions**. The first successful deployment makes both URLs live.
