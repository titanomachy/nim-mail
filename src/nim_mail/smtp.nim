## Plaintext SMTP greeting and extension discovery. No authentication or delivery.
import std/[asyncdispatch, asyncnet, net, strutils]
import ./types, ./private/transport
export types

type
  SmtpReply* = object
    ## A complete reply, including refusals. Treat server text as untrusted.
    code*: int
    enhancedCode*: string ## Empty if absent.
    lines*: seq[string] ## One entry per line without status prefixes or CRLF.

  SmtpClientBase*[SocketType] = ref object
    stream: MailStream
    host*: string
    port*: Port
    limits*: MailLimits
    capabilities*: seq[string] ## Uppercase keywords with original parameters.

  SmtpClient* = SmtpClientBase[Socket]
  AsyncSmtpClient* = SmtpClientBase[AsyncSocket]

proc newSmtpClient*(host: string, port = Port(25), limits = MailLimits()): SmtpClient =
  ## Create a blocking client. The session budget starts at connect.
  limits.validate()
  SmtpClient(host: host, port: port, limits: limits)

proc newAsyncSmtpClient*(host: string, port = Port(25), limits = MailLimits()): AsyncSmtpClient =
  ## Create an asyncdispatch client with the same limits.
  limits.validate()
  AsyncSmtpClient(host: host, port: port, limits: limits)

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

proc connect*(client: SmtpClient | AsyncSmtpClient): Future[SmtpReply] {.multisync.} =
  ## Read the greeting. Only a 220 reply leaves the connection open for EHLO.
  client.close()
  client.stream = newMailStream(client.limits, client.host)
  try:
    runIo(client, client.stream.open(client.host, client.port, false, ""))
    result = runIo(client, client.stream.readReply())
    if result.code != 220:
      client.close()
  except CatchableError:
    client.close()
    raise

proc command(stream: MailStream, line: string): Future[SmtpReply] {.async.} =
  try:
    await stream.send(line & "\r\n")
    result = await stream.readReply()
    if result.code == 421:
      stream.close()
  except CatchableError:
    stream.close()
    raise

proc ehlo*(client: SmtpClient | AsyncSmtpClient, identity: string): Future[SmtpReply] {.multisync.} =
  ## Supply the client's domain or address literal. Only 250 populates capabilities.
  if identity.len notin 1..255 or not identity.allCharsInSet({'!'..'~'}):
    raise newException(ValueError, "invalid SMTP EHLO identity")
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

proc quit*(client: SmtpClient | AsyncSmtpClient): Future[SmtpReply] {.multisync.} =
  ## Send QUIT and close even if the final reply is incomplete.
  defer: client.close()
  result = runIo(client, client.stream.command("QUIT"))
