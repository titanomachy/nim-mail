## Run with nim c -r --outdir:build examples/local_inbox.nim
import std/options
import nim_mail/imap
import ../tests/local_server

const message = "From: Ada <ada@example.com>\r\nSubject: Lunch tomorrow?\r\n\r\n" &
                "Meet at the station at noon?"

# A local mailbox with three unread messages. The server checks that the
# client opens it read-only and fetches the message without setting Seen.
withServer([reply("* PREAUTH ready\r\n"),
            expectCommand("A1 STATUS INBOX (MESSAGES UNSEEN)"),
            reply("* STATUS INBOX (MESSAGES 128 UNSEEN 3)\r\nA1 OK done\r\n"),
            expectCommand("A2 EXAMINE INBOX"),
            reply("* 128 EXISTS\r\nA2 OK [READ-ONLY] done\r\n"),
            expectCommand("A3 UID SEARCH UNSEEN"),
            reply("* SEARCH 142 154 160\r\nA3 OK done\r\n"),
            expectCommand("A4 UID FETCH 142 (UID BODY.PEEK[])"),
            reply("* 110 FETCH (UID 142 BODY[] {" & $message.len & "}\r\n" &
                  message & ")\r\nA4 OK done\r\n"),
            expectCommand("A5 UID SEARCH UNSEEN"),
            reply("* SEARCH 142 154 160\r\nA5 OK done\r\n"),
            expectCommand("A6 LOGOUT"), reply("* BYE\r\nA6 OK done\r\n")], port):
  let client = newImapClient(Loopback, port)
  defer: client.close()
  client.connect()
  let inbox = client.status("INBOX", ["MESSAGES", "UNSEEN"])
  echo inbox.unseen, " unread out of ", inbox.exists, " messages"

  discard client.examine("INBOX")
  let unread = client.uidSearch("UNSEEN")
  if unread.len > 0:
    let source = client.uidSource(unread[0])
    if source.isSome:
      echo ""
      echo source.get
      echo ""
  echo client.uidSearch("UNSEEN").len, " messages still unread"
