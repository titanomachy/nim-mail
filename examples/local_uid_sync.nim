## Run with nim c -r --outdir:build examples/local_uid_sync.nim
import std/options
import nim_mail/imap
import ../tests/local_server

withServer([reply("* OK ready\r\n"),
            expectCommand("A1 EXAMINE INBOX"),
            reply("* OK [UIDVALIDITY 8] no messages are recent\r\nA1 OK [READ-ONLY] done\r\n"),
            expectCommand("A2 UID SEARCH ALL"),
            reply("* SEARCH 3 42\r\nA2 OK done\r\n"),
            expectCommand("A3 UID FETCH 3 (UID BODY.PEEK[])"),
            reply("A3 OK gone\r\n"),
            expectCommand("A4 UID FETCH 42 (UID BODY.PEEK[])"),
            reply("* 1 FETCH (UID 42 BODY[] {7}\r\n\r\nHello)\r\nA4 OK done\r\n"),
            expectCommand("A5 SEARCH UNSEEN"),
            reply("* SEARCH\r\nA5 OK done\r\n"),
            expectCommand("A6 LOGOUT"), reply("A6 OK bye\r\n")], port):
  let limits = MailLimits(maxMessageBytes: 1_048_576, sessionTimeoutMs: 15_000)
  let client = newImapClient(Loopback, port, limits = limits)
  defer: client.close()
  client.connect()

  # The application saved these values for this account and mailbox.
  let savedValidity = 7
  let lastProcessedUid = 42
  let snapshot = client.examineUids("INBOX")
  for uid in snapshot.uids:
    if snapshot.uidValidity == savedValidity and uid <= lastProcessedUid:
      continue
    let source = client.uidSource(uid)
    if source.isSome:
      echo "UID ", uid, " returned ", source.get.len, " bytes"
    else:
      echo "UID ", uid, " disappeared after the search"

  # A missing SEARCH reply raises ImapError before we report an empty result.
  if client.search("UNSEEN").len == 0:
    echo "No unseen messages"
