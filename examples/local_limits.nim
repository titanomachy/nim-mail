## Run with nim c -r --outdir:build examples/local_limits.nim
import std/asyncdispatch
import nim_mail
import ../tests/local_server

let limits = MailLimits(maxMessageBytes: 8)

withServer([reply("* OK ready\r\n"), expectCommand("A1 UID FETCH 42 (BODY.PEEK[])"),
            reply("* 1 FETCH (BODY[] {9}\r\n"), expectDisconnect()], port):
  let client = newImapClient(Loopback, port, limits = limits)
  defer: client.close()
  client.connect()
  try:
    discard client.uidFetch("42", "(BODY.PEEK[])")
  except MessageTooLargeError:
    echo "IMAP rejected the announced 9 bytes before downloading the message"

withServer([reply("+OK ready\r\n"), expectCommand("RETR 1"),
            reply("+OK message\r\n..ab\r\nxyz\r\n.\r\n"),
            expectCommand("QUIT"), reply("+OK bye\r\n")], port):
  let client = newAsyncPop3Client(Loopback, port, limits = limits)
  defer: waitFor client.close()
  waitFor client.connect()
  let message = waitFor client.retr(1)
  echo "POP3 returned ", message.len, " bytes after dot removal"
