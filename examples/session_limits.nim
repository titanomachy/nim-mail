# nim c -r --outdir:build examples/session_limits.nim
import std/[monotimes, times]
import nim_mail

let
  limits = MailLimits(readTimeoutMs: 3_000)
  client = newImapClient("imap.example.com", limits = limits)
  start = getMonoTime()
  session = startSession(client.limits, start)

# Simulate successive reads without opening a socket or sleeping.
for seconds in [0, 14, 15]:
  let now = start + initDuration(seconds = seconds)
  try:
    echo session.waitMs(limits.readTimeoutMs, now), " ms available for this read"
  except MailTimeoutError:
    echo "Session expired"
    break
