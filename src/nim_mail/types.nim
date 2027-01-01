## Limits and errors shared by IMAP, POP3 and SMTP. The session budget
## starts at connect and continues across commands, even while idle.
## See the [connection guide](https://github.com/titanomachy/nim-mail/blob/master/docs/connections.md).

import std/[monotimes, times]

type
  MailLimits* = object
    ## Positive millisecond budgets and byte ceiling for one mail session.
    connectTimeoutMs*: int = 5_000
    readTimeoutMs*: int = 5_000
    sessionTimeoutMs*: int = 15_000
    maxMessageBytes*: int = 1_048_576
    maxMetadataBytes*: int = 1_048_576 ## Per server reply, including line endings.

  MailSession* = object
    deadline: MonoTime

  MailError* = object of IOError
  MailTimeoutError* = object of MailError
  MailTlsError* = object of MailError
  MessageTooLargeError* = object of MailError
  IncompleteResponseError* = object of MailError
  SmtpError* = object of MailError
  Pop3Error* = object of MailError
  ImapError* = object of MailError
  AuthenticationError* = object of MailError

proc newMailError*(msg: string): ref MailError =
  newException(MailError, msg)

proc newSmtpError*(msg: string): ref SmtpError =
  newException(SmtpError, msg)

proc newPop3Error*(msg: string): ref Pop3Error =
  newException(Pop3Error, msg)

proc newImapError*(msg: string): ref ImapError =
  newException(ImapError, msg)

proc newAuthError*(msg: string): ref AuthenticationError =
  newException(AuthenticationError, msg)

proc validate*(limits: MailLimits) =
  ## Reject disabled limits and timeouts outside the socket timer range.
  for timeout in [limits.connectTimeoutMs, limits.readTimeoutMs, limits.sessionTimeoutMs]:
    if timeout < 1 or timeout > high(int32):
      raise newException(ValueError, "mail timeouts must be 1..2147483647 ms")
  if limits.maxMetadataBytes < 1:
    raise newException(ValueError, "maxMetadataBytes must be positive")
  if limits.maxMessageBytes < 1:
    raise newException(ValueError, "maxMessageBytes must be positive")

proc startSession*(limits: MailLimits, now = getMonoTime()): MailSession =
  ## Start once before connecting. Reuse this deadline across all waits.
  limits.validate()
  result.deadline = now + initDuration(milliseconds = limits.sessionTimeoutMs)

proc waitMs*(session: MailSession, timeoutMs: int, now = getMonoTime()): int =
  ## Cap an operation at the remaining whole milliseconds. Fail early when
  ## even a one-millisecond wait could exceed the deadline.
  if timeoutMs < 1:
    raise newException(ValueError, "operation timeout must be positive")
  let remaining = (session.deadline - now).inMilliseconds
  if remaining < 1:
    raise newException(MailTimeoutError, "mail session deadline exhausted")
  result = int(min(timeoutMs.int64, remaining))
