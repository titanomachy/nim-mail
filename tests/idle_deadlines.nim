import std/[asyncdispatch, monotimes, times, unittest]
import nim_mail/imap
import local_server

when defined(futureLogging):
  import std/[asyncfutures, tables]

proc checkDispatcherIdle*() =
  # withTimeout can leave inactive timers queued until their expiry.
  # Nim 2.0 drain subtracts cumulative elapsed time on every iteration.
  let deadline = getMonoTime() + initDuration(seconds = 2)
  while hasPendingOperations() and getMonoTime() < deadline:
    poll(25)
  check not hasPendingOperations()
  when defined(futureLogging):
    for info, count in getFuturesInProgress():
      checkpoint info.fromProc
      check count == 0

template run(call: untyped): untyped =
  when typeof(call) is Future: waitFor call
  else: call

proc checkIdleTimeouts*(client: ImapClient | AsyncImapClient, handshake, shutdown: seq[Step]) =
  let greeting = handshake & @[reply("* PREAUTH [CAPABILITY IMAP4rev1 IDLE] ready\r\n")]
  let baseline = activeDescriptors()
  var tag = 0
  for interval in [1000, 60]:
    let duration = interval
    inc tag
    var script = greeting & @[expectCommand("A" & $tag & " IDLE"), reply("+ listening\r\n")]
    client.limits = MailLimits(connectTimeoutMs: 1000, readTimeoutMs: 300)
    if duration < client.limits.readTimeoutMs:
      script.add expectCommand("DONE")
    script.add expectAbort()
    withServer(script, port):
      client.port = port
      run client.connect()
      expect MailTimeoutError:
        run client.idle(duration, proc(update: string): bool = true)
      check activeDescriptors() == baseline

    inc tag
    let logout = "A" & $tag
    client.limits = MailLimits(connectTimeoutMs: 1000, readTimeoutMs: 1000)
    withServer(greeting & @[expectCommand(logout & " LOGOUT"),
               reply(logout & " OK bye\r\n")] & shutdown, port):
      client.port = port
      run client.connect()
      run client.logout()
    check activeDescriptors() == baseline
