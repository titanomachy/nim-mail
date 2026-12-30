## SMTP greeting, extension discovery, verified TLS authentication and envelope negotiation.
import std/[asyncdispatch, asyncnet, base64, net, options, strutils]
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

  SmtpClientBase*[SocketType] = ref object
    stream: MailStream
    host*: string
    port*: Port
    limits*: MailLimits
    useSsl, startTls: bool
    caFile: string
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
  ## Release the socket locally without sending QUIT.
  client.stream.close()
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
  while true:
    # RFC 5321 limits reply lines to 512 bytes including CRLF.
    let line = await stream.readLine(511)
    if line.len < 3 or line[0] notin {'2'..'5'} or line[1] notin {'0'..'5'} or
        line[2] notin Digits or (line.len > 3 and line[3] notin {' ', '-'}):
      raise newException(SmtpError, "malformed SMTP reply")
    let code = parseInt(line[0..2])
    if result.code != 0 and result.code != code:
      raise newException(SmtpError, "inconsistent SMTP reply codes")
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

proc ehlo*(client: SmtpClient | AsyncSmtpClient, identity: string): Future[SmtpReply] {.multisync.} =
  ## Supply the client's domain or address literal. Only 250 populates capabilities.
  validateIdentity(identity)
  client.capabilities.setLen(0)
  result = runIo(client, client.stream.command("EHLO " & identity))
  if result.code == 250:
    # The first line identifies the server, even for single-line replies.
    for i in 1..<result.lines.len:
      let extension = result.lines[i].split(' ', maxsplit = 1)
      if extension[0].len > 0:
        client.capabilities.add(extension[0].toUpperAscii)
        if extension.len == 2:
          client.capabilities[^1].add(" " & extension[1])

proc connect*(client: SmtpClient | AsyncSmtpClient,
              startTlsIdentity = ""): Future[SmtpReply] {.multisync.} =
  ## Return the greeting. With startTls, supply the client's EHLO identity.
  ## A 220 then guarantees a verified upgrade and a fresh successful EHLO.
  client.close()
  validateTlsMode(client.useSsl, client.startTls)
  if client.startTls:
    validateIdentity(startTlsIdentity)
  elif startTlsIdentity.len > 0:
    raise newException(ValueError, "STARTTLS identity requires startTls")
  client.stream = newMailStream(client.limits, client.host)
  try:
    runIo(client, client.stream.open(client.host, client.port, client.useSsl, client.caFile))
    result = runIo(client, client.stream.readReply())
    if result.code != 220:
      client.close()
      return
    if client.startTls:
      let initial = await client.ehlo(startTlsIdentity)
      if initial.code != 250 or "STARTTLS" notin client.capabilities:
        raise newException(MailTlsError, "SMTP STARTTLS unavailable")
      client.capabilities.setLen(0)
      let response = runIo(client, client.stream.command("STARTTLS"))
      if response.code != 220:
        raise newException(MailTlsError, "SMTP STARTTLS refused")
      runIo(client, client.stream.upgrade(client.host, client.caFile))
      let secure = await client.ehlo(startTlsIdentity)
      if secure.code != 250:
        raise newException(SmtpError, "SMTP EHLO failed after STARTTLS")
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
  let stream = client.stream
  client.requireAuth("LOGIN", username, password)
  runIo(client, stream.authStep("AUTH LOGIN", 334))
  runIo(client, stream.authStep(encode(username), 334))
  runIo(client, stream.authStep(encode(password), 235))

proc validateMailbox(address: string) =
  # Reserve two bytes of the 256-byte path for the angle brackets.
  if address.len notin 1..254 or not address.allCharsInSet({'!'..'~'} - {'<', '>'}):
    raise newException(ValueError, "invalid SMTP envelope address")

proc envelopeCommand(stream: MailStream, line: string): Future[SmtpReply] {.async.} =
  result = await stream.command(line)
  if result.code div 100 == 3:
    stream.close()
    raise newException(SmtpError, "unexpected SMTP continuation during envelope")

proc beginEnvelope*(client: SmtpClient | AsyncSmtpClient, message, returnPath: string,
                    recipients: seq[string]): Future[SmtpEnvelope] {.multisync.} =
  ## Issue MAIL FROM and one RCPT TO per address after EHLO. Use bare ASCII
  ## addresses and an empty returnPath for <>. Validate before sending MAIL.
  ## Message headers never determine routing. No DATA or message bytes are sent.
  if returnPath.len > 0:
    validateMailbox(returnPath)
  if recipients.len == 0:
    raise newException(ValueError, "SMTP requires at least one recipient")
  for address in recipients:
    validateMailbox(address)

  let stream = client.stream
  result.senderReply = runIo(client, stream.envelopeCommand("MAIL FROM:<" & returnPath & ">"))
  if result.senderReply.code div 100 != 2:
    return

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

proc quit*(client: SmtpClient | AsyncSmtpClient): Future[SmtpReply] {.multisync.} =
  ## Send QUIT and close even if the final reply is incomplete.
  defer: client.close()
  result = runIo(client, client.stream.command("QUIT"))
