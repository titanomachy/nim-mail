## Run with nim c -r -d:ssl --outdir:build examples/local_store.nim
import std/asyncdispatch
import nim_mail/imap
import ../tests/local_server

proc updateFlags(client: AsyncImapClient) {.async.} =
  await client.connect()
  let mailbox = await client.select("INBOX")
  doAssert mailbox.exists == 1
  discard await client.store("1", "+FLAGS.SILENT", ["\\Seen"])
  let response = await client.uidStore("42", "+FLAGS", @["\\Flagged"])
  let updates = parseFetchResponse(response.untagged)
  doAssert updates.len == 1 and updates[0].uid == 42
  doAssert updates[0].flags == @["\\Seen", "\\Flagged"]
  echo "UID ", updates[0].uid, " flags ", updates[0].flags

withServer([reply("* PREAUTH ready\r\n"),
            expectCommand("A1 SELECT INBOX"),
            reply("* 1 EXISTS\r\nA1 OK selected\r\n"),
            expectCommand("A2 STORE 1 +FLAGS.SILENT (\\Seen)"),
            reply("A2 OK updated\r\n"),
            expectCommand("A3 UID STORE 42 +FLAGS (\\Flagged)"),
            reply("* 1 FETCH (UID 42 FLAGS (\\Seen \\Flagged))\r\nA3 OK updated\r\n"),
            expectCommand("A4 LOGOUT"), reply("A4 OK bye\r\n")], port):
  let client = newAsyncImapClient(Loopback, port)
  defer: waitFor client.close()
  waitFor client.updateFlags()
