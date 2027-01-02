## Run with nim c -r --outdir:build examples/local_idle.nim
import nim_mail/imap
import ../tests/local_server

withServer([reply("* PREAUTH [CAPABILITY IMAP4rev1 IDLE] ready\r\n"),
            expectCommand("A1 EXAMINE INBOX"), reply("A1 OK ready\r\n"),
            expectCommand("A2 IDLE"), reply("+ listening\r\n* 2 EXISTS\r\n"),
            expectCommand("DONE"), reply("* 1 EXPUNGE\r\nA2 OK done\r\n"),
            expectCommand("A3 IDLE"), reply("+ listening\r\n"),
            expectCommand("DONE"), reply("A3 OK done\r\n"),
            expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
  let limits = MailLimits(readTimeoutMs: 2_000, sessionTimeoutMs: 5_000)
  let client = newImapClient(Loopback, port, limits = limits)
  defer: client.close()
  client.connect()
  discard client.examine("INBOX")
  var updates: seq[string]
  proc receive(update: string): bool =
    updates.add(update)
    false # Request DONE. Queued updates still arrive before completion.

  client.idle(1_000, receive)
  doAssert updates == @["2 EXISTS", "1 EXPUNGE"]
  # A second IDLE can expire quietly on the same connection.
  client.idle(100, receive)
  doAssert updates.len == 2
  for update in updates: echo update

# A shorter read limit can end a quiet session before DONE is due.
withServer([reply("* PREAUTH [CAPABILITY IMAP4rev1 IDLE] ready\r\n"),
            expectCommand("A1 EXAMINE INBOX"), reply("A1 OK ready\r\n"),
            expectCommand("A2 IDLE"), reply("+ listening\r\n"),
            expectAbort()], port):
  let client = newImapClient(Loopback, port, limits = MailLimits(readTimeoutMs: 500))
  defer: client.close()
  client.connect()
  discard client.examine("INBOX")
  try:
    client.idle(2_000, proc(update: string): bool = true)
  except MailTimeoutError:
    echo "IDLE timed out. Reconnect and resynchronize the mailbox."
