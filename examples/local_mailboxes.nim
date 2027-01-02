## Run with nim c -r -d:ssl --outdir:build examples/local_mailboxes.nim
import nim_mail/imap
import ../tests/local_server

withServer([reply("* PREAUTH ready\r\n"),
            expectCommand("A1 LIST \"\" \"*\""),
            reply("* LIST () \"/\" {7}\r\n\"Hello\"\r\nA1 OK done\r\n"),
            expectCommand("A2 LSUB \"\" \"*\""),
            reply("* LSUB () NIL {4}\r\nBox \r\nA2 OK done\r\n"),
            expectCommand("A3 STATUS \"Box \" (UIDNEXT)"),
            reply("* STATUS {4}\r\nBox  (UIDNEXT 42)\r\nA3 OK done\r\n"),
            expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
  let client = newImapClient(Loopback, port)
  defer: client.close()
  client.connect()
  doAssert client.list()[0].name == "\"Hello\""
  let name = client.lsub()[0].name
  doAssert name == "Box "
  let status = client.status("\"Box \"", ["UIDNEXT"])
  doAssert status.uidNext == 42
  echo "Subscribed mailbox [", name, "] has next UID ", status.uidNext
