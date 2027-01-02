## Read-only synchronization starts with `examineUids`. Keep the returned
## UIDVALIDITY with saved UIDs for this account and mailbox. Use `uidSource`
## to distinguish a vanished message from an empty one. Lower-level commands
## such as `search` and `fetch` take IMAP syntax directly.
## See the [IMAP guide](https://github.com/titanomachy/nim-mail/blob/master/docs/imap.md).

import std/[net, asyncnet, asyncdispatch, options, sets, strutils]
import ./types, ./private/transport
export types

type
  ImapClientBase*[SocketType] = ref object
    stream: MailStream
    host*: string
    port*: Port
    useSsl*, startTls*: bool
    limits*: MailLimits
    tagCounter: int
    busy: bool
    capabilities*: seq[string]
    caFile*: string

  ImapClient* = ImapClientBase[Socket]
  AsyncImapClient* = ImapClientBase[AsyncSocket]

  ImapResponseKind* = enum
    irkOk, irkNo, irkBad

  ImapResponse* = object
    kind*: ImapResponseKind
    tag*: string
    text*: string
    untagged*: seq[string]

  IdleHandler* = proc(update: string): bool {.closure.}
    ## Return true to keep listening or false to request DONE.

  MailboxInfo* = object
    name*: string
    flags*: seq[string]
    delimiter*: string

  MailboxStatus* = object
    name*: string
    exists*: int
    recent*: int
    unseen*: int
    uidNext*: int
    uidValidity*: int
    flags*: seq[string]
    permanentFlags*: seq[string]

  FetchResult* = object
    id*: int
    uid*: int
    flags*: seq[string]
    size*: int
    headers*: string
    body*: string  ## BODY[] contains the complete, undecoded message source.
    hasSource, hasFlags: bool

  SearchResult* = seq[int]

# ---------------------------------------------------------------------------
# Constructors
# ---------------------------------------------------------------------------

proc newImapClient*(host: string, port = Port(143),
                    useSsl = false, limits = MailLimits(), caFile = "", startTls = false): ImapClient =
  ## Choose useSsl for implicit TLS or startTls for a required upgrade.
  ## Both verify the host with system roots or caFile and require -d:ssl.
  limits.validate()
  result = ImapClient(host: host, port: port, useSsl: useSsl,
                      limits: limits, caFile: caFile, startTls: startTls)

proc newAsyncImapClient*(host: string, port = Port(143),
                         useSsl = false, limits = MailLimits(), caFile = "", startTls = false): AsyncImapClient =
  ## Choose useSsl for implicit TLS or startTls for a required upgrade.
  ## Both verify the host with system roots or caFile and require -d:ssl.
  limits.validate()
  result = AsyncImapClient(host: host, port: port, useSsl: useSsl,
                           limits: limits, caFile: caFile, startTls: startTls)

# ---------------------------------------------------------------------------
# Tag generation
# ---------------------------------------------------------------------------

proc nextTag(client: ImapClientBase): string =
  inc client.tagCounter
  result = "A" & $client.tagCounter

# ---------------------------------------------------------------------------
# Parsing (pure functions — no I/O)
# ---------------------------------------------------------------------------

func startsIgnoreCase(line, prefix: string): bool =
  line.len >= prefix.len and line[0..<prefix.len].cmpIgnoreCase(prefix) == 0

func isSearch(line: string): bool =
  line.cmpIgnoreCase("SEARCH") == 0 or line.startsIgnoreCase("SEARCH ")

func parseCount(value: string): int =
  const limit = min(high(uint32).int64, high(int).int64)
  if value.len == 0:
    raise newImapError("Missing IMAP number")
  var number = 0'i64
  for digit in value:
    if digit notin Digits:
      raise newImapError("Invalid IMAP number")
    number = number * 10 + (ord(digit) - ord('0'))
    if number > limit:
      raise newImapError("IMAP number out of range")
  result = int(number)

func parseIdentifier(value: string): int =
  # Unlike counts, nz-number forbids zero and leading zeroes.
  if value.len notin 1..10 or value[0] == '0':
    raise newImapError("Invalid IMAP identifier")
  result = parseCount(value)

func fetchOffset(line: string, start = 0): int =
  # Match only a numbered FETCH response, never text in a status response.
  var i = start
  while i < line.len and line[i] in Digits: inc i
  if i > start and i + 7 <= line.len and line[i ..< i + 7].cmpIgnoreCase(" FETCH ") == 0:
    return i + 1
  return -1

proc parseFlags*(s: string): seq[string] =
  ## Parse "(\\Seen \\Flagged \\Deleted)" into ``@["\\Seen", "\\Flagged", "\\Deleted"]``
  var inner = s.strip()
  if inner.startsWith("(") and inner.endsWith(")"):
    inner = inner[1..^2]
  if inner.len == 0:
    return @[]
  for flag in inner.split(' '):
    let f = flag.strip()
    if f.len > 0:
      result.add(f)

proc parseCapabilities*(line: string): seq[string] =
  ## Parse "CAPABILITY IMAP4rev1 STARTTLS AUTH=PLAIN" into seq
  var s = line
  if s.startsIgnoreCase("CAPABILITY "):
    s = s[11..^1]
  for cap in s.split(' '):
    let c = cap.strip()
    if c.len > 0:
      result.add(c)

proc parseSearchResponse*(line: string): SearchResult =
  ## Parse "SEARCH 1 2 3 4" into ``@[1, 2, 3, 4]``
  var s = line
  if s.isSearch:
    s = s[6..^1].strip()
  if s.len == 0:
    return @[]
  for part in s.split(' '):
    let p = part.strip()
    if p.len > 0:
      result.add(parseIdentifier(p))

proc takeQuoted(data: string, offset: var int): string =
  inc offset
  while offset < data.len:
    case data[offset]
    of '"':
      inc offset
      return
    of '\\':
      inc offset
      if offset >= data.len or data[offset] notin {'"', '\\'}:
        raise newImapError("Invalid IMAP escape")
    of '\r', '\n', '\0':
      raise newImapError("Invalid quoted IMAP value")
    else: discard
    result.add(data[offset])
    inc offset
  raise newImapError("Unterminated quoted IMAP value")

proc parseLiteralLength(digits: string): int =
  if digits.len == 0 or not digits.allCharsInSet(Digits):
    raise newImapError("Invalid IMAP literal length")
  try:
    result = parseInt(digits)
  except ValueError:
    raise newImapError("Invalid IMAP literal length")

proc takeLiteral(data: string, offset: var int): string =
  let markerEnd = data.find("}\r\n", offset)
  if markerEnd < 0:
    raise newException(IncompleteResponseError, "Incomplete IMAP literal marker")
  let size = parseLiteralLength(data[offset + 1..<markerEnd])
  let start = markerEnd + 3
  if size > data.len - start:
    raise newException(IncompleteResponseError, "Incomplete IMAP literal")
  offset = start + size
  result = data[start..<offset]

proc parseMailboxListLine*(line: string): MailboxInfo =
  ## Parse LIST or LSUB without the untagged prefix. Include the literal
  ## marker and CRLF for literal names. Only quoted names decode escapes.
  var s = line
  if s.startsIgnoreCase("LIST ") or s.startsIgnoreCase("LSUB "):
    s = s[5..^1]

  # Parse flags (...)
  let flagStart = s.find('(')
  let flagEnd = s.find(')')
  if flagStart >= 0 and flagEnd > flagStart:
    result.flags = parseFlags(s[flagStart..flagEnd])
    s = s[flagEnd + 1..^1].strip(trailing = false)

  var offset = 0
  if s.startsWith('"'):
    result.delimiter = takeQuoted(s, offset)
  elif s.startsIgnoreCase("NIL "):
    offset = 3
  else:
    raise newImapError("Invalid LIST delimiter")
  if offset >= s.len or s[offset] != ' ':
    raise newImapError("Missing LIST mailbox")
  while offset < s.len and s[offset] == ' ': inc offset
  if offset < s.len and s[offset] == '"':
    result.name = takeQuoted(s, offset)
  elif offset < s.len and s[offset] == '{':
    result.name = takeLiteral(s, offset)
  else:
    result.name = s[offset..^1].strip(leading = false)

proc parseMailboxList*(lines: seq[string]): seq[MailboxInfo] =
  for line in lines:
    if line.startsIgnoreCase("LIST ") or line.startsIgnoreCase("LSUB "):
      result.add(parseMailboxListLine(line))

proc parseSelectResponse*(lines: seq[string], requireSyncStatus = false): MailboxStatus =
  ## Read numbered EXISTS and RECENT updates independently of OK response text.
  ## For cursor-based sync, require an explicit EXISTS and exactly one UIDVALIDITY.
  var hasExists = false
  for line in lines:
    let stripped = line.strip()
    let upper = stripped.toUpperAscii()
    if upper.len > 0 and upper[0] in Digits:
      let fields = upper.split(' ', 1)
      if fields.len == 2 and fields[0].allCharsInSet(Digits):
        case fields[1]
        of "EXISTS":
          result.exists = parseCount(fields[0])
          hasExists = true
        of "RECENT": result.recent = parseCount(fields[0])
        else: discard
    elif upper.startsWith("FLAGS "):
      result.flags = parseFlags(stripped[6..^1])
    elif upper.startsWith("OK [PERMANENTFLAGS "):
      let s = stripped[19..^1]
      let bracket = s.find(']')
      if bracket > 0:
        result.permanentFlags = parseFlags(s[0..bracket - 1])
    elif upper.startsWith("OK [UIDNEXT "):
      let s = stripped[12..^1]
      let bracket = s.find(']')
      if bracket < 0:
        raise newImapError("Malformed UIDNEXT")
      result.uidNext = parseIdentifier(s[0..<bracket])
    elif upper.startsWith("OK [UIDVALIDITY "):
      if requireSyncStatus and result.uidValidity != 0:
        raise newImapError("Duplicate UIDVALIDITY")
      let s = stripped[16..^1]
      let bracket = s.find(']')
      if bracket < 0:
        raise newImapError("Malformed UIDVALIDITY")
      result.uidValidity = parseIdentifier(s[0..<bracket])
    elif upper.startsWith("OK [UNSEEN "):
      let s = stripped[11..^1]
      let bracket = s.find(']')
      if bracket > 0:
        try: result.unseen = parseInt(s[0..bracket - 1])
        except ValueError: discard
  if requireSyncStatus and (not hasExists or result.uidValidity == 0):
    raise newImapError("Missing EXISTS or UIDVALIDITY")

proc takeAtom(data: string, offset: var int): string =
  let start = offset
  while offset < data.len and data[offset] notin {' ', '(', ')', '"', '{', '\r', '\n'}:
    inc offset
  if start == offset:
    raise newImapError("Missing FETCH value")
  result = data[start..<offset]

proc skipValue(data: string, offset: var int) =
  # Parentheses inside quoted strings and literals do not affect list depth.
  var depth = 0
  while offset < data.len:
    case data[offset]
    of '(':
      inc depth
      inc offset
    of ')':
      if depth == 0: raise newImapError("Missing FETCH value")
      dec depth
      inc offset
    of '"': discard takeQuoted(data, offset)
    of '{': discard takeLiteral(data, offset)
    of ' ': inc offset
    else: discard takeAtom(data, offset)
    if depth == 0: return
  raise newImapError("Incomplete FETCH value")

proc takeKey(data: string, offset: var int): string =
  let start = offset
  # Section names can include a parenthesized list of header fields.
  while offset < data.len and data[offset] notin {' ', '(', ')'}:
    if data[offset] == '[':
      let stop = data.find(']', offset)
      if stop < 0: raise newImapError("Incomplete FETCH section")
      offset = stop
    inc offset
  if start == offset or offset >= data.len or data[offset] != ' ':
    raise newImapError("Invalid FETCH attribute")
  result = data[start..<offset].toUpperAscii()
  inc offset
  if offset >= data.len or data[offset] in {' ', ')'}:
    raise newImapError("Missing FETCH value")

proc parseFetchResponseLine*(line: string): FetchResult =
  ## Parse one complete numbered FETCH response, retaining opaque message bytes.
  let fetchPos = fetchOffset(line)
  if fetchPos < 0: return
  result.id = parseIdentifier(line[0 ..< fetchPos - 1])
  var i = fetchPos + "FETCH ".len
  if i >= line.len or line[i] != '(':
    raise newImapError("Missing FETCH attribute list")
  inc i
  var seen: HashSet[string]
  while i < line.len:
    let key = takeKey(line, i)
    if seen.containsOrIncl(key):
      raise newImapError("Duplicate FETCH attribute")
    case key
    of "FLAGS":
      if line[i] != '(': raise newImapError("Invalid FETCH flags")
      let start = i
      skipValue(line, i)
      result.flags = parseFlags(line[start..<i])
      result.hasFlags = true
    of "UID":
      result.uid = parseIdentifier(takeAtom(line, i))
    of "RFC822.SIZE":
      result.size = parseLiteralLength(takeAtom(line, i))
    of "BODY[]", "BODY[HEADER]", "BODY[TEXT]", "RFC822", "RFC822.HEADER",
       "BODY.PEEK[]", "BODY.PEEK[HEADER]", "BODY.PEEK[TEXT]":
      var value: string
      let present = line[i] in {'{', '"'}
      case line[i]
      of '{': value = takeLiteral(line, i)
      of '"': value = takeQuoted(line, i)
      else:
        if takeAtom(line, i).cmpIgnoreCase("NIL") != 0:
          raise newImapError("Invalid FETCH string")
      if key.contains("HEADER"):
        result.headers = value
      elif key in ["BODY[]", "BODY.PEEK[]"]:
        if result.hasSource: raise newImapError("Duplicate FETCH source")
        result.hasSource = present
        result.body = value
      elif not result.hasSource:
        result.body = value
    else:
      skipValue(line, i)
    if i == line.high and line[i] == ')': return
    if i >= line.len or line[i] != ' ':
      raise newImapError("Malformed FETCH attribute list")
    inc i
  raise newImapError("Incomplete FETCH attribute list")

proc parseFetchResponse*(lines: seq[string]): seq[FetchResult] =
  ## Parse complete untagged responses from fetch or uidFetch. Keep each
  ## literal marker, CRLF, payload and continuation together in one string.
  for line in lines:
    if fetchOffset(line) >= 0:
      result.add(parseFetchResponseLine(line))

# ---------------------------------------------------------------------------
# Low-level I/O (multisync)
# ---------------------------------------------------------------------------

template runIo(client: ImapClient | AsyncImapClient, operation: untyped): untyped =
  when client is ImapClient:
    waitFor operation
  else:
    await operation

proc literalSize(stream: MailStream, digits: string): int =
  try:
    result = parseLiteralLength(digits)
  except ImapError:
    stream.close()
    raise
  if result > stream.limits.maxMessageBytes:
    stream.close()
    raise newException(MessageTooLargeError, "IMAP literal exceeds message limit")

func isFetchLine(line: string): bool =
  line.startsWith("* ") and fetchOffset(line, 2) >= 0

func allowsLiteral(line: string): bool =
  # Tagged replies and untagged status text can end in arbitrary braces.
  for prefix in ["* STATUS ", "* NAMESPACE ", "* ID "]:
    if line.startsIgnoreCase(prefix): return true

func isMessageString(line: string, quote: int): bool =
  if quote < 2 or line[quote - 1] != ' ': return false
  let last = quote - 2
  if line[last] in {']', '>'}: return true
  let start = line.rfind({' ', '('}, 0, last) + 1
  result = line[start..last].toUpperAscii() in ["RFC822", "RFC822.HEADER", "RFC822.TEXT"]

proc readImapLine(stream: MailStream, budget: ResponseBudget, fetchContinuation = false): Future[string] =
  # Watch new bytes only. An escape pair consumes one decoded message byte.
  var quoted, escaped, bounded: bool
  proc observe(line: string, first: int) {.gcsafe.} =
    if not fetchContinuation and not line.isFetchLine:
      stream.consume(budget.metadata, line.len - first)
      return
    for i in first..<line.len:
      if not quoted:
        if line[i] == '"':
          quoted = true
          bounded = isMessageString(line, i)
      elif not escaped and line[i] == '"':
        quoted = false
      elif not escaped and line[i] == '\\':
        escaped = true
      else:
        escaped = false
        if bounded:
          stream.consume(budget.message, 1)
          continue
      stream.consume(budget.metadata, 1)
  # The observer sees CR but readLine consumes LF separately.
  stream.consume(budget.metadata, 1)
  stream.readLine(high(int), observe)

proc readResponseLine(stream: MailStream, budget: ResponseBudget): Future[string] {.async.} =
  var line = await stream.readImapLine(budget)
  if line == "":
    stream.close()
    raise newImapError("Empty IMAP response line")

  # Preserve mailbox literal syntax without charging names to FETCH data.
  let fetch = line.isFetchLine
  let mailboxList = line.startsIgnoreCase("* LIST ") or line.startsIgnoreCase("* LSUB ")
  let canReadLiteral = fetch or mailboxList or line.allowsLiteral
  var prefix = ""
  while canReadLiteral and line.endsWith('}'):
    let braceStart = line.rfind('{')
    if braceStart <= 0 or line[braceStart - 1] notin {' ', '('}:
      break
    let litSize = stream.literalSize(line[braceStart + 1..^2])
    if fetch:
      stream.consume(budget.message, litSize)
    else:
      stream.consume(budget.metadata, litSize)
    if fetch or mailboxList:
      prefix.add(line)
      prefix.add("\r\n")
    else:
      prefix.add(line[0..<braceStart])
    prefix.add(await stream.readBytes(litSize))
    line = await stream.readImapLine(budget, fetch)
  if prefix.len > 0:
    prefix.add(line)
    line = move(prefix)
  return line

proc taggedResponse(line, tag: string): ImapResponse =
  result.tag = tag
  let parts = line[tag.len + 1..^1].split(' ', 1)
  case parts[0].toUpperAscii()
  of "OK": result.kind = irkOk
  of "NO": result.kind = irkNo
  of "BAD": result.kind = irkBad
  else: raise newImapError("Invalid tagged status")
  if parts.len == 2: result.text = parts[1]

proc checkSuccess(response: ImapResponse) =
  case response.kind
  of irkBad: raise newImapError("IMAP command rejected (BAD)")
  of irkNo: raise newImapError("IMAP command rejected (NO)")
  of irkOk: discard

proc readResponse(client: ImapClient | AsyncImapClient,
                  tag: string): Future[ImapResponse] {.multisync.} =
  var untagged: seq[string]
  let budget = client.stream.responseBudget()
  while true:
    let line = runIo(client, client.stream.readResponseLine(budget))
    if line.startsWith(tag & " "):
      result = taggedResponse(line, tag)
      result.untagged = move(untagged)
      return
    elif line.startsWith("* "):
      untagged.add(line[2..^1])

template beginOperation(client: untyped) =
  # Also guard blocking clients against dispatcher callbacks inside waitFor.
  if client.busy:
    raise newImapError("IMAP operation already in progress")
  client.busy = true
  defer: client.busy = false

proc validateCommand(command: string) =
  if command.find({'\r', '\n', '\0'}) >= 0:
    raise newException(ValueError, "IMAP command contains CR, LF or NUL")

proc sendCommand(client: ImapClient | AsyncImapClient,
                 command: string): Future[ImapResponse] {.multisync.} =
  validateCommand(command)
  let tag = client.nextTag()
  runIo(client, client.stream.send(tag & " " & command & "\r\n"))
  result = await client.readResponse(tag)

proc sendCommandChecked(client: ImapClient | AsyncImapClient,
                        command: string): Future[ImapResponse] {.multisync.} =
  beginOperation(client)
  result = await client.sendCommand(command)
  result.checkSuccess()

# ---------------------------------------------------------------------------
# Authentication commands
# ---------------------------------------------------------------------------

proc refreshCapabilities(client: ImapClient | AsyncImapClient) {.multisync.} =
  let resp = await client.sendCommand("CAPABILITY")
  resp.checkSuccess()
  for line in resp.untagged:
    if line.toUpperAscii.startsWith("CAPABILITY "):
      client.capabilities = parseCapabilities(line[11..^1])
      return
  raise newImapError("Missing IMAP capabilities")

proc capability*(client: ImapClient | AsyncImapClient): Future[seq[string]] {.multisync.} =
  beginOperation(client)
  await client.refreshCapabilities()
  result = client.capabilities

func hasCapability(client: ImapClientBase, name: string): bool =
  for item in client.capabilities:
    if item.cmpIgnoreCase(name) == 0: return true

proc readCapabilityCode(client: ImapClientBase, text: string) =
  if text.startsIgnoreCase("[CAPABILITY "):
    let stop = text.find(']')
    if stop >= 0:
      client.capabilities = parseCapabilities(text[12..<stop])

proc connect*(client: ImapClient | AsyncImapClient) {.multisync.} =
  ## Start a fresh session deadline. Only untagged OK and PREAUTH greetings
  ## are accepted. Other greetings close the stream and raise ImapError.
  beginOperation(client)
  client.stream.close()
  validateTlsMode(client.useSsl, client.startTls)
  client.stream = newMailStream(client.limits)
  runIo(client, client.stream.open(client.host, client.port, client.useSsl, client.caFile))
  client.capabilities.setLen(0)
  let greeting = runIo(client, client.stream.readLine())
  let fields = greeting.split(' ', 2)
  if fields.len < 2 or fields[0] != "*" or
      fields[1].toUpperAscii() notin ["OK", "PREAUTH"]:
    client.stream.close()
    raise newImapError("Invalid IMAP greeting")
  if fields.len == 3:
    client.readCapabilityCode(fields[2])
  if client.startTls:
    try:
      await client.refreshCapabilities()
      if not client.hasCapability("STARTTLS") or
          (await client.sendCommand("STARTTLS")).kind != irkOk:
        raise newException(MailTlsError, "IMAP STARTTLS unavailable")
      runIo(client, client.stream.upgrade(client.host, client.caFile))
      client.capabilities.setLen(0)
      await client.refreshCapabilities()
    except ImapError:
      client.stream.close()
      raise newException(MailTlsError, "IMAP capability negotiation failed")
    except CatchableError:
      client.stream.close()
      raise

func quotedArgument(value: string): string =
  result = "\""
  for c in value:
    if c notin {' '..'~'}:
      raise newException(ValueError, "IMAP argument requires printable ASCII")
    if c in {'"', '\\'}: result.add('\\')
    result.add(c)
  result.add('"')

proc login*(client: ImapClient | AsyncImapClient,
            username, password: string) {.multisync.} =
  ## LOGIN requires verified TLS and printable ASCII credentials.
  ## Reject LOGINDISABLED before transmitting either credential.
  beginOperation(client)
  client.stream.requireTls()
  let command = "LOGIN " & quotedArgument(username) & " " & quotedArgument(password)
  if client.capabilities.len == 0:
    await client.refreshCapabilities()
  if client.hasCapability("LOGINDISABLED"):
    raise newAuthError("Server disabled LOGIN")
  client.stream.requireTls()
  let resp = await client.sendCommand(command)
  if resp.kind != irkOk:
    raise newAuthError("IMAP login rejected")
  # Capabilities can change upon authentication.
  client.capabilities.setLen(0)
  for line in resp.untagged:
    if line.toUpperAscii.startsWith("CAPABILITY "):
      client.capabilities = parseCapabilities(line[11..^1])
  client.readCapabilityCode(resp.text)

proc logout*(client: ImapClient | AsyncImapClient) {.multisync.} =
  ## Wait for the matching tagged reply, then send TLS close_notify within
  ## the session budget. An interrupted reply raises IncompleteResponseError.
  beginOperation(client)
  let stream = client.stream
  defer: stream.close()
  discard await client.sendCommand("LOGOUT")
  runIo(client, stream.shutdownAfterReply())

# ---------------------------------------------------------------------------
# Mailbox commands
# ---------------------------------------------------------------------------

proc runIdle(stream: MailStream, tag: string, durationMs: int,
             onUpdate: IdleHandler) {.async.} =
  type Phase = enum waitingForContinuation, listening, finishing
  var phase = waitingForContinuation
  var stop, completed: bool
  defer:
    # A failed callback or incomplete exchange leaves the wire out of sync.
    if not completed: stream.close()

  let budget = stream.responseBudget()
  await stream.send(tag & " IDLE\r\n")
  while true:
    if phase == listening and (stop or stream.writeDue):
      await stream.sendScheduled()
    let line = await stream.readResponseLine(budget)
    if phase == listening and not stream.writePending:
      phase = finishing
    if line.startsWith("* "):
      if line.cmpIgnoreCase("* BYE") == 0 or line.startsIgnoreCase("* BYE "):
        raise newException(IncompleteResponseError, "Server ended IMAP IDLE")
      if not onUpdate(line[2..^1]): stop = true
    elif phase == waitingForContinuation and (line == "+" or line.startsWith("+ ")):
      phase = listening
      stream.scheduleWrite("DONE\r\n", durationMs)
    elif line.startsWith(tag & " "):
      let response = taggedResponse(line, tag)
      if response.kind == irkOk and phase != finishing:
        raise newImapError("Unexpected IMAP IDLE completion")
      stream.cancelScheduledWrite()
      completed = true
      response.checkSuccess()
      return
    else:
      raise newImapError("Unexpected IMAP IDLE response")

proc idle*(client: ImapClient | AsyncImapClient, durationMs: int,
           onUpdate: IdleHandler) {.multisync.} =
  ## Listen for live updates after EXAMINE or SELECT. Requires advertised IDLE.
  ## The handler receives each complete untagged response without "* " or CRLF.
  ## Return false to send DONE early. Queued updates still reach the handler
  ## until the tagged reply. Wait for idle to finish before issuing commands.
  ## Allow readTimeoutMs and the remaining session budget to cover durationMs
  ## plus completion. Each repeat call shares the remaining session budget.
  ## Sending DONE does not restart the pending read. Exhausting either
  ## budget raises MailTimeoutError and closes the connection. Failed writes,
  ## handler exceptions and close also abort the connection. Await an
  ## outstanding async idle even after close.
  if durationMs < 1 or durationMs > high(int32) or onUpdate == nil:
    raise newException(ValueError, "IMAP IDLE requires a valid duration and handler")
  beginOperation(client)
  if client.capabilities.len == 0:
    await client.refreshCapabilities()
  if not client.hasCapability("IDLE"):
    raise newImapError("IMAP IDLE unavailable")
  runIo(client, client.stream.runIdle(client.nextTag(), durationMs, onUpdate))

proc select*(client: ImapClient | AsyncImapClient,
             mailbox: string): Future[MailboxStatus] {.multisync.} =
  let resp = await client.sendCommandChecked("SELECT " & mailbox)
  result = parseSelectResponse(resp.untagged)
  result.name = mailbox

proc examine*(client: ImapClient | AsyncImapClient,
              mailbox: string, requireSyncStatus = false): Future[MailboxStatus] {.multisync.} =
  ## Open a mailbox read-only. With requireSyncStatus, raise ImapError unless
  ## the server reports at least one EXISTS count and exactly one UIDVALIDITY.
  ## An explicit zero count is valid. The latest count wins.
  let resp = await client.sendCommandChecked("EXAMINE " & mailbox)
  result = parseSelectResponse(resp.untagged, requireSyncStatus)
  result.name = mailbox

proc list*(client: ImapClient | AsyncImapClient,
           reference = "\"\"", pattern = "\"*\""): Future[seq[MailboxInfo]] {.multisync.} =
  let resp = await client.sendCommandChecked("LIST " & reference & " " & pattern)
  result = parseMailboxList(resp.untagged)

proc lsub*(client: ImapClient | AsyncImapClient,
           reference = "\"\"", pattern = "\"*\""): Future[seq[MailboxInfo]] {.multisync.} =
  let resp = await client.sendCommandChecked("LSUB " & reference & " " & pattern)
  result = parseMailboxList(resp.untagged)

proc statusCommand(client: ImapClient | AsyncImapClient,
                   mailbox, itemStr: string): Future[MailboxStatus] {.multisync.} =
  let resp = await client.sendCommandChecked("STATUS " & mailbox & " " & itemStr)
  result.name = mailbox
  for line in resp.untagged:
    if line.startsIgnoreCase("STATUS "):
      let parenStart = line.rfind('(')
      if parenStart < 0 or not line.endsWith(')'):
        raise newImapError("Malformed STATUS list")
      let parts = line[parenStart + 1..^2].splitWhitespace()
      if parts.len mod 2 != 0:
        raise newImapError("Missing STATUS value")
      var i = 0
      while i < parts.len - 1:
        case parts[i].toUpperAscii()
        of "MESSAGES": result.exists = parseCount(parts[i + 1])
        of "RECENT": result.recent = parseCount(parts[i + 1])
        of "UNSEEN": result.unseen = parseCount(parts[i + 1])
        of "UIDNEXT":
          result.uidNext = parseIdentifier(parts[i + 1])
        of "UIDVALIDITY":
          result.uidValidity = parseIdentifier(parts[i + 1])
        else: discard
        i += 2

# Materialize openArray arguments before entering an async iterator.
proc status*(client: ImapClient, mailbox: string,
             items: openArray[string]): MailboxStatus =
  ## Query mailbox counters. Malformed lists, counts and identifiers raise ImapError.
  client.statusCommand(mailbox, "(" & items.join(" ") & ")")

proc status*(client: AsyncImapClient, mailbox: string,
             items: openArray[string]): Future[MailboxStatus] =
  ## Query mailbox counters asynchronously. Invalid counts raise ImapError.
  client.statusCommand(mailbox, "(" & items.join(" ") & ")")

proc create*(client: ImapClient | AsyncImapClient,
             mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("CREATE " & mailbox)

proc delete*(client: ImapClient | AsyncImapClient,
             mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("DELETE " & mailbox)

proc rename*(client: ImapClient | AsyncImapClient,
             oldName, newName: string) {.multisync.} =
  discard await client.sendCommandChecked("RENAME " & oldName & " " & newName)

proc subscribe*(client: ImapClient | AsyncImapClient,
                mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("SUBSCRIBE " & mailbox)

proc unsubscribe*(client: ImapClient | AsyncImapClient,
                  mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("UNSUBSCRIBE " & mailbox)

# ---------------------------------------------------------------------------
# Message commands
# ---------------------------------------------------------------------------

proc fetch*(client: ImapClient | AsyncImapClient,
            sequence: string,
            items: string): Future[ImapResponse] {.multisync.} =
  result = await client.sendCommandChecked("FETCH " & sequence & " " & items)

proc requiredSearch(response: ImapResponse): SearchResult =
  for line in response.untagged:
    if line.isSearch:
      return parseSearchResponse(line)
  raise newImapError("Missing SEARCH response")

proc search*(client: ImapClient | AsyncImapClient,
             criteria: string): Future[SearchResult] {.multisync.} =
  ## Return matching sequence numbers. A missing SEARCH reply raises ImapError.
  let resp = await client.sendCommandChecked("SEARCH " & criteria)
  result = requiredSearch(resp)

proc storeCommand(command, sequence, action: string, flags: openArray[string]): string =
  # Materialize the borrowed flags before sendCommandChecked can suspend.
  command & " " & sequence & " " & action & " (" & flags.join(" ") & ")"

proc store*(client: ImapClient, sequence, action: string,
            flags: openArray[string]): ImapResponse =
  ## Update flags by sequence number. Tagged NO or BAD raises ImapError.
  client.sendCommandChecked(storeCommand("STORE", sequence, action, flags))

proc store*(client: AsyncImapClient, sequence, action: string,
            flags: openArray[string]): Future[ImapResponse] =
  ## Update flags by sequence number. Tagged NO or BAD raises ImapError.
  client.sendCommandChecked(storeCommand("STORE", sequence, action, flags))

proc copy*(client: ImapClient | AsyncImapClient,
           sequence: string, mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("COPY " & sequence & " " & mailbox)

proc expunge*(client: ImapClient | AsyncImapClient) {.multisync.} =
  discard await client.sendCommandChecked("EXPUNGE")

proc appendCommand(client: ImapClient | AsyncImapClient,
                   cmd, message: string): Future[void] {.multisync.} =
  beginOperation(client)
  validateCommand(cmd)
  let stream = client.stream
  let budget = stream.responseBudget()
  if message.len > budget.message:
    raise newException(MessageTooLargeError, "APPEND exceeds message limit")
  let tag = client.nextTag()
  var sent = false
  var response: ImapResponse
  try:
    runIo(client, stream.send(tag & " " & cmd & "\r\n"))
    while true:
      let line = runIo(client, stream.readResponseLine(budget))
      if line.startsWith(tag & " "):
        response = taggedResponse(line, tag)
        if not sent and response.kind == irkOk:
          raise newImapError("Premature APPEND completion")
        break
      if line.cmpIgnoreCase("* BYE") == 0 or line.startsIgnoreCase("* BYE "):
        raise newImapError("Server closed during APPEND")
      if line.startsWith("* "): continue
      if sent or (line != "+" and not line.startsWith("+ ")):
        raise newImapError("Unexpected APPEND response")
      runIo(client, stream.send(message & "\r\n"))
      sent = true
  except CatchableError:
    stream.close()
    raise
  # Tagged NO/BAD ends the exchange without losing synchronization.
  response.checkSuccess()

func appendHeader(mailbox: string, size: int, flags: openArray[string]): string =
  result = "APPEND " & mailbox
  if flags.len > 0:
    result.add(" (" & flags.join(" ") & ")")
  result.add(" {" & $size & "}")

proc append*(client: ImapClient, mailbox, message: string,
             flags: openArray[string] = []): void =
  ## Store raw message bytes after continuation. Reject unsafe headers and
  ## messages exceeding maxMessageBytes before writing the command.
  client.appendCommand(appendHeader(mailbox, message.len, flags), message)

proc append*(client: AsyncImapClient, mailbox, message: string,
             flags: openArray[string] = []): Future[void] =
  ## Store raw message bytes asynchronously under the same APPEND limits.
  client.appendCommand(appendHeader(mailbox, message.len, flags), message)

proc noop*(client: ImapClient | AsyncImapClient) {.multisync.} =
  discard await client.sendCommandChecked("NOOP")

proc closeMailbox*(client: ImapClient | AsyncImapClient) {.multisync.} =
  discard await client.sendCommandChecked("CLOSE")

# ---------------------------------------------------------------------------
# UID commands
# ---------------------------------------------------------------------------

proc uidFetch*(client: ImapClient | AsyncImapClient,
               sequence: string,
               items: string): Future[ImapResponse] {.multisync.} =
  result = await client.sendCommandChecked("UID FETCH " & sequence & " " & items)

proc uidSearch*(client: ImapClient | AsyncImapClient,
                criteria: string): Future[SearchResult] {.multisync.} =
  ## Return matching UIDs. A missing SEARCH reply raises ImapError.
  let resp = await client.sendCommandChecked("UID SEARCH " & criteria)
  result = requiredSearch(resp)

proc examineUids*(client: ImapClient | AsyncImapClient, mailbox: string):
    Future[tuple[uidValidity: int, uids: SearchResult]] {.multisync.} =
  ## Open a mailbox read-only and list all UIDs regardless of flags.
  ## Pass the mailbox name without quotes. Discard saved UIDs for this
  ## account and mailbox when UIDVALIDITY changes.
  if mailbox.len == 0:
    raise newException(ValueError, "Empty IMAP mailbox name")
  let argument = if mailbox.allCharsInSet(IdentChars + {'-', '.', '/'}):
                   mailbox
                 else:
                   quotedArgument(mailbox)
  let status = await client.examine(argument)
  if status.uidValidity <= 0:
    raise newImapError("Missing or invalid UIDVALIDITY")
  result.uidValidity = status.uidValidity
  result.uids = await client.uidSearch("ALL")

proc uidSource*(client: ImapClient | AsyncImapClient, uid: int):
    Future[Option[string]] {.multisync.} =
  ## Fetch the complete source without setting the Seen flag. A successful
  ## command with no message returns none. A mismatched UID raises ImapError.
  if uid <= 0 or uid.uint64 > high(uint32).uint64:
    raise newException(ValueError, "Invalid IMAP UID")
  let response = await client.uidFetch($uid, "(UID BODY.PEEK[])")
  for message in parseFetchResponse(response.untagged):
    # Other sessions may cause unsolicited flag updates during a fetch.
    if not message.hasSource and message.hasFlags:
      continue
    if message.uid != uid:
      raise newImapError("Unexpected UID in IMAP FETCH")
    if not message.hasSource or result.isSome:
      raise newImapError("Expected one complete IMAP message source")
    result = some(message.body)

proc uidStore*(client: ImapClient, sequence, action: string,
               flags: openArray[string]): ImapResponse =
  ## Update flags by UID. Tagged NO or BAD raises ImapError.
  client.sendCommandChecked(storeCommand("UID STORE", sequence, action, flags))

proc uidStore*(client: AsyncImapClient, sequence, action: string,
               flags: openArray[string]): Future[ImapResponse] =
  ## Update flags by UID. Tagged NO or BAD raises ImapError.
  client.sendCommandChecked(storeCommand("UID STORE", sequence, action, flags))

proc uidCopy*(client: ImapClient | AsyncImapClient,
              sequence: string, mailbox: string) {.multisync.} =
  discard await client.sendCommandChecked("UID COPY " & sequence & " " & mailbox)

# ---------------------------------------------------------------------------
# Connection management
# ---------------------------------------------------------------------------

proc close*(client: ImapClient | AsyncImapClient) {.multisync.} =
  ## Log out once if connected. For cleanup, suppress logout errors.
  ## Abort the connection if a command is still in progress.
  ## Await close() on AsyncImapClient, even when used in defer.
  ## Use logout explicitly when the caller needs to observe failures.
  if client.busy:
    client.stream.close()
  elif client.stream.isOpen:
    try:
      await client.logout()
    except CatchableError:
      discard
