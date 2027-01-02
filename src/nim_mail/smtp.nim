## SMTP greeting, extension discovery, verified TLS authentication and message submission.
## Complete each operation before starting the next one on this client.
## Check for a successful EHLO before MAIL. When the final DATA reply is
## lost, verify acceptance before retrying to avoid duplicate delivery.
## See the [SMTP guide](https://github.com/titanomachy/nim-mail/blob/master/docs/smtp.md).
import std/[asyncdispatch, asyncnet, base64, net, options, strutils]
from std/unicode import validateUtf8
import ./types, ./private/transport
export types

type
  SmtpReply* = object
    ## A complete reply, including refusals. Treat server text as untrusted.
    code*: int
    enhancedCode*: string ## Empty if absent.
    lines*: seq[string] ## One entry per line without status prefixes or CRLF.

  SmtpRecipientStatus* = enum
    rcptAccepted, rcptTemporaryFailure, rcptPermanentFailure

  SmtpRecipient* = object
    address*: string
    reply*: SmtpReply
    status*: SmtpRecipientStatus

  SmtpTransfer* = object
    ## Original message and only the addresses accepted for this transaction.
    message*: string
    recipients*: seq[string]

  SmtpEnvelope* = object
    senderReply*: SmtpReply
    recipients*: seq[SmtpRecipient] ## In command order, only attempted addresses.
    pending*: Option[SmtpTransfer] ## Eligibility for DATA, never proof of delivery.

  SmtpOutcome* = enum
    deliveryAccepted, deliveryRefused, deliveryUncertain

  SmtpDelivery* = object
    ## DATA refusal or final reply. Absent when acceptance is uncertain.
    reply*: Option[SmtpReply]
    recipients*: seq[tuple[recipient: SmtpRecipient, outcome: SmtpOutcome]]

  SmtpPhase = enum
    needsEhlo, readyForMail, envelopeOpen

  SmtpClientBase*[SocketType] = ref object
    stream: MailStream
    busy: bool
    phase: SmtpPhase
    transaction: SmtpEnvelope
    host*: string
    port*: Port
    limits*: MailLimits
    useSsl*, startTls*: bool
    caFile*: string
    capabilities*: seq[string] ## Uppercase keywords with original parameters.

  SmtpClient* = SmtpClientBase[Socket]
  AsyncSmtpClient* = SmtpClientBase[AsyncSocket]

proc newSmtpClient*(host: string, port = Port(25), limits = MailLimits(),
                    useSsl = false, caFile = "", startTls = false): SmtpClient =
  ## Choose useSsl for implicit TLS or startTls for a required upgrade.
  ## caFile replaces system trust roots. The session budget starts at connect.
  limits.validate()
  SmtpClient(host: host, port: port, limits: limits,
             useSsl: useSsl, caFile: caFile, startTls: startTls)

proc newAsyncSmtpClient*(host: string, port = Port(25), limits = MailLimits(),
                         useSsl = false, caFile = "", startTls = false): AsyncSmtpClient =
  ## Async version of newSmtpClient with the same TLS options and limits.
  limits.validate()
  AsyncSmtpClient(host: host, port: port, limits: limits,
                  useSsl: useSsl, caFile: caFile, startTls: startTls)

proc close*(client: SmtpClient | AsyncSmtpClient) =
  ## Release the socket locally without sending QUIT. Call directly even
  ## on AsyncSmtpClient. Use quit() first for an orderly TLS shutdown.
  client.stream.close()
  client.phase = needsEhlo
  client.transaction = SmtpEnvelope()
  client.capabilities.setLen(0)

proc enhancedPrefix(text: string, code: int): string =
  if text.len < 5 or text[0] notin {'2', '4', '5'} or ord(text[0]) - ord('0') != code div 100:
    return
  let token = text.split(' ', maxsplit = 1)[0]
  let parts = token.split('.')
  if parts.len != 3 or parts[0].len != 1:
    return
  for part in parts:
    if part.len notin 1..3 or not part.allCharsInSet(Digits):
      return
  return token

proc readReply(stream: MailStream): Future[SmtpReply] {.async.} =
  let budget = stream.responseBudget()
  while true:
    # RFC 5321 limits reply lines to 512 bytes including CRLF.
    let line = await stream.readLine(budget, 511)
    if line.len < 3 or line[0] notin {'2'..'5'} or line[1] notin {'0'..'5'} or
        line[2] notin Digits or (line.len > 3 and line[3] notin {' ', '-'}):
      raise newSmtpError("malformed SMTP reply")
    let code = parseInt(line[0..2])
    if result.code != 0 and result.code != code:
      raise newSmtpError("inconsistent SMTP reply codes")
    result.code = code
    var text = if line.len > 4: line[4..^1] else: ""
    let enhanced = enhancedPrefix(text, code)
    if enhanced.len > 0:
      if result.lines.len == 0:
        result.enhancedCode = enhanced
      if enhanced == result.enhancedCode:
        text = text[enhanced.len..^1].strip(leading = true, trailing = false)
    result.lines.add(text)
    if line.len == 3 or line[3] == ' ':
      return

template runIo(client, operation: untyped): untyped =
  when client is SmtpClient:
    waitFor operation
  else:
    await operation

proc command(stream: MailStream, line: string): Future[SmtpReply] {.async.} =
  try:
    await stream.send(line & "\r\n")
    result = await stream.readReply()
    if result.code == 421:
      stream.close()
  except CatchableError:
    stream.close()
    raise

proc validateIdentity(identity: string) =
  if identity.len notin 1..255 or not identity.allCharsInSet({'!'..'~'}):
    raise newException(ValueError, "invalid SMTP EHLO identity")

template beginOperation(client: untyped) =
  # waitFor can also re-enter a blocking client through a dispatcher callback.
  if client.busy:
    raise newSmtpError("SMTP operation already in progress")
  client.busy = true
  defer: client.busy = false

proc negotiate(client: SmtpClient | AsyncSmtpClient, identity: string): Future[SmtpReply] {.multisync.} =
  validateIdentity(identity)
  client.phase = needsEhlo
  client.transaction = SmtpEnvelope()
  client.capabilities.setLen(0)
  result = runIo(client, client.stream.command("EHLO " & identity))
  if result.code == 250:
    client.phase = readyForMail
    # The first line identifies the server, even for single-line replies.
    for i in 1..<result.lines.len:
      let extension = result.lines[i].split(' ', maxsplit = 1)
      if extension[0].len > 0:
        client.capabilities.add(extension[0].toUpperAscii)
        if extension.len == 2:
          client.capabilities[^1].add(" " & extension[1])

proc ehlo*(client: SmtpClient | AsyncSmtpClient, identity: string): Future[SmtpReply] {.multisync.} =
  ## Supply the client's domain or address literal. Only 250 populates capabilities.
  beginOperation(client)
  result = await client.negotiate(identity)

proc connect*(client: SmtpClient | AsyncSmtpClient,
              startTlsIdentity = ""): Future[SmtpReply] {.multisync.} =
  ## Return the greeting. With startTls, supply the client's EHLO identity.
  ## A 220 then guarantees a verified upgrade and a fresh successful EHLO.
  beginOperation(client)
  client.close()
  validateTlsMode(client.useSsl, client.startTls)
  if client.startTls:
    validateIdentity(startTlsIdentity)
  elif startTlsIdentity.len > 0:
    raise newException(ValueError, "STARTTLS identity requires startTls")
  client.stream = newMailStream(client.limits)
  try:
    runIo(client, client.stream.open(client.host, client.port, client.useSsl, client.caFile))
    result = runIo(client, client.stream.readReply())
    if result.code != 220:
      client.close()
      return
    if client.startTls:
      let initial = await client.negotiate(startTlsIdentity)
      if initial.code != 250 or "STARTTLS" notin client.capabilities:
        raise newException(MailTlsError, "SMTP STARTTLS unavailable")
      client.phase = needsEhlo
      client.capabilities.setLen(0)
      let response = runIo(client, client.stream.command("STARTTLS"))
      if response.code != 220:
        raise newException(MailTlsError, "SMTP STARTTLS refused")
      runIo(client, client.stream.upgrade(client.host, client.caFile))
      let secure = await client.negotiate(startTlsIdentity)
      if secure.code != 250:
        raise newSmtpError("SMTP EHLO failed after STARTTLS")
  except CatchableError:
    client.close()
    raise

proc requireAuth(client: SmtpClient | AsyncSmtpClient, mechanism, username, password: string) =
  client.stream.requireTls()
  for value in [username, password]:
    if value.len == 0 or value.find({'\0', '\r', '\n'}) >= 0:
      raise newException(ValueError, "invalid SMTP credentials")
  for extension in client.capabilities:
    let fields = extension.toUpperAscii.splitWhitespace()
    if fields.len > 0 and fields[0] == "AUTH" and mechanism in fields[1..^1]:
      return
  raise newAuthError("SMTP AUTH mechanism unavailable")

proc authStep(stream: MailStream, line: string, expected: int) {.async.} =
  let response = await stream.command(line)
  if response.code != expected:
    # An unexpected challenge leaves the server waiting for credential data.
    if response.code == 334:
      stream.close()
    raise newAuthError("SMTP authentication failed")

proc authPlain*(client: SmtpClient | AsyncSmtpClient,
                username, password: string) {.multisync.} =
  ## Authenticate over verified TLS after EHLO advertises PLAIN.
  beginOperation(client)
  let stream = client.stream
  client.requireAuth("PLAIN", username, password)
  let payload = encode("\0" & username & "\0" & password)
  # RFC 4954 omits the initial response if the command would exceed 512 bytes.
  if "AUTH PLAIN ".len + payload.len + 2 > 512:
    runIo(client, stream.authStep("AUTH PLAIN", 334))
    runIo(client, stream.authStep(payload, 235))
  else:
    runIo(client, stream.authStep("AUTH PLAIN " & payload, 235))

proc authLogin*(client: SmtpClient | AsyncSmtpClient,
                username, password: string) {.multisync.} =
  ## Send each LOGIN response only after a challenge over verified TLS.
  beginOperation(client)
  let stream = client.stream
  client.requireAuth("LOGIN", username, password)
  runIo(client, stream.authStep("AUTH LOGIN", 334))
  runIo(client, stream.authStep(encode(username), 334))
  runIo(client, stream.authStep(encode(password), 235))

func validUtf8Text(value: string): bool =
  # validateUtf8 checks continuation bytes. Enforce the remaining RFC 3629
  # scalar boundaries on three- and four-byte sequences.
  if validateUtf8(value) != -1: return false
  for i, c in value:
    case c
    of '\xe0':
      if value[i+1] < '\xa0': return false
    of '\xed':
      if value[i+1] >= '\xa0': return false
    of '\xf0':
      if value[i+1] < '\x90': return false
    of '\xf4':
      if value[i+1] >= '\x90': return false
    of '\xf5'..'\xff': return false
    else: discard
  return true

proc validateMailbox(address: string) =
  # Reserve two bytes of the 256-byte path for the angle brackets.
  if address.len notin 1..254 or not validUtf8Text(address) or
      address.find({'\0'..' ', '\x7f', '<', '>'}) >= 0:
    raise newException(ValueError, "invalid SMTP envelope address")

func hasHighBytes(value: string): bool =
  value.find({'\x80'..'\xff'}) >= 0

func canonicalMessage(message: string): string =
  for line in message.splitLines():
    # RFC 5321 allows 1000 bytes including CRLF, before dot-stuffing.
    if line.len > 998:
      raise newException(ValueError, "SMTP message line exceeds 998 bytes")
    result.add(line)
    result.add("\r\n")
  # splitLines yields an empty final field after a trailing line break.
  if message.len == 0 or message[^1] in {'\r', '\n'}:
    result.setLen(result.len - 2)

proc mailParameters(message: string, internationalPath: bool,
                    capabilities: seq[string]): string =
  # An empty first line ends the headers before any paragraph breaks.
  let separator = if message.startsWith("\r\n"): -1 else: message.find("\r\n\r\n")
  let headers = if separator < 0: "" else: message[0..<separator]
  let body = if separator < 0: message else: message[separator + 4..^1]
  if not validUtf8Text(headers) or '\0' in message:
    raise newException(ValueError, "invalid SMTP message")
  if body.hasHighBytes:
    if "8BITMIME" notin capabilities:
      raise newSmtpError("SMTP requires 8BITMIME")
    result.add(" BODY=8BITMIME")
  if internationalPath or headers.hasHighBytes:
    if "SMTPUTF8" notin capabilities:
      raise newSmtpError("SMTP requires SMTPUTF8")
    result.add(" SMTPUTF8")

proc envelopeCommand(stream: MailStream, line: string): Future[SmtpReply] {.async.} =
  result = await stream.command(line)
  if result.code div 100 == 3:
    stream.close()
    raise newSmtpError("unexpected SMTP continuation during envelope")

proc beginEnvelope*(client: SmtpClient | AsyncSmtpClient, message, returnPath: string,
                    recipients: seq[string]): Future[SmtpEnvelope] {.multisync.} =
  ## Issue MAIL FROM and one RCPT TO per address after EHLO. Use bare UTF-8
  ## addresses and an empty returnPath for <>. Validate before sending MAIL.
  ## Non-ASCII paths or headers require SMTPUTF8 and 8-bit bodies require
  ## 8BITMIME. Input without a blank separator is treated as body text.
  ## A leading blank line starts the body immediately.
  ## Once this call owns the client, even a validation failure cancels the
  ## previous pending transfer. Only a valid replacement sends RSET.
  ## Message headers never determine routing. No DATA or message bytes are sent.
  beginOperation(client)
  client.transaction = SmtpEnvelope()
  if returnPath.len > 0:
    validateMailbox(returnPath)
  if recipients.len == 0:
    raise newException(ValueError, "SMTP requires at least one recipient")
  var internationalPath = returnPath.hasHighBytes
  for address in recipients:
    validateMailbox(address)
    internationalPath = internationalPath or address.hasHighBytes

  let stream = client.stream
  if not stream.isOpen:
    raise newException(IncompleteResponseError, "mail connection closed")
  if client.phase == needsEhlo:
    raise newSmtpError("SMTP requires a successful EHLO before MAIL")
  if message.len > stream.limits.maxMessageBytes:
    raise newException(MessageTooLargeError, "SMTP message exceeds configured limit")
  let parameters = mailParameters(canonicalMessage(message),
                                  internationalPath, client.capabilities)
  if client.phase == envelopeOpen:
    # Even an envelope with no accepted recipients is still open at the server.
    let reset = runIo(client, stream.command("RSET"))
    if reset.code != 250:
      client.close()
      raise newSmtpError("SMTP transaction reset failed")
    client.phase = readyForMail
  result.senderReply = runIo(client, stream.envelopeCommand("MAIL FROM:<" & returnPath & ">" & parameters))
  if result.senderReply.code div 100 != 2:
    return

  client.phase = envelopeOpen
  var accepted: seq[string]
  for address in recipients:
    let reply = runIo(client, stream.envelopeCommand("RCPT TO:<" & address & ">"))
    let status = case reply.code div 100
      of 2: rcptAccepted
      of 4: rcptTemporaryFailure
      else: rcptPermanentFailure
    result.recipients.add(SmtpRecipient(address: address, reply: reply, status: status))
    if reply.code == 421:
      # The server closed the transaction, including any earlier acceptances.
      return
    if status == rcptAccepted:
      accepted.add(address)
  if accepted.len > 0:
    result.pending = some(SmtpTransfer(message: message, recipients: accepted))
    client.transaction = result

func dataFrame(message: string): string =
  let canonical = canonicalMessage(message)
  if canonical.startsWith("."):
    result.add('.')
  result.add(canonical.replace("\r\n.", "\r\n.."))
  result.add(".\r\n")

proc transfer(client: SmtpClient | AsyncSmtpClient, message: string): Future[Option[SmtpReply]] {.async.} =
  let stream = client.stream
  let permission = await stream.command("DATA")
  if permission.code div 100 in {4, 5}:
    return some(permission)
  if permission.code != 354:
    stream.close()
    raise newSmtpError("unexpected SMTP DATA response")

  # Once the terminator may have reached the server, retry risks duplicates.
  try:
    await stream.send(dataFrame(message))
    let final = await stream.readReply()
    client.phase = readyForMail
    if final.code == 421 or final.code div 100 == 3:
      stream.close()
    if final.code div 100 != 3:
      return some(final)
  except CatchableError:
    stream.close()
  return none(SmtpReply)

proc sendData*(client: SmtpClient | AsyncSmtpClient): Future[SmtpDelivery] {.multisync.} =
  ## Consume the current pending envelope exactly once. A positive final
  ## reply means server acceptance. Never automatically retry an uncertain
  ## transfer. Earlier RCPT refusals retain their original replies.
  beginOperation(client)
  let envelope = move(client.transaction)
  if envelope.pending.isNone:
    raise newSmtpError("no pending SMTP envelope")
  result.reply = runIo(client, client.transfer(envelope.pending.get.message))
  let outcome =
    if result.reply.isNone: deliveryUncertain
    elif result.reply.get.code div 100 == 2: deliveryAccepted
    else: deliveryRefused
  for recipient in envelope.recipients:
    result.recipients.add((recipient,
      if recipient.status == rcptAccepted: outcome else: deliveryRefused))

proc quit*(client: SmtpClient | AsyncSmtpClient): Future[SmtpReply] {.multisync.} =
  ## Return the complete QUIT reply, including refusals. Flush TLS
  ## close_notify before returning unless 421 already closed the stream.
  ## An incomplete reply closes the stream and raises an error.
  beginOperation(client)
  defer: client.close()
  result = runIo(client, client.stream.command("QUIT"))
  if client.stream.isOpen:
    runIo(client, client.stream.shutdownAfterReply())
