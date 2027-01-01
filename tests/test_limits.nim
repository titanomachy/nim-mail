import std/[monotimes, net, times, unittest]
import nim_mail

suite "Mail limits":
  test "existing constructors use the incoming mail profile":
    check newImapClient("host").limits == MailLimits()
    check newAsyncImapClient("host", Port(143), false).limits.sessionTimeoutMs == 15_000
    check newPop3Client("host").limits.maxMessageBytes == 1_048_576
    check newAsyncPop3Client("host", useSsl = false).limits == MailLimits()

  test "all clients retain custom limits":
    let limits = MailLimits(connectTimeoutMs: 1, readTimeoutMs: 2,
      sessionTimeoutMs: 3, maxMessageBytes: 1)
    check newImapClient("host", limits = limits).limits == limits
    check newAsyncImapClient("host", limits = limits).limits == limits
    check newPop3Client("host", limits = limits).limits == limits
    check newAsyncPop3Client("host", limits = limits).limits == limits

  test "invalid limits fail before connection":
    for invalid in [0, -1]:
      for limits in [MailLimits(connectTimeoutMs: invalid),
                     MailLimits(readTimeoutMs: invalid),
                     MailLimits(sessionTimeoutMs: invalid),
                     MailLimits(maxMetadataBytes: invalid),
                     MailLimits(maxMessageBytes: invalid)]:
        expect ValueError:
          discard newImapClient("host", limits = limits)

  test "read and submission deadlines expire independently":
    let
      start = getMonoTime()
      incoming = MailLimits(maxMessageBytes: 1_048_576, sessionTimeoutMs: 15_000)
      outgoing = MailLimits(sessionTimeoutMs: 8_000)
    proc checkDeadline(limits: MailLimits, expectedMs: int) =
      let session = startSession(limits, start)
      let expiry = start + initDuration(milliseconds = expectedMs)
      check session.waitMs(20_000, start) == expectedMs
      check session.waitMs(20_000, expiry - initDuration(milliseconds = 1)) == 1
      expect MailTimeoutError:
        discard session.waitMs(20_000, expiry)

    checkDeadline(newImapClient("host", limits = incoming).limits, 15_000)
    checkDeadline(newAsyncImapClient("host", limits = incoming).limits, 15_000)
    checkDeadline(newPop3Client("host", limits = incoming).limits, 15_000)
    checkDeadline(newAsyncPop3Client("host", limits = incoming).limits, 15_000)
    checkDeadline(newSmtpClient("host", limits = outgoing).limits, 8_000)
    checkDeadline(newAsyncSmtpClient("host", limits = outgoing).limits, 8_000)

  test "each read shares the original deadline":
    let
      start = getMonoTime()
      limits = MailLimits(connectTimeoutMs: 20, readTimeoutMs: 4, sessionTimeoutMs: 10)
      session = startSession(limits, start)
    check session.waitMs(limits.connectTimeoutMs, start) == 10
    for elapsed in [0, 4, 8]:
      let now = start + initDuration(milliseconds = elapsed)
      check session.waitMs(limits.readTimeoutMs, now) == min(4, 10 - elapsed)
    for elapsed in [10, 11]:
      expect MailTimeoutError:
        discard session.waitMs(limits.readTimeoutMs, start + initDuration(milliseconds = elapsed))

  test "fractional milliseconds never extend the budget":
    let start = getMonoTime()
    let session = startSession(MailLimits(sessionTimeoutMs: 2), start)
    check session.waitMs(2, start + initDuration(nanoseconds = 1)) == 1
    expect MailTimeoutError:
      discard session.waitMs(2, start + initDuration(microseconds = 1001))
    expect ValueError:
      discard session.waitMs(0, start)

  test "largest supported timeout fits the deadline":
    let start = getMonoTime()
    let maximum = high(int32).int
    let session = startSession(MailLimits(sessionTimeoutMs: maximum), start)
    check session.waitMs(maximum, start) == maximum
    when sizeof(int) > 4:
      expect ValueError:
        discard startSession(MailLimits(sessionTimeoutMs: maximum + 1))

  test "specific failures remain catchable as mail and I/O errors":
    proc failWith(error: ref MailError) =
      raise error

    template checkFailure(kind: typedesc) =
      expect MailError:
        failWith(newException(kind, "test"))
      expect IOError:
        failWith(newException(kind, "test"))
    checkFailure(MailTlsError)
    checkFailure(AuthenticationError)
    checkFailure(MailTimeoutError)
    checkFailure(MessageTooLargeError)
    checkFailure(IncompleteResponseError)
    checkFailure(ImapError)
    checkFailure(Pop3Error)
    expect AuthenticationError:
      failWith(newAuthError("test"))

  test "SMTP exposes TLS configuration and a typed error":
    let implicit = newSmtpClient("host", useSsl = true, caFile = "trusted.pem")
    let upgrade = newAsyncSmtpClient("host", startTls = true, caFile = "trusted.pem")
    check implicit.useSsl and not implicit.startTls
    check upgrade.startTls and not upgrade.useSsl
    check implicit.caFile == "trusted.pem" and upgrade.caFile == implicit.caFile
    let error: ref SmtpError = newSmtpError("rejected")
    check error.msg == "rejected"
