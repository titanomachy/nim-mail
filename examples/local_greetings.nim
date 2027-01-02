## Run with nim c -r -d:ssl --outdir:build examples/local_greetings.nim
import std/asyncdispatch
import nim_mail
import ../tests/local_server

withServer([reply("* oK [CAPABILITY IMAP4rev1] ready\r\n"),
            expectCommand("A1 APPEND INBOX {6}"),
            reply("* 1 EXISTS\r\n+ ready\r\n"), expectCommand("sample"),
            reply("A1 OK stored\r\n"),
            expectCommand("A2 STATUS INBOX (MESSAGES RECENT UNSEEN UIDNEXT)"),
            reply("* STATUS INBOX (MESSAGES 2 RECENT 0 UNSEEN 0 UIDNEXT 3)\r\nA2 OK done\r\n"),
            expectCommand("A3 LOGOUT"), reply("* BYE\r\nA3 OK done\r\n")], port):
  let client = newImapClient(Loopback, port)
  defer: client.close()
  client.connect()
  echo "IMAP capabilities: ", client.capabilities
  client.append("INBOX", "sample")
  let info = client.status("INBOX", ["MESSAGES", "RECENT", "UNSEEN", "UIDNEXT"])
  echo info.exists, " messages, ", info.recent, " recent, ", info.unseen, " unseen"
  echo "Next predicted UID: ", info.uidNext

withServer([reply("+O"), pauseMs(5), reply("K ready\r\n"),
            expectCommand("STAT"), reply("+OK  1   42\r\n"),
            expectCommand("UIDL 1"), reply("+OK 1   sample-id\r\n"),
            expectCommand("RETR 1"), reply("+OK\r\nsample\r\n"),
            pauseMs(5), reply(".\r\n"),
            expectCommand("STAT"), reply("+OK 1 42\r\n"),
            expectCommand("QUIT"), reply("+OK bye\r\n")], port):
  let client = newAsyncPop3Client(Loopback, port)
  defer: waitFor client.close()
  waitFor client.connect()
  echo "POP3 greeting: ", client.greeting
  let mailbox = waitFor client.stat()
  if mailbox.count > 0:
    let first = waitFor client.uidl(1)
    echo "First POP3 message ID: ", first.uid
    # Wait for the final dot before starting STAT on this connection.
    let message = waitFor client.retr(first.id)
    echo "Downloaded bytes: ", message.len
    echo "Mailbox count after download: ", (waitFor client.stat()).count
