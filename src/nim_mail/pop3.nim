## Use `stat` for mailbox totals and `uidl` for identifiers that survive
## reconnects. Pass the current message number to `retr` or `top`.
## Overlapping operations raise Pop3Error. Idle close attempts QUIT, which
## can commit deletions. During another command, close aborts the connection.
## See the [POP3 guide](https://github.com/titanomachy/nim-mail/blob/master/docs/pop3.md).

import std/[net, asyncnet, asyncdispatch, strutils]
import ./types, ./private/transport
export types

type
  Pop3ClientBase*[SocketType] = ref object
    stream: MailStream
    busy: bool
    host*: string
    port*: Port
    useSsl*, startTls*: bool
    limits*: MailLimits
    greeting*: string
    caFile*: string

  Pop3Client* = Pop3ClientBase[Socket]
  AsyncPop3Client* = Pop3ClientBase[AsyncSocket]

  Pop3Response* = object
    ok*: bool
    message*: string

  MessageStat* = object
    count*: int
    size*: int

  MessageInfo* = object
    id*: int
    size*: int

  MessageUid* = object
    id*: int
    uid*: string

# ---------------------------------------------------------------------------
# Constructors
# ---------------------------------------------------------------------------

proc newPop3Client*(host: string, port = Port(110),
                    useSsl = false, limits = MailLimits(), caFile = "", startTls = false): Pop3Client =
  ## Choose useSsl for implicit TLS or startTls for a required upgrade.
  ## Both verify the host with system roots or caFile and require -d:ssl.
  limits.validate()
  result = Pop3Client(host: host, port: port, useSsl: useSsl,
                      limits: limits, caFile: caFile, startTls: startTls)

proc newAsyncPop3Client*(host: string, port = Port(110),
                         useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncPop3Client =
  ## Choose useSsl for implicit TLS or startTls for a required upgrade.
  ## Both verify the host with system roots or caFile and require -d:ssl.
  limits.validate()
  result = AsyncPop3Client(host: host, port: port, useSsl: useSsl,
                           limits: limits, caFile: caFile, startTls: startTls)

# ---------------------------------------------------------------------------
# Parsing (pure functions — no I/O)
# ---------------------------------------------------------------------------

type ReplyStatus = enum
  statusOk, statusError, statusUnknown

func replyStatus(line: string): ReplyStatus =
  if line == "+OK" or line.startsWith("+OK "): statusOk
  elif line == "-ERR" or line.startsWith("-ERR "): statusError
  else: statusUnknown

proc parseResponse*(line: string): Pop3Response =
  ## Preserve unknown status lines verbatim as unsuccessful replies.
  case replyStatus(line)
  of statusOk:
    result.ok = true
    if line.len > 3:
      result.message = line[4..^1]
  of statusError:
    if line.len > 4:
      result.message = line[5..^1]
  of statusUnknown:
    result.message = line

proc metadataFields(line: string): tuple[first, second: string] =
  let fields = line.splitWhitespace(maxsplit = 2)
  if fields.len < 2:
    raise newPop3Error("Missing POP3 metadata field")
  (fields[0], fields[1])

proc metadataNumber(field: string): int =
  if not field.allCharsInSet(Digits):
    raise newPop3Error("Invalid POP3 metadata number")
  try:
    result = parseInt(field)
  except ValueError:
    raise newPop3Error("POP3 metadata number out of range")

proc parseStat*(response: string): MessageStat =
  ## Parse the STAT count and size. Missing or invalid fields raise Pop3Error.
  let (count, size) = metadataFields(response)
  MessageStat(count: metadataNumber(count), size: metadataNumber(size))

proc parseMessageInfo*(line: string): MessageInfo =
  ## Parse a LIST entry. Missing or invalid fields raise Pop3Error.
  let (id, size) = metadataFields(line)
  MessageInfo(id: metadataNumber(id), size: metadataNumber(size))

proc parseList*(lines: seq[string]): seq[MessageInfo] =
  for line in lines:
    let stripped = line.strip()
    if stripped.len > 0:
      result.add(parseMessageInfo(stripped))

proc parseMessageUid*(line: string): MessageUid =
  ## Parse a UIDL entry. Missing or invalid fields raise Pop3Error.
  let (id, uid) = metadataFields(line)
  MessageUid(id: metadataNumber(id), uid: uid)

proc parseUidl*(lines: seq[string]): seq[MessageUid] =
  for line in lines:
    let stripped = line.strip()
    if stripped.len > 0:
      result.add(parseMessageUid(stripped))

proc unstuffDot*(lines: seq[string]): seq[string] =
  for line in lines:
    if line.startsWith(".."):
      result.add(line[1..^1])
    else:
      result.add(line)

# ---------------------------------------------------------------------------
# Low-level I/O (multisync)
# ---------------------------------------------------------------------------

template runIo(client: Pop3Client | AsyncPop3Client, operation: untyped): untyped =
  when client is Pop3Client:
    waitFor operation
  else:
    await operation

template beginOperation(client: untyped) =
  # Blocking waitFor can also dispatch callbacks that use this client.
  if client.busy:
    raise newPop3Error("POP3 operation already in progress")
  client.busy = true
  defer: client.busy = false

proc sendCommand(client: Pop3Client | AsyncPop3Client,
                 command: string,
                 budget = client.stream.responseBudget()): Future[Pop3Response] {.multisync.} =
  runIo(client, client.stream.send(command & "\r\n"))
  let line = runIo(client, client.stream.readLine(budget))
  result = parseResponse(line)

proc sendCommandChecked(client: Pop3Client | AsyncPop3Client,
                        command: string,
                        budget = client.stream.responseBudget()): Future[Pop3Response] {.multisync.} =
  result = await client.sendCommand(command, budget)
  if not result.ok:
    raise newPop3Error("POP3 command rejected")

proc sendCommandMulti(client: Pop3Client | AsyncPop3Client,
                      command: string): Future[seq[string]] {.multisync.} =
  let stream = client.stream
  let budget = stream.responseBudget()
  discard await client.sendCommandChecked(command, budget)
  while true:
    let line = runIo(client, stream.readLine(budget))
    if line == ".":
      break
    result.add(line)
  result = unstuffDot(result)

proc connect*(client: Pop3Client | AsyncPop3Client) {.multisync.} =
  ## Start a fresh session deadline before connecting and reading the greeting.
  beginOperation(client)
  client.stream.close()
  validateTlsMode(client.useSsl, client.startTls)
  client.stream = newMailStream(client.limits)
  runIo(client, client.stream.open(client.host, client.port, client.useSsl, client.caFile))
  let line = runIo(client, client.stream.readLine())
  let resp = parseResponse(line)
  if not resp.ok:
    client.stream.close()
    raise newPop3Error("POP3 connection rejected")
  client.greeting = resp.message
  if client.startTls:
    try:
      let capabilities = await client.sendCommandMulti("CAPA")
      var offered = false
      for line in capabilities:
        if line.cmpIgnoreCase("STLS") == 0: offered = true
      if not offered or not (await client.sendCommand("STLS")).ok:
        raise newException(MailTlsError, "POP3 STLS unavailable")
      runIo(client, client.stream.upgrade(client.host, client.caFile))
    except Pop3Error:
      client.stream.close()
      raise newException(MailTlsError, "POP3 capability negotiation failed")
    except CatchableError:
      client.stream.close()
      raise

# ---------------------------------------------------------------------------
# AUTHORIZATION commands
# ---------------------------------------------------------------------------

func validateUsername(username: string) =
  if username.len == 0 or not username.allCharsInSet({'!'..'~'}):
    raise newException(ValueError, "Expected a printable POP3 username without spaces")

func validatePassword(password: string) =
  if password.len == 0 or not password.allCharsInSet({' '..'~'}):
    raise newException(ValueError, "Expected a nonempty printable ASCII password")

proc authenticate(client: Pop3Client | AsyncPop3Client, command: string) {.multisync.} =
  let resp = await client.sendCommand(command)
  if not resp.ok:
    raise newAuthError("POP3 authentication rejected")

proc user*(client: Pop3Client | AsyncPop3Client,
           username: string) {.multisync.} =
  ## Send a single printable ASCII username over verified TLS.
  beginOperation(client)
  client.stream.requireTls()
  validateUsername(username)
  await client.authenticate("USER " & username)

proc pass*(client: Pop3Client | AsyncPop3Client,
           password: string) {.multisync.} =
  ## PASS preserves spaces and punctuation over verified TLS.
  beginOperation(client)
  client.stream.requireTls()
  validatePassword(password)
  await client.authenticate("PASS " & password)

proc login*(client: Pop3Client | AsyncPop3Client,
            username, password: string) {.multisync.} =
  ## Validate both arguments before sending USER over verified TLS.
  beginOperation(client)
  client.stream.requireTls()
  validatePassword(password)
  validateUsername(username)
  await client.authenticate("USER " & username)
  await client.authenticate("PASS " & password)

proc apop*(client: Pop3Client | AsyncPop3Client,
           username, digest: string) {.multisync.} =
  ## Send the caller's 32-digit hexadecimal digest over verified TLS.
  beginOperation(client)
  client.stream.requireTls()
  validateUsername(username)
  if digest.len != 32 or not digest.allCharsInSet(HexDigits):
    raise newException(ValueError, "Invalid POP3 APOP digest")
  await client.authenticate("APOP " & username & " " & digest)

# ---------------------------------------------------------------------------
# TRANSACTION commands
# ---------------------------------------------------------------------------

func validateMessageNumber(msgNum: int) =
  if msgNum < 1:
    raise newException(ValueError, "POP3 message numbers start at 1")

proc stat*(client: Pop3Client | AsyncPop3Client): Future[MessageStat] {.multisync.} =
  beginOperation(client)
  let resp = await client.sendCommandChecked("STAT")
  result = parseStat(resp.message)

proc list*(client: Pop3Client | AsyncPop3Client): Future[seq[MessageInfo]] {.multisync.} =
  beginOperation(client)
  let lines = await client.sendCommandMulti("LIST")
  result = parseList(lines)

proc list*(client: Pop3Client | AsyncPop3Client,
           msgNum: int): Future[MessageInfo] {.multisync.} =
  ## A message number below 1 raises ValueError before transmission.
  beginOperation(client)
  validateMessageNumber(msgNum)
  let resp = await client.sendCommandChecked("LIST " & $msgNum)
  result = parseMessageInfo(resp.message)

proc readMessage(stream: MailStream): Future[string] {.async.} =
  var first = true
  while true:
    let remaining = stream.limits.maxMessageBytes - result.len
    # Allow one transparency dot and the CR that readLine strips.
    let line = await stream.readLine(min(remaining, high(int) - 2) + 2)
    if line == ".":
      return
    let start = int(line.startsWith(".."))
    let separator = if first: 0 else: 2
    if line.len - start > remaining - separator:
      stream.close()
      raise newException(MessageTooLargeError, "POP3 message exceeds byte limit")
    if not first:
      result.add("\r\n")
    result.add(line[start..^1])
    first = false

proc retr*(client: Pop3Client | AsyncPop3Client,
           msgNum: int): Future[string] {.multisync.} =
  ## Enforce maxMessageBytes on unstuffed content including internal CRLF.
  ## A message number below 1 raises ValueError before transmission.
  beginOperation(client)
  validateMessageNumber(msgNum)
  discard await client.sendCommandChecked("RETR " & $msgNum)
  result = runIo(client, client.stream.readMessage())

proc dele*(client: Pop3Client | AsyncPop3Client,
           msgNum: int) {.multisync.} =
  ## A message number below 1 raises ValueError before transmission.
  beginOperation(client)
  validateMessageNumber(msgNum)
  discard await client.sendCommandChecked("DELE " & $msgNum)

proc noop*(client: Pop3Client | AsyncPop3Client) {.multisync.} =
  beginOperation(client)
  discard await client.sendCommandChecked("NOOP")

proc rset*(client: Pop3Client | AsyncPop3Client) {.multisync.} =
  beginOperation(client)
  discard await client.sendCommandChecked("RSET")

proc top*(client: Pop3Client | AsyncPop3Client,
          msgNum, lines: int): Future[string] {.multisync.} =
  ## Enforce maxMessageBytes on unstuffed content including internal CRLF.
  ## A message number below 1 raises ValueError before transmission.
  ## Zero lines requests headers only. Negative counts raise ValueError.
  beginOperation(client)
  validateMessageNumber(msgNum)
  if lines < 0:
    raise newException(ValueError, "POP3 TOP line count must be nonnegative")
  discard await client.sendCommandChecked("TOP " & $msgNum & " " & $lines)
  result = runIo(client, client.stream.readMessage())

proc uidl*(client: Pop3Client | AsyncPop3Client): Future[seq[MessageUid]] {.multisync.} =
  beginOperation(client)
  let lines = await client.sendCommandMulti("UIDL")
  result = parseUidl(lines)

proc uidl*(client: Pop3Client | AsyncPop3Client,
           msgNum: int): Future[MessageUid] {.multisync.} =
  ## A message number below 1 raises ValueError before transmission.
  beginOperation(client)
  validateMessageNumber(msgNum)
  let resp = await client.sendCommandChecked("UIDL " & $msgNum)
  result = parseMessageUid(resp.message)

proc quit*(client: Pop3Client | AsyncPop3Client) {.multisync.} =
  ## Both +OK and -ERR trigger bounded TLS shutdown and return no status.
  ## Blank or malformed replies raise Pop3Error. After DELE, reconnect and
  ## check saved UIDs if the reply was invalid or interrupted. The stream
  ## stays closed on error and cleanup never retries QUIT.
  beginOperation(client)
  # Detach before yielding so cleanup cannot issue a second QUIT.
  let stream = move(client.stream)
  defer: stream.close()
  runIo(client, stream.send("QUIT\r\n"))
  let line = runIo(client, stream.readLine())
  if replyStatus(line) == statusUnknown:
    raise newPop3Error("Invalid POP3 QUIT reply")
  runIo(client, stream.shutdownAfterReply())

proc close*(client: Pop3Client | AsyncPop3Client) {.multisync.} =
  ## When idle, attempt QUIT once and suppress errors. This can commit deletions.
  ## Abort other work without QUIT. An in-flight QUIT retains its stream.
  ## Await close() on AsyncPop3Client, even when used in defer.
  if client.busy:
    client.stream.close()
  elif client.stream.isOpen:
    try:
      await client.quit()
    except CatchableError:
      discard
